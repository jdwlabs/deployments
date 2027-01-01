"""Render tests for the post-sync end-to-end gate the backend charts include."""

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
CHARTS = ROOT / "charts"
GATED = ("usersrole", "identity-service", "profile-service")


@unittest.skipUnless(shutil.which("helm"), "helm is not installed")
class GateRenderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.charts = Path(cls.tmp.name)
        for name in ("common", "e2e-gate", *GATED):
            shutil.copytree(CHARTS / name, cls.charts / name, ignore=shutil.ignore_patterns("charts"))
        for name in GATED:
            subprocess.run(["helm", "dependency", "build", str(cls.charts / name)],
                           check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def render(self, chart, environment, *args, namespace=None):
        path = self.charts / chart
        return subprocess.run(
            ["helm", "template", f"jdwlabs-{chart}-{environment}", str(path),
             "--namespace", namespace or f"jdwlabs-{environment}",
             "-f", str(path / "values.yaml"), "-f", str(path / f"values-{environment}.yaml"), *args],
            capture_output=True, text=True,
        )

    def gate(self, chart, environment):
        result = self.render(chart, environment, "--set", "e2eGate.enabled=true")
        self.assertEqual(result.returncode, 0, result.stderr)
        documents = [d for d in yaml.safe_load_all(result.stdout) if d]
        name = f"e2e-gate-jdwlabs-{chart}-{environment}"
        ours = {d["kind"]: d for d in documents if d["metadata"]["name"] == name}
        self.assertEqual(set(ours), {"ExternalSecret", "Job", "PrometheusRule"})
        return ours, documents

    def test_off_in_every_environment(self):
        for chart in GATED:
            for environment in ("non", "prd"):
                with self.subTest(chart=chart, environment=environment):
                    result = self.render(chart, environment)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertNotIn("e2e-gate", result.stdout.replace("helm.sh/chart", ""))

    def test_a_quoted_false_stays_off(self):
        result = self.render("usersrole", "non", "--set-string", "e2eGate.enabled=false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("kind: Job", result.stdout)

    def test_refuses_a_switch_that_is_not_a_boolean(self):
        for value in ("yes", "False", "1", ""):
            with self.subTest(value=value):
                result = self.render("usersrole", "non", "--set-string", f"e2eGate.enabled={value}")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must be true or false", result.stderr)

    def test_job_is_a_bounded_post_sync_hook(self):
        for chart in GATED:
            with self.subTest(chart=chart):
                ours, _ = self.gate(chart, "non")
                job = ours["Job"]
                self.assertEqual(job["metadata"]["annotations"], {
                    "argocd.argoproj.io/hook": "PostSync",
                    "argocd.argoproj.io/hook-delete-policy": "BeforeHookCreation",
                })
                self.assertEqual(job["spec"]["backoffLimit"], 0)
                self.assertEqual(job["spec"]["activeDeadlineSeconds"], 600)
                container = job["spec"]["template"]["spec"]["containers"][0]
                self.assertEqual(container["resources"]["requests"]["cpu"], "50m")
                self.assertEqual(container["resources"]["limits"]["cpu"], "250m")
                self.assertIn("@sha256:", container["image"])

    def test_job_pods_stay_out_of_the_app_service(self):
        for chart in GATED:
            with self.subTest(chart=chart):
                ours, documents = self.gate(chart, "non")
                labels = ours["Job"]["spec"]["template"]["metadata"]["labels"]
                selectors = [d["spec"]["selector"] for d in documents if d["kind"] == "Service"]
                self.assertTrue(selectors)
                for selector in selectors:
                    self.assertFalse(selector.items() <= labels.items(), selector)

    def environment_of(self, ours):
        container = ours["Job"]["spec"]["template"]["spec"]["containers"][0]
        return {e["name"]: e.get("value") for e in container["env"]}

    def test_non_runs_the_non_profile_and_warns(self):
        ours, _ = self.gate("usersrole", "non")
        env = self.environment_of(ours)
        self.assertEqual(env["E2E_PROFILE"], "non-incluster")
        self.assertIn("E2E_ADMIN_PASSWORD", env)
        rule = ours["PrometheusRule"]["spec"]["groups"][0]["rules"][0]
        self.assertEqual(rule["labels"]["severity"], "warning")
        self.assertEqual(
            rule["expr"],
            'kube_job_failed{namespace="jdwlabs-non", job_name="e2e-gate-jdwlabs-usersrole-non",'
            ' condition="true"} > 0',
        )

    def test_prd_is_never_given_an_admin_and_pages(self):
        ours, _ = self.gate("usersrole", "prd")
        env = self.environment_of(ours)
        self.assertEqual(env["E2E_PROFILE"], "prd-incluster")
        self.assertNotIn("E2E_ADMIN_EMAIL", env)
        remotes = [d["remoteRef"] for d in ours["ExternalSecret"]["spec"]["data"]]
        self.assertEqual({r["key"] for r in remotes}, {"jdwlabs/e2e/prd"})
        self.assertEqual({r["property"] for r in remotes}, {"user_username", "user_password"})
        rule = ours["PrometheusRule"]["spec"]["groups"][0]["rules"][0]
        self.assertEqual(rule["labels"]["severity"], "critical")

    def test_refuses_a_namespace_with_no_environment(self):
        result = self.render("usersrole", "non", "--set", "e2eGate.enabled=true", namespace="default")
        self.assertNotEqual(result.returncode, 0)


class GateFilesTest(unittest.TestCase):
    def test_switch_is_only_in_environment_values(self):
        # values-prd.yaml has a code owner and values.yaml has none.
        for path in sorted(CHARTS.glob("*/*.yaml")):
            if path.name in ("values-non.yaml", "values-prd.yaml", "Chart.yaml"):
                continue
            with self.subTest(path=str(path.relative_to(ROOT))):
                values = yaml.safe_load(path.read_text()) or {}
                self.assertNotIn("enabled", values.get("e2eGate") or {})

    def gate_image(self, chart):
        image = yaml.safe_load((CHARTS / chart / "values.yaml").read_text())["e2eGate"]["image"]
        return f'{image["repository"]}:{image["tag"]}'

    def test_image_is_the_one_the_promotion_gate_runs(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/e2e.yml").read_text())
        pinned = workflow["jobs"]["api-gate"]["env"]["E2E_IMAGE"]
        for chart in GATED:
            with self.subTest(chart=chart):
                self.assertEqual(self.gate_image(chart), pinned)

    def test_renovate_updates_the_chart_pins(self):
        manager = json.loads((ROOT / "renovate.json").read_text())["customManagers"][0]
        files = [re.compile(p.strip("/")) for p in manager["managerFilePatterns"]]
        patterns = [re.compile(p.replace("(?<", "(?P<")) for p in manager["matchStrings"]]
        for chart in GATED:
            with self.subTest(chart=chart):
                path = f"charts/{chart}/values.yaml"
                self.assertTrue(any(f.search(path) for f in files))
                text = (ROOT / path).read_text()
                found = [m for p in patterns for m in p.finditer(text)]
                self.assertEqual(len(found), 1)
                self.assertEqual(
                    f'{found[0]["depName"]}:{found[0]["currentValue"]}@{found[0]["currentDigest"]}',
                    self.gate_image(chart),
                )


if __name__ == "__main__":
    unittest.main()
