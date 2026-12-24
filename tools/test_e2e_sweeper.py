import base64
import importlib.util
import json
import pathlib
import shutil
import subprocess
import unittest
from datetime import datetime, timedelta, timezone

ROOT = pathlib.Path(__file__).resolve().parent.parent
CHART = ROOT / "charts" / "e2e-sweeper"
spec = importlib.util.spec_from_file_location("sweep", CHART / "files" / "sweep.py")
sweep = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sweep)

NOW = datetime(2026, 1, 10, tzinfo=timezone.utc)
HOST = "usersrole.non.jdwlabs.com"
ADMIN = "e2e-admin-bot@example.com"
ENV = {"SWEEP_API_HOST": HOST, "SWEEP_ADMIN_EMAIL": ADMIN, "SWEEP_ADMIN_PASSWORD": "not-printed"}


def user(number, email, age_hours=48):
    created = (NOW - timedelta(hours=age_hours)).isoformat().replace("+00:00", "Z")
    return {"id": number, "emailAddress": email, "createdTime": created}


class FakeApi:
    def __init__(self, users, issuer=f"https://{HOST}:443", delete_status=204):
        self.users, self.delete_status, self.calls = users, delete_status, []
        payload = base64.urlsafe_b64encode(json.dumps({"iss": issuer}).encode()).decode().rstrip("=")
        self.token = f"h.{payload}.s"

    def request(self, method, path, body=None, token=None):
        self.calls.append((method, path))
        if path == "/auth/authenticate":
            return 200, {"jwtToken": self.token}
        if method == "GET":
            page = int(path.split("page=")[1].split("&")[0])
            return 200, self.users[page * 100:(page + 1) * 100]
        return self.delete_status, None

    def deleted_users(self):
        return [int(p.rsplit("/", 1)[1]) for m, p in self.calls if m == "DELETE" and p.startswith("/api/users/")]


def run(api, **env):
    lines = []
    code = sweep.main({**ENV, **env}, api=api, now=NOW, log=lines.append)
    return code, lines


class SweeperTest(unittest.TestCase):
    def test_deletes_old_throwaway_users_profile_first(self):
        api = FakeApi([user(1, "e2e-ab12-w0-1@example.com"), user(2, "parity-1f2e3d4c@example.com")])
        self.assertEqual(run(api, SWEEP_DRY_RUN="false")[0], 0)
        self.assertEqual(api.deleted_users(), [1, 2])
        self.assertLess(api.calls.index(("DELETE", "/api/profiles/by-user/1")),
                        api.calls.index(("DELETE", "/api/users/1")))

    def test_near_miss_names_survive(self):
        survivors = [
            "e2e@example.com", "e2euser@example.com", "e2e_run@example.com", "E2E-run@example.com",
            "xe2e-run@example.com", "my.e2e-run@example.com", "parity@example.com",
            "parityx-1@example.com", "e2e-run@jdwlabs.com", "e2e-run@example.org",
            "e2e-run@example.com.evil.test", "e2e-run@sub.example.com", " e2e-run@example.com",
            "e2e-run@example.com ", "e2e-@example.com", "jacob@jdwlabs.com",
            "e2e-seeded-user@example.com", "e2e-seeded-admin@example.com", ADMIN,
        ]
        api = FakeApi([user(i, email) for i, email in enumerate(survivors, 1)])
        run(api, SWEEP_DRY_RUN="false")
        self.assertEqual(api.deleted_users(), [])

    def test_age_is_required_and_readable(self):
        api = FakeApi([
            user(1, "e2e-fresh@example.com", age_hours=23.9),
            user(2, "e2e-future@example.com", age_hours=-5),
            {"id": 3, "emailAddress": "e2e-undated@example.com"},
            {"id": 4, "emailAddress": "e2e-naive@example.com", "createdTime": "2020-01-01T00:00:00"},
            user(5, "e2e-old@example.com", age_hours=24),
        ])
        run(api, SWEEP_DRY_RUN="false")
        self.assertEqual(api.deleted_users(), [5])

    def test_dry_run_is_the_default_and_deletes_nothing(self):
        for env in ({}, {"SWEEP_DRY_RUN": "no"}, {"SWEEP_DRY_RUN": "False"}):
            api = FakeApi([user(1, "e2e-old@example.com")])
            _, lines = run(api, **env)
            self.assertEqual(api.deleted_users(), [], env)
            self.assertTrue(any("would delete e2e-old@example.com" in line for line in lines))
            self.assertNotIn("not-printed", "\n".join(lines))

    def test_reads_every_page_before_deleting(self):
        api = FakeApi([user(i, f"e2e-{i}@example.com") for i in range(1, 251)])
        run(api, SWEEP_DRY_RUN="false")
        self.assertEqual(len(api.deleted_users()), 250)
        last_list = max(i for i, (m, p) in enumerate(api.calls) if m == "GET")
        self.assertLess(last_list, min(i for i, (m, _) in enumerate(api.calls) if m == "DELETE"))

    def test_refuses_prd_before_sending_anything(self):
        for host in ("usersrole.prd.jdwlabs.com", "platform-gateway-nginx.nginx-gateway.svc", ""):
            api = FakeApi([])
            with self.assertRaises(sweep.Refused):
                run(api, SWEEP_API_HOST=host)
            self.assertEqual(api.calls, [])

    def test_refuses_a_backend_that_issues_prd_tokens(self):
        api = FakeApi([user(1, "e2e-old@example.com")], issuer="https://usersrole.prd.jdwlabs.com:443")
        with self.assertRaises(sweep.Refused):
            run(api, SWEEP_DRY_RUN="false")
        self.assertEqual(api.calls, [("POST", "/auth/authenticate")])

    def test_refuses_an_age_under_a_day(self):
        with self.assertRaises(sweep.Refused):
            run(FakeApi([]), SWEEP_MIN_AGE_HOURS="1")

    def test_refuses_unusable_settings_before_sending_anything(self):
        for settings in (
            {"SWEEP_MIN_AGE_HOURS": "a day"},
            {"SWEEP_ADMIN_EMAIL": ""},
            {"SWEEP_ADMIN_PASSWORD": ""},
        ):
            api = FakeApi([])
            with self.assertRaises(sweep.Refused):
                run(api, **settings)
            self.assertEqual(api.calls, [])

    def test_a_failed_delete_fails_the_job(self):
        api = FakeApi([user(1, "e2e-old@example.com")], delete_status=500)
        self.assertEqual(run(api, SWEEP_DRY_RUN="false")[0], 1)
        self.assertEqual(api.deleted_users(), [])


@unittest.skipUnless(shutil.which("helm"), "helm is not installed")
class ChartTest(unittest.TestCase):
    def render(self, *args):
        return subprocess.run(
            ["helm", "template", "sweeper", str(CHART), "-f", str(CHART / "values-non.yaml"), *args],
            capture_output=True, text=True,
        )

    def test_renders_nothing_until_enabled(self):
        result = self.render()
        self.assertEqual((result.returncode, result.stdout.strip()), (0, ""), result.stderr)

    def test_enabled_is_still_a_dry_run(self):
        result = self.render("--set", "enabled=true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r'name: SWEEP_DRY_RUN\s+value: "true"')
        self.assertIn("kind: CronJob", result.stdout)

    def test_refuses_to_render_outside_non(self):
        result = self.render("--set", "enabled=true", "--set", "environment=prd")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("non only", result.stderr)


if __name__ == "__main__":
    unittest.main()
