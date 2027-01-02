#!/usr/bin/env bash
# Structural checks on the E2E gate and its link to Promote PRD. Neither
# workflow runs on a pull request, so a rename, a dropped trigger or a leaked
# artifact would otherwise surface only after merge, as promotion quietly never
# firing or a password in a public download.
# The stand-in scripts are written unexpanded on purpose.
# shellcheck disable=SC2016
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
E2E="${ROOT}/.github/workflows/e2e.yml"
PROMOTE="${ROOT}/.github/workflows/promote-prd.yml"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$3', got '$2'"; fi
}

assert_before() {
  if [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] && [ "$2" -lt "$3" ]; then
    ok "$1"
  else
    no "$1" "step indexes '$2' and '$3'"
  fi
}

step_index() {
  yq ".jobs[\"api-gate\"].steps | to_entries | map(select((.value.run // \"\") | test(\"$1\"))) | .[0].key" "$E2E"
}

assert_eq "the gate workflow is named exactly E2E" "$(yq '.name' "$E2E")" "E2E"
assert_eq "Promote PRD follows exactly the E2E workflow" \
  "$(yq -o=json -I=0 '.on.workflow_run.workflows' "$PROMOTE")" '["E2E"]'
assert_eq "Promote PRD follows only E2E runs on main" \
  "$(yq -o=json -I=0 '.on.workflow_run.branches' "$PROMOTE")" '["main"]'
assert_eq "E2E receives apps-deployed" \
  "$(yq -o=json -I=0 '.on.repository_dispatch.types' "$E2E")" '["apps-deployed"]'
assert_eq "E2E can be dispatched by hand" "$(yq '.on | has("workflow_dispatch")' "$E2E")" "true"
assert_eq "E2E has no trigger other than dispatches" \
  "$(yq -o=json -I=0 '.on | keys' "$E2E")" '["repository_dispatch","workflow_dispatch"]'
assert_eq "the canary input offers exactly none, version, credentials" \
  "$(yq -o=json -I=0 '.on.workflow_dispatch.inputs.canary.options' "$E2E")" '["none","version","credentials"]'
assert_eq "the gate runs on a GitHub-hosted runner" "$(yq '.jobs["api-gate"].runs-on' "$E2E")" "ubuntu-latest"
assert_eq "the gate reads the non environment" "$(yq '.jobs["api-gate"].environment' "$E2E")" "non"
assert_eq "workflow-level permissions are empty" "$(yq -o=json -I=0 '.permissions' "$E2E")" '{}'

image=$(yq '.jobs["api-gate"].env.E2E_IMAGE' "$E2E")
if [[ "$image" =~ ^ghcr\.io/jdwlabs/platform-e2e-api:[0-9A-Za-z._-]+@sha256:[0-9a-f]{64}$ ]]; then
  ok "the gate image is pinned by digest"
else
  no "the gate image is pinned by digest" "got '$image'"
fi

unpinned=$(yq '.jobs[].steps[].uses | select(. != null)' "$E2E" | grep -Ev '@[0-9a-f]{40}$' || true)
assert_eq "every action is pinned to a commit SHA" "$unpinned" ""

arc=$(grep -rl 'ubuntu-jdwlabs' "${ROOT}/.github" || true)
assert_eq "nothing under .github targets the retired self-hosted runner" "$arc" ""

guard=$(step_index 'require-env.sh')
wait=$(step_index 'wait-for-versions.sh')
gate=$(step_index 'docker run')
assert_before "the secret guard runs before the version wait" "$guard" "$wait"
assert_before "the version wait runs before the gate" "$wait" "$gate"

guard_run=$(yq ".jobs[\"api-gate\"].steps[${guard:-0}].run" "$E2E")
while read -r secret; do
  case "$guard_run" in
    *"$secret"*) ok "the guard checks ${secret}" ;;
    *) no "the guard checks ${secret}" "guard step: $guard_run" ;;
  esac
done < <(grep -o 'secrets\.E2E_[A-Z_]*' "$E2E" | sed 's/^secrets\.//' | sort -u)

paths=$(yq '.jobs["api-gate"].steps[] | select((.uses // "") | test("upload-artifact")) | .with.path' "$E2E")
# shellcheck disable=SC2016 # the expression is matched literally
assert_eq "the report artifact is exactly junit.xml" "$paths" '${{ runner.temp }}/e2e-report/junit.xml'

