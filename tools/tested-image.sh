#!/usr/bin/env bash
# Ties a prd image to a passing test run on non.
#
#   record <targets-file> <checksums-out>
#     Run in the E2E workflow after the tests. Writes "<hex digest>  <repo>" for
#     every image it can show non ran, for the workflow to sign.
#   check <base-sha> <head-sha>
#     Run on a pull request. Fails when a commit puts an image into prd that has
#     neither a signed record nor an earlier life as that chart's prd pin.
#
# Both render the charts, so an image that arrives through base values, a
# template or a new app is seen like a values-prd.yaml edit.
#
# Env: record: UI_PASSED=true when the browser suite passed
#      check:  REPO, GH_TOKEN
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREDICATE_TYPE="https://jdwlabs.com/attestations/tested-on-non/v1"
DIGEST_RE='@(sha256:[0-9a-f]{64})$'

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Prints "<image> <pull policy>" for every container a chart renders. Helm test
# pods are left out: ArgoCD never runs them. The chart may come from a pull
# request, so helm gets no token.
render() { # <tree> <chart-path> <values-file>...
  local tree="$1" chart="$2" f
  shift 2
  local -a args=()
  for f in "$@"; do args+=(-f "$chart/$f"); done
  (
    cd "$tree"
    env -u GH_TOKEN helm dependency build "$chart" > /dev/null
    env -u GH_TOKEN helm template release "$chart" "${args[@]}" > "$WORK/rendered.yaml"
  )
  yq -N 'select(.metadata.annotations."helm.sh/hook" != "test") | .. | select(tag == "!!map" and has("image"))
    | select(.image | tag == "!!str") | .image + " " + (.imagePullPolicy // "-")' "$WORK/rendered.yaml"
}

repository_of() {
  local ref="${1%@*}"
  [[ "${ref##*/}" != *:* ]] || ref="${ref%:*}"
  printf '%s' "$ref"
}

# ----------------------------------------------------------------- record ----

skip() { echo "::warning::[$1] no record: $2"; }

# Echoes the digest non pulled for <image>, or explains why that cannot be known.
digest_on_non() { # <chart> <image> <pull-policy> <version>
  local chart="$1" image="$2" policy="$3" version="$4"
  local repo tag digest hub pushed changed

  if [[ "$image" =~ $DIGEST_RE ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  repo=$(repository_of "$image")
  tag="${image#"$repo":}"
  [ "$tag" = "$version" ] || { skip "$chart" "renders ${image}, but the run waited for ${version}." >&2; return 1; }
  [ "$policy" = Always ] || { skip "$chart" "pull policy is ${policy}, so a node may run an older build of ${tag}." >&2; return 1; }
  [[ "$repo" =~ ^[a-z0-9_-]+/[a-z0-9._-]+$ ]] || { skip "$chart" "${repo} is not a Docker Hub repository." >&2; return 1; }

  digest=$(bash "${RESOLVER:-$TOOLS/resolve-image-digest.sh}" "$repo" "$tag") ||
    { skip "$chart" "could not resolve ${image}." >&2; return 1; }
  # A tag that has not been pushed since non was told to run it names the same
  # content now as when non's pods pulled it.
  hub=$(curl -fsS --max-time 30 "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}") ||
    { skip "$chart" "could not read the push time of ${image}." >&2; return 1; }
  if ! pushed=$(jq -er .tag_last_pushed <<< "$hub") || ! pushed=$(date -d "$pushed" +%s); then
    skip "$chart" "the registry gave no push time for ${image}." >&2
    return 1
  fi
  [ "$(jq -r .digest <<< "$hub")" = "$digest" ] ||
    { skip "$chart" "${image} moved while it was being read." >&2; return 1; }
  changed=$(git log -1 --format=%ct -G'^(appVersion|  tag|  repository):' -- \
    "charts/$chart/Chart.yaml" "charts/$chart/values.yaml" "charts/$chart/values-non.yaml")
  if [ -z "$changed" ] || [ "$pushed" -ge "$changed" ]; then
    skip "$chart" "${image} was pushed after the commit that moved non to it, so non may run other content." >&2
    return 1
  fi
  printf '%s' "$digest"
}

record() {
  local targets="$1" out="$2" chart url version image policy digest
  : > "$out"
  bash "$TOOLS/e2e-expected-versions.sh" "$targets" non > "$WORK/expected"
  while read -r chart url version; do
    # Only the API services are exercised by the gate that has already passed.
    if [[ "$url" != */actuator/info ]] && [ "${UI_PASSED:-}" != true ]; then
      skip "$chart" "it is tested by the browser suite, which did not pass."
      continue
    fi
    # Asked again after the tests: non must not have moved while they ran.
    printf '%s %s %s\n' "$chart" "$url" "$version" > "$WORK/one"
    if ! WAIT_TIMEOUT_SECONDS=0 bash "$TOOLS/wait-for-versions.sh" "$WORK/one" < /dev/null; then
      skip "$chart" "non no longer serves ${version}."
      continue
    fi
    render . "charts/$chart" values.yaml values-non.yaml > "$WORK/images"
    while read -r image policy; do
      digest=$(digest_on_non "$chart" "$image" "$policy" "$version") || continue
      printf '%s  %s\n' "${digest#sha256:}" "$(repository_of "$image")" >> "$out"
      echo "[$chart] tested on non: $(repository_of "$image")@${digest}"
    done < "$WORK/images"
  done < "$WORK/expected"
  sort -u -o "$out" "$out"
}

# ------------------------------------------------------------------ check ----

# Writes "<chart> <image>" for everything prd would run at <commit>.
prd_images() { # <commit> <out>
  local tree="$WORK/tree-$1" chart
  local -a files
  if [ ! -d "$tree" ]; then
    mkdir "$tree"
    git archive "$1" -- argocd charts | tar -x -C "$tree"
  fi
  : > "$2"
  yq '.apps[].chartPath' "$tree/argocd/prd/config.yaml" > "$WORK/charts"
  while read -r chart; do
    mapfile -t files < <(CHART="$chart" yq '.apps[] | select(.chartPath == strenv(CHART)) | .valueFiles[]' "$tree/argocd/prd/config.yaml")
    render "$tree" "$chart" "${files[@]}" > "$WORK/images"
    awk -v chart="${chart##*/}" '{ print chart, $1 }' "$WORK/images" >> "$2"
  done < "$WORK/charts"
  sort -u -o "$2" "$2"
}

# Read from the base branch only, so a pull request cannot write its own past.
ran_in_prd() { # <base> <chart> <digest>
  local sha tag file="charts/$2/values-prd.yaml"
  git log --format=%H "$1" -- "$file" > "$WORK/history"
  while read -r sha; do
    tag=$(git show "$sha:$file" 2>/dev/null | yq '.image.tag // ""') || continue
    [[ "$tag" != *"@$3" ]] || return 0
  done < "$WORK/history"
  return 1
}

# The certificate identity is this workflow file as run from main: a run of a
# branch or a fork is signed under another one.
recorded() { # <repository> <digest>
  gh attestation verify "oci://$1@$2" --repo "${REPO:?}" \
    --predicate-type "$PREDICATE_TYPE" \
    --cert-identity "https://github.com/${REPO:?}/.github/workflows/e2e.yml@refs/heads/main" \
    --source-ref refs/heads/main \
    --deny-self-hosted-runners > /dev/null
}

check() {
  local base="$1" head="$2" commit chart image digest failed=0
  : "${REPO:?}"
  git rev-list --reverse --topo-order "$base..$head" > "$WORK/commits"
  : > "$WORK/new"
  # Commit by commit: a rebase merge puts each one on main, where a later pull
  # request would read it as history.
  while read -r commit; do
    if git diff --quiet "$commit^1" "$commit" -- argocd charts; then continue; fi
    prd_images "$commit^1" "$WORK/before"
    prd_images "$commit" "$WORK/after"
    comm -13 "$WORK/before" "$WORK/after" >> "$WORK/new"
  done < "$WORK/commits"
  sort -u -o "$WORK/new" "$WORK/new"

  if [ ! -s "$WORK/new" ]; then
    echo "No image change in prd."
    return 0
  fi
  while read -r chart image; do
    if [[ ! "$image" =~ $DIGEST_RE ]]; then
      echo "::error::[$chart] ${image} has no digest, so no test run can be tied to it."
      failed=1
      continue
    fi
    digest="${BASH_REMATCH[1]}"
    if ran_in_prd "$base" "$chart" "$digest"; then
      echo "[$chart] ${image}: ran in prd before."
    elif recorded "$(repository_of "$image")" "$digest" < /dev/null; then
      echo "[$chart] ${image}: passed the tests on non."
    else
      echo "::error::[$chart] ${image} has no record of passing the tests on non. Deploy exactly this image to non, let the E2E workflow pass on main, then re-run this job."
      failed=1
    fi
  done < "$WORK/new"
  return "$failed"
}

case "${1:-}" in
  record | check)
    [ "$#" -eq 3 ] || { echo "usage: $(basename "$0") record <targets> <out> | check <base> <head>" >&2; exit 2; }
    "$@"
    ;;
  *)
    echo "usage: $(basename "$0") record <targets> <out> | check <base> <head>" >&2
    exit 2
    ;;
esac
