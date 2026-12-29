#!/usr/bin/env python3
"""Tests for tools/check-app-removal.py against real git repositories."""

import contextlib
import importlib.util
import io
import subprocess
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "check_app_removal", Path(__file__).resolve().parent / "check-app-removal.py"
)
car = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(car)


def entry(name, namespace="ns", chart="charts/a", wave="1"):
    return f'  - name: {name}\n    namespace: {namespace}\n    chartPath: {chart}\n    syncWave: "{wave}"\n'


def reading(name, *files, **kwargs):
    return entry(name, **kwargs) + "    valueFiles:\n" + "".join(f"      - {f}\n" for f in files)


def apps(*entries):
    return "apps:\n" + "".join(entries)


NON = "argocd/non/config.yaml"
PRD = "argocd/prd/config.yaml"
TWO = apps(entry("a-non"), entry("b-non"))


class RepoCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.git("init", "-q", "-b", "main")
        self.base = self.commit({NON: TWO, PRD: apps(entry("a-prd"))})

    def git(self, *args):
        return subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t",
             "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

    def commit(self, files):
        for name, text in files.items():
            path = self.repo / name
            if text is None:
                path.unlink()
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "c")
        return self.git("rev-parse", "HEAD")

    def run_check(self, event="push", before=None):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = car.main(["--repo", str(self.repo), "--event", event,
                             "--before", self.base if before is None else before])
        return code, out.getvalue()

    def check(self, files):
        self.commit(files)
        return self.run_check()


class Changes(RepoCase):
    def assert_fails(self, files, text):
        code, out = self.check(files)
        self.assertEqual(code, 1, out)
        self.assertIn(text, out)

    def assert_passes(self, files):
        code, out = self.check(files)
        self.assertEqual(code, 0, out)

    def test_emptied_list(self):
        self.assert_fails({NON: "apps: []\n"}, "non/b-non is removed")

    def test_missing_apps_key(self):
        self.assert_fails({NON: "other: 1\n"}, "'apps' is missing")

    def test_null_apps(self):
        self.assert_fails({NON: "apps:\n"}, "'apps' is missing")

    def test_missing_apps_key_in_a_new_file(self):
        self.assert_fails({"argocd/new/config.yaml": "{}\n"}, "'apps' is missing")

    def test_deleted_file(self):
        self.assert_fails({PRD: None}, "prd/a-prd is removed")

    def test_removed_entry(self):
        self.assert_fails({NON: apps(entry("a-non"))}, "non/b-non is removed")

    def test_renamed_entry(self):
        self.assert_fails({NON: apps(entry("a-non"), entry("c-non"))}, "non/b-non is removed")

    def test_changed_namespace(self):
        self.assert_fails({NON: apps(entry("a-non", namespace="x"), entry("b-non"))},
                          "move non/a-non: <reason>")

    def test_changed_chart_path(self):
        self.assert_fails({NON: apps(entry("a-non", chart="charts/b"), entry("b-non"))},
                          "move non/a-non: <reason>")

    def test_duplicate_name(self):
        self.assert_fails({NON: apps(entry("a-non"), entry("a-non"), entry("b-non"))}, "listed twice")

    def test_invalid_yaml(self):
        self.assert_fails({NON: "apps: [\n"}, "not valid YAML")

    def test_yaml_that_crashes_the_parser(self):
        for text in ("apps: !!bool maybe\n", "apps: !!timestamp foo\n"):
            self.assert_fails({NON: text}, "argocd/non/config.yaml: not valid YAML")

    def test_additions_reordering_and_changed_values(self):
        self.assert_passes({
            NON: apps(entry("b-non", wave="9"), entry("a-non"), entry("c-non")),
            "argocd/new/config.yaml": "apps: []\n",
        })

    def test_declared_removal(self):
        self.assert_passes({NON: apps(entry("a-non")), car.DECLARATIONS: "# h\nremove non/b-non: retired\n"})

    def test_declared_environment_removal(self):
        self.assert_passes({PRD: None, car.DECLARATIONS: "remove prd/a-prd: retired\n"})

    def test_declared_move(self):
        self.assert_passes({
            NON: apps(entry("a-non", namespace="x"), entry("b-non")),
            car.DECLARATIONS: "move non/a-non: new namespace\n",
        })

    def test_wrong_action_does_not_count(self):
        self.assert_fails({NON: apps(entry("a-non")), car.DECLARATIONS: "move non/b-non: x\n"},
                          "non/b-non is removed")

    def test_declaration_without_reason(self):
        self.assert_fails({NON: apps(entry("a-non")), car.DECLARATIONS: "remove non/b-non:\n"},
                          "cannot read line")

    def test_old_declaration_permits_nothing(self):
        self.base = self.commit({car.DECLARATIONS: "remove non/b-non: earlier\n"})
        self.assert_fails({NON: apps(entry("a-non"))}, "non/b-non is removed")

    def test_same_line_added_again_counts(self):
        line = "remove non/b-non: retired\n"
        self.base = self.commit({car.DECLARATIONS: line})
        self.assert_passes({NON: apps(entry("a-non")), car.DECLARATIONS: line * 2})

    def test_output_cannot_start_a_workflow_command(self):
        code, out = self.check({NON: 'apps:\n  - name: "x\\n::warning::y"\n' + entry("a-non") + entry("b-non")
                                     + '  - name: "x\\n::warning::y"\n'})
        self.assertEqual(code, 1)
        self.assertNotIn("\n::warning", out)


