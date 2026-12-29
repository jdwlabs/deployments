#!/usr/bin/env python3
"""Fail when a change would make Argo CD delete or replace an application.

The ApplicationSet reads argocd/<env>/config.yaml, and a shorter list is valid
input to it: it deletes the applications that are gone, workloads included. So
an entry may only disappear, change where it deploys, or stop reading a values
file, when the same change adds a line to argocd/removals.txt:

    remove <env>/<name>: <reason>   (removed or renamed)
    move <env>/<name>: <reason>     (namespace, chartPath or valueFiles changed)
    repair <path>: <reason>         (the base branch's copy cannot be read)

A repaired file is compared with its last readable version.

Renaming a values file without editing it stops nothing. Reordering counts only
when it switches something off, and dropping a leading values.yaml never counts,
because Helm reads that file anyway.

Only a line the change itself adds counts, so an old line permits nothing.

Exit codes: 0 pass, 1 undeclared or invalid, 2 the base could not be read.
"""

import argparse
import collections
import os
import re
import subprocess
import sys
from pathlib import Path

import yaml

DECLARATIONS = "argocd/removals.txt"
CONFIG = re.compile(r"argocd/([^/]+)/config\.yaml")
DECLARATION = re.compile(r"(remove|move|repair) (\S+): *(\S.*)")
# A change to either one makes Argo CD prune what the application deployed.
MOVE_FIELDS = ("namespace", "chartPath")
# The generator runs "git ls-files", whose "*" also matches "/".
READ_BY_ARGO = re.compile(r"argocd/.+/config\.yaml")


class BaseUnreadable(Exception):
    pass


def clean(value):
    # Pull request content reaches the job log, where a newline could start a
    # workflow command.
    return str(value).encode("unicode_escape").decode().replace("%", "%25")


def git(repo, *args):
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, errors="replace")
    if result.returncode != 0:
        raise BaseUnreadable(f"git {args[0]} failed: {result.stderr.strip()}")
    return result.stdout


def resolve_base(repo, event, before):
    if event == "pull_request":
        # The checkout is the merge of the head into the current base branch,
        # so its first parent isolates exactly what the pull request changes.
        git(repo, "rev-parse", "--verify", "HEAD^2^{commit}")
        ref = "HEAD^1"
    elif event == "push":
        if not re.fullmatch(r"[0-9a-f]{40}", before) or set(before) == {"0"}:
            raise BaseUnreadable("the push event names no previous commit")
        ref = before
    elif event == "workflow_dispatch":
        ref = git(repo, "merge-base", "refs/remotes/origin/main", "HEAD").strip()
    else:
        raise BaseUnreadable(f"unsupported event {event!r}")
    return git(repo, "rev-parse", "--verify", f"{ref}^{{commit}}").strip()


def read_base(repo, base):
    paths = git(repo, "ls-tree", "-r", "-z", "--name-only", base, "--", "argocd").split("\0")
    return {p: git(repo, "show", f"{base}:{p}") for p in paths if READ_BY_ARGO.fullmatch(p) or p == DECLARATIONS}


def read_head(repo):
    paths = [*repo.glob("argocd/**/config.yaml"), repo / DECLARATIONS]
    return {p.relative_to(repo).as_posix(): p.read_text(errors="replace") for p in paths if p.is_file()}


def parse_file(path, text):
    """Map "<env>/<name>" to what each entry of that name says, or report why not."""
    env = CONFIG.fullmatch(path).group(1)
    try:
        document = yaml.safe_load(text)
    except Exception:  # bad tags raise KeyError, AttributeError and others
        return {}, [f"{clean(path)}: not valid YAML"]
    entries = document.get("apps") if isinstance(document, dict) else None
    if not isinstance(entries, list):
        return {}, [f"{clean(path)}: 'apps' is missing or is not a list"]
    apps, problems = {}, []
    for index, entry in enumerate(entries):
        name = entry.get("name") if isinstance(entry, dict) else None
        if not isinstance(name, str) or not name:
            problems.append(f"{clean(path)}: apps[{index}] has no name")
            continue
        values = {f: entry.get(f) for f in MOVE_FIELDS}
        listed = entry.get("valueFiles")
        values["valueFiles"] = [str(f) for f in listed] if isinstance(listed, list) else []
        apps.setdefault(f"{env}/{name}", []).append(values)
    return apps, problems


def merge(base, over):
    """Layer one values document over another the way Helm does."""
    if not (isinstance(base, dict) and isinstance(over, dict)):
        return over
    merged = dict(base)
    for key, value in over.items():
        if value is None:
            merged.pop(key, None)
        else:
            merged[key] = merge(base.get(key), value)
    return merged


def switched_off(before, after):
    """Say whether a setting that was on in before is off or gone in after."""
    if isinstance(before, dict) and isinstance(after, dict):
        return any(switched_off(value, after.get(key)) for key, value in before.items())
    on = before not in (None, False, {}, [])
    return on and after in (None, False, {}, [])


def layered(texts):
    merged = {}
    for text in texts:
        document = yaml.safe_load(text)
        merged = merge(merged, {} if document is None else document)
    return merged


def effective_order(files):
    """Helm layers a file listed twice both times, so its last place decides."""
    return list(dict.fromkeys(reversed(files)))[::-1]


