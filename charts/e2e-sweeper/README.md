# e2e-sweeper

Removes users the live e2e suites left in non: addresses starting `e2e-` or `parity-` at `example.com`, at least 24 hours old. `e2e-seeded-*` and the sweeper's own account are never removed. prd does not render, and the script refuses it.

It is off, and no `argocd/*/config.yaml` entry points at it, so merging deploys nothing.

## Turning it on

1. Vault: write `admin_username` and `admin_password` of the seeded non admin to the `jdwlabs/e2e/non` entry of the KV mount the `vault` store reads.
2. `platform`: allow egress from pods labelled `app.kubernetes.io/name: e2e-sweeper` in `jdwlabs-non` to the `nginx-gateway` namespace on 443. The tenant may not create NetworkPolicies, and the default policies deny this.
3. Set `enabled: true` in `values-non.yaml` and add an `e2e-sweeper-non` app to `argocd/non/config.yaml`.
4. Read a dry run (`kubectl create job --from=cronjob/<name> <job>`), then set `dryRun: false`.
