# Deployments

[![CI](https://github.com/jdwlabs/deployments/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/jdwlabs/deployments/actions/workflows/ci.yml)
[![Release](https://github.com/jdwlabs/deployments/actions/workflows/release.yml/badge.svg?branch=main)](https://github.com/jdwlabs/deployments/actions/workflows/release.yml)
[![License](https://img.shields.io/badge/License-PolyForm%20NonCommercial%201.0-blue)](https://polyformproject.org/licenses/noncommercial/1.0.0/)

Helm charts and Argo CD configuration that deploy the [jdwlabs apps](https://github.com/jdwlabs/apps): Argo CD syncs non-production and production from `main`, and production image versions change only through reviewed promotion pull requests.

The platform's `jdwlabs-deployments` ApplicationSet reads this repository and deploys each app into a namespace that the
`jdwlabs` tenant owns.

## Repository Structure

```
deployments/
├── argocd/
│   ├── non/
│   │   └── config.yaml        # Defines apps for non-prod environment
│   └── prd/
│       └── config.yaml        # Defines apps for prod environment
├── charts/
│   ├── common/                # Library chart: shared workload scaffold
│   ├── e2e-gate/              # Library chart: post-sync end-to-end check (docs/e2e-gate.md)
│   └── <chart-name>/
│       ├── Chart.yaml         # Declares the file://../common dependency
│       ├── templates/         # One-line includes of common.* + app-specific extras
│       ├── values.yaml        # Base values
│       ├── values-non.yaml    # Non-prod overrides
│       └── values-prd.yaml    # Prod overrides
├── docs/                      # Promotion, cutover and tooling notes
└── tools/                     # CI checks and promotion scripts
```

## How It Works

The platform's `jdwlabs-deployments` ApplicationSet uses a matrix generator that:

1. Scans `argocd/*/config.yaml` (one file per environment)
2. Expands the `apps` array from each config file
3. Creates an ArgoCD Application for each entry, named `jdwlabs-<name>`

All apps use automated sync with prune, self-heal, `ServerSideApply`, and `PruneLast`.

## Versioning & prd Promotion

Per chart, three version fields have distinct owners — see
[docs/prd-promotion.md](docs/prd-promotion.md) for the full contract:

- `Chart.yaml` `version` — chart **packaging** only (templates/values
  structure/dependencies). Never mirror an image tag into it; it drives the
  Helm repo release stream.
- `Chart.yaml` `appVersion` — what **non** runs; maintained by the apps-repo
  release bot via direct commit.
- `values-prd.yaml` `image.tag` — what **prd** runs; changed **only** by
  pull requests opened by the `Promote PRD` workflow after a passing non E2E
  run (or a manual dispatch). Never hand-edit it. prd-path changes require a
  code-owner review to merge.

## Config Schema

Each `argocd/<env>/config.yaml` contains:

```yaml
apps:
  - name: <app-name>                # Unique name for the application
    namespace: <tenant>-<ns>        # Must be a namespace the tenant owns
    chartPath: charts/<chart-name>  # Path to chart in the deployment repo
    syncWave: "0"                   # Written onto the Application (default: "0")
    valueFiles:
      - values.yaml
      - values-<env>.yaml
```

| Field        | Required | Description                                                  |
|--------------|----------|--------------------------------------------------------------|
| `name`       | Yes      | Unique name for the application (used in ArgoCD Application) |
| `namespace`  | Yes      | Target namespace for deployment (must be owned by tenant)    |
| `chartPath`  | Yes      | Path to the Helm chart within the deployment repo            |
| `syncWave`   | No       | Sync wave written onto the Application (default: "0")        |
| `valueFiles` | yes      | List of values files to use (base + environment-specific)    |

## Adding a New App

1. Create the Helm chart under `charts/<name>/` — consume the `common` library chart for the standard
   scaffold (see `charts/common/README.md`)
2. Add base `values.yaml` and per-environment `values-<env>.yaml` files
3. Add an entry to each relevant `argocd/<env>/config.yaml`
4. Open a pull request; merging it to `main` deploys the app

## Removing, Renaming or Moving an App

Argo CD deletes an application and its workloads when its entry leaves
`argocd/<env>/config.yaml`, so CI (`validate-config`) fails unless the same
change adds a line to `argocd/removals.txt`:

```
remove <env>/<name>: <reason>   # entry removed or renamed, or the whole file deleted
move <env>/<name>: <reason>     # namespace or chartPath changed, or a values file is no longer read
```

A values file is no longer read when it leaves `valueFiles`, or when a
reordering lets a later file switch off what an earlier one switched on. Adding
a file, renaming one without editing it, and dropping a `values.yaml` listed
first (Helm reads it anyway) need no line. Editing the contents of a listed file
is not checked.

Only lines the change adds count, so keep the old ones; rewording one adds
nothing. Config files live only at `argocd/<env>/config.yaml`: Argo CD's `*`
also matches `/`, so CI rejects a deeper one.

Reverting a declared change is a change of its own and needs a new line, so an
urgent rollback must include it. `git revert` also takes out the line the
original change added; putting back that same text alone is not a new line. For
a move of `prd/usersrole-prd` out of `jdwlabs-prd`:

```sh
git revert --no-commit <commit>            # may report a conflict in removals.txt
git checkout HEAD -- argocd/removals.txt   # keep the old lines; settles that conflict
echo 'move prd/usersrole-prd: roll back the namespace change' >> argocd/removals.txt
git add argocd/removals.txt
git commit
```

The check compares a pull request with the base branch it had when the run
started. A stacked pull request retargeted to `main` without a push keeps its
old green result, so push to it, or close and reopen it. Re-running the job is
not enough: a re-run tests the same commit against the same base.

If `main` holds a file that cannot be read, add `repair <path>: <reason>` with
the fix. It is then compared with its last readable version. `apps` must stay a list:
retiring every app of an environment means `apps: []` plus one line per app, or
deleting the file plus the same lines.

## Adding a New Environment

1. Create `argocd/<env>/config.yaml` with the app definitions
2. Add `values-<env>.yaml` files for each chart as needed
3. Ensure the namespace exists in the platform tenant config (`tenants/jdwlabs/tenant.yaml`)

## Environments

| Environment | Namespace     | Config                   |
|-------------|---------------|--------------------------|
| non         | `jdwlabs-non` | `argocd/non/config.yaml` | 
| prd         | `jdwlabs-prd` | `argocd/prd/config.yaml` |

## Sync Waves

`syncWave` is written onto the Application but does not make one Application
wait for another. An Application that starts too early is retried a few times,
then waits for a new revision or a manual sync.

| Wave | Charts                 |
|------|------------------------|
| 1    | All application charts |

## Prerequisites

The following must exist in the cluster before deploying (all managed by the platform repo):

- Tenant namespaces provisioned by the platform
- External Secrets Operator (ESO) installed
- `vault` ClusterSecretStore (platform-managed, reads from Vault)
- `k8s-secret-store` ClusterSecretStore (platform-managed, reads from `database` namespace)
- cert-manager with `letsencrypt-prod` ClusterIssuer
- The shared `platform-gateway` (NGINX Gateway Fabric), which the charts' HTTPRoutes attach to
- CNPG PostgreSQL clusters in the `database` namespace

Secret stores are managed centrally by the platform - no per-tenant secret store setup is needed.

## About jdwlabs

jdwlabs is a self-hosted platform on a self-hosted Kubernetes cluster, built in the open across four repositories:

- [infrastructure](https://github.com/jdwlabs/infrastructure) - Terraform and `talops`, which provision the machines and the Talos cluster
- [platform](https://github.com/jdwlabs/platform) - The GitOps platform on that cluster: tenants, shared services and policy
- **deployments** (this repository) - Helm charts and Argo CD configuration for the applications
- [apps](https://github.com/jdwlabs/apps) - The applications themselves

The licence allows noncommercial use only.