def lost_values(old, new, read_old, read_new):
    """Describe what new no longer takes from the values files old listed."""
    was, now = old["valueFiles"], new["valueFiles"]
    renamed, lost = {}, []
    added = [f for f in now if f not in was]
    for index, name in enumerate(was):
        if name in now:
            renamed[name] = name
            continue
        content = read_old(old["chartPath"], name)
        same = next((f for f in added if content is not None and read_new(new["chartPath"], f) == content), None)
        if same is not None:
            added.remove(same)
            renamed[name] = same
        # Helm reads the chart's values.yaml as the bottom layer in any case.
        elif not (name == "values.yaml" and index == 0):
            lost.append(f"stops reading {clean(name)}")
    kept = [renamed[f] for f in effective_order(was) if f in renamed]
    reordered = [f for f in effective_order(now) if f in kept]
    if kept != reordered:
        texts = {f: read_new(new["chartPath"], f) for f in kept}
        try:
            off = switched_off(*(layered(texts[f] for f in order) for order in (kept, reordered)))
        except Exception:  # a file that cannot be read cannot be shown harmless
            off = True
        if off:
            lost.append("reorders valueFiles so that a setting is switched off")
    return lost


def changes(old, new, read_old, read_new):
    moved = [f"{f} from {clean(old[f])} to {clean(new[f])}" for f in MOVE_FIELDS if old[f] != new[f]]
    return ([f"changes {', '.join(moved)}"] if moved else []) + lost_values(old, new, read_old, read_new)


def parse_declarations(text):
    """Count lines by (action, id), so rewording a reason declares nothing new."""
    found, unreadable = collections.Counter(), collections.Counter()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = DECLARATION.fullmatch(line)
        if match:
            found[match.group(1, 2)] += 1
        else:
            unreadable[line] += 1
    return found, unreadable


def last_readable(path, history):
    for text in history(path):
        entries, problems = parse_file(path, text)
        if not problems:
            return entries
    print(f"::warning::{clean(path)}: no readable version in history, nothing to compare with")
    return {}


def compare(base_files, head_files, history, read_old, read_new):
    errors = []
    old_lines, old_unreadable = parse_declarations(base_files.get(DECLARATIONS, ""))
    new_lines, new_unreadable = parse_declarations(head_files.get(DECLARATIONS, ""))
    declared = set(new_lines - old_lines)
    for line in new_unreadable:
        if new_unreadable[line] > old_unreadable[line]:
            errors.append(f"{DECLARATIONS}: cannot read line: {clean(line)}")
        else:
            print(f"::warning::{DECLARATIONS}: cannot read line: {clean(line)}")

    before, after = {}, {}
    for path in sorted(base_files.keys() | head_files.keys()):
        if path == DECLARATIONS:
            continue
        if not CONFIG.fullmatch(path):
            if path in head_files:
                errors.append(f"{clean(path)}: Argo CD reads this too, because its '*' matches '/'; keep config files at argocd/<env>/config.yaml")
            continue
        old, old_problems = parse_file(path, base_files[path]) if path in base_files else ({}, [])
        new, new_problems = parse_file(path, head_files[path]) if path in head_files else ({}, [])
        if old_problems:
            # Failing here unconditionally would leave no way to repair the base
            # branch, and would block every change that does not touch the file.
            if head_files.get(path) == base_files[path]:
                for problem in old_problems:
                    print(f"::warning::{problem} (already on the base branch, unchanged here)")
                continue
            if ("repair", path) not in declared:
                errors.extend(f"base branch: {p}" for p in old_problems)
                errors.append(
                    f"{clean(path)} cannot be compared. To repair it, add to {DECLARATIONS}: "
                    f"repair {clean(path)}: <reason>"
                )
                continue
            print(f"::warning::{clean(path)}: repair declared, comparing with its last readable version")
            old = last_readable(path, history)
        if new_problems:
            errors.extend(new_problems)
            continue
        for identifier, values in new.items():
            if len(values) > 1:
                message = f"{clean(path)}: {clean(identifier)} is listed twice"
                if len(values) > len(old.get(identifier, [])):
                    errors.append(message)
                else:
                    print(f"::warning::{message}")
        before.update(old)
        after.update(new)
    for identifier, old_values in sorted(before.items()):
        if identifier not in after:
            action, what = "remove", "is removed or renamed"
        else:
            changed = []
            for new_values in after[identifier]:
                differences = [changes(old, new_values, read_old, read_new) for old in old_values]
                if all(differences):
                    changed = differences[0]
                    break
            if not changed:
                continue
            action = "move"
            what = ", ".join(changed)
        if (action, identifier) in declared:
            print(f"declared: {clean(identifier)} {what}")
        else:
            errors.append(
                f"{clean(identifier)} {what}; Argo CD would delete what it deployed. "
                f"If intended, add to {DECLARATIONS}: {action} {clean(identifier)}: <reason>"
            )
    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--event", required=True, help="GitHub event name")
    parser.add_argument("--before", default="", help="previous commit of a push event")
    parser.add_argument("--repo", type=Path, default=Path("."))
    args = parser.parse_args(argv)
    def history(path):
        for commit in git(args.repo, "log", "--format=%H", base, "--", path).split():
            try:
                yield git(args.repo, "show", f"{commit}:{path}")
            except BaseUnreadable:
                continue  # the commit that deleted the file

    def read_old(chart, name):
        try:
            return git(args.repo, "show", f"{base}:{os.path.normpath(f'{chart}/{name}')}")
        except (BaseUnreadable, ValueError):
            return None

    def read_new(chart, name):
        try:
            return (args.repo / str(chart) / name).read_text(errors="replace")
        except (OSError, ValueError):
            return None

    try:
        base = resolve_base(args.repo, args.event, args.before)
        errors = compare(read_base(args.repo, base), read_head(args.repo), history, read_old, read_new)
    except BaseUnreadable as exc:
        print(f"::error::cannot read the base to compare against: {clean(exc)}")
        return 2
    for error in errors:
        print(f"::error::{error}")
    if not errors:
        print(f"no undeclared application removals or moves since {base}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
