#!/usr/bin/env bash
# Ties a prd image to a passing test run on non.
#
#   settle
#     Run in each test job just before its suite. Waits until the tested commit
#     is old enough for non to have rolled it out, and reports the start time.
#   record <targets-file> <checksums-out>
#     Run in the E2E workflow after the tests. Writes "<hex digest>  <repo>" for
#     every image it can show non ran, for the workflow to sign.
#   render <base-sha> <head-sha> <list-out>
#     Run on a pull request, without a token. Lists every image the pull request
#     puts into prd as "<chart> <image> <ran-in-prd: yes|no>".
#   verify <list>
#     Fails when a listed image has neither a signed record nor an earlier life
#     as that chart's prd pin.
#
# Charts are rendered the way the tenant's ArgoCD ApplicationSet does it, so an
# image that arrives through base values, a template or a new app is seen like a
# values-prd.yaml edit. Anything that would make ArgoCD's render differ from
# this one in a way that cannot be reproduced is refused, not guessed at.
#
# Env: record: UI_PASSED=true when the browser suite passed
#              API_STARTED, UI_STARTED: what each suite's settle step reported
#      verify: REPO, GH_TOKEN
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREDICATE_TYPE="https://jdwlabs.com/attestations/tested-on-non/v1"
DIGEST_RE='@(sha256:[0-9a-f]{64})$'
# The ApplicationSet's release name is "<tenant>-<app name>".
TENANT=jdwlabs
PRD_NS=jdwlabs-prd
NON_NS=jdwlabs-non
# Seconds for Argo CD to sync a commit and for the new pods to replace the old.
ROLLOUT_MARGIN=600
# How far back another build of the same version could still be running.
REUSE_WINDOW=$((30 * 24 * 3600))

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cannot() { echo "::error::cannot be judged: $*" >&2; return 1; }

# ------------------------------------------------------------------ trees ----

# Writes the charts and app lists of <rev> under $WORK/tree/<rev>, byte for byte
# as committed. A checkout or an archive would let the commit's own attributes
# drop or rewrite files.
materialize() { # <rev>
  local dir="$WORK/tree/$1" meta path mode type sha rc
  [ ! -f "$dir.ok" ] || return 0
  rm -rf "$dir"
  mkdir -p "$dir"
  git ls-tree -r -z --full-tree "$1" > "$WORK/entries" || return 1
  while IFS=$'\t' read -r -d '' meta path; do
    read -r mode type sha <<< "$meta"
    if [ "${path##*/}" = .gitattributes ]; then
      # Not piped: a reader that stops early would fail the writer, and that
      # reads like "no match".
      git cat-file blob "$sha" > "$WORK/attributes" || return 1
      rc=0
      grep -E '(^|[[:space:]])(filter|ident|working-tree-encoding)([[:space:]=]|$)' "$WORK/attributes" > /dev/null || rc=$?
      [ "$rc" -le 1 ] || { cannot "${path} cannot be read."; return 1; }
      [ "$rc" -eq 1 ] || { cannot "${path} changes file content on checkout."; return 1; }
    fi
    case "$path" in argocd/* | charts/*) ;; *) continue ;; esac
    # Symlinks and submodules lead ArgoCD to content that is not read here.
    if [ "$type" != blob ] || [[ "$mode" != 100644 && "$mode" != 100755 ]]; then
      cannot "${path} is a symlink or a submodule."
      return 1
    fi
    case "/$path/" in */../*) cannot "${path} has a '..' segment."; return 1 ;; esac
    mkdir -p "$dir/${path%/*}"
    git cat-file blob "$sha" > "$dir/$path" || return 1
  done < "$WORK/entries"
  : > "$dir.ok"
}

# Prints "<name>\t<namespace>\t<chart-path>\t<value files>" for every app of
# every file the ApplicationSet reads. Its "*" matches "/" too.
apps_of() { # <tree>
  local tree="$1" file
  [ -d "$tree/argocd" ] || return 0
  (cd "$tree" && find argocd -type f -name config.yaml -print0 > "$WORK/configs") &&
    sort -z -o "$WORK/configs" "$WORK/configs" || return 1
  while IFS= read -r -d '' file; do
    [[ "$file" == argocd/*/config.yaml ]] || continue
    # A key beside "apps" is merged over every app's own values.
    if [ "$(yq ea '[.] | length' "$tree/$file")" != 1 ] ||
      ! yq -o=json 'explode(.)' "$tree/$file" > "$WORK/config.json" ||
      ! jq -r '
        def text($re): type == "string" and test($re);
        if type == "object" and keys == ["apps"] and (.apps | type == "array") and all(.apps[];
          type == "object"
          and (keys - ["chartPath", "name", "namespace", "syncWave", "valueFiles"] == [])
          and (.name | text("^[a-z0-9-]+$"))
          and (.namespace | text("^[a-z0-9-]+$"))
          and (.chartPath | text("^charts/[a-z0-9-]+$"))
          and (.valueFiles | type == "array" and length > 0 and all(text("^[A-Za-z0-9._-][A-Za-z0-9._/-]*$"))))
        then .apps[] | [.name, .namespace, .chartPath, (.valueFiles | join(" "))] | @tsv
        else error("unexpected shape") end' "$WORK/config.json" 2> /dev/null; then
      cannot "${file} is not a plain list of apps."
      return 1
    fi
  done < "$WORK/configs"
}