class ValueFiles(RepoCase):
    OFF = "extra:\n  enabled: false\n"
    ON = "extra:\n  enabled: true\n"

    def setUp(self):
        super().setUp()
        self.base = self.commit({
            NON: apps(reading("a", "values.yaml", "on.yaml", "off.yaml")),
            "charts/a/values.yaml": "replicas: 1\n",
            "charts/a/on.yaml": self.ON,
            "charts/a/off.yaml": "other: 1\n",
        })

    def listing(self, *files, **more):
        return self.check({NON: apps(reading("a", *files)), **more})

    def assert_needs_line(self, files, text, **more):
        code, out = self.listing(*files, **more)
        self.assertEqual(code, 1, out)
        self.assertIn(text, out)
        self.assertIn("move non/a: <reason>", out)

    def test_file_taken_out(self):
        self.assert_needs_line(("values.yaml", "off.yaml"), "stops reading on.yaml")

    def test_every_file_taken_out(self):
        code, out = self.check({NON: apps(entry("a"))})
        self.assertEqual(code, 1, out)
        self.assertIn("move non/a: <reason>", out)

    def test_declared(self):
        code, out = self.listing("values.yaml", "off.yaml", **{car.DECLARATIONS: "move non/a: x\n"})
        self.assertEqual(code, 0, out)

    def test_added_file_passes(self):
        code, out = self.listing("values.yaml", "on.yaml", "off.yaml", "more.yaml")
        self.assertEqual(code, 0, out)

    def test_rename_with_the_same_content_passes(self):
        code, out = self.listing("values.yaml", "new.yaml", "off.yaml",
                                 **{"charts/a/new.yaml": self.ON, "charts/a/on.yaml": None})
        self.assertEqual(code, 0, out)

    def test_rename_with_other_content(self):
        self.assert_needs_line(("values.yaml", "new.yaml", "off.yaml"), "stops reading on.yaml",
                               **{"charts/a/new.yaml": self.OFF, "charts/a/on.yaml": None})

    def test_chart_default_values_listed_first_can_be_dropped(self):
        # Helm loads it as the base layer whether or not it is listed.
        code, out = self.listing("on.yaml", "off.yaml")
        self.assertEqual(code, 0, out)

    def test_chart_default_values_listed_later_cannot_be_dropped(self):
        self.base = self.commit({NON: apps(reading("a", "on.yaml", "values.yaml"))})
        self.assert_needs_line(("on.yaml",), "stops reading values.yaml")

    def test_reordering_files_that_do_not_overlap_passes(self):
        code, out = self.listing("off.yaml", "on.yaml", "values.yaml")
        self.assertEqual(code, 0, out)

    def test_reordering_that_switches_nothing_off_passes(self):
        self.base = self.commit({"charts/a/off.yaml": self.OFF})
        code, out = self.listing("values.yaml", "off.yaml", "on.yaml")
        self.assertEqual(code, 0, out)

    def test_reordering_that_switches_something_off(self):
        self.base = self.commit({NON: apps(reading("a", "off.yaml", "on.yaml")),
                                 "charts/a/off.yaml": self.OFF})
        self.assert_needs_line(("on.yaml", "off.yaml"), "reorders valueFiles")

    def test_a_file_listed_twice_counts_at_its_last_place(self):
        for before, after in ((("on.yaml", "off.yaml", "on.yaml"), ("on.yaml", "off.yaml")),
                              (("off.yaml", "on.yaml"), ("off.yaml", "on.yaml", "off.yaml"))):
            with self.subTest(after=after):
                self.base = self.commit({NON: apps(reading("a", *before)), "charts/a/off.yaml": self.OFF})
                self.assert_needs_line(after, "reorders valueFiles")

    def test_dropping_a_repeat_that_changes_nothing_passes(self):
        self.base = self.commit({NON: apps(reading("a", "off.yaml", "off.yaml", "on.yaml")),
                                 "charts/a/off.yaml": self.OFF})
        code, out = self.listing("off.yaml", "on.yaml")
        self.assertEqual(code, 0, out)

    def test_reordering_an_unreadable_file_fails_closed(self):
        self.base = self.commit({"charts/a/off.yaml": "!!bool maybe\n"})
        self.assert_needs_line(("values.yaml", "off.yaml", "on.yaml"), "reorders valueFiles")

    def test_editing_a_listed_file_passes(self):
        code, out = self.check({"charts/a/on.yaml": self.OFF})
        self.assertEqual(code, 0, out)


