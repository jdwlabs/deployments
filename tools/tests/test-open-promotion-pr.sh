#!/usr/bin/env bash
# Tests for tools/open-promotion-pr.sh, with gh faked: the script runs only
# after merge, against prd pins, so its order of operations is checked here.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/open-promotion-pr.sh"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$3', got '$2'"; fi; }
assert_has() { if grep -qF -- "$2" "$3"; then ok "$1"; else no "$1" "missing '$2' in: $(cat "$3")"; fi; }
assert_lacks() { if grep -qF -- "$2" "$3"; then no "$1" "unexpected '$2'"; else ok "$1"; fi; }

digest() { printf 'sha256:%064d' "$1"; }
OLD="1.0.0@$(digest 1)"
MID="1.0.1@$(digest 2)"
NEW="1.0.2@$(digest 3)"
COMMIT=cccccccccccccccccccccccccccccccccccccccc

mkdir -p "$WORK_DIR/bin" "$WORK_DIR/repo"
cat > "$WORK_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
args="$*"
for a in "$@"; do case "$a" in body=@*) cp "${a#body=@}" "$GH_BODY" ;; esac; done
case "$args" in
  "pr create"*) while [ "$#" -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "$GH_BODY"; shift; done ;;
  *"-X PUT"*) [ "${FAKE_PUT_FAILS:-}" = 1 ] && exit 1; echo "$FAKE_COMMIT" ;;
  *"-X DELETE"* | *"-X POST"* | *"-X PATCH"*) ;;
  *"/pulls?state=open"*) printf '%s\n' "${FAKE_PR:-}" ;;
  *"/pulls/"*"--jq .title") printf '%s\n' "${FAKE_TITLE:-}" ;;
  *"/contents/"*"?ref="*) printf 'image:\n  tag: "%s"\n' "${FAKE_PROPOSED:-}" | base64 ;;
  *"/git/ref/heads/"*) case "$args" in *-staging) exit 1 ;; esac; [ "${FAKE_BRANCH:-}" = 1 ] ;;
esac
GH
chmod +x "$WORK_DIR/bin/gh"

cd "$WORK_DIR/repo" || exit 1
git init -q .
mkdir -p .github
printf 'api https://api.example/info\nauthui https://authui.example/VERSION\nservicediscovery https://sd.example/info\n' > .github/e2e-version-targets
printf '# listed charts\nauthui\n' > .github/prd-auto-promote
for c in api container authui servicediscovery; do
  mkdir -p "charts/$c"
  printf 'image:\n  tag: "%s"\nsidecar:\n  image:\n    tag: keep\n' "$OLD" > "charts/$c/values-prd.yaml"
  printf 'name: %s\nappVersion: "1.0.2"\n' "$c" > "charts/$c/Chart.yaml"
done
git add -A
git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm fixture
BASE=$(git rev-parse HEAD)

run() {
  export GH_LOG="$WORK_DIR/log" GH_BODY="$WORK_DIR/body"
  : > "$GH_LOG"; : > "$GH_BODY"
  PATH="$WORK_DIR/bin:$PATH" REPO=org/repo GH_TOKEN=x TRIGGER_DESC=desc TRIGGER_URL=url E2E_BACKED="${BACKED:-true}" \
    FAKE_COMMIT=$COMMIT bash "$SCRIPT" "$@" > "$WORK_DIR/out" 2>&1
}
mutations() { grep -cE -- '-X (PUT|POST|PATCH)|^pr create' "$WORK_DIR/log"; }

run api "$OLD"
assert_eq "already live: succeeds" "$?" 0
assert_eq "already live: changes nothing" "$(mutations)" 0

run api "$NEW"
assert_eq "new proposal: succeeds" "$?" 0
assert_has "new proposal: staging starts at the checkout" "ref=refs/heads/chore/promote-api-prd-staging -f sha=$BASE" "$WORK_DIR/log"
assert_has "new proposal: branch is created at the commit" "ref=refs/heads/chore/promote-api-prd -f sha=$COMMIT" "$WORK_DIR/log"
assert_has "new proposal: opens the pull request" "pr create -R org/repo --base main --head chore/promote-api-prd" "$WORK_DIR/log"
assert_has "new proposal: removes the staging branch" "-X DELETE repos/org/repo/git/refs/heads/chore/promote-api-prd-staging" "$WORK_DIR/log"
assert_has "covered chart: says E2E tests it" "tests it through non's public routes." "$WORK_DIR/body"
assert_has "API chart: warns about paths non sends elsewhere" "On non, another service may answer a path that prd sends to this one" "$WORK_DIR/body"
assert_has "unlisted chart: rollback is a revert" "revert this PR to re-pin \`$OLD\`" "$WORK_DIR/body"
assert_lacks "unlisted chart: no auto-promote step" "prd-auto-promote" "$WORK_DIR/body"
content=$(grep -oE 'content=[A-Za-z0-9+/=]+' "$WORK_DIR/log" | cut -d= -f2- | base64 -d)
assert_eq "new proposal: changes only the image tag" "$content" \
  "$(printf 'image:\n  tag: "%s"\nsidecar:\n  image:\n    tag: keep' "$NEW")"
assert_eq "new proposal: leaves the checkout clean" "$(git status --porcelain)" ""

run container "$NEW"
assert_has "uncovered chart: says E2E does not test it" "Not covered by the E2E gate" "$WORK_DIR/body"
assert_has "module-federation chart: says to merge the set together" "merged together" "$WORK_DIR/body"

