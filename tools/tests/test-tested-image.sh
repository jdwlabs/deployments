#!/usr/bin/env bash
# Tests for tools/tested-image.sh. gh, the registry and non are faked; git and
# helm are real, on a small fixture repository.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tested-image.sh"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$3', got '$2'"; fi; }
assert_has() { if grep -qF -- "$2" "$3"; then ok "$1"; else no "$1" "missing '$2' in: $(cat "$3")"; fi; }

digest() { printf 'sha256:%064d' "$1"; }
hex() { printf '%064d' "$1"; }

mkdir -p "$WORK_DIR/bin" "$WORK_DIR/repo" "$WORK_DIR/hub"

# Accepts a record only when the identity and ref asked for are the ones it was
# signed under, as the real verification does.
cat > "$WORK_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
[ "$1 $2" = "attestation verify" ] || { echo "unexpected gh call: $*" >&2; exit 2; }
image="$3"; shift 3
identity="" ref=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --cert-identity) identity="$2" ;;
    --source-ref) ref="$2" ;;
  esac
  shift
done
grep -qxF -- "$image $identity $ref" "$RECORDS"
GH
cat > "$WORK_DIR/bin/curl" <<'CURL'
#!/usr/bin/env bash
url="${*: -1}"
cat "$HUB/$(printf '%s' "${url#*/repositories/}" | tr '/' '_')"
CURL
cat > "$WORK_DIR/bin/resolve" <<'RESOLVE'
#!/usr/bin/env bash
jq -r .digest "$HUB/$(printf '%s_tags_%s' "$1" "$2" | tr '/' '_')"
RESOLVE
cat > "$WORK_DIR/bin/version" <<'VERSION'
#!/usr/bin/env bash
host="${1#https://}"
cat "$SERVED/${host%%.*}"
VERSION
chmod +x "$WORK_DIR"/bin/*
export RECORDS="$WORK_DIR/records" HUB="$WORK_DIR/hub" SERVED="$WORK_DIR/served"

cd "$WORK_DIR/repo" || exit 1
git init -q -b main .
git config user.name t
git config user.email t@t
git config commit.gpgsign false

chart() { # <name> <version> <prd-digest-number>
  mkdir -p "charts/$1/templates"
  printf 'apiVersion: v2\nname: %s\nversion: 0.1.0\nappVersion: "%s"\n' "$1" "$2" > "charts/$1/Chart.yaml"
  printf 'image:\n  repository: org/%s\n  tag: ""\n  pullPolicy: IfNotPresent\n' "$1" > "charts/$1/values.yaml"
  printf 'image:\n  pullPolicy: Always\n' > "charts/$1/values-non.yaml"
  pin "$1" "$2@$(digest "$3")"
  cat > "charts/$1/templates/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
spec:
  template:
    spec:
      containers:
        - name: app
          image: "{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}"
          imagePullPolicy: {{ .Values.image.pullPolicy }}
---
apiVersion: v1
kind: Pod
metadata:
  name: test
  annotations:
    helm.sh/hook: test
spec:
  containers:
    - name: wget
      image: busybox
YAML
}
pin() { printf 'image:\n  tag: "%s"\n' "$2" > "charts/$1/values-prd.yaml"; }
config() {
  mkdir -p argocd/prd
  { echo "apps:"; for c in "$@"; do
    printf '  - name: %s-prd\n    chartPath: charts/%s\n    valueFiles:\n      - values.yaml\n      - values-prd.yaml\n' "$c" "$c"
  done; } > argocd/prd/config.yaml
}
commit() { git add -A && git commit -qm "$1"; }

chart api 1.0.0 1
chart web 1.0.0 11
config api web
commit "first pins"
pin api "1.0.1@$(digest 2)"
commit "api 1.0.1"
MAIN=$(git rev-parse HEAD)

SIGNER=https://github.com/org/repo/.github/workflows/e2e.yml
signed() { # <repo> <digest-number> [git-ref]
  printf 'oci://%s@%s %s@%s %s\n' "$1" "$(digest "$2")" "$SIGNER" "${3:-refs/heads/main}" "${3:-refs/heads/main}" >> "$RECORDS"
}

pr() { git checkout -q -B pr "$MAIN"; : > "$RECORDS"; }
check() {
  PATH="$WORK_DIR/bin:$PATH" REPO=org/repo GH_TOKEN=x bash "$SCRIPT" check "$MAIN" "$(git rev-parse HEAD)" > "$WORK_DIR/out" 2>&1
}
expect() { # <name> <exit> [text]
  check
  assert_eq "$1" "$?" "$2"
  [ -z "${3:-}" ] || assert_has "$1: says why" "$3" "$WORK_DIR/out"
}

# ------------------------------------------------------------------ check ----

pr
echo docs > README.md
commit docs
expect "no chart change passes" 0 "No image change in prd."

pr
printf '# note\n' >> charts/api/values-prd.yaml
commit comment
expect "a values-prd change that keeps the image passes" 0 "No image change in prd."

pr
pin api "1.0.2@$(digest 3)"
commit bump
expect "an untested digest is blocked" 1 "has no record"
signed org/api 3
expect "a tested digest passes" 0 "passed the tests on non."

pr
pin api "1.0.2@$(digest 4)"
commit bump
signed org/api 3
expect "the tested version with another digest is blocked" 1 "has no record"

pr
pin api "1.0.2@$(digest 3)"
commit bump
signed org/api 3 refs/heads/e2e-test/x
expect "a record signed on a branch is refused" 1
: > "$RECORDS"
printf 'oci://org/api@%s https://github.com/fork/repo/.github/workflows/e2e.yml@refs/heads/main refs/heads/main\n' "$(digest 3)" > "$RECORDS"
expect "a record signed by a fork is refused" 1
signed org/web 3
expect "a record for another repository is refused" 1

pr
pin api "1.0.2"
commit bare
expect "a bare tag is blocked" 1 "has no digest"

pr
pin api "1.0.0@$(digest 1)"
commit rollback
expect "rollback to a digest that ran in prd passes without a record" 0 "ran in prd before."

pr
pin api "1.0.0@$(digest 11)"
commit borrowed
expect "another chart's history does not count" 1

pr
pin api "1.0.2@$(digest 3)"
commit bump
pin api "1.0.1@$(digest 2)"
commit undo
expect "an untested digest in an intermediate commit is blocked" 1 "$(digest 3)"

pr
pin api "1.0.2@$(digest 3)"
pin web "1.0.2@$(digest 13)"
commit "two charts"
signed org/api 3
expect "several charts: one untested chart blocks" 1 "[web]"
signed org/web 13
expect "several charts: all tested passes" 0

pr
chart extra 1.0.0 21
config api web extra
commit "new app"
expect "a chart nothing tests is blocked" 1 "[extra]"

pr
sed -i 's|repository: org/api|repository: other/api|' charts/api/values.yaml
pin api "1.0.2@$(digest 3)"
commit repo
signed org/api 3
expect "a record does not carry over to another repository" 1 "other/api"

pr
printf 'image:\n  pullPolicy: Always\n' > charts/api/values-prd.yaml
commit unpin
expect "dropping the pin so appVersion applies is blocked" 1 "has no digest"

pr
rm charts/api/templates/deployment.yaml
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
commit broken
check
rc=$?
assert_eq "a chart that cannot be rendered fails the check" "$((rc != 0))" 1

# ----------------------------------------------------------------- record ----

git checkout -q -B main "$MAIN"
sed -i 's/appVersion: .*/appVersion: "1.0.2"/' charts/api/Chart.yaml charts/web/Chart.yaml
git add -A
GIT_COMMITTER_DATE="2026-01-02T00:00:00Z" git commit -qm "non runs 1.0.2"
printf 'api https://api.non.example/actuator/info\nweb https://web.non.example/VERSION\n' > "$WORK_DIR/targets"
mkdir -p "$SERVED"

hub() { # <repo> <digest-number> <pushed>
  printf '{"digest":"%s","tag_last_pushed":"%s"}\n' "$(digest "$2")" "$3" > "$HUB/org_$1_tags_1.0.2"
}
reset_non() {
  echo 1.0.2 > "$SERVED/api"; echo 1.0.2 > "$SERVED/web"
  hub api 3 2026-01-01T23:59:00.5Z
  hub web 13 2026-01-01T23:59:00Z
}
record() { # <ui-passed>
  PATH="$WORK_DIR/bin:$PATH" UI_PASSED="$1" VERSION_FETCH="$WORK_DIR/bin/version" RESOLVER="$WORK_DIR/bin/resolve" \
    bash "$SCRIPT" record "$WORK_DIR/targets" "$WORK_DIR/tested" > "$WORK_DIR/out" 2>&1
  rc=$?
  git checkout -q -- . && git clean -qfd
}
recorded() { tr '\n' ' ' < "$WORK_DIR/tested"; }

reset_non
record true
assert_eq "record: succeeds" "$rc" 0
assert_eq "record: both charts, without the test hook image" "$(recorded)" "$(hex 3)  org/api $(hex 13)  org/web "

record ""
assert_eq "record: a failed browser run records no frontend" "$(recorded)" "$(hex 3)  org/api "

echo 1.0.1 > "$SERVED/api"
record true
assert_eq "record: a service that no longer serves the version is left out" "$(recorded)" "$(hex 13)  org/web "
assert_eq "record: one unprovable chart does not fail the run" "$rc" 0

reset_non
hub api 4 2026-01-02T00:00:01Z
record true
assert_eq "record: a tag pushed after non moved to it is left out" "$(recorded)" "$(hex 13)  org/web "
assert_has "record: says why" "was pushed after" "$WORK_DIR/out"

reset_non
sed -i 's/Always/IfNotPresent/' charts/api/values-non.yaml
git commit -qam policy
record true
assert_eq "record: a node that may cache the tag proves nothing" "$(recorded)" "$(hex 13)  org/web "

printf 'image:\n  pullPolicy: Always\n  tag: "1.0.2@%s"\n' "$(digest 5)" > charts/api/values-non.yaml
git commit -qam pinned
record true
assert_eq "record: a pin on non is recorded as it is" "$(recorded)" "$(hex 5)  org/api $(hex 13)  org/web "

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