class Base(RepoCase):
    def test_push_compares_the_whole_range(self):
        self.commit({NON: apps(entry("a-non"))})
        self.commit({"x": "later commit\n"})
        self.assertEqual(self.run_check()[0], 1)

    def merge_of(self, branch_files, main_files=None):
        self.git("checkout", "-q", "-b", "pr")
        self.commit(branch_files)
        self.git("checkout", "-q", "main")
        if main_files:
            self.commit(main_files)
        self.git("merge", "-q", "--no-ff", "-m", "m", "pr")

    def test_pull_request_fails_on_its_own_removal(self):
        self.merge_of({NON: apps(entry("a-non"))})
        self.assertEqual(self.run_check("pull_request", "")[0], 1)

    def test_pull_request_ignores_what_main_gained_meanwhile(self):
        self.merge_of({"x": "1\n"}, {PRD: apps(entry("a-prd"), entry("z-prd"))})
        code, out = self.run_check("pull_request", "")
        self.assertEqual(code, 0, out)

    def test_pull_request_without_a_merge_commit_fails_closed(self):
        self.assertEqual(self.run_check("pull_request", "")[0], 2)

    def test_shallow_checkout_fails_closed(self):
        self.merge_of({"x": "1\n"})
        with tempfile.TemporaryDirectory() as clone:
            subprocess.run(["git", "clone", "-q", "--depth=1", f"file://{self.repo}", clone], check=True)
            self.repo = Path(clone)
            self.assertEqual(self.run_check("pull_request", "")[0], 2)
            self.assertEqual(self.run_check("push")[0], 2)

    def test_unknown_or_zero_previous_commit_fails_closed(self):
        for before in ("", "0" * 40, "1" * 40, "HEAD"):
            self.assertEqual(self.run_check("push", before)[0], 2, before)

    def test_unsupported_event_fails_closed(self):
        self.assertEqual(self.run_check("schedule")[0], 2)

    def test_dispatch_compares_with_the_merge_base(self):
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.commit({NON: apps(entry("a-non"))})
        self.assertEqual(self.run_check("workflow_dispatch", "")[0], 1)



