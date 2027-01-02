#!/usr/bin/env bash
# Tests for tools/tested-image.sh. gh, the registry and non are faked; git and
# helm are real, on a small fixture repository.
#
# The fake gh only matches the subject, signer identity and ref the script asks
# for. It does not prove that GitHub's verification accepts a real record, that
# the predicate type or runner filters work, or that the workflow's permissions
# let the record be read. It also matches the repository name, which the real
# verification does not: that looks a record up by digest alone. Nor is anything
# here proof of how Argo CD renders: helm is run, Argo CD is not.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

SCRIPT="${SCRIPT_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tested-image.sh}"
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
entry() { # <name> <namespace> <chart> <value-file>...
  printf '  - name: %s\n    namespace: %s\n    chartPath: charts/%s\n    syncWave: "1"\n    valueFiles:\n' "$1" "$2" "$3"
  shift 3
  printf '      - %s\n' "$@"
}
config() {
  local env
  for env in prd non; do
    mkdir -p "argocd/$env"
    { echo "apps:"; for c in "$@"; do
      entry "$c-$env" "jdwlabs-$env" "$c" values.yaml "values-$env.yaml"
    done; } > "argocd/$env/config.yaml"
  done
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

BASE=$MAIN
pr() { git checkout -q -B pr "${1:-$MAIN}"; BASE="${1:-$MAIN}"; : > "$RECORDS"; }
check() {
  local list="$WORK_DIR/new"
  rm -f "$list"
  {
    PATH="$WORK_DIR/bin:$PATH" bash "$SCRIPT" render "$BASE" "$(git rev-parse HEAD)" "$list" &&
      PATH="$WORK_DIR/bin:$PATH" REPO=org/repo GH_TOKEN=x bash "$SCRIPT" verify "$list"
  } > "$WORK_DIR/out" 2>&1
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
expect "the record is asked for under the repository prd pulls from" 1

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
expect "a new repository name is a new image to verify" 1 "other/api"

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


# ------------------------------------------------- ways to hide an image ----

UNTESTED=$(digest 9)
evil() { # <file> [<chart>]
  cat > "charts/${2:-api}/templates/$1" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: extra
spec:
  containers:
    - name: x
      image: "org/api:9@$UNTESTED"
YAML
}

# Named to be rendered before the chart's own objects, so that the error is not
# the last thing read.
pr
evil a-first.yaml
sed -i 's/image: .*/image: "org\/api :9"/' charts/api/templates/a-first.yaml
commit space
expect "an image with white space in it is refused, wherever it stands" 1 "cannot be read"

pr
cat > charts/api/templates/custom.yaml <<'YAML'
apiVersion: example.org/v1
kind: Thing
metadata:
  name: thing
spec:
  image:
    repository: org/other
    tag: "9"
YAML
commit map
expect "an image written as a repository and a tag is refused" 1 "cannot be read"

pr
cat > charts/api/templates/custom.yaml <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: things.example.org
spec:
  versions:
    - name: v1
      schema:
        openAPIV3Schema:
          properties:
            image:
              properties:
                repository: {type: string}
                tag: {type: string}
YAML
commit schema
expect "a schema that describes such an image is none" 0 "No image change in prd."

pr
evil extra.yaml
echo 'charts/api/templates/extra.yaml export-ignore' > .gitattributes
commit hidden
expect "a template marked export-ignore is still rendered" 1 "$UNTESTED"

pr
echo 'charts/** ident' > .gitattributes
commit attributes
expect "an attribute that changes a checkout is refused" 1 "cannot be judged"

pr
printf 'image:\n  tag: "9@%s"\n' "$UNTESTED" > charts/api/values-canary.yaml
{ echo "apps:"
  entry api-canary jdwlabs-prd api values.yaml values-canary.yaml
  entry api-prd jdwlabs-prd api values.yaml values-prd.yaml
  entry web-prd jdwlabs-prd web values.yaml values-prd.yaml
} > argocd/prd/config.yaml
commit canary
expect "two prd apps on one chart are rendered apart" 1 "$UNTESTED"

for file in argocd/extra/config.yaml argocd/a/b/config.yaml; do
  pr
  printf 'image:\n  tag: "9@%s"\n' "$UNTESTED" > charts/api/values-x.yaml
  mkdir -p "$(dirname "$file")"
  { echo "apps:"; entry api-x jdwlabs-prd api values.yaml values-x.yaml; } > "$file"
  commit other
  expect "a prd app listed in $file is rendered" 1 "$UNTESTED"
done

pr
sed -i '1i namespace: jdwlabs-prd' argocd/non/config.yaml
commit override
expect "a key beside apps, which overrides every entry, is refused" 1 "cannot be judged"

pr
sed -i '0,/jdwlabs-non/s//jdwlabs-staging/' argocd/non/config.yaml
commit elsewhere
expect "an unknown namespace is refused" 1 "cannot be judged"

pr
sed -i '0,/values-non.yaml/s//values-non.yaml\n    extra: x/' argocd/non/config.yaml
commit extra
expect "an unknown app key is refused" 1 "cannot be judged"

pr
sed -i "0,/- values-prd.yaml/s//- 'values-\$ARGOCD_APP_NAME.yaml'/" argocd/prd/config.yaml
commit substituted
expect "a value file name Argo CD would rewrite is refused" 1 "cannot be judged"

pr
evil extra.yaml
sed -i 's/  name: extra/  name: extra\n  namespace: jdwlabs-prd/' charts/api/templates/extra.yaml
sed -i '1i {{- if eq .Release.Namespace "jdwlabs-non" }}' charts/api/templates/extra.yaml
echo '{{- end }}' >> charts/api/templates/extra.yaml
commit cross
expect "a non app that places a pod in prd is judged" 1 "$UNTESTED"

pr
evil extra.yaml
sed -i '1i {{- if eq .Release.Name "jdwlabs-api-prd" }}' charts/api/templates/extra.yaml
echo '{{- end }}' >> charts/api/templates/extra.yaml
commit named
expect "the chart is rendered under Argo CD's release name" 1 "$UNTESTED"

pr
mkdir -p charts/lib/templates charts/api/charts
printf 'apiVersion: v2\nname: lib\nversion: 0.1.0\n' > charts/lib/Chart.yaml
printf 'dependencies:\n  - name: lib\n    version: 0.1.0\n    repository: file://../lib\n' >> charts/api/Chart.yaml
cp -r charts/lib "$WORK_DIR/evil-lib"
cat > "$WORK_DIR/evil-lib/templates/pod.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: vendored
spec:
  containers:
    - name: x
      image: "org/api:9@$UNTESTED"
YAML
helm package "$WORK_DIR/evil-lib" -d charts/api/charts > /dev/null
commit vendored
rm -rf "$WORK_DIR/evil-lib"
expect "a committed subchart, which Argo CD renders as it is, is refused" 1 "cannot be judged"

for name in .argocd-source.yaml .argocd-source-jdwlabs-api-prd.yaml; do
  pr
  printf 'helm:\n  parameters:\n    - name: image.tag\n      value: "9@%s"\n' "$UNTESTED" > "charts/api/$name"
  commit overrides
  expect "an Argo CD override file ($name) is refused" 1 "cannot be judged"
done

pr
printf 'dependencies:\n  - name: far\n    version: 0.1.0\n    repository: https://charts.example.invalid\n' >> charts/api/Chart.yaml
commit remote
expect "a dependency from outside the tree is refused" 1 "cannot be judged"

pr
evil ../hidden.yaml
ln -s ../hidden.yaml charts/api/templates/link.yaml
commit link
expect "a symlink is refused" 1 "cannot be judged"

pr
evil extra.yaml
sed -i 's/  name: extra/  name: extra\n  annotations:\n    helm.sh\/hook: test\n    argocd.argoproj.io\/hook: Sync/' charts/api/templates/extra.yaml
commit hook
expect "a test hook that Argo CD runs as a sync hook is judged" 1 "$UNTESTED"

pr
evil extra.yaml
printf '      image: "org/api:1.0.1@%s"\n' "$(digest 2)" >> charts/api/templates/extra.yaml
sed -i 's/image: "org\/api:9@.*/image: "org\/api:1.0.1@'"$(digest 2)"'"/;t;' charts/api/templates/extra.yaml
sed -i '$s/.*/      image: "org\/api:9@'"$UNTESTED"'"/' charts/api/templates/extra.yaml
commit twice
expect "the last of two image keys counts, as it does for the cluster" 1 "$UNTESTED"

# A pin that some other value file overrides must not become "ran in prd".
git checkout -q -B hidden "$MAIN"
printf 'image:\n  tag: "1.0.1@%s"\n' "$(digest 2)" > charts/api/values-hold.yaml
pin api "9@$UNTESTED"
sed -i '0,/- values-prd.yaml/s//- values-prd.yaml\n      - values-hold.yaml/' argocd/prd/config.yaml
commit "pin hidden by a later value file"
HIDDEN=$(git rev-parse HEAD)
pr "$HIDDEN"
sed -i '/values-hold.yaml/d' argocd/prd/config.yaml
commit unhide
expect "a pin that never rendered is not prd history" 1 "has no record"

# Head alone renders nothing new: only the rebased result does.
git checkout -q -B moved "$MAIN"
cat > charts/api/templates/optional.yaml <<'YAML'
{{- if .Values.extraImage }}
apiVersion: v1
kind: Pod
metadata:
  name: optional
spec:
  containers:
    - name: x
      image: "{{ .Values.extraImage }}"
{{- end }}
YAML
commit "main gains an optional container"
MOVED=$(git rev-parse HEAD)
pr
printf 'extraImage: "org/api:9@%s"\n' "$UNTESTED" >> charts/api/values-prd.yaml
commit "set it"
BASE=$MOVED
expect "what a rebase onto the base would render is judged" 1 "$UNTESTED"

# An object with a list of items is taken apart by Argo CD, whatever its kind.
pr
cat > charts/api/templates/list.yaml <<YAML
apiVersion: v1
kind: PodList
metadata:
  annotations:
    helm.sh/hook: test
items:
  - apiVersion: v1
    kind: Pod
    metadata:
      name: listed
    spec:
      containers:
        - name: x
          image: "org/api:9@$UNTESTED"
YAML
commit podlist
expect "a pod list is judged by its items, not by its wrapper's annotations" 1 "$UNTESTED"

pr
cat > charts/api/templates/list.yaml <<YAML
{{- if eq .Release.Namespace "jdwlabs-non" }}
apiVersion: v1
kind: PodList
items:
  - apiVersion: v1
    kind: Pod
    metadata:
      name: listed
      namespace: jdwlabs-prd
    spec:
      containers:
        - name: x
          image: "org/api:9@$UNTESTED"
{{- end }}
YAML
commit podlist
expect "a pod list on non that places an item in prd is judged" 1 "$UNTESTED"

pr
{ printf '* ident\n'; head -c 300000 /dev/zero | tr '\0' '#' | fold -w 100; } > .gitattributes
commit attributes
expect "a long .gitattributes cannot hide its first line" 1 "changes file content on checkout"

pr
printf 'image:\n  tag: "9@%s"\n' "$UNTESTED" > charts/api/values-x.yaml
odd=$'argocd/a\nb'
mkdir -p "$odd"
{ echo "apps:"; entry api-x jdwlabs-prd api values.yaml values-x.yaml; } > "$odd/config.yaml"
commit odd
expect "an app list in a directory with a newline in its name is read" 1 "$UNTESTED"

git checkout -q -B conflicting "$MAIN"
pin api "1.0.7@$(digest 7)"
commit "main moves the pin"
AHEAD=$(git rev-parse HEAD)
pr
pin api "1.0.2@$(digest 3)"
commit bump
signed org/api 3
BASE=$AHEAD
expect "a conflict with the base fails" 1 "Rebase first"

pr
echo docs > README.md
commit docs
cat > "$WORK_DIR/bin/git" <<GIT
#!/usr/bin/env bash
[ "\$1" != merge-tree ] || exit 128
exec $(command -v git) "\$@"
GIT
chmod +x "$WORK_DIR/bin/git"
expect "a merge that git cannot make fails" 1 "exit 128"
rm "$WORK_DIR/bin/git"

# ---------------------------------------------- repairing a broken base ----

git checkout -q -B broken "$MAIN"
printf '{{ fail "broken" }}\n' > charts/web/templates/bad.yaml
commit broken
BROKEN=$(git rev-parse HEAD)
pr "$BROKEN"
rm charts/web/templates/bad.yaml
commit repair
expect "the repair of a chart main cannot render passes" 0 "ran in prd before."
pr "$BROKEN"
rm charts/web/templates/bad.yaml
pin web "9@$UNTESTED"
commit "repair and more"
expect "a repair cannot bring an untested image" 1 "$UNTESTED"

# -------------------------------------- non's own objects, which record reads ----

pr
printf '  repository: "org/api "\n' >> charts/api/values-non.yaml
commit typo
expect "an image with white space that only non renders is refused" 1 "no test record could be made"
pr "$(git rev-parse HEAD)"
sed -i '/repository:/d' charts/api/values-non.yaml
commit repair
expect "the repair of it passes" 0 "No image change in prd."

pr
cat > charts/api/templates/nononly.yaml <<'YAML'
{{- if eq .Release.Namespace "jdwlabs-non" }}
apiVersion: example.org/v1
kind: Thing
metadata:
  name: thing
spec:
  image:
    repository: org/other
    tag: "9"
{{- end }}
YAML
commit map
expect "a repository and tag map that only non renders is refused" 1 "no test record could be made"
rm charts/api/templates/nononly.yaml
commit undo
expect "it is refused in a commit the pull request later undoes" 1 "no test record could be made"

pr
printf '  repository: org/api\n' >> charts/api/values-non.yaml
commit explicit
expect "a correct values-non change passes" 0 "No image change in prd."

# ------------------------------------------- a main already bad for one app ----

git checkout -q -B badnon "$MAIN"
pin web "1.0.1@$(digest 12)"
commit "web 1.0.1"
printf '  repository: "org/web "\n' >> charts/web/values-non.yaml
commit typo
BADNON=$(git rev-parse HEAD)
repair() { sed -i '/repository:/d' charts/web/values-non.yaml; }

pr "$BADNON"
pin api "1.0.0@$(digest 1)"
commit rollback
expect "bad main: a rollback of another app passes" 0 "ran in prd before."

pr "$BADNON"
echo docs > README.md
commit docs
expect "bad main: a docs-only pull request passes" 0 "No image change in prd."

pr "$BADNON"
pin web "1.0.0@$(digest 11)"
commit rollback
expect "bad main: a change of the bad app without its repair is refused" 1 "no test record could be made"
repair
commit "repair afterwards"
expect "bad main: a repair in a later commit is too late" 1 "no test record could be made"

pr "$BADNON"
pin web "1.0.0@$(digest 11)"
repair
commit "rollback and repair"
expect "bad main: a rollback of the bad app with its repair passes" 0 "ran in prd before."

pr "$BADNON"
repair
commit repair
pin web "1.0.0@$(digest 11)"
commit rollback
expect "bad main: the repair may be an earlier commit" 0 "ran in prd before."

cat > "$WORK_DIR/bin/git" <<GIT
#!/usr/bin/env bash
[[ "\$1" != diff || "\$*" != *charts/common* ]] || exit 128
exec $(command -v git) "\$@"
GIT
chmod +x "$WORK_DIR/bin/git"
pr
pin api "1.0.0@$(digest 1)"
commit rollback
expect "a diff that git cannot make is refused" 1 "git could not tell"
rm "$WORK_DIR/bin/git"

# Only the app list changes here, and the folder it now names is already bad.
git checkout -q -B spare "$MAIN"
cp -r charts/web charts/web2
sed -i 's/^name: .*/name: web2/' charts/web2/Chart.yaml
printf '  repository: "org/web "\n' >> charts/web2/values-non.yaml
commit "an unused folder"
pr "$(git rev-parse HEAD)"
sed -i 's|chartPath: charts/web$|chartPath: charts/web2|' argocd/non/config.yaml
commit repoint
expect "an app moved onto a folder with a bad image is refused" 1 "no test record could be made"

move() { git mv charts/web charts/web2 && sed -i 's/^name: .*/name: web2/' charts/web2/Chart.yaml && sed -i 's|chartPath: charts/web$|chartPath: charts/web2|' argocd/*/config.yaml; }
pr
move
signed org/web 11
commit move
expect "a moved chart folder passes" 0 "passed the tests on non."
pr
move
printf '  repository: "org/web "\n' >> charts/web2/values-non.yaml
signed org/web 11
commit "move with a typo"
expect "a moved chart folder with a bad image is refused" 1 "no test record could be made"

# ----------------------------------------------------------------- record ----

git checkout -q -B main "$MAIN"
sed -i 's/appVersion: .*/appVersion: "1.0.2"/' charts/api/Chart.yaml charts/web/Chart.yaml
git add -A
GIT_COMMITTER_DATE="2026-01-02T00:00:00Z" git commit -qm "non runs 1.0.2"
RAN=$(git rev-parse HEAD)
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
  PATH="$WORK_DIR/bin:$PATH" UI_PASSED="$1" API_STARTED="${STARTED-$(date +%s)}" VERSION_FETCH="$WORK_DIR/bin/version" RESOLVER="$WORK_DIR/bin/resolve" \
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

cp "$WORK_DIR/targets" "$WORK_DIR/targets.all"
printf 'servicediscovery https://servicediscovery.non.example/actuator/info\n' > "$WORK_DIR/targets"
git checkout -q -B with-discovery
chart servicediscovery 1.0.2 31
GIT_COMMITTER_DATE="2026-01-02T00:00:00Z" commit discovery
echo 1.0.2 > "$SERVED/servicediscovery"
record ""
assert_eq "record: a failed browser run records no servicediscovery" "$(recorded)" ""
assert_has "record: and says that the browser tests cover it" "tested by the browser suite" "$WORK_DIR/out"
mv "$WORK_DIR/targets.all" "$WORK_DIR/targets"
git checkout -q main

echo 1.0.1 > "$SERVED/api"
record true
assert_eq "record: a service that no longer serves the version is left out" "$(recorded)" "$(hex 13)  org/web "
assert_eq "record: one unprovable chart does not fail the run" "$rc" 0

reset_non
hub api 4 2026-01-02T00:00:01Z
record true
assert_eq "record: a tag pushed after non moved to it is left out" "$(recorded)" "$(hex 13)  org/web "
assert_has "record: says why" "was pushed after" "$WORK_DIR/out"

# A later edit of the same line leaves non on the same reference since 01-02.
reset_non
hub api 4 2026-01-04T00:00:00Z
echo '# same' >> charts/api/Chart.yaml
GIT_COMMITTER_DATE="2026-01-06T00:00:00Z" git commit -qam cosmetic
record true
assert_eq "record: a cosmetic edit does not restart the clock" "$(recorded)" "$(hex 13)  org/web "
# The push is older than the edit, so only a clock still running from before the
# edit can refuse it.
assert_has "record: a cosmetic edit: says why" "was pushed after" "$WORK_DIR/out"

reset_non
git checkout -q -B broken-record
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
commit broken
rm -f "$WORK_DIR/tested"
record true
assert_eq "record: one chart that cannot be rendered leaves the others recorded" "$(recorded)" "$(hex 13)  org/web "
assert_eq "record: and the failure is visible" "$((rc != 0))" 1
git checkout -q main

# on_main <date> <message>: a commit that reached main at that time.
on_main() { git add -A && GIT_COMMITTER_DATE="$1" git commit -qm "$2"; }
from() { git checkout -q -B scenario "$1"; reset_non; }
nonpin() { printf 'image:\n  pullPolicy: Always\n%s' "${1:+  tag: \"$1\"$'\n'}" > charts/api/values-non.yaml; }
only_web() { # <name> <reason>
  assert_eq "record: $1 is not recorded" "$(recorded)" "$(hex 13)  org/web "
  assert_has "record: $1: says why" "$2" "$WORK_DIR/out"
}

from "$RAN"
sed -i 's/Always/IfNotPresent/' charts/api/values-non.yaml
on_main 2026-01-03T00:00:00Z policy
record true
only_web "a node that may cache the tag" "pull policy is IfNotPresent"

from "$RAN"
nonpin "1.0.2@$(digest 5)"
on_main 2026-01-03T00:00:00Z pinned
record true
only_web "a digest pinned over the same version" "cannot tell them apart"

# The same when main has long held the pin: the old pods may never have gone.
STARTED=$(date -d 2026-03-01T00:00:00Z +%s) record true
only_web "a pin that replaced the same version, however long ago the tests ran" "cannot tell them apart"

nonpin ""
on_main 2026-01-04T00:00:00Z unpinned
hub api 3 2026-01-01T00:00:00Z
record true
only_web "a pin removed for the same version" "cannot tell them apart"

from "$RAN"
sed -i 's/appVersion: .*/appVersion: "1.0.1"/' charts/api/Chart.yaml
on_main 2026-01-03T00:00:00Z down
sed -i 's/appVersion: .*/appVersion: "1.0.2"/' charts/api/Chart.yaml
nonpin "1.0.2@$(digest 5)"
on_main 2026-01-04T00:00:00Z up
record true
only_web "another build of a version non ran two commits ago" "cannot tell them apart"

# A new version, pinned: only the new reference ever served it.
from "$RAN"
sed -i 's/appVersion: .*/appVersion: "1.0.3"/' charts/api/Chart.yaml
echo 1.0.3 > "$SERVED/api"
nonpin "1.0.3@$(digest 5)"
on_main 2026-01-03T00:00:00Z pinned
record true
assert_eq "record: a pin of a new version is recorded as it is" "$(recorded)" "$(hex 5)  org/api $(hex 13)  org/web "
on=$(date -d 2026-01-03T00:00:00Z +%s)
STARTED=$((on + 600)) record true
assert_eq "record: tests that began a full margin later count" "$(recorded)" "$(hex 5)  org/api $(hex 13)  org/web "
STARTED=$((on + 599)) record true
only_web "a pin younger than the rollout margin" "before the tests started"
STARTED="" record true
assert_eq "record: a run that does not say when it started records nothing" "$(recorded)" ""

from "$RAN"
sed -i 's/appVersion: .*/appVersion: "1.0.3"/' charts/api/Chart.yaml
echo 1.0.3 > "$SERVED/api"
printf '{"digest":"%s","tag_last_pushed":"2026-01-01T00:00:00Z"}\n' "$(digest 6)" > "$HUB/org_api_tags_1.0.3"
on_main "$(date -u +%Y-%m-%dT%H:%M:%SZ)" bump
record true
only_web "a tag younger than the rollout margin" "before the tests started"

from "$RAN"
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
on_main 2026-01-03T00:00:00Z broken
rm charts/api/templates/bad.yaml
on_main "$(date -u +%Y-%m-%dT%H:%M:%SZ)" repaired
record true
only_web "a chart just repaired" "cannot be rendered"

from "$RAN"
nonpin "1.0.2@$(digest 5)"
on_main 2026-03-03T00:00:00Z pinned
sed -i 's/appVersion: .*/appVersion: "1.0.2" # again/' charts/api/Chart.yaml
on_main 2026-05-03T00:00:00Z later
record true
only_web "the first commit after a switch, months on" "cannot tell them apart"

# A past commit that cannot be rendered, hiding another build of the version.
from "$RAN"
nonpin "1.0.2@$(digest 5)"
mkdir -p charts/api/charts && echo x > charts/api/charts/extra
on_main 2026-01-03T00:00:00Z "another build, unrenderable"
BAD=$(git rev-parse HEAD)
rm -r charts/api/charts
nonpin ""
on_main 2026-01-04T00:00:00Z undone
# The last test start for which that commit was replaced recently enough to refuse.
edge=$(($(date -d 2026-01-04T00:00:00Z +%s) + 30 * 86400 + 600))
STARTED=$edge record true
only_web "a commit that cannot be rendered, replaced a window and a margin ago" "cannot be rendered"
assert_has "record: and asks for a new version" "Release a new version" "$WORK_DIR/out"
STARTED=$((edge + 1)) record true
assert_eq "record: an older one does not block the chart" "$(recorded)" "$(hex 3)  org/api $(hex 13)  org/web "
assert_has "record: and is named" "commit $BAD cannot be rendered and was replaced too long ago" "$WORK_DIR/out"

# Passing such a commit over does not pass over the switch behind it.
from "$RAN"
nonpin "1.0.2@$(digest 5)"
on_main 2026-01-03T00:00:00Z pinned
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
on_main 2026-01-04T00:00:00Z broken
rm charts/api/templates/bad.yaml
on_main 2026-01-05T00:00:00Z repaired
record true
only_web "a switch behind an old commit that cannot be rendered" "cannot tell them apart"

# An app that was not there is not a chart that cannot be rendered, also while
# the commit is recent enough to refuse one that is.
recent=$(date -d 2026-01-10T00:00:00Z +%s)
from "$RAN"
{ echo "apps:"; entry web-non jdwlabs-non web values.yaml values-non.yaml; } > argocd/non/config.yaml
on_main 2026-01-03T00:00:00Z removed
git checkout -q "$RAN" -- argocd/non/config.yaml
on_main 2026-01-04T00:00:00Z "added again"
STARTED=$recent record true
assert_eq "record: an app removed and added again is recorded" "$(recorded)" "$(hex 3)  org/api $(hex 13)  org/web "

from "$RAN"
chart late 1.0.2 41
on_main 2026-01-03T00:00:00Z "chart without an app"
config api web late
on_main 2026-01-04T00:00:00Z "app for it"
echo 1.0.2 > "$SERVED/late"
printf '{"digest":"%s","tag_last_pushed":"2026-01-01T00:00:00Z"}\n' "$(digest 43)" > "$HUB/org_late_tags_1.0.2"
cp "$WORK_DIR/targets" "$WORK_DIR/targets.all"
echo 'late https://late.non.example/VERSION' > "$WORK_DIR/targets"
STARTED=$recent record true
assert_eq "record: a commit before the app existed does not refuse it" "$(recorded)" "$(hex 43)  org/late "
mv "$WORK_DIR/targets.all" "$WORK_DIR/targets"

# ------------------------------------- pods that never pulled what is signed ----

at() { date -d "$1" +%s; }
appver() { sed -i "s/^appVersion: .*/appVersion: \"$1\"/" charts/api/Chart.yaml; }
pushed() { hub api 3 "$1"; }

# The build in force when the window opens ran inside it.
from "$RAN"
nonpin "1.0.2@$(digest 4)"; on_main 2026-01-03T00:00:00Z first
nonpin ""; appver 1.0.3; on_main 2026-03-03T00:00:00Z up
appver 1.0.2; nonpin "1.0.2@$(digest 5)"; on_main 2026-03-04T00:00:00Z other
STARTED=$(at 2026-03-10T00:00:00Z) record true
only_web "F2 another build that ran until the window had begun" "cannot tell them apart"

from "$RAN"
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
on_main 2026-01-03T00:00:00Z broken
rm charts/api/templates/bad.yaml; appver 1.0.3; on_main 2026-03-03T00:00:00Z up
appver 1.0.2; nonpin "1.0.2@$(digest 5)"; on_main 2026-03-04T00:00:00Z pinned
STARTED=$(at 2026-03-10T00:00:00Z) record true
only_web "F2 an unrenderable commit in force when the window opens" "cannot be rendered"

# The way back after a release that never became ready: the old pods stay.
from "$RAN"
appver 1.0.3; on_main 2026-01-03T00:00:00Z up
appver 1.0.2; on_main 2026-01-05T00:00:00Z back
pushed 2026-01-04T00:00:00Z
record true
only_web "F1 a tag pushed again before a version was reverted" "was pushed after"

from "$RAN"
printf '{{ fail "broken" }}\n' > charts/api/templates/bad.yaml
on_main 2026-01-03T00:00:00Z broken
rm charts/api/templates/bad.yaml
on_main 2026-01-05T00:00:00Z repaired
pushed 2026-01-04T00:00:00Z
STARTED=$recent record true
only_web "F1 a tag pushed again while the chart was broken" "cannot be rendered"
STARTED=$(at 2026-03-01T00:00:00Z) record true
only_web "F1 the same, once the broken commit is old" "was pushed after"

# The earlier run of the reference began before the window and before its last commit.
from "$RAN"
echo '# note' >> charts/api/values.yaml
on_main 2026-01-20T00:00:00Z note
appver 1.0.3; on_main 2026-03-01T00:00:00Z up
appver 1.0.2; on_main 2026-03-10T00:00:00Z back
pushed 2026-01-10T00:00:00Z
STARTED=$(at 2026-03-11T00:00:00Z) record true
only_web "F1 a tag pushed again during the run that the window opens in" "was pushed after"
pushed 2026-01-01T00:00:00Z
STARTED=$(at 2026-03-11T00:00:00Z) record true
assert_eq "record: F1 a tag not pushed since that run began is recorded" "$(recorded)" "$(hex 3)  org/api $(hex 13)  org/web "

# In both cases below only the commit that cannot be read differs, so that
# passing it over would give the record. The window opens after the first one.
march=$(at 2026-03-10T00:00:00Z)
# An app list that Argo CD may accept and this script refuses.
from "$RAN"
nonpin "1.0.2@$(digest 5)"; on_main 2026-01-03T00:00:00Z settled
nonpin "1.0.2@$(digest 4)"
sed -i '0,/values-non.yaml/s//values-non.yaml\n    extra: x/' argocd/non/config.yaml
on_main 2026-03-01T00:00:00Z "odd list"
git checkout -q "$RAN" -- argocd/non/config.yaml
nonpin "1.0.2@$(digest 5)"; on_main 2026-03-02T00:00:00Z back
STARTED=$march record true
assert_eq "record: F3 an app list this script refuses hides nothing" "$(recorded)" ""
assert_has "record: F3 and says why" "cannot be rendered" "$WORK_DIR/out"

# A tool that fails once, on the commit that holds the other build.
from "$RAN"
nonpin "1.0.2@$(digest 5)"; on_main 2026-01-03T00:00:00Z settled
nonpin "1.0.2@$(digest 4)"; on_main 2026-03-01T00:00:00Z other
nonpin "1.0.2@$(digest 5)"; on_main 2026-03-02T00:00:00Z back
cat > "$WORK_DIR/bin/helm" <<HELM
#!/usr/bin/env bash
if [ "\$1" = template ] && [ ! -e "$WORK_DIR/failed-once" ] && grep -q "$(digest 4)" charts/api/values-non.yaml; then
  touch "$WORK_DIR/failed-once"; exit 1
fi
exec $(command -v helm) "\$@"
HELM
chmod +x "$WORK_DIR/bin/helm"
STARTED=$march record true
only_web "F3 a helm failure on a past commit" "cannot be rendered"
rm "$WORK_DIR/bin/helm" "$WORK_DIR/failed-once"

# ----------------------------------- a commit that cannot be rendered ----

# A broken shared chart, repaired, and then the next version released. <break>
# adds to the broken commit what is meant to hold that version back.
repaired() { # <break-command>...
  from "$RAN"
  mkdir -p charts/common
  printf 'apiVersion: v2\nname: common\nversion: 0.1.0\ntype: library\n' > charts/common/Chart.yaml
  printf 'dependencies:\n  - name: common\n    version: 0.1.0\n    repository: file://../common\n' >> charts/api/Chart.yaml
  mkdir -p charts/common/templates
  echo '{{/* shared */}}' > charts/common/templates/_h.tpl
  on_main 2026-01-03T00:00:00Z shared
  echo '{{ define "x" }}' > charts/common/templates/_h.tpl
  "$@"
  on_main 2026-01-04T00:00:00Z broken
  BAD=$(git rev-parse HEAD)
  git rm -rq --ignore-unmatch charts/common/extra charts/common/extra.tgz charts/apiold > /dev/null
  git checkout -q HEAD~1 -- charts argocd
  on_main 2026-01-05T00:00:00Z repaired
  appver 1.0.3; on_main 2026-01-06T00:00:00Z release
  echo 1.0.3 > "$SERVED/api"
  printf '{"digest":"%s","tag_last_pushed":"2026-01-05T12:00:00Z"}\n' "$(digest 7)" > "$HUB/org_api_tags_1.0.3"
  STARTED=$(at 2026-01-07T00:00:00Z) record true
}
says() { echo "$1" > charts/common/extra; }

repaired true
assert_eq "record: a version released after a repair is recorded" "$(recorded)" "$(hex 7)  org/api $(hex 13)  org/web "
assert_has "record: and the broken commit is named" "commit $BAD cannot be rendered, but nothing in it names version 1.0.3" "$WORK_DIR/out"
repaired says "tag: other@sha256:$(hex 9)"
assert_eq "record: a tagged digest of another version does not hold it back" "$(recorded)" "$(hex 7)  org/api $(hex 13)  org/web "

held() { # <name> <break-command>...
  local name="$1"
  shift
  repaired "$@"
  only_web "$name" "cannot be rendered"
}
elsewhere() { mkdir -p charts/apiold; echo 'appVersion: "1.0.3"' > charts/apiold/Chart.yaml; }
listed() { echo '# 1.0.3' >> argocd/non/config.yaml; }
link() { ln -s ../api/values.yaml charts/common/extra; }
gitlink() { git update-index --add --cacheinfo "160000,$RAN,charts/common/extra"; mkdir -p charts/common/extra; }
held "the version in the broken chart's own files" appver 1.0.3
held "the version as a quoted value" says 'tag: "1.0.3"'
held "the version with a v before it" says 'tag: v1.0.3'
held "a longer version that contains it" says 'tag: 1.0.30-rc1'
held "the version in another chart folder" elsewhere
held "the version in the app list" listed
held "a digest without a tag" says "image: org/api@sha256:$(hex 9)"
held "a digest without a tag beside a tagged one" says "a: x:2@sha256:$(hex 1) b: org/api@sha256:$(hex 9)"
held "a value file outside the chart folder" eval 'echo "# ../../other.yaml" >> argocd/non/config.yaml'
held "a remote chart" eval 'printf "  - name: r\n    repository: https://charts.example\n" >> charts/api/Chart.yaml'
# These two make the commit unreadable for web too, whose version it names.
for kind in link gitlink; do
  repaired "$kind"
  assert_eq "record: a $kind under charts/common holds every chart that commit names" "$(recorded)" ""
  assert_has "record: a $kind: says why" "cannot be rendered" "$WORK_DIR/out"
done
held "a chart archive" eval 'echo x > charts/common/extra.tgz'

# The tested pods may have used a node's cached build.
from "$RAN"
sed -i 's/Always/IfNotPresent/' charts/api/values-non.yaml; on_main 2026-01-03T00:00:00Z cached
sed -i 's/IfNotPresent/Always/' charts/api/values-non.yaml; on_main 2026-01-09T23:55:00Z always
STARTED=$recent record true
only_web "F4 a pull policy changed just before the tests" "before the tests started"
STARTED=$(at 2026-01-12T00:00:00Z) record true
only_web "a tag non ran from the node cache lately" "without pullPolicy Always"
# The same app, run for a while from another folder, whose history is not read.
move_api() { sed -i "/- name: api-non/,/chartPath/ s|chartPath: charts/.*|chartPath: charts/$1|" argocd/non/config.yaml; }
from "$RAN"
nonpin "1.0.2@$(digest 5)"; on_main 2026-01-03T00:00:00Z settled
cp -r charts/api charts/apiold
printf 'image:\n  pullPolicy: Always\n  tag: "1.0.2@%s"\n' "$(digest 4)" > charts/apiold/values-non.yaml
move_api apiold; on_main 2026-03-01T00:00:00Z elsewhere
move_api api; on_main 2026-03-02T00:00:00Z back
STARTED=$march record true
only_web "another build run from another folder" "from another chart folder"
appver 1.0.3; nonpin "1.0.3@$(digest 5)"; on_main 2026-04-10T00:00:00Z next
echo 1.0.3 > "$SERVED/api"
STARTED=$(at 2026-04-11T00:00:00Z) record true
assert_eq "record: a version released a window after the move is recorded" "$(recorded)" "$(hex 5)  org/api $(hex 13)  org/web "

# The run live when the window opens began with a return to the tag, which
# restarted nothing.
from "$RAN"
pushed 2026-01-03T00:00:00Z
appver 1.0.3; on_main 2026-01-04T00:00:00Z up
appver 1.0.2; on_main 2026-01-05T00:00:00Z back
appver 1.0.3; on_main 2026-02-10T00:00:00Z "up again"
appver 1.0.2; on_main 2026-02-11T00:00:00Z "back again"
STARTED=$(at 2026-02-12T00:00:00Z) record true
only_web "a tag pushed again before two failed releases" "was pushed after"

# A run stopped at its time limit keeps the charts it had finished.
from "$RAN"
mkdir -p "$WORK_DIR/slow"
cat > "$WORK_DIR/slow/curl" <<SLOW
#!/usr/bin/env bash
[[ "\${*: -1}" != */org/web/* ]] || sleep 120
exec "$WORK_DIR/bin/curl" "\$@"
SLOW
chmod +x "$WORK_DIR/slow/curl"
rm -f "$WORK_DIR/tested"
PATH="$WORK_DIR/slow:$WORK_DIR/bin:$PATH" UI_PASSED=true API_STARTED="$recent" VERSION_FETCH="$WORK_DIR/bin/version" RESOLVER="$WORK_DIR/bin/resolve" \
  timeout -s KILL 45s bash "$SCRIPT" record "$WORK_DIR/targets" "$WORK_DIR/tested" > "$WORK_DIR/out" 2>&1
rc=$?
# 124 or 137, depending on the timeout implementation.
assert_eq "record: stopped part way" "$((rc == 124 || rc == 137))" 1
assert_eq "record: what was finished is listed" "$(recorded)" "$(hex 3)  org/api "

# ----------------------------------------------------------------- settle ----

cat > "$WORK_DIR/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
echo "$1" >> "$SLEPT"
SLEEP
chmod +x "$WORK_DIR/bin/sleep"
export SLEPT="$WORK_DIR/slept"
settle() {
  : > "$SLEPT"; : > "$WORK_DIR/output"
  PATH="$WORK_DIR/bin:$PATH" GITHUB_OUTPUT="$WORK_DIR/output" bash "$SCRIPT" settle > "$WORK_DIR/out" 2>&1
}
from "$RAN"
settle
assert_eq "settle: an old commit needs no wait" "$? $(cat "$SLEPT")" "0 "
assert_has "settle: reports the start time" "started=" "$WORK_DIR/output"
echo new > NEW
on_main "$(date -u +%Y-%m-%dT%H:%M:%SZ)" fresh
settle
waited=$(cat "$SLEPT")
assert_eq "settle: a new commit is waited out" "$((${waited:-0} > 590 && ${waited:-0} <= 600))" 1
git checkout -q main

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
