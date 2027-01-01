#!/usr/bin/env bash
# Test for the production identity-service route.
#
# The route shares a hostname with the JVM's catch-all. Without its path rules
# it would render as a second catch-all and compete for every path there.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHART="${ROOT}/charts/identity-service"
RELEASE=jdwlabs-identity-service-prd

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$3', got '$2'"; fi
}

if ! helm dependency build "$CHART" >/dev/null 2>&1; then
  echo "FAIL helm dependency build ${CHART}"
  exit 1
fi

if ! prd=$(helm template "$RELEASE" "$CHART" -f "$CHART/values.yaml" -f "$CHART/values-prd.yaml"); then
  echo "FAIL helm template ${CHART}"
  exit 1
fi

routes=$(printf '%s\n' "$prd" | yq ea -o=json -I=0 '[select(.kind == "HTTPRoute")]')
field() { printf '%s\n' "$routes" | yq -p=json -o=json -I=0 "$1"; }

# Without the ingress block the JVM serves these paths: that is the state before
# the cutover and after an undo, so an undo needs no change to this test.
if [ "$(field 'length')" = 0 ]; then
  ok "prd: no route, the JVM serves every path"
  printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
  exit 0
fi

assert_eq "prd: exactly one HTTPRoute" "$(field 'length')" "1"
assert_eq "prd: the shared API host only" \
  "$(field '.[0].spec.hostnames')" '["usersrole.prd.jdwlabs.com"]'
assert_eq "prd: exactly one rule" "$(field '.[0].spec.rules | length')" "1"
assert_eq "prd: only the user and role prefixes" \
  "$(field '.[0].spec.rules[0].matches')" \
  '[{"path":{"type":"PathPrefix","value":"/api/users"}},{"path":{"type":"PathPrefix","value":"/api/roles"}}]'
assert_eq "prd: the rule targets the chart's own Service" \
  "$(field '.[0].spec.rules[0].backendRefs')" \
  "[{\"name\":\"${RELEASE}\",\"port\":8080}]"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
