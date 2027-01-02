# prd Promotion

prd image tags change **only** through pull requests opened by the
[`Promote PRD` workflow](../.github/workflows/promote-prd.yml). Hand-editing
`charts/*/values-prd.yaml` is forbidden — the file is code-owned and a
prd-touching PR cannot merge without an explicit code-owner review.

## Versioning contract

Three version fields exist per chart and they mean different things:

| Field | Meaning | Who changes it |
|---|---|---|
| `Chart.yaml` `version` | Chart **packaging** version. Bumped only when templates, values structure, or chart dependencies change. Drives the Helm repo release (`Release Chart` workflow on `*-[0-9]*.[0-9]*.[0-9]*` tags, e.g. `<chart>-1.2.3` — no `v` prefix, matching `helm/chart-releaser`'s convention). | Humans, in the PR that changes the chart itself |
| `Chart.yaml` `appVersion` | Latest app release delivered to **non**. `image.tag` is empty in `values.yaml`/`values-non.yaml`, so non runs `appVersion`. | The apps-repo release pipeline (direct bot commit on merge to apps `main`) |
| `values-prd.yaml` `image.tag` | The image **prd** actually runs. | The `Promote PRD` workflow, via reviewed PR only |

Historical note: chart `version` used to be hand-bumped to mirror the prd
image tag (that is why, before this convention landed, every chart's
`version` equals its prd pin). That mirroring is **stopped**: promotion PRs
never touch `Chart.yaml`, and `version` must only move for packaging changes.
Mirroring an app tag into `version` pollutes the Helm repo release stream
with releases whose chart content did not change.

## How promotion works

1. The apps-repo pipeline releases a project, pushes its image, merges the
   chart `appVersion` bump here (non-only), and dispatches `apps-deployed`.
2. The `E2E` workflow (`.github/workflows/e2e.yml`, GitHub-hosted) resolves
   the version each entry in `.github/e2e-version-targets` should serve,
   waits up to 15 minutes for non to serve it and, if the commit is less than
   10 minutes old, until it is, then runs the api-gate suite
   from the digest-pinned `platform-e2e-api` image against public non. It
   runs on `main`; a dispatch with `-f canary=version` or
   `-f canary=credentials` forces a failure to prove the gate can go red.
   A second job, `ui-live`, waits for the same versions and then runs the
   browser suite from the digest-pinned `platform-e2e-ui` image. It is
   informative: `continue-on-error` keeps a red browser run from failing the
   run, so read the job itself, not the run's colour. Promotion still waits for
   the job to finish, and cancelling the run cancels promotion too. It uploads
   nothing.
   Make it blocking by removing that line, once it has stayed green across
   real releases. It already decides one thing: without a browser pass, no
   [test record](#only-a-tested-image-reaches-prd) is written for a frontend or
   servicediscovery.
   A third job, `record`, then signs the digests that passed.
3. On E2E **success** of a run on `main`, `Promote PRD` runs (it also
   supports direct `workflow_dispatch`, the only path for a chart that is not
   on the allowlist):
   - For every chart listed in [`.github/prd-auto-promote`](../.github/prd-auto-promote)
     whose `appVersion` differs from the pinned prd tag, it opens (or, for
     a newer version, updates) a single-commit PR on branch
     `chore/promote-<app>-prd` changing only `image.tag` in that chart's `values-prd.yaml`.
   - Charts not in the allowlist are never auto-proposed.
4. Normal CI (lint, template with the prd values stack, validate-config) and
   the [`tested-image` check](#only-a-tested-image-reaches-prd) run on the PR.
   The code owner reviews and merges; ArgoCD syncs prd.

Manual promotion (including to a tag other than `appVersion`):

```bash
gh workflow run promote-prd.yml -R jdwlabs/deployments \
  -f app=<chart> [-f tag=<image-tag>]
```

## Digest pinning

`values-prd.yaml` may only ever hold `<tag>@sha256:<digest>`, never a bare
tag. A bare tag is a mutable reference: republishing it changes what a node
pulls next, and under `imagePullPolicy: IfNotPresent` already-warm nodes go on
serving the old build while every probe stays green. That is not theoretical —
it is how a republished `servicediscovery:1.0.0` kept prd serving a binary
that predated the `/api/remotes` handler. `tools/check-image-pins.py` fails CI
on any unpinned prd reference, so a promotion PR carrying a bare tag cannot
merge in the first place.

The promotion workflow therefore resolves the tag itself, whichever path
supplied it:

| Tag source | What gets written to `values-prd.yaml` |
|---|---|
| Chart `appVersion` (auto-promotion, or dispatch with no `-f tag=`) | `appVersion@sha256:<index digest>`, resolved against the registry |
| `-f tag=<bare tag>` | `<bare tag>@sha256:<index digest>`, resolved against the registry |
| `-f tag=<tag>@sha256:<digest>` | used verbatim — the digest was chosen deliberately (a rollback pins a digest the tag no longer points at), so it is never re-resolved |

Resolution is `tools/resolve-image-digest.sh <repository> <tag>`, which reads
the registry manifest API and prints the digest of the manifest the tag
addresses. If it cannot resolve, the promotion **fails** — it never falls back
to the bare tag, because a fallback is exactly the mutable reference the pin
exists to prevent. Common causes and fixes:

- *tag does not exist* — the release pipeline has not pushed it yet; re-run
  the promotion once the image is published.
- *registry unreachable / rate-limited* — the resolver already retries; re-run,
  or dispatch with an explicit `-f tag='<tag>@sha256:<index digest>'`.
- *private repository* — the resolver only does anonymous pulls; registry
  credentials would have to be wired into the workflow.

### Index digest, never a child digest

For a multi-arch tag the pinned digest is the **manifest index** (manifest
list) digest, not a per-architecture child manifest digest. Both are valid
pull references, so a child digest deploys fine and then quietly poisons every
later comparison: a pod reports the child manifest its node pulled in
`.status.containerStatuses[].imageID`, `docker buildx imagetools inspect`
reports the index, and containerd deduplicates by config digest — so a
child-pinned chart reads as drift against tooling that is in fact in sync. The
resolver offers index media types first and never sends a platform hint, and
it refuses any response it cannot classify. A tag that genuinely has no index
(single-platform image) resolves to its only digest, and the run log says so
explicitly.

### Guardrails

- One chart per PR; the workflow verifies the diff is exactly one line — and
  that the line is the image tag — and aborts that chart otherwise.
- `app` and `tag` values are validated up front (chart-name and Docker image
  tag grammar) before they reach any file path, git ref, or edit command.
- Every candidate is re-checked for a digest before any PR is opened, so a
  bare tag cannot reach `values-prd.yaml` even if the resolution step is later
  changed to permit one.
- An open PR that already proposes the version is left alone, review included.
  A newer version replaces its one commit with one built on `main`, so PRs
  never accumulate commits. If such a PR conflicts with `main`, close it and
  dispatch `Promote PRD` for the chart to rebuild it.
- The commit is created through the GitHub contents API, so it is signed and
  attributable to the bot App.
- The `PRD Promotion Review Gate` ruleset plus `.github/CODEOWNERS` block
  merging any prd-path change without a code-owner review.

### Requirements

- Repository secrets `RELEASE_APP_ID` and `RELEASE_APP_PRIVATE_KEY` (same
  GitHub App the apps repo uses for delivery). Without them the workflow
  falls back to `GITHUB_TOKEN`: the PR still opens, but CI must be triggered
  manually (`gh workflow run ci.yaml --ref chore/promote-<app>-prd`) because
  GitHub suppresses workflow runs for events created by `GITHUB_TOKEN`.
- The App needs **Contents: Read & write** and **Pull requests: Read &
  write** on this repository.

## Only a tested image reaches prd

A version string does not identify an image: the same tag can be pushed again.
The rule is on the digest: a pull request may put an image into prd only if
exactly that digest passed the tests on non, or has been that chart's prd pin
before. An emergency fix follows the same path.

### The record

After the tests of an `E2E` run on `main`, its `record` job
(`tools/tested-image.sh record`) looks at each chart in
`.github/e2e-version-targets` and signs the digest non ran only if all of these
hold:

- the api-gate job passed, and, for the frontends and servicediscovery, which
  only the browser suite reaches, that suite passed too;
- non still serves the expected version after the tests;
- non's rendered Deployment names that version in its tag, and `main`, read
  again at this point, has rendered exactly that reference (without a digest,
  with that pull policy too) since at least 10
  minutes before the first suite started. Each test job waits out those
  minutes (`tools/tested-image.sh settle`), so a normal release only runs
  longer;
- non has rendered no *other* reference of that version in the 30 days before
  that. A digest added, changed or removed under the same version is refused:
  the old pods serve the same version, so nothing shows that the new ones
  took over. Release a new version instead;
- the app on non was not run from another chart folder at a commit read for
  these rules. That folder's history is not read, so the record is refused; a
  version non moves to more than 30 days after the app left it is not affected;
- those 30 days include what non already had when they began, even if the
  commit that put it there is older;
- every commit read for these rules that was still what `main` said no more than
  30 days and 10 minutes before the first suite started either renders, or
  cannot have run the version. One that does not render may have held another
  build of it, so it is searched as plain text, and the record is refused unless
  all of this is true of that commit:
  - the version, without a leading `v`, appears nowhere under `charts/` or
    `argocd/`, including inside a longer version;
  - every `@sha256:` there has a tag before it, since a digest alone names no
    version;
  - nothing there points outside what was searched: no `../` under `argocd/`, no
    remote chart dependency, symlink, submodule or chart archive.

  So after a broken change is repaired, a newly released version is recorded at
  once. A version the broken commit names, which includes one released while
  `main` was still broken, or a number that happens to appear anywhere in the
  charts, gets no record until a new E2E run starts its tests more than 30 days
  and 10 minutes after the commit that replaced the broken one: release the next
  one. A break that the search cannot see past, such as a symlink, still holds
  every version that long, for every chart if it is under `charts/common` or
  `argocd/`. The history is rendered with the script and Helm of today, so a
  change to either can make old commits unreadable too. Re-running only the
  `record` job keeps the old start time. A passing failure, such as of the
  runner, clears with a new run. A commit replaced longer ago than that and that
  cannot be rendered is named in the log and passed over. A commit with no app
  for the chart on non, before it existed or after it was removed, is not such a
  commit;
- without a digest in the reference, it has `pullPolicy: Always`, and Docker Hub
  says the tag was last pushed *before* the earliest commit at which non
  rendered it. The history is read back until non ran something else for 30 days
  on end: going back to a tag, by a revert or by repairing a broken chart, does
  not restart pods that are still running it, so such a pod can hold what the
  tag named many releases earlier. A tag pushed since gets no record: release a new
  version. So does a tag that any of those commits ran without
  `pullPolicy: Always`, which a node may have served from its cache.

The commit times are those GitHub gives a commit when it is rebased onto
`main`, which is what makes them the time non could first see it.

The record has 7 minutes. Reading the history takes longer the longer non has
served the same images, and charts are judged in the order of
`.github/e2e-version-targets`. A run stopped there signs what it had finished,
turns the `record` job red and says so in its log; the other charts have no
record. Run `E2E` again, and if it stops at the same place raise `RECORD_LIMIT_SECONDS`
in `e2e.yml`, with the step and job limits above it, in a pull request, which
the check passes because it changes no image.

A chart that misses one gets a warning in the run and no record; the other
charts are still recorded. A chart that cannot be rendered, or a signing step
that fails, turns the `record` job red but not the run, so `Promote PRD` still
follows. The missing record blocks only at the check.

The record is a [GitHub artifact attestation](https://docs.github.com/en/actions/concepts/security/artifact-attestations)
(predicate type `https://jdwlabs.com/attestations/tested-on-non/v1`), signed
with the run's built-in identity. Its certificate names the workflow file and
the ref it ran from, and the check accepts only `e2e.yml@refs/heads/main`, so a
run of a branch, a fork or a pull request cannot make one. Nothing expires it.
Because the repository is public, each record is also listed in Sigstore's
public transparency log.

```bash
gh attestation verify oci://jdwlabs/<name>@sha256:<digest> -R jdwlabs/deployments \
  --predicate-type https://jdwlabs.com/attestations/tested-on-non/v1 \
  --cert-identity https://github.com/jdwlabs/deployments/.github/workflows/e2e.yml@refs/heads/main
```

Other places a record could live were rejected: a workflow artifact expires
after at most 90 days, any branch workflow can post a commit status or check
run on a `main` commit, and a file in the repository needs a writer to `main`.

### The check

The `tested-image` job (`.github/workflows/tested-image.yml`) runs `main`'s
copy of the script and reads the pull request's commits only as data. Its first
step renders, with no token; its second asks GitHub for the records.

The workflow file itself comes from the pull request, because GitHub blocks
`pull_request_target` on public repositories. A pull request that edits it runs
its own edit, so **look at the diff of `.github/` before approving**: no such
edit merges without the code owner.

**A missing `tested-image` is not a pass.** GitHub doesn't start it while the
pull request conflicts with `main`, when its last commit message says
`[skip ci]`, or while the run of a new outside contributor waits for approval.
Resolve the conflict, push a commit without those words, or approve the run.

It renders as the tenant's ApplicationSet in `platform` does: every app of every
`argocd/*/config.yaml` (`*` also matches `/`), each with its own value files in
order, under its release name and namespace, with the Helm version Argo CD
bundles. Every image an object places outside `jdwlabs-non` counts, including
one from a non app that names another namespace. It does this before and after
**each commit** of the pull request, and for the result of merging it into its
base, so an image that arrives through `values.yaml`, a template, `appVersion`
or a new app counts like a `values-prd.yaml` edit. A pull request that brings in
no new prd image passes. Each new one needs a digest, and either a record or a
place in that chart's history: a commit on the base branch that pinned the
digest in `values-prd.yaml` and rendered it.

Files are read as committed, without `.gitattributes`. The check fails, naming
the reason, on anything it cannot reproduce:

- a symlink or submodule under `argocd/` or `charts/`, or a `.gitattributes`
  that sets `filter`, `ident` or `working-tree-encoding`;
- an app list with a key beside `apps`, an unknown app key, a namespace other
  than `jdwlabs-prd` or `jdwlabs-non`, or a chart outside `charts/<name>`;
- a committed subchart (`charts/<name>/charts/`), `requirements.yaml`, a
  dependency that is not a `file://` chart under `charts/`, or an
  `.argocd-source*.yaml` override file;
- an `image` written as a `repository` and a `tag`.

It also reads, for each commit and for the merged result but not for the base,
what a non app places in `jdwlabs-non`, and fails when that cannot be read. It
does so for the apps where the change touches `argocd/`, `charts/common` or the
app's own chart folder, which are the paths the `record` job reads history by.
Those images need no record. The `record` job reads them, and a commit it cannot
read can still [hold back records](#the-record) after its repair. While `main` is
in that state for an app, a pull request fails this check if it touches one of those
paths for the app without repairing it. Docs, and changes to other charts, such
as their prd rollback, still pass.

To roll back prd for the chart that is broken in that way, put the repair in the
rollback pull request, in the same commit as the rollback or in an earlier one.
A repair in a later commit does not help, because each commit is judged.

If the base itself cannot be rendered, every image in the result counts as new,
so the pull request that repairs it passes when each of them has a record or
history.

- **Rollback** is a revert, or a dispatch with the old `tag@sha256:` reference:
  the digest is in the chart's history. This includes digests from before
  records existed. They ran in prd, but nothing shows they passed these tests.
- **A digest from before records existed that never ran in prd** has neither.
  It passes once non runs it and an `E2E` run records it, which non can do
  only for a version it has not lately run with another image.
- **A pending promotion** opened before its digest was recorded: run `E2E`
  (`gh workflow run e2e.yml -R jdwlabs/deployments`), then re-run the failed
  `tested-image` job.
- **A renamed chart starts with no history.** Older digests of it then need a
  record, as does a pin from a commit that no longer renders under these rules.
- A pull request opened with `GITHUB_TOKEN` (missing App secrets) triggers no
  workflows. Close and reopen it as a person.

### What it does not prove

- The record does not read the cluster, so it never sees the `imageID` of a
  running pod: the E2E workflow runs on GitHub's runners with no cluster
  access. It rests on the version non reports, the 10 minute margin, Docker
  Hub's push time and `pullPolicy: Always`. Still unproven:
  - that every replica was replaced. A rollout of more than one replica that
    stalls with some old pods left, or an Argo CD sync that takes longer than
    the margin for a reference whose version is already served, looks finished;
  - that no older build of the same version survives from more than 30 days
    back (releases that never became ready, one or several in a row, for that
    long keep the pods from before them, and so can a commit replaced that long
    ago that Argo CD rendered and this script cannot), or from a change to non
    made outside this repository;
  - what servicediscovery runs beyond its pod spec, which is where it takes the
    version it reports from;
  - that the pods answering with that version run that tag. Another tag whose
    build reports the same version is not told apart from it;
  - that a commit which cannot be rendered did not run the version it does not
    spell out: one put together from parts by a template, written with YAML
    escapes, reached through a reference with no tag and no digest, or supplied
    by something outside this repository;
  - that a move between chart folders is seen when two non apps share a folder.
    The move is noticed only if no non app used the chart's folder at that
    commit. Each non app has its own folder today.
- A pass means the suites passed with that image running, not that they
  exercise it. On non, some API paths are answered by a different service than
  on prd.
- It covers the image, not the configuration: a values or template change in
  prd is not tested by this.
- It sees an image only as a string under a key `image`, or `image.reference`.
  It misses an image named another way (`imageName`, an argument, an environment
  variable or a `ConfigMap`), and one that an operator or admission webhook adds
  in the cluster.
- Argo CD renders with the cluster's Kubernetes version and API list, the check
  with Helm's defaults, so a template that branches on `.Capabilities` can
  differ. So can one that uses the clock or random values. `lookup` is empty in
  both.
- It knows only this repository's `argocd/*/config.yaml`. A change to the
  ApplicationSet in `platform`, another `Application`, parameters set on one in
  the cluster, or an Argo CD upgrade that changes Helm is not seen. Keep the
  Helm version in `tested-image.yml` and `e2e.yml` equal to Argo CD's.
- It judges what `main` was when the check ran. If `main` moves afterwards, the
  check is not run again.
- It runs on pull requests only: a direct push to `main` is not judged.
- A record is not withdrawn if the same digest fails a later run.
- History is read from `values-prd.yaml`, so a digest merged there counts as
  having run in prd.
- Required checks are matched by name. Anyone who can push a branch can run a
  workflow that reports a passing `tested-image`. The check stops mistakes and
  automation, not a person with write access who sets out to fake it.
- The record is as trustworthy as `e2e.yml` and the scripts it runs, which is
  why they are code-owned.

### Making the check required (owner, not applied)

Until this is done GitHub lets a pull request merge with the check red. The
release bot does not: it refuses to merge a chart bump when any reported check
failed or was cancelled, `tested-image` included. A bump moves only `appVersion`,
which prd's pins override, so the check passes; it fails one if prd would take
the new version, if a prd app cannot be rendered or judged, or if the job itself
fails (fetching Helm, for example). Runs are never cancelled by a newer one.

The check goes in a ruleset of
its own with **no bypass actors**: the existing rulesets let organization
admins, and two of them the release App, merge past a required check.

Order matters, because a required check that never reports blocks every pull
request:

1. Merge the workflows. Let one `E2E` run on `main` finish and confirm its
   `record` job lists every chart in `.github/e2e-version-targets`.
2. Confirm `tested-image` reports on a pull request. Rebase or push
   to any pull request that was already open.
3. Create the ruleset:

   ```bash
   gh api -X POST repos/jdwlabs/deployments/rulesets --input - <<'JSON'
   {
     "name": "Tested Image Required",
     "target": "branch",
     "enforcement": "active",
     "conditions": { "ref_name": { "include": ["refs/heads/main"], "exclude": [] } },
     "bypass_actors": [],
     "rules": [
       {
         "type": "required_status_checks",
         "parameters": {
           "strict_required_status_checks_policy": false,
           "do_not_enforce_on_create": false,
           "required_status_checks": [{ "context": "tested-image", "integration_id": 15368 }]
         }
       }
     ]
   }
   JSON
   ```
4. Export it to `.github/rulesets/tested-image-required.json` (see the header of
   `apply.sh`) and merge that.

## Rollback

Revert the promotion PR. The revert re-pins the previous tag and ArgoCD syncs
it like any other merge. For a chart in `.github/prd-auto-promote`, delete its
line in the same pull request: `appVersion` still names the bad version, so the
next passing E2E run would propose it again. Put the line back once a fixed
version is out. If the rollback is a dispatch with an older tag instead of a
revert, delete the line when that pull request merges. Image tags are never
deleted from the registry, so a revert is always executable.

That invariant covers every tag, including ones no environment points at any
more. `jdwlabs/rolesui:0.5.4-promotion-demo` — an artifact of a promotion
workflow demonstration that briefly served prd — is retained for this reason
rather than by oversight. Deleting it would buy tidiness at the cost of the
guarantee above, and the guarantee is what makes a rollback dependable at the
moment it is actually needed. Provenance, not deletion, is the control: prd
pins digests, so what a tag name suggests never decides what runs.

## Current prd position

The authoritative pins are the chart files themselves, never a table in this
document — a duplicated table goes stale every release and then reads as a
hard stop that isn't one. Two commands answer "what is where":

```bash
grep -H 'tag:' charts/*/values-prd.yaml     # what prd runs (digest-pinned)
grep -H appVersion charts/*/Chart.yaml      # what non runs
```

Every app chart tracks its current major line. A prd pin that trails
`appVersion` is ordinary promotion lag, not a version gap — the drift check
below answers how far each one trails — and a numerically newer `appVersion` is
a normal promotion candidate.

`.github/prd-auto-promote` lists every app chart except `usersrole`, which is
being decommissioned and stays a manual `workflow_dispatch`. The
`apps-deployed` → E2E → `Promote PRD` chain (see
[How promotion works](#how-promotion-works)) opens a pull request for each
listed chart that is behind, and prd still moves only when the code owner
merges it. A failing E2E run is visible in the Actions tab and skips
`Promote PRD`.

The E2E gate waits only for the services and frontends in `.github/e2e-version-targets`. A
pull request for any other chart is opened on a pass that says nothing about
that chart, its body says so, and its `tested-image` check fails. A chart whose
`appVersion` moved while E2E was running is left to the run for that bump.

The wait covers all of them at once. If one service or frontend never serves its
version on non, the run fails and **no** chart is promoted automatically, not
only that one. It clears once non serves the version `main` asks for and E2E has
run again.

Dispatching `Promote PRD` by hand does not get around this. A record needs the
api-gate job to pass, and that job waits for every target, so **one broken
service on non stops new records for every chart**. With the
[ruleset](#making-the-check-required-owner-not-applied) in place, no new image
of any chart reaches prd until non is healthy again, an emergency fix included.
What remains:

- a [rollback](#rollback) still passes, because the image ran in prd before;
- repair non: release a fixed version of the broken service, or revert its
  `appVersion` bump on `main` so that non returns to the version that worked.
  The next passing `E2E` run records the other charts again, and their waiting
  pull requests pass on a re-run. The reverted service is recorded only if its
  tag has not been pushed again since non first ran it, and for a digest only
  under the [rules above](#the-record); otherwise release a fixed version.

A red browser run is narrower: it costs only the frontends and servicediscovery
their records.

## What the drift check covers

Because promotion waits for a review, and an unlisted chart for a dispatch, a
release can reach non and simply never reach prd. Nothing on the release path notices: the apps release job, the
deliver jobs, and the self-merging chart bump all succeed without ever touching
`values-prd.yaml`. That gap was found once by reading these files by hand
during an incident, four days and three container versions after it opened.

The `prd Drift` workflow closes that. It runs daily, and on
`workflow_dispatch`, and reports every chart where `Chart.yaml` `appVersion`
and the `values-prd.yaml` `image.tag` version disagree:

```bash
python3 tools/check-prd-drift.py            # the same check, locally
python3 tools/check-prd-drift.py --full     # including charts that are level
python3 tools/check-prd-drift.py --json     # machine-readable
```

What it grades, and how each outcome should be read:

| Outcome | Meaning | Exit |
|---|---|---|
| level | prd runs the latest released version | pass |
| settling | behind for less than the threshold (default 24h) — a promotion in flight | pass |
| held | behind on purpose, with a reason in `tools/prd-drift-holds.yaml` | pass |
| drifted | behind for longer than the threshold — a release that never landed | fail |
| ahead | prd runs a version never released to non, so it was not promoted from here | fail |
| unreadable | no `values-prd.yaml`, no `appVersion`, or a tag with no version in it | fail |
| not in prd | no app in `argocd/prd/config.yaml` deploys the chart and it has no `values-prd.yaml`; listed, not graded | pass |

Age is the finding, not the difference. Every chart is behind for a while after
each release, so a check reporting mere inequality would be red permanently and
read as noise; how long the gap has stood is what separates a promotion in
flight from one that is never coming. The age is measured by walking
`Chart.yaml` back through git to the last commit whose `appVersion` still
equalled what prd pins, so the report gives the moment the gap opened rather
than the moment it was noticed. A gap older than the history window is reported
as a lower bound (`>=27d`), never as unknown.

The digest half of the pin is stripped before comparing. `appVersion` has no
digest to compare against, and the same version republished under a different
digest is a pinning question, not a promotion one — [Digest
pinning](#digest-pinning) and `tools/check-image-pins.py` own that.

### Where the result goes

A red scheduled run is a record, not a notification. Nothing watches the
Actions tab, no review blocks on this workflow, and nobody is told when it
turns — which is how it ran red for a fortnight over a real gap without
reaching a person. Every run therefore also posts one alert to Alertmanager
through `tools/notify-alert.py`, and the severity picks the audience:

| Run outcome | Exit | Alert | Reaches |
|---|---|---|---|
| level, settling, or held | 0 | none sent | — |
| drifted, ahead, or unreadable | 1 | `severity: warning`, no tenant | the AI-SRE relay only |
| the check reached no verdict | 2 | `severity: critical` | the relay **and** Discord |

A finding is triage, not a page. It stands for as long as it takes someone to
dispatch the promotions, so sending it to Discord daily would either nag until
it is filtered or — worse — post a `resolved` line minutes later when
Alertmanager expires the alert, which reads as the gap having closed while
nothing has moved. The relay takes warnings without a tenant label and nothing
else does, which is exactly the audience a standing backlog item wants.

No verdict is the opposite case. `tools/check-prd-drift.py` exits 2 when it
cannot grade the charts at all, separately from the 1 it exits on a finding,
because a check that cannot run looks identical to a working one with nothing
to say — and while it is down, nothing is watching prd. That is rare, urgent,
and worth a page, so it goes critical and reaches Discord too.

Alerts carry no `endsAt`; Alertmanager expires them on its own
`resolve_timeout`, so a run that stops reporting a finding stops alerting. Two
conditions this cannot cover, both of which need an `absent()` rule beside the
cluster's other Prometheus rules rather than a step inside a job that is not
running: a schedule that stops firing at all, and a run killed by the job
timeout, which takes the notify step with it.

### Holding a gap open

A cross-generation gap awaiting the [verification
below](#verification-before-a-cross-generation-promotion) is a decision, not a
lapse, and a check that cannot say so goes red every day until its reader stops
looking. Declare it in `tools/prd-drift-holds.yaml` with the chart, the exact
version prd pins, and a reason:

```yaml
holds:
  - chart: usersrole
    prdTag: "0.10.14"
    reason: >-
      Behind by a generation on purpose; the cross-generation verification
      has not been recorded yet.
```

The key includes the pinned version, so the hold expires the moment prd moves
and cannot outlive the position it excused. A hold matching no drifted chart
fails the check rather than sitting there unnoticed.

Nothing is held today. `usersrole` is deliberately left reporting: it is the
one outstanding promotion this document already names, and silencing it would
remove the only standing signal that it is still outstanding.

### What it deliberately does not do

It never promotes, and it is not a pull-request gate — the distance between
`appVersion` and a prd pin is a property of `main`, and gating branches on it
would block unrelated changes for a gap they cannot close.

It also reads repository state rather than the conclusions of `Promote PRD`
runs. Those runs are cancelled in ordinary operation: they share one serialised
concurrency group that retains a single pending run, so dispatching several
promotions at once cancels all but two. A `cancelled` conclusion reads as
success to anything matching only on `failure`, which is the same way a missed
promotion hid in the first place. Two files either agree or they do not.

## E2E gate setup (human steps)

The `E2E` workflow reads the GitHub environment `non`. Nothing in this
repository, and no agent, creates that environment or its secrets: a human does,
once, in this order. Do the environment before the secrets, so a secret is never
readable from a branch the policy has not restricted yet. (Merging the workflow
before this is done is safe: `environment: non` makes GitHub create an empty
environment on first use, and the run then fails at the secret guard naming
each missing secret. Still apply the policy below before adding any secret.)

`E2E` runs on `main`: `repository_dispatch` (`apps-deployed`) and
`workflow_dispatch` are the normal path. Branches named `e2e-test/*` exist only
to try a workflow change before merge, with
`gh workflow run E2E -R jdwlabs/deployments --ref e2e-test/<name>`. Only
`jdwillmsen` and organization admins (the `OrganizationAdmin` bypass) can
create, update or delete such a branch (the `E2E Test Branches` ruleset), so the
release bot cannot: pre-merge testing on one is a human action. The ruleset is
applied by a human with `.github/rulesets/apply.sh` once it has merged. A green
run on such a branch does not promote anything, because `Promote PRD` follows
only runs on `main`.

1. Create the environment with a deployment branch policy and no required
   reviewers:

   ```bash
   gh api -X PUT repos/jdwlabs/deployments/environments/non --input - <<'JSON'
   {"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true},"reviewers":[],"wait_timer":0}
   JSON
   gh api -X POST repos/jdwlabs/deployments/environments/non/deployment-branch-policies -f name=main -f type=branch
   gh api -X POST repos/jdwlabs/deployments/environments/non/deployment-branch-policies -f name='e2e-test/*' -f type=branch
   ```

   `*` in an environment branch pattern does not match `/`, so keep test
   branch names to one level (`e2e-test/my-change`, not `e2e-test/a/b`).
2. Create the four seeded-account secrets. `gh` prompts for each value, which
   keeps it out of the shell history:

   ```bash
   for s in E2E_USER_EMAIL E2E_USER_PASSWORD E2E_ADMIN_EMAIL E2E_ADMIN_PASSWORD; do
     gh secret set "$s" --env non -R jdwlabs/deployments
   done
   ```
3. Check the result. None of these commands prints a secret value:

   ```bash
   gh api repos/jdwlabs/deployments/environments/non --jq '{policy: .deployment_branch_policy, reviewers: [.protection_rules[] | select(.type == "required_reviewers")] | length}'
   gh api repos/jdwlabs/deployments/environments/non/deployment-branch-policies --jq '.branch_policies[].name'
   gh secret list --env non -R jdwlabs/deployments
   ```

   Expected: `custom_branch_policies: true` with `protected_branches: false`,
   zero required-reviewer rules, the two names `main` and `e2e-test/*`, and the
   four secret names.

How a run behaves, for reading a red one:

- **Wait step.** `tools/wait-for-versions.sh` polls each target's
  `/actuator/info`, or a frontend's `/VERSION`, for up to 15 minutes. Each fetch is capped at
  `FETCH_TIMEOUT_SECONDS` (default 10), so the worst case is the wait plus one
  fetch cap, and the step carries `timeout-minutes: 16`. A malformed line in
  the expected-versions file exits 2 instead of being skipped.
- **Report artifact.** Only `junit.xml` is uploaded (`api-gate-report`, 14
  days), and only after a scan finds no authorization header, bearer or JWT
  value, or seeded account value (literal or XML-escaped) in it. If the scan
  matches or errors, the upload is skipped and the step log of the run is the
  record. Traces and `results.json` are never uploaded, because the repository
  is public and anyone signed in can download its artifacts.

## Promotion sequencing

### Verification before a cross-generation promotion

Applies to `usersrole`, and to any future chart whose prd pin and `appVersion`
diverge by a major version:

1. Diff the pinned image's behavior against the main-line image in non: API
   contract, module federation runtime, and user-visible feature set.
2. Land any functionality that exists only in the pinned line on apps `main`
   (source convergence), release it, and let the bot bump `appVersion` here.
3. Record the verification outcome before promoting.

A promotion within the same major line does not need this. It is a patch step,
and CI plus the code-owner review are the controls.

### Phase 1 — decoupled services first

`servicediscovery` and `usersrole` have no module-federation coupling, so they
promote independently of the rest. `usersrole` is the outstanding one, by a
whole generation; `servicediscovery` moves in ordinary patch steps. Promote
one at a time via a bot PR, merge,
and soak in prd (suggested: 24h, watch error rates and probes) before the next
app. Note prd resource overrides in `values-prd.yaml` stay as-is — promotion
PRs only move `image.tag`.

### Phase 2 — the micro-frontend set

`container` (shell) and `authui`/`rolesui`/`usersui` (remotes) share the
remotes-API contract. They crossed onto the current line together, and they
move as a set whenever that contract changes:

1. Verify in non that the shell and all remotes work as a set. The browser
   tests cover part of this. They do not stop the proposal, but no frontend or
   servicediscovery gets a test record without them, so its `tested-image`
   check fails: read the `ui-live` job.
2. Promote the set in one coordinated window: one bot PR per app (reviewable
   independently), merged consecutively, with ArgoCD expected to converge
   within the window. Schedule in a low-traffic period.
3. Keep the previous pins recorded in each PR body; rollback is reverting the
   set in reverse order.

A patch step that leaves the remotes contract untouched does not need the full
coordinated window, but keeping the four aligned is cheaper than reasoning
each time about which pairings are safe to split.

### Phase 3 — steady-state auto-promotion

Enabled for the charts in `.github/prd-auto-promote`. They were added together
rather than one at a time because every prd pin already equalled its
`appVersion`, so there was no backlog for the first run to propose. The
proposals are separate pull requests: when several module-federation charts
(`container`, `authui`, `rolesui`, `usersui`) are proposed at once, review and
merge them together. To disable a chart, delete its line.

## Why the release App has no bypass on the review gate

The release App reaches `main` only through a pull request it opens and merges.
On the Baseline and Production Gates rulesets it has a bypass scoped to
`pull_request`, not `always`: it cannot push to `main` directly.

It has none on the PRD Promotion Review Gate, the ruleset that asks for a code
owner's review of `charts/*/values-prd.yaml`. The App opens those promotion pull
requests, so it must not also be exempt from their review.

Whether a `pull_request` bypass lets an App merge past an unmet requirement was
tried only through the `gh` client, before the approval count was removed:

| Attempt | Result |
| --- | --- |
| `gh pr merge --auto` | armed, then sat indefinitely; five pull requests, none merged |
| `gh pr merge --rebase` (explicit) | `the base branch policy prohibits the merge`, 12 attempts across 4 charts |

That refusal is the client's own message, not an answer from the merge API, so
it does not prove that GitHub would refuse. Treat a bypass as able to merge.

Those merges were blocked either way, so the approval requirement was removed
rather than the bypass widened:

- `required_approving_review_count` is `0` on all three rulesets covering
  `main`. It was never satisfiable — GitHub forbids approving your own pull
  request, an App cannot approve the pull request it opened, and the only other
  org identity is the break-glass owner account. It produced an admin override
  on every merge instead of a review, which is worse for auditability than no
  rule, because an admin merge is indistinguishable from bypassing anything else.
- The `pull_request` rule itself stays, so a pull request is still mandatory and
  direct pushes to `main` stay blocked for everyone.
- `require_code_owner_review` is independent of that count, so dropping the
  count alone would have changed nothing while looking correct. `CODEOWNERS`
  previously opened with a `* @jdwillmsen` catch-all that made every file owned;
  removing it leaves `charts/*/values-prd.yaml`, `argocd/prd/` and `/.github/`
  owned and gated, and everything else unowned.

The net effect is that the non delivery path (`Chart.yaml` `appVersion`) is
unattended, while prd promotion still requires an explicit human review. The
nine required status checks, linear history, no-force-push and deletion
protection are unchanged and are what actually gate merges now.

A path-scoped bypass is still not available: bypass actors are scoped to the
ruleset, and a bypass actor skips rules, so a file-path rule could never
constrain the App. Path scoping comes from `CODEOWNERS`, as above.

With the approval requirement gone, the App's bypass on the other two rulesets
may no longer be load bearing either. Removing it there should be changed and
observed on its own.

Merged commits on `main` are unsigned despite `required_signatures`, because
rebase-merge re-creates commits and discards the signature GitHub applies to the
API-minted commit on the branch. That is a repo-wide property of rebase-only
merging, not specific to the release path.

## Why the OrganizationAdmin bypass stays at `always`

All six rulesets in this repository also list `OrganizationAdmin` with
`bypass_mode: always`. That is a different exception from the App's, and it is
deliberate: it is the break-glass path back into `main` when the gates
themselves are what is broken — a wedged required check, a ruleset that matches
more than it should, a revert that has to land while CI cannot run.

Removing it is not free. With no admin bypass, repairing a misconfigured
ruleset means editing that ruleset in the GitHub UI before any fix can merge,
which is a slower and less reviewable path than the one being protected.

The control on it is convention, not configuration: the working agreement is
that `main` is a merge target only, and every change reaches it through a pull
request. That agreement holds in practice — of the twenty most recent commits
on `main`, twenty are associated with a merged pull request, bot-authored chart
bumps included:

```
$ for sha in $(git log -20 --format=%H origin/main); do \
    gh api "repos/jdwlabs/deployments/commits/$sha/pulls" --jq 'length'; done
```

If that ever stops being true, tighten the bypass to `pull_request` rather than
removing it. That still allows merging an emergency pull request with no
approving review — GitHub never lets an author approve their own — while
closing the direct push to `main`.