run authui "$NEW"
assert_has "frontend: says a red browser run blocks it" "if they did not pass, the \`tested-image\` check on this pull request fails." "$WORK_DIR/body"
assert_lacks "frontend: does not claim the gate tests it" "tests it through" "$WORK_DIR/body"
assert_has "listed chart: rollback also removes the auto-promote line" "Delete the \`authui\` line from \`.github/prd-auto-promote\` in the same PR, or the next passing E2E run proposes the chart's \`appVersion\` again. Put the line back" "$WORK_DIR/body"
assert_lacks "frontend: no route warning" "another service may answer" "$WORK_DIR/body"
assert_has "module-federation chart: revert order" "revert them in reverse order" "$WORK_DIR/body"
assert_lacks "tag is appVersion: no other-tag note" "This tag is not the chart's" "$WORK_DIR/body"

run servicediscovery "$NEW"
assert_has "servicediscovery: a red browser run blocks it too" "if they did not pass, the \`tested-image\` check on this pull request fails." "$WORK_DIR/body"
assert_lacks "servicediscovery: no route warning" "another service may answer" "$WORK_DIR/body"
BACKED=false run servicediscovery "$NEW"
assert_lacks "servicediscovery by hand: no route warning" "another service may answer" "$WORK_DIR/body"

BACKED=false run authui "$MID"
assert_has "listed chart, other tag: names what E2E will propose" "not the chart's \`appVersion\` (\`1.0.2\`), which the next passing E2E run proposes" "$WORK_DIR/body"
assert_has "listed chart, other tag: covers a rollback by dispatch" "If this PR is itself a rollback, delete the \`authui\` line" "$WORK_DIR/body"
BACKED=false run api "$MID"
assert_lacks "unlisted chart, other tag: no note" "This tag is not the chart's" "$WORK_DIR/body"

printf 'authui-next\nmy-authui\n' > "$WORK_DIR/similar-list"
AUTO_PROMOTE="$WORK_DIR/similar-list" run authui "$NEW"
assert_lacks "similar names in the list do not count" "prd-auto-promote" "$WORK_DIR/body"

AUTO_PROMOTE=does-not-exist run authui "$NEW"
assert_eq "no auto-promote list: succeeds" "$?" 0
assert_lacks "no auto-promote list: no auto-promote step" "prd-auto-promote" "$WORK_DIR/body"

printf 'Bad_Name\nauthui\n' > "$WORK_DIR/bad-list"
AUTO_PROMOTE="$WORK_DIR/bad-list" run authui "$NEW"
assert_eq "bad entry in the list: still succeeds" "$?" 0
assert_has "bad entry in the list: valid entries still count" "Delete the \`authui\` line" "$WORK_DIR/body"

BACKED=false run api "$NEW"
assert_has "manual dispatch: says what the check needs" "passes only if this exact digest passed the tests on non, or ran in prd before" "$WORK_DIR/body"
assert_has "manual dispatch of an API chart: route warning too" "test such paths directly on this chart's non pod" "$WORK_DIR/body"
assert_lacks "manual dispatch: does not say E2E tests it" "tests it through" "$WORK_DIR/body"

FAKE_PR=7 FAKE_BRANCH=1 FAKE_PROPOSED="$NEW" FAKE_TITLE="chore(api): promote prd image tag to $MID" run api "$NEW"
assert_eq "stale title: succeeds" "$?" 0
assert_has "stale title: is corrected" "-X PATCH repos/org/repo/pulls/7 -f title=chore(api): promote prd image tag to $NEW" "$WORK_DIR/log"
assert_eq "stale title: nothing else changes, so the review stays" "$(mutations)" 1

FAKE_PR=7 FAKE_BRANCH=1 FAKE_PROPOSED="$NEW" FAKE_TITLE="chore(api): promote prd image tag to $NEW" run api "$NEW"
assert_eq "same proposal open: succeeds" "$?" 0
assert_eq "same proposal open: keeps it and its review" "$(mutations)" 0

FAKE_PR=7 FAKE_BRANCH=1 FAKE_PROPOSED="$MID" run api "$NEW"
assert_eq "older proposal open: succeeds" "$?" 0
assert_has "older proposal open: branch moves to the commit" "-X PATCH repos/org/repo/git/refs/heads/chore/promote-api-prd -f sha=$COMMIT" "$WORK_DIR/log"
assert_lacks "older proposal open: branch never sits at main" "git/refs/heads/chore/promote-api-prd -f sha=$BASE" "$WORK_DIR/log"
assert_has "older proposal open: retitles it" "-X PATCH repos/org/repo/pulls/7 -f title=chore(api): promote prd image tag to $NEW" "$WORK_DIR/log"
assert_lacks "older proposal open: opens no second one" "pr create" "$WORK_DIR/log"

FAKE_PR=7 FAKE_BRANCH=1 FAKE_PROPOSED="$MID" FAKE_PUT_FAILS=1 run api "$NEW"
rc=$?
if [ "$rc" -ne 0 ]; then ok "commit fails: exits non-zero"; else no "commit fails: exits non-zero" "got 0"; fi
assert_lacks "commit fails: the open proposal is untouched" "git/refs/heads/chore/promote-api-prd -f" "$WORK_DIR/log"
assert_has "commit fails: removes the staging branch" "-X DELETE" "$WORK_DIR/log"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