# Refuses a chart whose render by ArgoCD can differ from the one made here.
check_chart() { # <tree> <chart-path>
  local tree="$1" chart="$2" f repo target
  [ -f "$tree/$chart/Chart.yaml" ] || { cannot "${chart} has no Chart.yaml."; return 1; }
  [ "$(yq '.apiVersion' "$tree/$chart/Chart.yaml")" = v2 ] || { cannot "${chart} is not an apiVersion v2 chart."; return 1; }
  # ArgoCD renders a committed subchart as it is, and merges override files
  # into the app's helm settings.
  for f in "$tree/$chart"/charts "$tree/$chart"/tmpcharts* "$tree/$chart"/requirements.* "$tree/$chart"/.argocd-source*; do
    [ ! -e "$f" ] || { cannot "${chart}/${f##*/} changes what ArgoCD renders."; return 1; }
  done
  for f in Chart.yaml Chart.lock; do
    [ -f "$tree/$chart/$f" ] || continue
    yq '(.dependencies // [])[] | .repository // "none"' "$tree/$chart/$f" > "$WORK/deps-${chart//\//_}-$f" || return 1
    while read -r repo; do
      [[ "$repo" == file://* ]] || { cannot "${chart} depends on ${repo}, which is not a chart in this repository."; return 1; }
      target=$(realpath -m "$tree/$chart/${repo#file://}")
      [[ "$target" == "$tree"/charts/* ]] || { cannot "${chart} depends on a chart outside charts/."; return 1; }
      check_chart "$tree" "${target#"$tree"/}" || return 1
    done < "$WORK/deps-${chart//\//_}-$f"
  done
}

# ----------------------------------------------------------------- render ----

# Prints "<image> <pull policy>" for every object an app renders into a
# namespace the filter keeps. The chart may come from a pull request, so helm
# gets an empty environment.
render_app() { # <tree> <name> <namespace> <chart-path> <"only"|"not"> <filter-ns> <value-file>...
  local tree="$1" name="$2" namespace="$3" chart="$4" mode="$5" filter="$6" f path
  shift 6
  local -a args=() clean=(env -i "PATH=$PATH" "HOME=$WORK/home")
  check_chart "$tree" "$chart" || return 1
  for f in "$@"; do
    path=$(realpath -m "$tree/$chart/$f")
    { [[ "$path" == "$tree"/* ]] && [ -f "$path" ]; } || { cannot "${chart} has no value file ${f}."; return 1; }
    args+=(-f "$chart/$f")
  done
  (
    cd "$tree" &&
      "${clean[@]}" helm dependency build "$chart" > /dev/null &&
      "${clean[@]}" helm template "${TENANT}-${name}" "$chart" --namespace "$namespace" --include-crds "${args[@]}" > "$WORK/rendered.yaml"
  ) || { cannot "helm cannot render ${chart} for ${name}."; return 1; }
  # What the build just added would look committed to the next app of this chart.
  rm -rf "${tree:?}/$chart/charts"
  # Through JSON so that a repeated key counts as it does for the cluster: the
  # last one wins.
  yq -o=json -I=0 'explode(.)' "$WORK/rendered.yaml" > "$WORK/rendered.json" || { cannot "the render of ${name} is not YAML."; return 1; }
  # One run over all inputs: run once per input, jq carries on after an error and
  # exits with the status of the last one, which would drop a refused image.
  jq -nr --arg ns "$namespace" --arg mode "$mode" --arg filter "$filter" '
    # ArgoCD takes anything with a list of items apart, whatever its kind.
    def objects_: if type == "object" and (.items | type) == "array" then .items[] | objects_ else . end;
    inputs | objects_ | select(type == "object")
    # ArgoCD does not run helm test pods, unless it is told to by its own hook.
    | select((.metadata.annotations // {}) as $a
        | ($a["helm.sh/hook"] == "test" and $a["argocd.argoproj.io/hook"] == null) | not)
    | select(((.metadata.namespace // $ns) == $filter) == ($mode == "only"))
    | .. | objects | select(has("image"))
    | .imagePullPolicy as $policy
    | .image
    | if type == "string" then . elif type == "object" and (.reference | type) == "string" then .reference
      # Some operators join these into an image themselves, in their own way.
      elif type == "object" and ((.repository | type) == "string" or (.tag | type) == "string") then error("an image written as a repository and a tag")
      else empty end
    | if test("^[^[:space:]]+$") then "\(.) \($policy // "-")" else error("an image with white space or nothing in it") end
  ' "$WORK/rendered.json" || { cannot "the images of ${name} cannot be read."; return 1; }
}

# Writes "<chart> <image>" for everything ArgoCD would run outside non at <rev>,
# optionally for the apps of one chart only.
prd_images() { # <rev> <out> [<chart>]
  local rev="$1" out="$2" only="${3:-}" tree="$WORK/tree/$1" name namespace chart files
  local -a list
  materialize "$rev" || return 1
  apps_of "$tree" > "$WORK/apps" || return 1
  : > "$out"
  while IFS=$'\t' read -r name namespace chart files; do
    [ -z "$only" ] || [ "${chart##*/}" = "$only" ] || continue
    case "$namespace" in
      "$PRD_NS" | "$NON_NS") ;;
      *) cannot "${name} targets the namespace ${namespace}."; return 1 ;;
    esac
    read -ra list <<< "$files"
    # A non app is rendered too: an object may name another namespace itself.
    render_app "$tree" "$name" "$namespace" "$chart" not "$NON_NS" "${list[@]}" > "$WORK/images" || return 1
    awk -v chart="${chart##*/}" '{ print chart, $1 }' "$WORK/images" >> "$out" || return 1
  done < "$WORK/apps"
  sort -u -o "$out" "$out" || return 1
}

# The record reads the images of non's own objects, which are no part of what prd
# runs. A commit where they cannot be read can hold back records long after its
# repair, so it must not reach main. Only the apps whose history the record would
# read this change in are checked, so that one already broken on main does not
# hold up changes to the others.
check_non() { # <before> <after>
  local tree="$WORK/tree/$2" name namespace chart files rc
  local -a list
  apps_of "$tree" > "$WORK/apps" || return 1
  while IFS=$'\t' read -r name namespace chart files; do
    [ "$namespace" = "$NON_NS" ] || continue
    # The paths on_non_since reads history by.
    rc=0
    git diff --quiet "$1" "$2" -- argocd charts/common "$chart" || rc=$?
    case "$rc" in
      0) continue ;;
      1) ;;
      *)
        echo "::error::git could not tell whether ${name} is changed (exit ${rc}), so the result cannot be judged." >&2
        return 1
        ;;
    esac
    read -ra list <<< "$files"
    render_app "$tree" "$name" "$namespace" "$chart" only "$NON_NS" "${list[@]}" < /dev/null > /dev/null || {
      echo "::error::what ${name} runs on non cannot be read, so no test record could be made from this commit." >&2
      return 1
    }
  done < "$WORK/apps"
}