scan=$(yq '.jobs["api-gate"].steps | to_entries | map(select(.value.name == "Refuse to publish a report that carries credentials")) | .[0].key' "$E2E")
upload=$(yq '.jobs["api-gate"].steps | to_entries | map(select((.value.uses // "") | test("upload-artifact"))) | .[0].key' "$E2E")
assert_before "the credential scan runs before the upload" "$scan" "$upload"
upload_if=$(yq '.jobs["api-gate"].steps[] | select((.uses // "") | test("upload-artifact")) | .if' "$E2E")
case "$upload_if" in
  *"steps.scan.outcome == 'success'"*) ok "the upload runs only when the scan succeeded" ;;
  *) no "the upload runs only when the scan succeeded" "if: $upload_if" ;;
esac
assert_eq "the scan step is the one the upload gates on" \
  "$(yq '.jobs["api-gate"].steps[] | select(.name == "Refuse to publish a report that carries credentials") | .id' "$E2E")" "scan"
assert_eq "checkout keeps no credentials in the workspace" \
  "$(yq '.jobs["api-gate"].steps[0].with["persist-credentials"]' "$E2E")" "false"

# Run the scan step's own script against fabricated reports: a structural
# match would not catch a fail-open branch or an unescaped comparison.
scan_script="$WORK_DIR/scan.sh"
yq '.jobs["api-gate"].steps[] | select(.id == "scan") | .run' "$E2E" > "$scan_script"
run_scan() {
  local body="$1"
  rm -rf "$WORK_DIR/tmp"; mkdir -p "$WORK_DIR/tmp/e2e-report"
  printf '%s' "$body" > "$WORK_DIR/tmp/e2e-report/junit.xml"
  RUNNER_TEMP="$WORK_DIR/tmp" E2E_USER_EMAIL='u@example.test' E2E_USER_PASSWORD="p&w<d>\"x'y" \
    E2E_ADMIN_EMAIL='a@example.test' E2E_ADMIN_PASSWORD='plain-admin-pw' \
    bash -e "$scan_script" > "$WORK_DIR/scan.out" 2>&1
}
report_kept() { [ -f "$WORK_DIR/tmp/e2e-report/junit.xml" ] && echo kept || echo removed; }

run_scan '<testsuite><testcase name="ok"/></testsuite>'; rc=$?
assert_eq "scan: a clean report passes" "$rc/$(report_kept)" "0/kept"
run_scan '<failure>login with plain-admin-pw failed</failure>'; rc=$?
assert_eq "scan: a literal seeded value removes the report" "$rc/$(report_kept)" "0/removed"
run_scan '<failure>login with p&amp;w&lt;d&gt;&quot;x&apos;y failed</failure>'; rc=$?
assert_eq "scan: an XML-escaped seeded value removes the report" "$rc/$(report_kept)" "0/removed"
run_scan '<system-out>Authorization: Basic abc</system-out>'; rc=$?
assert_eq "scan: an Authorization header removes the report" "$rc/$(report_kept)" "0/removed"
if [ "$(id -u)" -ne 0 ]; then
  run_scan '<testsuite/>'; chmod 000 "$WORK_DIR/tmp/e2e-report/junit.xml"
  RUNNER_TEMP="$WORK_DIR/tmp" E2E_USER_EMAIL=x E2E_USER_PASSWORD=x E2E_ADMIN_EMAIL=x E2E_ADMIN_PASSWORD=x \
    bash -e "$scan_script" > "$WORK_DIR/scan.out" 2>&1; rc=$?
  assert_eq "scan: a grep error fails the step instead of passing" "$rc" "1"
fi
if grep -q 'a&b\|p&w' "$WORK_DIR/scan.out"; then no "scan: seeded values stay out of the log" "found in output"; else ok "scan: seeded values stay out of the log"; fi

# The browser job runs beside the gate and must not decide promotion yet.
assert_eq "ui-live cannot fail the run" "$(yq '.jobs["ui-live"].continue-on-error' "$E2E")" "true"
assert_eq "api-gate can fail the run" "$(yq '.jobs["api-gate"] | has("continue-on-error")' "$E2E")" "false"
ui_image=$(yq '.jobs["ui-live"].env.E2E_IMAGE' "$E2E")
if [[ "$ui_image" =~ ^ghcr\.io/jdwlabs/platform-e2e-ui:[0-9A-Za-z._-]+@sha256:[0-9a-f]{64}$ ]]; then
  ok "the browser image is pinned by digest"
