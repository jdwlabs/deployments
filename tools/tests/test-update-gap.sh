#!/usr/bin/env bash
# A pod that gets SIGTERM while the gateway still routes to it loses requests,
# so every workload must wait first and still have time left to drain.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# Seconds each program may spend finishing requests after SIGTERM.
drain_seconds() {
  case "$1" in
    usersrole) echo 30 ;;
    *) echo 10 ;;
  esac
}

# The frontends do not run in prd with the wait yet.
prd_pending="authui container rolesui usersui"

for values in "${ROOT}"/charts/*/values-non.yaml "${ROOT}"/charts/*/values-prd.yaml; do
  dir=$(dirname "$values")
  chart=$(basename "$dir")
  [ -f "${dir}/templates/deployment.yaml" ] || continue
  env=$(basename "$values" .yaml)
  env=${env#values-}
  if [ "$env" = prd ] && [[ " ${prd_pending} " == *" ${chart} "* ]]; then
    continue
  fi
  if ! spec=$(helm template "jdwlabs-${chart}-${env}" "$dir" -f "${dir}/values.yaml" -f "$values" |
    yq 'select(.kind == "Deployment") | .spec.template.spec') || [ -z "$spec" ]; then
    no "${chart} ${env}: renders a Deployment" "render failed or produced none"
    continue
  fi

  wait=$(printf '%s\n' "$spec" | yq '.containers[0].lifecycle.preStop.sleep.seconds // 0')
  grace=$(printf '%s\n' "$spec" | yq '.terminationGracePeriodSeconds // 30')
  drain=$(drain_seconds "$chart")

  if [ "$wait" -lt 5 ]; then
    no "${chart} ${env}: waits before SIGTERM" "preStop sleep is ${wait}s, want at least 5s"
  elif [ $((grace - wait)) -lt "$drain" ]; then
    no "${chart} ${env}: leaves time to drain" "${grace}s period minus ${wait}s wait is under ${drain}s"
  else
    ok "${chart} ${env}: waits ${wait}s and keeps $((grace - wait))s to drain"
  fi
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