repository_of() {
  local ref="${1%@*}"
  [[ "${ref##*/}" != *:* ]] || ref="${ref%:*}"
  printf '%s' "$ref"
}

# ----------------------------------------------------------------- record ----

skip() { echo "::warning::[$1] no record: $2"; }

# Prints what non's apps of <chart> render at <rev>. Fails with status 3 when
# non has no app for the chart there, which is not a failure to render it.
non_images() { # <rev> <chart>
  local tree="$WORK/tree/$1" name namespace chart files found=0
  local -a list
  materialize "$1" || return 1
  apps_of "$tree" > "$WORK/apps-$1" || return 1
  while IFS=$'\t' read -r name namespace chart files; do
    [[ "$namespace" == "$NON_NS" && "$chart" == "charts/$2" ]] || continue
    read -ra list <<< "$files"
    render_app "$tree" "$name" "$namespace" "$chart" only "$NON_NS" "${list[@]}" < /dev/null || return 1
    found=1
  done < "$WORK/apps-$1"
  [ "$found" -eq 1 ] || { cannot "no app on non deploys ${2}."; return 3; }
}

absent() { # <git-grep-argument>...
  local rc=0
  git grep -q "$@" || rc=$?
  [ "$rc" -eq 1 ]
}

# True when nothing committed at <commit> names <version>, so that a commit which
# cannot be rendered cannot have put another build of it on non. Whatever could
# bring in content that is not searched here, and a digest without a tag, count
# as naming it.
never_named() { # <commit> <version>
  local number="${2#v}" rc=0
  [ -n "$number" ] || return 1
  absent -F -e "$number" "$1" -- argocd charts || return 1
  # A value file outside the chart folder, or a chart from elsewhere.
  absent -F -e '../' "$1" -- argocd || return 1
  absent -E -e '(https?|oci)://' "$1" -- ':(glob)charts/*/Chart.yaml' || return 1
  git ls-tree -r "$1" -- argocd charts > "$WORK/entries-then" || return 1
  awk '$1 !~ /^100/ || /\.(tgz|tar\.gz)$/ { found = 1 } END { exit found }' "$WORK/entries-then" || return 1
  git grep -h -F -e '@sha256:' "$1" -- argocd charts > "$WORK/pins" || rc=$?
  [ "$rc" -le 1 ] || return 1
  sed -E "s/(tag:[[:space:]]*[\"']?|:)[A-Za-z0-9_][A-Za-z0-9._-]*@sha256://g" "$WORK/pins" > "$WORK/bare" || return 1
  rc=0
  grep -qF '@sha256:' "$WORK/bare" || rc=$?
  [ "$rc" -eq 1 ]
}

