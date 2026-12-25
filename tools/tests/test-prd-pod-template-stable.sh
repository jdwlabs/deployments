#!/usr/bin/env bash
# A release to non bumps a chart's appVersion, and prd renders the same chart.
# Anything that carries either version into a prd pod template restarts
# production on a release that does not change what production runs.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# Release names mirror argocd/prd/config.yaml, which drive common.fullname.
pod_templates() {
  local dir="$1" chart="$2"
  helm template "jdwlabs-${chart}-prd" "$dir" \
    -f "${dir}/values.yaml" -f "${dir}/values-prd.yaml" |
    yq 'select(.spec.template != null or .spec.jobTemplate != null)
        | {"kind": .kind, "name": .metadata.name,
           "template": (.spec.template // .spec.jobTemplate.spec.template)}'
}

mkdir "${WORK}/charts"
cp -r "${ROOT}/charts/." "${WORK}/charts/"

checked=0
for values in "${ROOT}"/charts/*/values-prd.yaml; do
  chart=$(basename "$(dirname "$values")")
  copy="${WORK}/charts/${chart}"
  checked=$((checked + 1))

  if ! before=$(pod_templates "$copy" "$chart") || [ -z "$before" ]; then
    no "${chart}: renders a prd pod template" "render failed or produced none"
    continue
  fi

  for field in appVersion version; do
    cp "${ROOT}/charts/${chart}/Chart.yaml" "${copy}/Chart.yaml"
    field="$field" yq -i '.[strenv(field)] = "999.999.999"' "${copy}/Chart.yaml"
    if ! after=$(pod_templates "$copy" "$chart"); then
      no "${chart}: renders with a new ${field}" "render failed"
    elif [ "$before" = "$after" ]; then
      ok "${chart}: a new ${field} leaves the prd pod template unchanged"
    else
      no "${chart}: a new ${field} leaves the prd pod template unchanged" \
        "$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
    fi
  done
done

[ "$checked" -gt 0 ] || no "charts with a prd overlay are found" "none"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
