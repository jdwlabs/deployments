#!/usr/bin/env bash
# Proposes one chart's prd image pin: one commit on chore/promote-<app>-prd that
# changes only image.tag in charts/<app>/values-prd.yaml, and its pull request.
#
# One chart per invocation, so a failure stops this chart and not the rest.
#
# The commit is built on a staging branch and the promotion branch is then moved
# onto it. Resetting the promotion branch to main first would leave an open pull
# request with no commits, and GitHub closes those, taking the review with it.
#
# Usage: bash tools/open-promotion-pr.sh <chart> <tag@sha256:digest>
# Env:   REPO, GH_TOKEN, TRIGGER_DESC, TRIGGER_URL
#        E2E_BACKED=true when a passing E2E run triggered this, else false
#        E2E_TARGETS (default: .github/e2e-version-targets)
#        AUTO_PROMOTE (default: .github/prd-auto-promote)
# Exit codes: 0 = proposed, already proposed, or already live; other = failed.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $(basename "$0") <chart> <tag@digest>" >&2; exit 2; }
app="$1" ref="$2"
: "${REPO:?}" "${TRIGGER_DESC:?}" "${TRIGGER_URL:?}" "${E2E_BACKED:?}"
targets="${E2E_TARGETS:-.github/e2e-version-targets}"
auto_promote="${AUTO_PROMOTE:-.github/prd-auto-promote}"
# shellcheck source=tools/parse-prd-auto-promote.sh
source "$(dirname "${BASH_SOURCE[0]}")/parse-prd-auto-promote.sh"

file="charts/${app}/values-prd.yaml"
branch="chore/promote-${app}-prd"
staging="${branch}-staging"
base_sha=$(git rev-parse HEAD)
title="chore(${app}): promote prd image tag to ${ref}"

# Anchored to the two-space indent so only the direct child of the top-level
# image block matches, never a nested tag key.
prd_tag() {
  sed -n '/^image:/,/^[^[:space:]]/ s/^  tag:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' | head -1
}

current=$(prd_tag < "$file")
if [ "$current" = "$ref" ]; then
  echo "[${app}] prd already pins ${ref}; nothing to promote."
  exit 0
fi

pr=$(gh api "repos/${REPO}/pulls?state=open&head=${REPO%%/*}:${branch}" --jq '.[0].number // empty')
proposed=""
if [ -n "$pr" ]; then
  proposed=$(gh api "repos/${REPO}/contents/${file}?ref=${branch}" --jq .content | base64 -d | prd_tag)
  pr_title=$(gh api "repos/${REPO}/pulls/${pr}" --jq .title)
  if [ "$proposed" = "$ref" ] && [ "$pr_title" = "$title" ]; then
    echo "[${app}] pull request #${pr} already proposes ${ref}; leaving it and its review alone."
    exit 0
  fi
fi