# Prints the commit time since which non has rendered exactly <image>, under the
# same <pull-policy> when only a tag names its content, then the
# earliest commit time the walk saw it at: pods from then may still be running,
# because going back to a reference does not restart them. The last word says
# whether any of those commits let a node use its cached copy. Fails
# with status 2 when non rendered another reference of the same version shortly
# before: old pods could still serve it, and the version would not tell. Fails
# with status 4, printing the commit, when one that cannot be rendered was still
# on non at <horizon> or later and may have named the version. One replaced before
# then, or naming no such version, is passed over, so that a commit broken for
# good does not block the chart for ever. Fails with status 5, printing the
# commit, when one ran the app from another chart folder.
on_non_since() { # <chart> <image> <version> <images-now> <horizon> <pull-policy>
  local sha time since="" first="" cached=no current=1 closed=0 held same rc ended next=""
  git log --format='%H %ct' HEAD -- argocd "charts/$1" charts/common > "$WORK/moves" || return 1
  while read -r sha time; do
    # What a commit put on non stayed there until the next one replaced it.
    ended="$next"
    next="$time"
    rc=0
    non_images "$sha" "$1" > "$WORK/then" 2> /dev/null < /dev/null || rc=$?
    case "$rc" in
      0) ;;
      3)
        # The same app under another folder ran something that is not read here.
        rc=0
        awk -F'\t' -v ns="$NON_NS" -v chart="charts/$1" '
          NR == FNR { if ($2 == ns && $3 == chart) name[$1] = 1; next }
          $2 == ns && ($1 in name) { found = 1 }
          END { exit !found }' "$WORK/apps-HEAD" "$WORK/apps-$sha" || rc=$?
        case "$rc" in
          0) printf '%s' "$sha"; return 5 ;;
          1) ;;
          *) return 1 ;;
        esac
        [ "$closed" -eq 0 ] || break
        # non ran nothing of this chart here, so the clock starts after it.
        current=0
        [ -n "$since" ] || return 1
        [ "$time" -ge $((since - REUSE_WINDOW)) ] || break
        continue
        ;;
      *)
        if [ -z "$ended" ] || [ "$ended" -ge "$5" ]; then
          if ! never_named "$sha" "$3"; then
            printf '%s' "$sha"
            return 4
          fi
          echo "::warning::[$1] commit ${sha} cannot be rendered, but nothing in it names version ${3}, so it is passed over." >&2
        else
          echo "::warning::[$1] commit ${sha} cannot be rendered and was replaced too long ago to refuse a record, so it is passed over." >&2
        fi
        current=0
        [ -n "$since" ] || return 1
        # Whatever was there before it is still to be read.
        continue
        ;;
    esac
    awk -v image="$2" '$1 == image { found = 1 } END { exit !found }' "$WORK/then" || rc=$?
    case "$rc" in
      0) held=1 ;;
      1) held=0 ;;
      *) return 1 ;;
    esac
    rc=0
    if [ "$closed" -eq 0 ]; then
      awk -v version="$3" '
        NR == FNR { now[$1] = 1; next }
        !($1 in now) {
          ref = $1; sub(/@.*/, "", ref); sub(/.*\//, "", ref)
          # A reference without a tag could be any version.
          if (!sub(/.*:/, "", ref) || ref == version) exit 2
        }' "$4" "$WORK/then" || rc=$?
      [ "$rc" -eq 0 ] || return "$rc"
    fi
    if [ "$held" -eq 1 ]; then
      if [ -z "$first" ] || [ "$time" -lt "$first" ]; then first="$time"; fi
      rc=0
      awk -v image="$2" '$1 == image && $2 != "Always" { found = 1 } END { exit !found }' "$WORK/then" || rc=$?
      case "$rc" in
        0) cached=yes ;;
        1) ;;
        *) return 1 ;;
      esac
    fi
    if [ "$current" -eq 1 ]; then
      same="$held"
      # Under another policy the pods may have taken the tag from a node's cache.
      if [ "$same" -eq 1 ] && ! [[ "$2" =~ $DIGEST_RE ]]; then
        rc=0
        awk -v image="$2" -v policy="$6" '$1 == image && $2 == policy { found = 1 } END { exit !found }' "$WORK/then" || rc=$?
        case "$rc" in
          0) ;;
          1) same=0 ;;
          *) return 1 ;;
        esac
      fi
      if [ "$same" -eq 1 ]; then since="$time"; else current=0; fi
      [ -n "$since" ] || return 1
    fi
    # The first commit older than the window was on non when it opened. Only a
    # tag can be pushed again, so a digest needs nothing older than that.
    if [ "$current" -eq 0 ] && [ "$time" -lt $((since - REUSE_WINDOW)) ]; then
      if [[ "$2" =~ $DIGEST_RE ]]; then break; fi
      closed=1
      # A pod from an earlier run survives every return to the tag, so the walk
      # ends only where non ran something else for a whole window.
      if [ "$held" -eq 0 ] && [ "$time" -lt $((first - REUSE_WINDOW)) ]; then break; fi
    fi
  done < "$WORK/moves"
  printf '%s %s %s' "$since" "$first" "$cached"
}

