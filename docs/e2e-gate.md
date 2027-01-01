# Post-sync end-to-end gate

`charts/e2e-gate` adds a PostSync hook Job to `usersrole`, `identity-service`
and `profile-service`. It runs the api-gate suite from `platform-e2e-api`, the
same image as `.github/workflows/e2e.yml`, against the in-cluster gateway. prd
runs only the tests tagged safe for prd and signs in as one synthetic user.

It is **off** everywhere: no values file sets `e2eGate.enabled`.

## What a failure does

PostSync starts once every resource of the sync is Healthy, so **the new
version is already live and serving**. A failed Job marks the sync failed and
raises `E2EGateFailed`. It blocks no traffic, rolls nothing back and does not
hold back the promotion to prd.

It does hold up later changes to that app. As read in Argo CD v3.5.5, the
version running when this was written:

- An automated sync with no `syncPolicy.retry` is retried 5 times, after 5, 10,
  20, 40 and 80 seconds. `platform`'s ApplicationSet sets none, so a failing
  gate runs **up to 6 times**.
- Retries repeat the same revision. Until the operation ends, auto-sync and
  self-heal skip the app, so a merged fix or revert waits. A Job that hangs to
  its 10 minute deadline every time keeps it waiting for about an hour.
- Each attempt replaces the Job, so only the last log is kept, and the alert
  can clear and fire again between attempts.

To end it early, save the log, then press Terminate on the sync operation in
the Argo CD UI, or run `argocd app terminate-op jdwlabs-<app>-<env>` (R3 on
prd: ask first). That deletes the running Job and stops the retries. Auto-sync
then waits for a new revision.

The Job cannot turn retries off itself. That is `syncPolicy.retry.limit: 0`
on the Application, which `platform` owns.

## Before turning it on

Do these per environment. Without the first two, every gate run fails or the
sync fails before it.

1. **Network.** The tenant namespaces deny egress by default, and this
   repository may not create NetworkPolicies. Add to the namespace's
   `extraNetworkPolicies` in `platform` (`tenants/jdwlabs/tenant.yaml`):

   ```yaml
   - name: allow-e2e-gate-to-gateway
     spec:
       podSelector:
         matchLabels:
           app.kubernetes.io/name: e2e-gate
       policyTypes: [Egress]
       egress:
         - to:
             - namespaceSelector:
                 matchLabels:
                   kubernetes.io/metadata.name: nginx-gateway
           ports:
             - port: 443
               protocol: TCP
   ```

   Policies only add, so the Job also keeps what the namespace grants every pod
   (DNS, database, monitoring, external HTTPS).
2. **Accounts.** Vault `kv` entry `jdwlabs/e2e/<env>` with `user_username` and
   `user_password`; non also needs `admin_username` and `admin_password`. The
   seeded user needs a profile, and the `vault` ClusterSecretStore must be
   allowed to read the entry.

   With the entry missing, the ExternalSecret turns Degraded and the sync fails
   **before** PostSync: no Job is created and `E2EGateFailed` cannot fire. The
   app's failed sync is the only sign. Check that the ExternalSecret is `Ready`
   straight after enabling.
3. **Retries.** Decide whether `platform` sets `syncPolicy.retry.limit: 0` for
   these three apps first. Otherwise accept the behaviour above.

## Quota

Each Job requests 50m CPU and is limited to 250m and 512Mi, and three can run
at once. Against the namespace ResourceQuota of 2 `requests.cpu` and 6
`limits.cpu`, with the replicas running on 1 January 2027:

| | apps | with three Jobs | and one usersrole surge pod |
|---|---|---|---|
| non `limits.cpu` | 3.55 | 4.30 | 5.30 |
| prd `limits.cpu` | 3.75 | 4.50 | 5.50 |
| non `requests.cpu` | 1.31 | 1.46 | 1.96 |
| prd `requests.cpu` | 0.91 | 1.06 | 1.46 |

There is little room left on non: a third usersrole replica and a rollout at
the same time as the gates can be refused. A Job refused by quota waits, counts
the wait against its deadline, then fails.

## Turning it on

In the same pull request, change `test_off_in_every_environment` in
`tools/test_e2e_gate.py`; it fails on any environment that renders the gate.

- non: add `e2eGate.enabled: true` to each of the three `values-non.yaml`.
- prd: only after non has passed and been seen to fail. Add it to the three
  `values-prd.yaml`, which need the owner's review. The promotion workflow
  changes only `image.tag` there, so the switch stays.

Never put the switch in `values.yaml`: it has no code owner and reaches both
environments. A test refuses it.

The gate runs with an automated or full sync of a changed app. A self-heal of
drifted resources runs no hooks, and a change to the test image alone takes
effect at the next sync.

## E2EGateFailed

The Job for the last sync failed: `warning` on non, `critical` on prd.

```bash
kubectl -n jdwlabs-<env> get jobs
kubectl -n jdwlabs-<env> logs job/e2e-gate-jdwlabs-<app>-<env>
```

- A named test failed: suspect the release. Revert its image bump, and end the
  running operation if the revert should not wait for the retries.
- Every test times out: the network policy is missing or the gateway is down.
- The pod never started: `kubectl -n jdwlabs-<env> describe job/<name>` shows a
  quota refusal; the pod's events show an image or Secret problem.
- Deadline exceeded: the events say what it waited for.

The last Job and its log stay until the next sync replaces them, and the alert
stays firing with them. After a fix that changes nothing in the app, sync it
again by hand (R3 on prd: ask first).