work=$(mktemp -d)
cleanup() {
  rm -rf "$work"
  gh api -X DELETE "repos/${REPO}/git/refs/heads/${staging}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Creates the branch at a commit, or moves it there.
set_branch() {
  if gh api "repos/${REPO}/git/ref/heads/$1" >/dev/null 2>&1; then
    gh api -X PATCH "repos/${REPO}/git/refs/heads/$1" -f sha="$2" -F force=true >/dev/null
  else
    gh api -X POST "repos/${REPO}/git/refs" -f ref="refs/heads/$1" -f sha="$2" >/dev/null
  fi
}

# Skipped when an earlier run moved the branch and then failed to update the
# pull request: only its title and body are still behind.
if [ "$proposed" != "$ref" ]; then
  # The caller validated the reference against the Docker tag grammar plus an
  # anchored 64-hex digest, so it cannot carry sed metacharacters.
  sed "/^image:/,/^[^[:space:]]/ s|^\(  tag:[[:space:]]*\).*|\1\"${ref}\"|" "$file" > "$work/after.yaml"
  removed=$(diff "$file" "$work/after.yaml" | grep '^<' || true)
  if [ "$(grep -c '^<' <<< "$removed")" -ne 1 ] || ! grep -q '^<   tag:' <<< "$removed"; then
    echo "::error::[${app}] expected exactly one changed line (the image tag) in ${file}; not proposing it."
    exit 1
  fi

  # Committing through the contents API makes GitHub sign the commit as the bot
  # identity behind GH_TOKEN.
  set_branch "$staging" "$base_sha"
  commit=$(gh api -X PUT "repos/${REPO}/contents/${file}" \
    -f message="chore(${app}): promote prd image tag to ${ref}" \
    -f branch="$staging" \
    -f sha="$(git rev-parse "HEAD:${file}")" \
    -f content="$(base64 -w0 "$work/after.yaml")" --jq .commit.sha)
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::[${app}] GitHub returned no commit for the promotion."; exit 1; }
  set_branch "$branch" "$commit"
  echo "[${app}] pushed promotion commit ${current} -> ${ref} on ${branch}."
fi

# The frontends, and servicediscovery that lists them: only the browser tests
# reach these. Every other target is an API service, whose paths are split
# between services differently on non and prd.
browser_tested=false
if [ "$app" = servicediscovery ] || grep -qE "^${app}[[:space:]].*/VERSION$" "$targets"; then
  browser_tested=true
fi
route_note=""
if [ "$browser_tested" = false ] && grep -qE "^${app}[[:space:]]" "$targets"; then
  route_note=" On non, another service may answer a path that prd sends to this one, and then no test through non's public hostnames reaches this chart: compare the two environments' routes and test such paths directly on this chart's non pod."
fi
if [ "$E2E_BACKED" != true ]; then
  coverage="Dispatched by hand: the \`tested-image\` check passes only if this exact digest passed the tests on non, or ran in prd before.${route_note}"
elif [ "$browser_tested" = true ] && grep -qE "^${app}[[:space:]]" "$targets"; then
  coverage="The E2E run waited for this version on non. This chart is tested by the browser tests: if they did not pass, the \`tested-image\` check on this pull request fails."
elif grep -qE "^${app}[[:space:]]" "$targets"; then
  coverage="The E2E gate waits for this chart's version on non and tests it through non's public routes.${route_note}"
else
  coverage="**Not covered by the E2E gate**, which does not wait for its version. A passing run says nothing about this chart: check it on non yourself."
fi
rollback="revert this PR to re-pin \`${current}\`; ArgoCD syncs the revert like any other merge."
# A malformed entry elsewhere in the list is the workflow's to report.
listed=$(parse_allowlist "$auto_promote" 2>/dev/null) || true
if grep -qxF -- "$app" <<< "$listed"; then
  rollback+=" Delete the \`${app}\` line from \`.github/prd-auto-promote\` in the same PR, or the next passing E2E run proposes the chart's \`appVersion\` again. Put the line back once a fixed version is out."
fi
app_version=$(sed -n 's/^appVersion:[[:space:]]*"\{0,1\}\([^"[:space:]]*\).*/\1/p' "charts/${app}/Chart.yaml" 2>/dev/null | head -1) || true
other_tag_note=""
if [ -n "$app_version" ] && [ "${ref%%@*}" != "$app_version" ] && grep -qxF -- "$app" <<< "$listed"; then
  other_tag_note="- [ ] This tag is not the chart's \`appVersion\` (\`${app_version}\`), which the next passing E2E run proposes. If this PR is itself a rollback, delete the \`${app}\` line from \`.github/prd-auto-promote\` when merging it."
fi
set_note=""
case "$app" in
  container | authui | rolesui | usersui)
    set_note="- [ ] \`container\`, \`authui\`, \`rolesui\` and \`usersui\` share the remotes contract: any of them open now are reviewed and merged together. If they went out together, revert them in reverse order." ;;
esac

# The "CI is green" line names required-check job contexts ("lint", "template",
# "validate-config") as literal text — keep it in lockstep with any rename,
# merge or removal of those jobs and with .github/rulesets/baseline.json (see
# that ruleset's apply.sh for the required-check rename procedure).
cat > "$work/body.md" <<EOF
Automated prd promotion proposal opened by the Promote PRD workflow.

| | |
|---|---|
| Chart | \`charts/${app}\` |
| prd image tag | \`${current}\` -> \`${ref}\` |
| Trigger | ${TRIGGER_DESC} (${TRIGGER_URL}) |
| E2E coverage | ${coverage} |

This PR changes **only** \`image.tag\` in \`charts/${app}/values-prd.yaml\`.
Chart.yaml (\`version\`, \`appVersion\`) is untouched by design - see
docs/prd-promotion.md for the versioning contract.

## Reviewer checklist

- [ ] The target tag's image is verified to supersede the currently pinned image (two release generations may coexist; a numerically newer-looking tag is not proof).
- [ ] The digest is the tag's manifest **index** digest, as resolved in this run's log - not a per-architecture child digest, which would read as drift against every other tool.
- [ ] CI is green: lint, template (values-prd stack renders), validate-config.
- [ ] Rollback plan understood: ${rollback}
${set_note}
${other_tag_note}

Merging this PR causes ArgoCD to sync prd to the new tag automatically.
EOF

if [ -n "$pr" ]; then
  gh api -X PATCH "repos/${REPO}/pulls/${pr}" -f title="$title" -F body=@"$work/body.md" >/dev/null
  echo "[${app}] pull request #${pr} now proposes ${ref}."
else
  gh pr create -R "$REPO" --base main --head "$branch" --title "$title" --body-file "$work/body.md"
fi
