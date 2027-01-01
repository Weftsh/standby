# Building Standby

## Layout

```
index.html        the public landing page (onstandby.dev), deployed with Weft
LICENSE.md        FSL-1.1-ALv2
README.md         product overview
BUILDING.md       this file
docs/             product + technical specs
  PRD.md            product requirements (v0.2, consolidated Jan 1, 2027)
  TRD.md            technical design (v0.2 + amendments; §2.5 is the
                    solvency controller, §13 the spike results, §14 the
                    reference code samples the gateway is ported from)
  PHASE0-MODEL.md   Phase 0 cost model and solvency math
  VALIDATION-PLAN.md  demand-validation plan (deposit gate, ad test)
  OAUTH-DESIGN.md   OAuth portal login spec (providers, data model,
                    security rules) — the spec for milestone 3 track A
db/
  oauth-schema.sql  Postgres DDL for users / oauth_identities /
                    sessions / queue_members (folds into the Postgres
                    backend when it lands; see the OAuth section)
gateway/          the Standby gateway app (Blood)
  package.blood
  config.blood      controller constants + model/price table (TRD §2.4-2.6),
                    API-key hashing (BLAKE2b-512)
  core.blood        job store, queues, two-tranche controller, floor-first
                    scheduler, gateway-side metering, ledger + unit tests
  persist.blood     durability: append-only event log + snapshots, replay
                    and crash recovery (milestone 2); also carries the
                    OAuth event kinds (milestone 3)
  oauth.blood       OAuth core (milestone 3): provider configs, PKCE,
                    identity resolution + verified-email linking, hashed
                    sliding sessions, queue memberships, provider HTTP
                    client + unit tests
  main.blood        async-reactor HTTP layer (client + provider + admin
                    surfaces, OAuth portal routes)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
    mock_oauth.py     faithful GitHub/Google OAuth double for the smoke
                      test (PKCE verified, single-use codes, personas)
    smoke.sh          end-to-end smoke: provision -> submit -> pull ->
                      stream -> ledger -> kill -9 -> restart recovery
    smoke-evidence.log  captured output of the last smoke run
  check.sh          THE verify entry point (see below)
```

## Persistence (milestone 2)

State lives in `STANDBY_DATA_DIR` (default `./data`):

- `events.log` — append-only log. Every durable mutation (queue created,
  key revoked, job submitted/pulled/completed, controller tick) appends
  one tab-separated, backslash-escaped line, fsynced before the
  mutation's response goes out. Streamed chunks are not events; the
  completion event carries the final gateway-counted totals and result.
- `snapshot.txt` — full-state snapshot, written atomically (rename)
  every `STANDBY_SNAPSHOT_EVERY` events (default 128), after which the
  log is truncated. Events carry sequence numbers and replay skips
  anything at or below the snapshot's seq, so a crash between the
  snapshot and the truncate is harmless. A torn final append (crash
  mid-write) is dropped on load: only newline-terminated lines replay.

Boot = load snapshot, replay newer events, then recover: jobs that were
RUNNING at kill time return to QUEUED with their partial metering
discarded, so they re-run and are charged exactly once (a ledger entry
is written only by a completion event, which a killed job never
emitted). Completed jobs, queue accounts, budgets, served totals, key
hashes and revocations all survive a restart bit-identically.

## The rule: fix it twice

Lundin's standing rule (Jan 1, 2027): **when a mistake is made in code, fix
it twice — once in the code, and once as a deterministic check (test,
invariant, or verify-script step) that would catch the same mistake, so it
can never recur silently.**

Every regression test in `gateway/core.blood` is named after the failure it
prevents. Compiler-caught classes of mistakes (Blood ownership/linear-type
violations) are guarded by `blood check` itself, which is step 1 of the
verify script and must pass clean before tests even run.

## Verify

One entry point runs everything, in order, and fails loudly:

```
gateway/check.sh
```

1. `blood check` — type + ownership + linear-resource checking
2. `blood test` — the full unit suite: solvency bound (a flooding queue can
   never cost more than 0.95 x net revenue), maintenance whole-job gate,
   floor fairness (max-min), liar-provider metering, idempotent reattach,
   score burn/regen, key-hash known answer + hash-only storage +
   revocation, recovery-never-double-charges, the persistence suite
   (f64 round-trip exactness, snapshot round-trip, event replay
   reproducing live state), and the OAuth suite (RFC 7636 PKCE vector,
   hashed session storage, verified-email linking, unverified-email
   isolation, session expiry + sliding, logout revocation, auth-state
   event replay + snapshot round-trip, HTTP Content-Length
   completeness)
3. `blood build` — produces `gateway/standby_gateway`
4. `tools/smoke.sh` — boots the real server and asserts, in order: auth
   negatives (no key / bad key / admin-token misuse -> 401), provisioning
   through the admin endpoint, the milestone-1 round trip (bounded-hold
   429 + Retry-After, provider pull/stream with gateway-side counting,
   reattach by Idempotency-Key, async job lifecycle, SSE keepalives +
   [DONE], ledger integrity — a provider reporting 999,999 tokens is
   recorded as 7), cross-queue isolation (404) and revocation (401),
   then `kill -9` with one job queued and one in-flight: after reboot,
   queue state, served totals, the ledger, API keys and the revocation
   must be identical, the in-flight job must be queued again (not lost,
   not stuck), and both surviving jobs complete with exactly one ledger
   entry each. A final phase repeats the reboot at a tiny snapshot
   cadence to exercise the snapshot path end to end. Sections 15-19
   then drive the OAuth login end to end over real HTTP against
   `tools/mock_oauth.py`: full GitHub and Google logins, state
   mismatch -> 403 with no session, code replay -> 403, verified-email
   account linking, unverified-email isolation, cookie/API-key
   separation in both directions, owner membership via provisioning,
   session survival across `kill -9`, and logout revocation.