# When the first of the suites that ran began.
tests_started() {
  local t first=""
  for t in "${API_STARTED:-}" "${UI_STARTED:-}"; do
    [[ "$t" =~ ^[0-9]+$ ]] || continue
    if [ -z "$first" ] || [ "$t" -lt "$first" ]; then first="$t"; fi
  done
  printf '%s' "$first"
}

# Echoes the digest non ran for <image>, or explains why that cannot be known.
digest_on_non() { # <chart> <image> <pull-policy> <version> <images-now>
  local chart="$1" image="$2" policy="$3" version="$4" now="$5"
  local ref repo tag digest="" hub pushed="" found since first cached started rc=0

  ref="${image%@*}"
  repo=$(repository_of "$image")
  tag="${ref#"$repo":}"
  [ "$tag" = "$version" ] || { skip "$chart" "renders ${image}, but the run waited for ${version}." >&2; return 1; }

  started=$(tests_started)
  found=$(on_non_since "$chart" "$image" "$version" "$now" $((${started:-0} - REUSE_WINDOW - ROLLOUT_MARGIN)) "$policy") || rc=$?
  if [ "$rc" -eq 2 ]; then
    skip "$chart" "non recently ran another reference of version ${version}, and the served version cannot tell them apart. Release a new version." >&2
    return 1
  fi
  if [ "$rc" -eq 5 ]; then
    skip "$chart" "commit ${found} ran the app on non from another chart folder, whose history is not read. This clears for a version non moves to more than $((REUSE_WINDOW / 86400)) days after the app left that folder." >&2
    return 1
  fi
  if [ "$rc" -eq 4 ]; then
    skip "$chart" "commit ${found} cannot be rendered and may have named version ${version}, so it may have run another reference of it on non. Release a new version. Running the E2E workflow anew clears a passing failure; this version is otherwise recorded only once its tests start more than $((REUSE_WINDOW / 86400)) days and $((ROLLOUT_MARGIN / 60)) minutes after the change that replaced that commit." >&2
    return 1
  fi
  read -r since first cached <<< "$found"
  if [ "$rc" -ne 0 ] || [ -z "$since" ]; then
    skip "$chart" "could not tell since when non renders ${image}." >&2
    return 1
  fi
  [ -n "$started" ] || { skip "$chart" "the run did not say when its tests started." >&2; return 1; }
  if [ $((since + ROLLOUT_MARGIN)) -gt "$started" ]; then
    skip "$chart" "non moved to ${image} less than ${ROLLOUT_MARGIN}s before the tests started, so they may have reached the old pods." >&2
    return 1
  fi

  if [[ "$image" =~ $DIGEST_RE ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  [ "$policy" = Always ] || { skip "$chart" "pull policy is ${policy}, so a node may run an older build of ${tag}." >&2; return 1; }
  [ "$cached" = no ] || { skip "$chart" "non also ran ${image} without pullPolicy Always lately, so a pod from then may hold an older build from its node's cache. Release a new version." >&2; return 1; }
  [[ "$repo" =~ ^[a-z0-9_-]+/[a-z0-9._-]+$ ]] || { skip "$chart" "${repo} is not a Docker Hub repository." >&2; return 1; }

  digest=$(bash "${RESOLVER:-$TOOLS/resolve-image-digest.sh}" "$repo" "$tag") ||
    { skip "$chart" "could not resolve ${image}." >&2; return 1; }
  # A tag that has not been pushed since non was first told to run it names the
  # same content now as when any of non's pods pulled it.
  hub=$(curl -fsS --max-time 30 "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}") ||
    { skip "$chart" "could not read the push time of ${image}." >&2; return 1; }
  if ! pushed=$(jq -er .tag_last_pushed <<< "$hub") || ! pushed=$(date -d "$pushed" +%s); then
    skip "$chart" "the registry gave no push time for ${image}." >&2
    return 1
  fi
  [ "$(jq -r .digest <<< "$hub")" = "$digest" ] ||
    { skip "$chart" "${image} moved while it was being read." >&2; return 1; }
  if [ "$pushed" -ge "$first" ]; then
    skip "$chart" "${image} was pushed after non first ran it, counting from $((REUSE_WINDOW / 86400)) days before its latest move to it, so a pod that never restarted may hold other content. Release a new version." >&2
    return 1
  fi
  printf '%s' "$digest"
}

settle() {
  local committed wait
  : "${GITHUB_OUTPUT:?}"
  committed=$(git log -1 --format=%ct HEAD)
  wait=$((committed + ROLLOUT_MARGIN - $(date +%s)))
  if [ "$wait" -gt 0 ]; then
    echo "Waiting ${wait}s for non to finish rolling out."
    sleep "$wait"
  fi
  echo "started=$(date +%s)" >> "$GITHUB_OUTPUT"
}

record() {
  local targets="$1" out="$2" chart url version image policy digest failed=0
  : > "$out"
  # The valid targets are printed even when another one is not.
  bash "$TOOLS/e2e-expected-versions.sh" "$targets" non > "$WORK/expected" || failed=1
  while read -r chart url version; do
    # The gate that has already passed exercises the API services only. It never
    # calls servicediscovery, which reports its version the way they do.
    if { [ "$chart" = servicediscovery ] || [[ "$url" != */actuator/info ]]; } && [ "${UI_PASSED:-}" != true ]; then
      skip "$chart" "it is tested by the browser suite, which did not pass."
      continue
    fi
    # Asked again after the tests: non must not have moved while they ran.
    printf '%s %s %s\n' "$chart" "$url" "$version" > "$WORK/one"
    if ! WAIT_TIMEOUT_SECONDS=0 bash "$TOOLS/wait-for-versions.sh" "$WORK/one" < /dev/null; then
      skip "$chart" "non no longer serves ${version}."
      continue
    fi
    if ! non_images HEAD "$chart" > "$WORK/images-$chart"; then
      echo "::error::[$chart] no record: its chart could not be rendered."
      failed=1
      continue
    fi
    cp "$WORK/images-$chart" "$WORK/images-now"
    while read -r image policy; do
      digest=$(digest_on_non "$chart" "$image" "$policy" "$version" "$WORK/images-now" < /dev/null) || continue
      printf '%s  %s\n' "${digest#sha256:}" "$(repository_of "$image")" >> "$out"
      echo "[$chart] tested on non: $(repository_of "$image")@${digest}"
    done < "$WORK/images-$chart"
    # The caller may kill this at its time limit and sign what is there, so the
    # list is never rewritten in place.
    sort -u "$out" > "$out.sorting" && mv "$out.sorting" "$out"
  done < "$WORK/expected"
  return "$failed"
}

# ------------------------------------------------------------------ check ----

# History is read from the base branch only, so a pull request cannot write its
# own past, and an old pin counts only if the chart rendered it then: a pin that
# another value file overrode was never run.
ran_in_prd() { # <base> <chart> <digest>
  local sha file="charts/$2/values-prd.yaml"
  git log --format=%H "$1" -- "$file" > "$WORK/history"
  while read -r sha; do
    git show "$sha:$file" 2> /dev/null | grep -F -- "@$3" > /dev/null || continue
    prd_images "$sha" "$WORK/then" "$2" < /dev/null 2> /dev/null || continue
    awk -v chart="$2" -v suffix="@$3" '$1 == chart && index($2, suffix) { found = 1 } END { exit !found }' "$WORK/then" && return 0
  done < "$WORK/history"
  return 1
}

# Appends to $WORK/new what prd runs at <after> and did not at <before>.
new_images() { # <before> <after>
  # A base that cannot be rendered is what a repair starts from. Everything in
  # the result then has to be justified.
  if ! prd_images "$1" "$WORK/before"; then
    echo "::warning::${1} cannot be rendered, so every image after it counts as new."
    : > "$WORK/before"
  fi
  prd_images "$2" "$WORK/after" || return 1
  check_non "$1" "$2" || return 1
  comm -13 "$WORK/before" "$WORK/after" >> "$WORK/new"
}

render() {
  local base="$1" head="$2" out="$3" commit merged chart image ran rc failed=0
  rm -f "$out"
  git rev-list --reverse --topo-order "$base..$head" > "$WORK/commits"
  : > "$WORK/new"
  # Commit by commit: a rebase merge puts each one on main, where a later pull
  # request would read it as history.
  while read -r commit; do
    if git diff --quiet "$commit^1" "$commit" -- argocd charts ':(glob)**/.gitattributes'; then continue; fi
    new_images "$commit^1" "$commit" < /dev/null || failed=1
  done < "$WORK/commits"
  # The base may have moved since the branch left it: judge the result too.
  rc=0
  merged=$(git merge-tree --write-tree "$base" "$head") || rc=$?
  case "$rc" in
    0) new_images "$base" "$merged" || failed=1 ;;
    1)
      echo "::error::this conflicts with the base, so the result cannot be judged. Rebase first."
      failed=1
      ;;
    *)
      echo "::error::git could not merge this with the base (exit ${rc}), so the result cannot be judged."
      failed=1
      ;;
  esac
  [ "$failed" -eq 0 ] || return 1
  sort -u -o "$WORK/new" "$WORK/new"
  : > "$WORK/list"
  while read -r chart image; do
    ran=no
    if [[ "$image" =~ $DIGEST_RE ]] && ran_in_prd "$base" "$chart" "${BASH_REMATCH[1]}"; then ran=yes; fi
    printf '%s %s %s\n' "$chart" "$image" "$ran" >> "$WORK/list"
  done < "$WORK/new"
  mv "$WORK/list" "$out"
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