else
  no "the browser image is pinned by digest" "got '$ui_image'"
fi
assert_eq "ui-live uploads nothing" \
  "$(yq '[.jobs["ui-live"].steps[] | select((.uses // "") | test("upload|cache"))] | length' "$E2E")" "0"
assert_eq "ui-live keeps reports inside the container" \
  "$(yq '.jobs["ui-live"].steps[] | select((.run // "") | test("docker run")) | .run | test(" -v | --volume|--mount|--trace")' "$E2E")" "false"
assert_eq "ui-live has a timeout" "$(yq '.jobs["ui-live"].timeout-minutes' "$E2E")" "45"
assert_eq "a hanging browser run fails its step before the job limit" \
  "$(yq -o=json -I=0 '[.jobs["ui-live"].steps[] | select(has("timeout-minutes")) | .timeout-minutes]' "$E2E")" "[16,11,10]"
assert_eq "ui-live can only read contents" "$(yq -o=json -I=0 '.jobs["ui-live"].permissions' "$E2E")" '{"contents":"read"}'
assert_eq "ui-live waits for the same versions as the gate" \
  "$(yq '.jobs["ui-live"].steps[] | select(.name == "Wait for non to serve them") | .run' "$E2E")" \
  "$(yq '.jobs["api-gate"].steps[] | select(.name == "Wait for non to serve them") | .run' "$E2E")"
assert_eq "the two jobs register users under different run ids" \
  "$(yq '[.jobs[].steps[].env.E2E_RUN_ID | select(. != null)] | unique | length' "$E2E")" "2"

# The signed record is only as good as the conditions it is written under.
cond=$(yq '.jobs.record.if' "$E2E")
for want in "needs.api-gate.result == 'success'" "github.ref == 'refs/heads/main'" "(inputs.canary || 'none') == 'none'" '!cancelled()'; do
  case "$cond" in
    *"$want"*) ok "record requires ${want}" ;;
    *) no "record requires ${want}" "if: $cond" ;;
  esac
done
# Each suite waits out the rollout, and the record is told when each began.
# shellcheck disable=SC2016
for job in api-gate ui-live; do
  assert_eq "$job lets the rollout settle just before its suite" \
    "$(yq ".jobs[\"$job\"].steps as \$s | \$s | to_entries | .[] | select(.value.id == \"settle\") | \$s[.key + 1].name" "$E2E")" "Run $job against non"
  assert_eq "$job reports when its suite started" "$(yq ".jobs[\"$job\"].outputs.started" "$E2E")" '${{ steps.settle.outputs.started }}'
done
assert_eq "the record reads main as it is when it runs" "$(yq '.jobs.record.steps[0].with.ref' "$E2E")" "refs/heads/main"
# shellcheck disable=SC2016
assert_eq "the record is told when both suites started" \
  "$(yq '.jobs.record.steps[] | select(.id == "digests") | .env.API_STARTED + " " + .env.UI_STARTED' "$E2E")" \
  '${{ needs.api-gate.outputs.started }} ${{ needs.ui-live.outputs.started }}'
assert_eq "only the record job can sign"   "$(yq -o=json -I=0 '[.jobs | to_entries | .[] | select(.value.permissions["id-token"] == "write") | .key]' "$E2E")" '["record"]'
assert_eq "the record job runs no container" "$(yq '[.jobs.record.steps[].run | select(. != null) | select(test("docker"))] | length' "$E2E")" "0"
assert_eq "ui-live reports a pass only after the suite step"   "$(yq '.jobs["ui-live"].steps | .[-1].id + " " + .[-2].name' "$E2E")" "passed Run ui-live against non"
assert_eq "e2e.yml cannot be called by another workflow" "$(yq '.on | has("workflow_call")' "$E2E")" "false"
# The step that finds the digests, run as written against a stand-in script.
yq '.jobs.record.steps[] | select(.id == "digests") | .run' "$E2E" > "$WORK_DIR/digests.sh"
mkdir -p "$WORK_DIR/step/tools"
# Implementations of timeout report a command they killed as 124 or as 137, so
# the step is run with a stand-in for each.
real_timeout=$(command -v timeout)
for code in 124 137; do
  mkdir -p "$WORK_DIR/timeout-$code"
  cat > "$WORK_DIR/timeout-$code/timeout" <<STAND_IN