Prerequisite: the Blood toolchain (`~/.blood/bin/blood`, v0.0.29) and
python3 for the stub provider. No other manual steps.

## Running the gateway locally

```
cd gateway
~/.blood/bin/blood build
./standby_gateway            # 127.0.0.1:8795
```

Environment knobs: `STANDBY_PORT` (8795), `STANDBY_HOLD_SECS` (240,
bounded hold for non-streaming chat completions), `STANDBY_KEEPALIVE_SECS`
(12, SSE keepalive interval), `STANDBY_TICK_SECS` (60, wall-clock seconds
per virtual controller hour), `STANDBY_RATIO` (0.55 blended cost ratio),
`STANDBY_DATA_DIR` (`./data`), `STANDBY_ADMIN_TOKEN` (unset = admin
surface disabled), `STANDBY_SNAPSHOT_EVERY` (128 events).

## Provisioning queues and API keys

There is no seed queue. With `STANDBY_ADMIN_TOKEN` set:

```
curl -X POST localhost:8795/admin/queues \
  -H "Authorization: Bearer $STANDBY_ADMIN_TOKEN" \
  -d '{"id": "acme"}'
# -> 201 {"queue": "acme", "api_key": "sk-standby-<48 hex>"}
```

The plaintext key is returned **once**, in that response. The gateway
stores only its BLAKE2b-512 hash (in memory, the event log, and
snapshots — the key itself is never written anywhere). Clients send it
as `Authorization: Bearer <key>` (or `X-Api-Key`); each key maps to
exactly one queue, and one queue's key cannot read another queue's jobs
(404). Unknown or revoked keys get 401. Revoke with:

```
curl -X POST localhost:8795/admin/queues/acme/revoke \
  -H "Authorization: Bearer $STANDBY_ADMIN_TOKEN"
# -> 200 {"ok": true, "queue": "acme"}
```

Revocation is durable (it is an event) and survives restarts.
Provisioning also accepts an optional `owner_user_id` (an OAuth user
id): that user becomes the queue's first **owner** in `queue_members`
and sees the queue in `GET /portal/me`. An unknown user id is a 400.

## OAuth portal login (milestone 3, track A)

Spec: `docs/OAUTH-DESIGN.md` (providers decided: **GitHub + Google**
for v1). Implemented on this branch behind the existing event-log
storage; the Postgres backend folds in `db/oauth-schema.sql` when it
lands (swap points are marked `POSTGRES-SWAP` in `gateway/oauth.blood`,
`gateway/core.blood`, and `gateway/persist.blood`).

Flow (authorization code + PKCE S256):

```
GET /auth/{github|google}/start     -> 302 to the provider, sets the
                                       standby_oauth_state cookie
                                       (random, 10-minute flow)
GET /auth/{github|google}/callback  -> state verified against the
                                       cookie (mismatch = 403, no
                                       session), code exchanged with
                                       the PKCE verifier, identity
                                       resolved, session cookie set,
                                       302 to /portal/me
POST /auth/logout                   -> session revoked server-side,
                                       cookie cleared
GET  /portal/me                     -> {user, identities, queues[]}
                                       for the session cookie
```

Identity resolution keys on `(provider, provider_subject)`; a second
provider whose **verified** email matches an existing user links to
that user. An unverified email never links and is never stored on the
user. Sessions are opaque 256-bit tokens; only their BLAKE2b-512 hash
is stored (same treatment as API keys), with a 30-day sliding expiry
(touched at most hourly). **Separation is hard:** session cookies
never authorize `/v1/*` (401), API keys never open portal routes
(401) — both directions are asserted in the smoke.

Configuration is env-only; a provider with no client id is disabled
(its routes 404):

```
STANDBY_OAUTH_GITHUB_CLIENT_ID / STANDBY_OAUTH_GITHUB_CLIENT_SECRET
STANDBY_OAUTH_GOOGLE_CLIENT_ID / STANDBY_OAUTH_GOOGLE_CLIENT_SECRET
STANDBY_PUBLIC_URL   public base for redirect URIs
                     (default http://127.0.0.1:$STANDBY_PORT)
```

Real GitHub/Google OAuth app registrations do not exist yet — the
smoke proves the whole flow against `tools/mock_oauth.py`, a faithful
double (it verifies the PKCE verifier, enforces single-use codes, and
answers userinfo in each provider's own shape). Per-endpoint overrides
exist so tests can point a provider at the mock; leave them unset in
production:

```
STANDBY_OAUTH_{GITHUB,GOOGLE}_{AUTHORIZE,TOKEN,USERINFO}_URL
```

Known simplifications on this branch (see `gateway/oauth.blood`
header): the provider token/userinfo calls are plain HTTP over raw
TCP, made inline in the reactor with a 10s deadline (production needs
TLS and an off-reactor worker — `HTTPS-SWAP` markers); GitHub's
private-email `/user/emails` fallback is not implemented; flows are
in-memory only (a restart mid-login just fails that login); session
`user_agent`/`ip` audit columns exist in the DDL but are not yet
populated.