verify() {
  local chart image ran digest failed=0
  : "${REPO:?}"
  [ -f "$1" ] || { echo "::error::no list of images to verify."; return 1; }
  if [ ! -s "$1" ]; then
    echo "No image change in prd."
    return 0
  fi
  while read -r chart image ran; do
    if [[ ! "$image" =~ $DIGEST_RE ]]; then
      echo "::error::[$chart] ${image} has no digest, so no test run can be tied to it."
      failed=1
      continue
    fi
    digest="${BASH_REMATCH[1]}"
    if [ "$ran" = yes ]; then
      echo "[$chart] ${image}: ran in prd before."
    elif recorded "$(repository_of "$image")" "$digest" < /dev/null; then
      echo "[$chart] ${image}: passed the tests on non."
    else
      echo "::error::[$chart] ${image} has no record of passing the tests on non. Deploy exactly this image to non, under a version non has not run with another image, let the E2E workflow pass on main, then re-run this job."
      failed=1
    fi
  done < "$1"
  return "$failed"
}

usage() {
  echo "usage: $(basename "$0") settle | record <targets> <out> | render <base> <head> <list> | verify <list>" >&2
  exit 2
}

case "${1:-}:$#" in
  settle:1 | record:3 | render:4 | verify:2) "$@" ;;
  *) usage ;;
esac