#!/usr/bin/env bash
"$real_timeout" "\$@"
rc=\$?
[ "\$rc" != 124 ] && [ "\$rc" != 137 ] || exit $code
exit "\$rc"
STAND_IN
  chmod +x "$WORK_DIR/timeout-$code/timeout"
done
digests() { # <code> <stand-in body>
  printf 'out="$3"\n: > "$out"\n%s\n' "$2" > "$WORK_DIR/step/tools/tested-image.sh"
  rm -f "$WORK_DIR/tested.txt"; : > "$WORK_DIR/output"
  (cd "$WORK_DIR/step" && PATH="$WORK_DIR/timeout-$1:$PATH" RECORD_LIMIT_SECONDS=2 RUNNER_TEMP="$WORK_DIR" \
    GITHUB_OUTPUT="$WORK_DIR/output" bash -e -o pipefail "$WORK_DIR/digests.sh") > "$WORK_DIR/step.out" 2>&1
  rc=$?
}
said() { grep -c "::error::the record $1" "$WORK_DIR/step.out"; }
for code in 124 137; do
  digests "$code" 'echo "b  org/b" >> "$out"; echo "a  org/a" >> "$out"'
  assert_eq "record step ($code): a run in time succeeds and signs" "$rc $(cat "$WORK_DIR/output")" "0 found=true"
  assert_eq "record step ($code): and reports no error" "$(grep -c '::error::' "$WORK_DIR/step.out")" "0"
  digests "$code" 'echo "a  org/a" >> "$out"; sleep 30; echo "b  org/b" >> "$out"'
  assert_eq "record step ($code): stopped at the limit, it fails and still signs" "$rc $(cat "$WORK_DIR/output")" "$code found=true"
  assert_eq "record step ($code): only what was finished" "$(cat "$WORK_DIR/tested.txt")" "a  org/a"
  assert_eq "record step ($code): and says that the limit stopped it" "$(said 'was stopped at its limit')" "1"
  digests "$code" 'sleep 30'
  assert_eq "record step ($code): stopped with nothing finished, it signs nothing" "$rc $(cat "$WORK_DIR/output")" "$code "
  # The script's own exit with the same code, as when it runs out of memory.
  digests "$code" "echo 'a  org/a' >> \"\$out\"; exit $code"
  assert_eq "record step ($code): an early $code still signs what was finished" "$rc $(cat "$WORK_DIR/output")" "$code found=true"
  assert_eq "record step ($code): and is not taken for the limit" "$(said 'was stopped at its limit') $(said "ended with exit code $code")" "0 1"
  digests "$code" 'echo "a  org/a" >> "$out"; kill -KILL $$'
  assert_eq "record step ($code): a killed script is not taken for the limit" "$(said 'was stopped at its limit') $(said 'ended with exit code')" "0 1"
  digests "$code" 'exit 1'
  assert_eq "record step ($code): a failure the script explained adds nothing" "$rc $(grep -c '::error::' "$WORK_DIR/step.out")" "1 0"
done

# A timeout that kills only the command it started, as some do. The step's output
# is a pipe, which whatever is left running must not keep open.
mkdir -p "$WORK_DIR/timeout-alone"
printf '#!/usr/bin/env bash\nexec "%s" --foreground "$@"\n' "$real_timeout" > "$WORK_DIR/timeout-alone/timeout"
chmod +x "$WORK_DIR/timeout-alone/timeout"
printf 'sleep 60\n' > "$WORK_DIR/step/tools/tested-image.sh"
SECONDS=0
(cd "$WORK_DIR/step" && PATH="$WORK_DIR/timeout-alone:$PATH" RECORD_LIMIT_SECONDS=2 RUNNER_TEMP="$WORK_DIR" \
  GITHUB_OUTPUT="$WORK_DIR/output" bash -e -o pipefail "$WORK_DIR/digests.sh" 2>&1) | cat > "$WORK_DIR/step.out"
assert_eq "record step: a process left running does not hold the step open" "$((SECONDS < 30))" "1"