class BrokenBase(RepoCase):
    def break_base(self, text="apps: [\n"):
        self.base = self.commit({NON: text})

    def test_untouched_broken_file_warns_and_passes(self):
        self.break_base()
        code, out = self.check({"x": "release\n"})
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::argocd/non/config.yaml: not valid YAML", out)

    def test_untouched_broken_file_does_not_hide_other_removals(self):
        self.break_base()
        code, out = self.check({PRD: "apps: []\n"})
        self.assertEqual(code, 1, out)
        self.assertIn("prd/a-prd is removed", out)

    def test_changing_a_broken_file_needs_a_repair_line(self):
        self.break_base()
        code, out = self.check({NON: TWO})
        self.assertEqual(code, 1, out)
        self.assertIn("repair argocd/non/config.yaml: <reason>", out)

    def test_declared_repair_passes_loudly(self):
        self.break_base()
        code, out = self.check({NON: TWO, car.DECLARATIONS: f"repair {NON}: syntax\n"})
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::", out)

    def test_declared_repair_still_guards_the_last_readable_version(self):
        self.break_base()
        code, out = self.check({NON: apps(entry("a-non")), car.DECLARATIONS: f"repair {NON}: syntax\n"})
        self.assertEqual(code, 1, out)
        self.assertIn("non/b-non is removed", out)

    def test_duplicate_on_the_base_does_not_block_other_changes(self):
        self.break_base(apps(entry("a-non"), entry("a-non"), entry("b-non")))
        code, out = self.check({"x": "release\n"})
        self.assertEqual(code, 0, out)
        self.assertIn("listed twice", out)

    def test_duplicate_on_the_base_can_be_repaired(self):
        self.break_base(apps(entry("a-non"), entry("a-non", namespace="x"), entry("b-non")))
        code, out = self.check({NON: TWO})
        self.assertEqual(code, 0, out)

    def test_duplicated_entry_is_still_guarded(self):
        self.break_base(apps(entry("a-non"), entry("a-non"), entry("b-non")))
        code, out = self.check({NON: apps(entry("b-non"))})
        self.assertEqual(code, 1, out)
        self.assertIn("non/a-non is removed", out)


class Declarations(RepoCase):
    def test_reworded_or_respaced_line_is_not_new(self):
        self.base = self.commit({car.DECLARATIONS: "remove non/b-non: earlier\n"})
        for line in ("remove non/b-non: reworded\n", "remove non/b-non:   earlier\n"):
            code, out = self.check({NON: apps(entry("a-non")), car.DECLARATIONS: line})
            self.assertEqual(code, 1, out)


class Rollback(RepoCase):
    def test_reverting_a_declared_move_needs_a_second_line(self):
        line = "move non/a-non: x\n"
        moved = apps(entry("a-non", namespace="x"), entry("b-non"))
        self.base = self.commit({NON: moved, car.DECLARATIONS: line})
        self.assertEqual(self.check({NON: TWO})[0], 1)
        self.assertEqual(self.check({car.DECLARATIONS: line + "move non/a-non: roll back\n"})[0], 0)


class Nested(RepoCase):
    NESTED = "argocd/non/x/config.yaml"

    def test_git_star_crosses_directories(self):
        self.commit({self.NESTED: "apps: []\n"})
        self.assertIn(self.NESTED, self.git("ls-files", "--", "argocd/*/config.yaml").split())

    def test_nested_config_fails(self):
        code, out = self.check({self.NESTED: apps(entry("z"))})
        self.assertEqual(code, 1, out)
        self.assertIn(self.NESTED, out)

if __name__ == "__main__":
    unittest.main()
