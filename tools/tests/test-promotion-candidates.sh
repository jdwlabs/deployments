#!/usr/bin/env bash
# Runs the "Determine promotion candidates" step of promote-prd.yml, taken from
# the workflow itself, against a fixture repo. No pull request triggers that
# workflow, so this is the only run it gets before it decides what prd is offered.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$3', got '$2'"; fi; }

yq '.jobs.promote.steps[] | select(.id == "candidates") | .run' \
  "$ROOT/.github/workflows/promote-prd.yml" > "$WORK_DIR/step.sh"
DIGEST="sha256:$(printf '%064d' 7)"

mkdir -p "$WORK_DIR/repo/tools" "$WORK_DIR/repo/.github"
cd "$WORK_DIR/repo" || exit 1
git init -q .
cp "$ROOT/tools/parse-prd-auto-promote.sh" tools/
cat > tools/resolve-image-digest.sh <<SH
echo "\$1" >> "$WORK_DIR/resolved"
[ "\$1" != org/broken ] && printf '%s' "$DIGEST"
SH
chart() {
  mkdir -p "charts/$1"
  printf 'appVersion: "%s"\n' "$2" > "charts/$1/Chart.yaml"
  printf 'image:\n  repository: org/%s\n' "$1" > "charts/$1/values.yaml"
  printf 'image:\n  tag: "%s@%s"\n' "$3" "$DIGEST" > "charts/$1/values-prd.yaml"
}
commit() { git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm "$1"; }
chart level 1.0.0 1.0.0
chart behind 1.1.0 1.0.0
chart broken 1.1.0 1.0.0
chart moved 1.1.0 1.0.0
chart unlisted 1.1.0 1.0.0
printf 'level\nbroken\nbehind\nmoved\n' > .github/prd-auto-promote
commit tested
TESTED=$(git rev-parse HEAD)
chart moved 1.2.0 1.0.0
commit "bump merged while E2E ran"

run() {
  : > "$WORK_DIR/resolved"; : > "$WORK_DIR/output"
  env EVENT="$1" INPUT_APP="${2:-}" INPUT_TAG="" TESTED_SHA="${3:-}" GITHUB_OUTPUT="$WORK_DIR/output" \
    bash -e "$WORK_DIR/step.sh" > "$WORK_DIR/out" 2>&1
}

run workflow_run "" "$TESTED"
assert_eq "automatic: one unresolvable chart does not fail the step" "$?" 0
assert_eq "automatic: proposes only the resolvable chart E2E ran against" "$(cat candidates.txt)" "behind 1.1.0@$DIGEST"
assert_eq "automatic: reports the unresolvable chart" "$(cat "$WORK_DIR/output")" "unresolved=1"
assert_eq "automatic: asks the registry only about charts that are behind" "$(sort "$WORK_DIR/resolved" | xargs)" "org/behind org/broken"
assert_eq "automatic: says why the moved chart waits" "$(grep -c '\[moved\] appVersion is 1.2.0 but this E2E run started from 1.1.0' "$WORK_DIR/out")" 1

run workflow_dispatch unlisted
assert_eq "dispatch: succeeds without a tested commit" "$?" 0
assert_eq "dispatch: proposes an unlisted chart" "$(cat candidates.txt)" "unlisted 1.1.0@$DIGEST"
assert_eq "dispatch: reports nothing unresolved" "$(cat "$WORK_DIR/output")" "unresolved=0"

if run workflow_dispatch broken; then no "dispatch: an unresolvable tag fails" "got 0"; else ok "dispatch: an unresolvable tag fails"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
