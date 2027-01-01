# usersrole → Go services cutover

Moves live traffic on `usersrole.<env>.jdwlabs.com` from the JVM `usersrole`
to `profile-service` and `identity-service`, one path group at a time. The JVM
keeps its catch-all route and keeps running throughout, so every step is
undone by reverting one values change.

## How routing works

`usersrole` owns an HTTPRoute with a single catch-all rule for the hostname.
Each step adds a rule with a `PathPrefix` match to a Go service's own
HTTPRoute on the **same hostname**. The Gateway sends each request to the most
specific matching rule across all routes, so the Go service takes only the
prefixes it claims and every other path stays on the JVM. `PathPrefix` matches
whole path segments: `/api/profiles` matches `/api/profiles` and
`/api/profiles/7/icon`, but not `/api/profilesX`.

Frontends are untouched. All three read one `AUTH_BASE_URL`, so no client
deploy is coupled to any step.

## Preconditions

| Check | non | prd |
|---|---|---|
| Go issuer origin equals what the JVM stamps (`https://usersrole.<env>.jdwlabs.com:443`) | done (#259) | done (#260) |
| Tenant appset uses ServerSideDiff with no HTTPRoute ignores, so `matches` reach the cluster | done (platform #464) | done |
| App has `prune: true`, so reverting `ingress` deletes the route | yes | yes |
| The running Go image sends the JVM's `Cache-Control: no-store`, HSTS and `X-XSS-Protection` headers (apps #306), checked on the service before its route merges | not required | done (0.0.16) |
| Before step 2: the running identity-service checks the current password on account updates | step 2 already live; the check arrives with its release | done 2027-01-01 (0.0.21, see the step 2 gates) |

Why the issuer origin has `:443`: the JVM builds `iss` and `aud` from the
forwarded request URL, and the gateway sets `X-Forwarded-Port`, so every token
reads `https://usersrole.<env>.jdwlabs.com:443/auth/authenticate`. The Go
verifiers compare exactly. Without the port they refuse every JVM token with
401 (proven in non pre-flight). The JVM does not check `iss` at all, which is
how this stayed hidden.

## Step 2 in production: gates

State on 2027-01-01. Do not merge the production route while any gate is open.

| Gate | State | Evidence, or what closes it |
|---|---|---|
| Production identity-service checks the current password on account updates | met | The production pod runs 0.0.23, the digest pinned in `values-prd.yaml`. At the tag `identity-service-0.0.23` in `jdwlabs/apps`, `updateUser` calls `confirmCurrentPassword` before it writes, and `update_password_test.go` covers it. Not exercised by a signed-in request in production. |
| 48-hour production soak of step 1 | met, latency not compared | 164 hours from 2026-12-26 01:19 UTC, see [step 1 soak evidence](#step-1-soak-evidence). |
| Step 2 verified on the test site | met | Seven days of metrics show no 5xx on `/api/users` or `/api/roles` and no identity-service restart; the route is accepted; the current pod's log has no `did not verify` and no error. The parity suite run of 2027-01-01 matched 33 of 33 operations. |
| identity-service reads the caller's current roles from the database for every request to these paths | met | 0.0.23 has it. On the test site on 2027-01-01, 33 of 33 operations matched usersrole, and a role taken from or given back to a signed-in user counted on the next request, on all 10 write operations and when granting `ADMIN`. Production runs 0.0.23 since 2027-01-01 22:50 UTC, without traffic on these paths. Check these gates again if production gets a newer version first. |
| A real production sign-in is seen to work on the running versions | **open** | A person signs in on production and records the date and versions here. |
| Production identity-service waits before stopping an old pod, as the test site does | met | `preStopSleepSeconds: 10` is rolled out since 2027-01-01 22:24 UTC. It has one replica, so an update without the wait could drop requests on these paths. |
| An ingress probe for `/api/users` is ready to merge right after the route | met | https://github.com/jdwlabs/platform/pull/708 is reviewed and waits. Merge it after the route is live; before that it would fire. For the undo see [Rollback](#rollback). |
| The service's database user may lock the role table in production | met | It needs `UPDATE` on `auth.users_roles`. `has_table_privilege` answered yes in production on 2027-01-01. |

### Step 1 soak evidence

Read on 2027-01-01 from Prometheus and Loki, over 2026-12-26 01:19 UTC onward
(164 hours):

- profile-service 5xx: none, in the counters and in the request logs
- restarts of profile-service, identity-service and usersrole: 0
- the deployment never had zero available replicas, and the ingress probe for
  `/api/profiles` never failed
- `a presented token did not verify`: one line, 2026-12-29, a malformed token
  from a `curl` client. Not an expiry, issuer, audience or signature error
- successful signed-in requests were few: a profile list, a profile read and an
  address added and deleted. No profile update appears
- route and `ClientSettingsPolicy` accepted
- latency: **not compared**. There is too little traffic, and no usersrole
  figure for these paths in the same window
- profile-service changed version during the window; the running 0.0.22
  started on 2026-12-31

## Steps

Each step is non first, then prd after the soak passes. One values change per
step, in one PR.

| Step | Prefixes | To | Values change |
|---|---|---|---|
| 1 | `/api/profiles` | profile-service | `ingress` block in `charts/profile-service/values-<env>.yaml` |
| 2 | `/api/users`, `/api/roles` | identity-service | `ingress` block in `charts/identity-service/values-<env>.yaml` |
| 3 | `/auth` | identity-service | add a `/auth` match to that same block |

Profiles go first because the context is separable: its three tables are
touched by nothing else. `/auth` goes last because a failure there signs
everyone out.

The step-1 block (step 2 has the same shape with its own prefixes):

```yaml
ingress:
  enabled: true
  gateway: { name: platform-gateway, namespace: nginx-gateway, sectionName: https }
  annotations: { cert-manager.io/cluster-issuer: letsencrypt-prod }
  hosts:
    - host: usersrole.<env>.jdwlabs.com
  rules:
    - matches:
        - path: { type: PathPrefix, value: /api/profiles }
```

`hosts` must always be set alongside `enabled: true`. An HTTPRoute with no
hostnames attaches to every host on the listener.

## Verify a step

1. The route is accepted: `kubectl -n jdwlabs-<env> get httproute
   jdwlabs-<svc>-<env> -o jsonpath='{.status.parents[0].conditions}'` shows
   `Accepted=True` and `ResolvedRefs=True`.
2. Requests land on the Go service. Its logs show the request lines (the JVM's
   `http_server_requests_seconds_count` for that `uri` stops rising), and
   `/actuator/health` on the hostname still answers from the JVM.
3. **non only:** run the parity harness through the gateway. See below.
   `platform-e2e` does not prove a backend step: it mocks every backend call
   (`sign-in-as.ts`, `page.route`).

### Parity suite (non, all operations)

The comparison of all 33 operations, including 16 on `/api/users` and
`/api/roles`, is the `parity` project of `apps/e2e/platform-live-e2e` in
`jdwlabs/apps`: the test is `src/suites/parity/contract.parity.ts`, the steps
and the comparison are in `src/harness/parity/`. It refuses production.

```sh
# E2E_PROFILE: a non profile that allows throwaway users
# E2E_ADMIN_EMAIL, E2E_ADMIN_PASSWORD: a test-site admin
# E2E_PARITY_JVM_URL, E2E_PARITY_GO_IDENTITY_URL, E2E_PARITY_GO_PROFILE_URL:
#   one address per backend, for example port-forwards
npx nx parity platform-live-e2e
```

It ignores ids, timestamps and list order, treats an embedded `profile` and a
`profileId` as equal, compares birthdates by date and token claims by name. It
does not compare headers or role paging.

### Parity harness (non, profiles and load)

`tools/cutover-parity.py` runs every profile operation twice, once per
backend, each with a fresh throwaway user it registers through the JVM, and
diffs status codes and normalised bodies. It mints tokens through the real
gateway so `iss` is exactly what browsers get. This default mode registers
users, so it refuses prd URLs; prd uses the account mode below.

```sh
kubectl -n nginx-gateway port-forward svc/platform-gateway-nginx 18443:443 &
kubectl -n jdwlabs-non port-forward svc/jdwlabs-usersrole-non 18080:8080 &
kubectl -n jdwlabs-non port-forward svc/jdwlabs-profile-service-non 18081:8080 &
python3 tools/cutover-parity.py --via-gateway 18443 \
  https://usersrole.non.jdwlabs.com http://localhost:18080 http://localhost:18081
```

After the step, pass the public hostname as the second backend, too. Both
columns should then read Go.

Known, accepted differences (JVM → Go). Those about rights and accounts that
last until the token expires are about profile-service only:

- `birthdate` is `1990-01-02T00:00:00.000Z` → `1990-01-02`. The Go form is the
  correct one: the profile page's `MomentDateAdapter` reads the JVM form as a
  UTC instant and shows the day before in any US timezone. The grid's filter
  and sort parse both forms to the same instant.
- Reading your own profile right after deleting it, with a token that still
  carries its `profile_id`: 403 → 404. Go authorises from the claim, finds
  nothing and says so.
- profile-service takes roles from the token; the JVM reads them again on every
  request. A user whose `ADMIN` role is revoked keeps admin access to profiles until the
  token expires, up to two hours. The reverse holds too: a user newly granted
  `ADMIN` gets 403 from profile-service until they sign in again.
- The JVM looks the user up by email on every request, so a user who is deleted
  or changes their email gets 401 at once. profile-service accepts their token
  until it expires, up to two hours, a deleted admin's included.
- A non-admin who deletes and recreates their profile gets 403 on calls that
  name the profile id (the profile, its addresses and its icon) until they sign
  in again, because the token still carries the old `profile_id`.
- Go caps the whole upload request at 2 MiB; the JVM caps the file at 2 MB
  inside a 4 MB request. An icon just under 2 MiB passes the UI's check and Go
  answers 400.
- The JVM before 1.3.11 accepts requests from any website. Go accepts only
  `https://*.jdwlabs.com`, which covers every prd frontend.

On `/api/users` and `/api/roles`, identity-service reads the caller's current
roles from the database for every request. It differs from usersrole like this:

- The caller is found by user id; usersrole finds them by email address.
- An account that is not `ACTIVE` gets 401.
- If the database cannot be read the answer is 500; usersrole answers 401.
- A change that cannot get its lock within 2 seconds answers 500 and saves
  nothing. Retry it once before treating it as a reason to roll back.
- A user carries `profileId`, not an embedded `profile` object. The deployed
  frontends handle both; any other client that reads `.profile` does not.
- The role list is paged, 100 by default and 500 at most, and a `page` that is
  not a number gets 400. usersrole ignores paging.

A Go route with `maxBodySize` set also renders a `ClientSettingsPolicy`. The
gateway applies the body limit of the route that matched, so without it an icon
upload over 1m on a moved path is refused with a 413.

Without signing in, an unauthenticated refusal tells the two backends apart:
both answer 401, but the JVM sends `access-denied-reason` twice and Go once.

```sh
h=https://usersrole.<env>.jdwlabs.com
reasons() { curl -s -o /dev/null -D - "$1" | grep -ci '^access-denied-reason'; }
reasons $h/api/profiles        # 1: Go
reasons $h/api/nothing         # 2: JVM
curl -s $h/actuator/info       # JVM: artifact "usersrole"
```

The count is a quirk of the JVM, so confirm it with the Go service's logs or
metrics, where the same request appears.

### Signed-in check (prd)

prd has no test account, so a signed-in person clicks through after the merge,
on `https://container.prd.jdwlabs.com` with the browser's network tab open.
Sign in fresh, then:

1. Open the account menu and choose **Profile**. The form shows the stored
   names. Note the birthdate before merging. In a timezone behind UTC, all of the
   US included, it now shows one day later, the true date, because the old form
   displayed the day before. Anywhere else it is unchanged.
2. Change the middle name, submit, reload, then change it back.
3. On the account page it returns to (`/users/user/<id>`), add an address, edit
   it, delete it.
4. Only if the profile has no icon, or you hold a copy of the current one: add
   an icon between 1 MB and 1.9 MB, reload and see it shown, then delete it or
   upload the original again.
5. Open `/users/profiles`. Admins see the grid with birthdates; sorting and the
   date filter on that column work. The dates lose their time part
   (`1990-01-02T00:00:00.000Z` becomes `1990-01-02`) but name the same day.
   Others are refused, as before.

With no profile yet, step 1 shows the add form instead: create one, run the
rest, then delete it from the account page.

Pass: every `/api/profiles` request is 2xx (a 404 is normal only before a
profile exists) and there is no CORS error in the console.

### Signed-in check for step 2 (prd)

A person with `ADMIN` does this on `https://container.prd.jdwlabs.com` right
after the merge, signed in fresh, with the network tab open:

1. Open the account menu, then the account page.
2. Open the users list, then one user.
3. Open the roles list, then one role.
4. Create a role named for this check, then edit its description.
5. Create a user with a throwaway address.
6. Under **Roles**, grant the new role to that user and revoke it, once through
   *assign roles* and once through *assign users*.
7. Edit the throwaway user, giving your own current password.
8. Delete the throwaway user and the role.

Pass: every step completes, every `/api/users` and `/api/roles` request in the
network tab is 2xx, and the console shows no CORS error. Anything else is a
fail: revert.

### Checks an agent runs after the step 2 merge

Before the merge and again after it, without signing in:

```sh
h=https://usersrole.prd.jdwlabs.com
for p in /api/users /api/roles /actuator/health; do
  echo "== $p"
  curl -s -o /dev/null -D - -w '%{http_code}\n' "$h$p" |
    grep -iE '^access-denied-reason|^[0-9]{3}'
done
```

Pass after the merge: `/api/users` and `/api/roles` answer 401 with **one**
`access-denied-reason`, and `/actuator/health` answers 200. Before the merge
the two paths send the header twice.

```sh
kubectl -n jdwlabs-prd logs -l app.kubernetes.io/instance=jdwlabs-identity-service-prd \
  --prefix --tail=-1 --since=1h |
  grep -E '/api/(users|roles)|did not verify|"level":"(WARN|ERROR)"'
kubectl -n jdwlabs-prd get pods -l app.kubernetes.io/instance=jdwlabs-identity-service-prd
```

Pass: request lines for both paths, no `did not verify` other than for expiry or
your own probes, no `"level":"ERROR"`, no restart.

```promql
sum by (pod, method, uri, status) (max_over_time(http_server_requests_seconds_count{namespace="jdwlabs-prd",container="identity-service",uri!~"/actuator.*"}[48h]))
sum by (pod, method, uri, status) (max_over_time(http_server_requests_seconds_count{namespace="jdwlabs-prd",container="identity-service",status=~"5.."}[48h]))
```

Set the window to the time since the merge. Pass: the first shows the moved
`uri`s after the signed-in check, and the second returns nothing.

The production latency of these paths is not measured: the load harness covers
profiles only.

### Checks an agent runs after the step 1 merge

Read every pod's log, not one picked by `deploy/`. `--tail=-1` is needed,
because a label selector otherwise returns ten lines per pod:

```sh
kubectl -n jdwlabs-prd logs -l app.kubernetes.io/instance=jdwlabs-profile-service-prd \
  --prefix --tail=-1 --since=1h |
  grep -E '/api/profiles|did not verify|"level":"(WARN|ERROR)"'
kubectl -n jdwlabs-prd get pods -l app.kubernetes.io/instance=jdwlabs-profile-service-prd
```

Read the raw counters, not `increase()`: a series starts at its first request,
so `increase()` reports 0 for a single 5xx or 401. Run both before the merge
and again after it, and compare. Set the window to the time since the merge.

```promql
sum by (pod, method, uri, status) (max_over_time(http_server_requests_seconds_count{namespace="jdwlabs-prd",container="profile-service",uri!~"/actuator.*"}[48h]))
sum by (pod, method, uri, status) (max_over_time(http_server_requests_seconds_count{namespace="jdwlabs-prd",container="profile-service",status=~"5.."}[48h]))
```

The second returns nothing when healthy. A 401 from an unauthenticated probe is
expected in the first.

### What nothing else catches

The moved path has no JVM fallback and normally one Go replica. A crashed or
unready pod means 502 or 503 from the gateway, which the service's own logs and
counters never see. `/actuator/health` does not check the database, so the pod
stays ready while every request answers 500. No alert fires on 5xx from this
service. The general Kubernetes alerts do report a crashed or unready pod, but
only after about 15 minutes. Through the soak, watch pod restarts and readiness, the 5xx query
above, and the unauthenticated `GET /api/profiles` (401 when the pod answers).
A valid signed-in request is the only one of these that exercises the database.

## Soak and abort criteria

Hold each step for at least 24h in non, then at least 48h in prd, before the
next step. Abort (roll back) on any of:

- any 5xx from the Go service on a moved path
- any 401 from the Go service with `a presented token did not verify` in its
  logs
- p95 or p99 for the moved `uri` above the JVM's figure for the same `uri`,
  from `http_server_requests_seconds` on both sides
- any authorisation anomaly: a 200 where the JVM gave 403, or the reverse,
  outside the accepted differences above
- the Go pod restarting, or staying unready
- the Go route or its `ClientSettingsPolicy` not accepted five minutes after
  the merge, or a moved path answering 502, 503 or a gateway 404
- in a browser: a CORS error, a 400 or 413 on an icon under 1.9 MB, or a
  birthdate that names a different day than expected: in the profile form, other
  than one day later behind UTC (signed-in check, step 1); in the admin grid,
  any other day (step 5)

A `did not verify` line whose error is token expiry means sign in again; an
issuer, audience or signature error is an abort.

prd carries almost no organic API traffic: 7 days before step 1, the JVM saw
445 requests, all `uri=UNKNOWN`. A latency comparison there needs synthetic
load from a real account.

### Synthetic load (prd)

The same harness with `--account` logs in as one pre-existing test account
instead of registering users. Create that account once, outside any agent
session (the password is a credential): an admin sends `POST /api/users` on the
prd host, because public sign-up is closed there. Default role only, no ADMIN,
so the admin-only 403 is exercised. Keep the
credential in Vault and export it only in the shell that runs the load:

```sh
export PARITY_ACCOUNT_EMAIL=... PARITY_ACCOUNT_PASSWORD=...
# or --account-file PATH: JSON {"emailAddress": ..., "password": ...}, mode 0600
```

Each cycle creates the account's profile, exercises all profile operations on
it, and deletes it. It stops before any write if the profile already exists,
and deletes it on the way out if a cycle dies midway. `--single` checks one
backend against the expected status table; response bodies are never printed
in account mode. Rehearse with `--dry-run` first: it prints the request
sequence and schedule and sends nothing.

```sh
# B0 before the step, B1 after it: 1 cycle / 10s for 60 min, cap 360
python3 tools/cutover-parity.py --env prd --account --single --preset baseline \
  --csv b0.csv https://usersrole.prd.jdwlabs.com https://usersrole.prd.jdwlabs.com
# soak canary: 1 cycle / 5 min, cap 600, bounded by a deadline
python3 tools/cutover-parity.py --env prd --account --single --preset soak \
  --deadline "$(date -u -d "+48 hours" +%FT%TZ)" --csv soak.csv \
  https://usersrole.prd.jdwlabs.com https://usersrole.prd.jdwlabs.com
```

The run exits non-zero after `--max-consecutive-failures` failed cycles in a
row (default 1): any status off the table, any 5xx, any timeout. The CSV holds
client-side latency per operation, measured at the same point before and
after the step, so it is comparable where the two sides' histogram buckets
are not.

## Rollback

Revert the step's PR. ArgoCD prunes the Go route within one sync, and the JVM's
catch-all takes the path back. Tokens are interchangeable in both directions
because the issuer origin matches, so nobody is signed out.

The production route of step 2 has a PR of its own that touches nothing but
`charts/identity-service/values-prd.yaml`, so its revert cannot conflict with
the records in this file. In this order:

1. Revert the route. This is what brings the paths back; wait for nothing else.
2. The path probe now meets the JVM and fires a critical alert after about five
   minutes. Silence it, naming the rollback.
3. Revert the probe in `jdwlabs/platform`. A probe that disappears raises
   `IngressPathProbeStale` for up to an hour, which the silence has to cover.

Rehearsed in non on step 1 (#262, re-applied by #263): the JVM answered
`/api/profiles` again 6s after the revert merged.

## Decommission gate

`usersrole` is removed only when every line below reads pass,
with the observed value beside it:

- [ ] all three steps live in prd, each soak passed
- [ ] zero requests to the JVM on the hostname for 7 consecutive days
      (`sum(increase(http_server_requests_seconds_count{namespace="jdwlabs-prd",container="usersrole",uri!~"/actuator.*"}[7d]))`,
      excluding `uri=UNKNOWN` scanner noise)
- [ ] rollback rehearsed in non with its recovery time recorded
- [ ] headline metric recorded: combined working set of the two Go services
      against the JVM, from the same query

Baseline, 24h max of `container_memory_working_set_bytes` on 2026-09-23:

| | non | prd |
|---|---|---|
| usersrole | 267 MiB | 238 MiB |
| identity-service + profile-service | 18.6 MiB | 18.3 MiB |

## Record

| Step | env | Live | Verified | Rolled back |
|---|---|---|---|---|
| 1 | non | 2026-09-23 (#261) | 2026-12-24: 7 days of metrics show no 5xx on the moved paths, 401s only from unauthenticated probes, no `did not verify` in its current logs | rehearsed, 6s (#262) |
| 1 | prd | 2026-12-26 (#369) | 2027-01-01: see step 1 soak evidence; latency not compared | not rolled back |
| 2 | non | 2026-10-13 (#266) | 2027-01-01: see the step 2 gates | |
| 2 | prd | | | |
