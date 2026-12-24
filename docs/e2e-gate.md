# Post-sync end-to-end gate

`charts/e2e-gate` adds a PostSync hook Job to `usersrole`, `identity-service`
and `profile-service`. It runs the api-gate suite from `platform-e2e-api`
against the in-cluster gateway after each sync. prd runs only the tests tagged
safe for prd and signs in as one synthetic user.

It is **off** (`e2eGate.enabled: false`) everywhere.

## Before turning it on

Enabling it early fails every sync of the three apps.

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
   seeded user needs a profile.
3. **Quota.** Each Job requests 250m CPU. Three can run at once; check the
   namespace ResourceQuota. A Job that does not fit waits for room and counts
   that wait against its 10 minute deadline.

## Turning it on

- non: set `e2eGate.enabled: true` in each of the three `values-non.yaml`.
- prd: only after non has passed and been seen to fail. `values-prd.yaml` is
  written by the promotion workflow, so decide how the flag gets there first.

Argo CD does not retry a failed automated sync unless the Application sets
`syncPolicy.retry`, which `platform`'s ApplicationSet owns.

## E2EGateFailed

The Job for the last sync failed: `warning` on non, `critical` on prd.

```bash
kubectl -n jdwlabs-<env> get jobs
kubectl -n jdwlabs-<env> logs job/e2e-gate-jdwlabs-<app>-<env>
```

- A named test failed: the release is at fault. Revert its image bump.
- Every test times out: the network policy is missing or the gateway is down.
- The pod never started: check the ExternalSecret and the ResourceQuota.
- Deadline exceeded: the pod's events say what it waited for.

The Job and its log stay until the next sync replaces them, and the alert stays
firing with them. After a fix, sync the app again (R3 on prd: ask first).