GATE="${ROOT}/.github/workflows/tested-image.yml"
assert_eq "the required check context is tested-image" "$(yq -o=json -I=0 '.jobs | keys' "$GATE")" '["tested-image"]'
assert_eq "the check uses an event that GitHub allows here" "$(yq -o=json -I=0 '.on | keys' "$GATE")" '["pull_request"]'
assert_eq "the check runs on every pull request to main" "$(yq '.on.pull_request | has("paths") or has("paths-ignore")' "$GATE")" "false"
# The pull request's own copy of the workflow runs, so only the owner may let an
# edit of it in. In CODEOWNERS the last line that matches a path decides.
owner_of() { # <codeowners file> <path>
  python3 - "$1" "$2" <<'PY'
import re, sys
owner = ""
for line in open(sys.argv[1]):
    words = line.split("#")[0].split()
    if not words:
        continue
    pattern = words[0]
    regex = re.escape(pattern.strip("/")).replace(r"\*\*", ".*").replace(r"\*", "[^/]*")
    start = "^" if "/" in pattern.rstrip("/") else "(^|.*/)"
    if re.match(start + regex + ("/" if pattern.endswith("/") else "(/|$)"), sys.argv[2]):
        owner = " ".join(words[1:])
print(owner)
PY
}
for path in .github/workflows/tested-image.yml .github/workflows/another.yml .github/CODEOWNERS tools/tested-image.sh; do
  assert_eq "an edit of ${path} needs the owner" "$(owner_of "${ROOT}/.github/CODEOWNERS" "$path")" "@jdwillmsen"
done
{ cat "${ROOT}/.github/CODEOWNERS"; printf '\n/.github/workflows/\n'; } > "$WORK_DIR/CODEOWNERS"
assert_eq "a later line without an owner is noticed" "$(owner_of "$WORK_DIR/CODEOWNERS" .github/workflows/tested-image.yml)" ""
assert_eq "the review gate asks for the code owner" \
  "$(jq -r '.enforcement + " " + ([.rules[] | select(.type == "pull_request") | .parameters.require_code_owner_review] | tostring)' \
    "${ROOT}/.github/rulesets/prd-promotion-review-gate.json")" "active [true]"
assert_eq "the check checks out main as it is now, never the head"   "$(yq '.jobs["tested-image"].steps[0].with.ref' "$GATE")" 'refs/heads/main'
assert_eq "nothing relies on the event's base commit, which can be old" "$(yq '.jobs["tested-image"] | .. | select(tag == "!!str") | select(test("base.sha"))' "$GATE")" ""

# A record that cannot be signed is shown red but must not stop promotion, and a
# job that hits its own limit cancels the run regardless.
assert_eq "a failed record job does not fail the run" "$(yq '.jobs.record.continue-on-error' "$E2E")" "true"
assert_eq "a hanging record fails its step before the job limit" \
  "$(yq '[.jobs.record.steps[] | select(.id == "digests") | .timeout-minutes] | .[0]' "$E2E")" "8"
assert_eq "the job leaves room to sign after it" "$(yq '.jobs.record.timeout-minutes' "$E2E")" "12"
assert_eq "the record is stopped before its step is" \
  "$(yq '.jobs.record.steps[] | select(.id == "digests") | .env.RECORD_LIMIT_SECONDS' "$E2E")" "420"
assert_eq "what could be recorded is signed even after a failure" \
  "$(yq '.jobs.record.steps[] | select((.uses // "") | test("actions/attest")) | .if | test("!cancelled\(\)")' "$E2E")" "true"

# The release bot refuses a chart bump on any failed or cancelled check.
assert_eq "no tested-image run is cancelled by a newer one" "$(yq 'has("concurrency")' "$GATE")" "false"
assert_eq "the charts are rendered without a token" \
  "$(yq '.jobs["tested-image"].steps[] | select((.run // "") | test("tested-image.sh render")) | (.env // {}) | to_entries | map(select(.value | test("token|secrets"))) | length' "$GATE")" "0"
assert_eq "the token reaches only the step that renders nothing" \
  "$(yq '[.jobs["tested-image"].steps[] | select(.env.GH_TOKEN) | .run | test("tested-image.sh verify")] | join(",")' "$GATE")" "true"
for workflow in "$GATE" "$E2E"; do
  assert_eq "$(basename "$workflow") renders with the helm version Argo CD bundles" \
    "$(yq '[.jobs[].steps[] | select((.uses // "") | test("setup-helm")) | .with.version] | unique | join(",")' "$workflow")" "v4.2.1"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
