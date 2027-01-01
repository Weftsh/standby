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
db/               Postgres, the database of record
  schema.sql        canonical schema (ADDITIVE: append new sections,
                    never rewrite history — see the file's header).
                    Section 1: gateway event store. Section 2: portal
                    identity (users / oauth_identities / sessions /
                    queue_members)
  oauth-schema.sql  pointer only — section 2 lives in schema.sql
  setup-local.sh    reproducible local setup: install, start, role,
                    database, schema (idempotent)
gateway/          the Standby gateway app (Blood)
  package.blood     (declares the libpq FFI link)
  config.blood      controller constants + model/price table (TRD §2.4-2.6),
                    API-key hashing (BLAKE2b-512)
  core.blood        job store, queues, two-tranche controller, floor-first
                    scheduler, gateway-side metering, ledger, Stripe
                    deposit records, OAuth identity cache + unit tests
  pg.blood          libpq via FFI: one connection, PQexec/PQescapeLiteral
  persist.blood     durability on Postgres: event rows + snapshot rows,
                    replay and crash recovery (milestones 2 + 2.5)
  stripe.blood      Stripe webhook signature verification (HMAC-SHA256,
                    constant-time compare, 300s tolerance)
  oauth.blood       OAuth 2.0 login core (auth code + PKCE): providers,
                    verified-email linking, hashed sessions; Postgres
                    write-through + boot load for the section-2 tables
  main.blood        async-reactor HTTP layer (client + provider + admin
                    surfaces, Stripe webhook, OAuth routes, portal
                    static files)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
    stripe_fixture.py signed Stripe webhook events for the smoke test
    mock_oauth.py     mock OAuth provider (GitHub/Google shapes) for smoke
    smoke.sh          end-to-end smoke, phases 1-25: core lifecycle and
                      crash recovery, Stripe provisioning, OAuth login,
                      portal serving
    smoke-evidence.log  captured output of the last smoke run
  check.sh          THE verify entry point (see below)
portal/           customer portal pages (static skeletons, sample data)
  login.html        GitHub/Google sign-in (buttons hit the real /auth/*
                    routes when served by the gateway)
  dashboard.html    queues, usage, members (sample data)
  settings.html     account/queue settings (sample data)
  portal.css/js     shared styling + placeholder-action toasts
  INVENTORY.md      the content contract the pages were built from
  DESIGN-REPORT.md  the unslop pass report for the portal pages
inference/        the inference service (Provider #0) — standalone
                  serving-side component; integrates with the gateway
                  ONLY through the provider pull protocol (TRD §1
                  principle #4). Python 3 stdlib only.
  provider_agent.py the provider agent: heartbeat telemetry, pull =
                  claim, streaming execution against the local
                  SGLang/vLLM backend, chunk forwarding (gateway meters)
  mock_backend.py   deterministic OpenAI-compatible backend for dev on
                  GPU-less machines (explicit prefix-cache model;
                  e2e only, never production)
  tools/e2e_client.py  client helper driven by the check
  check.sh          this component's verify entry point (see
                  "Inference service" below)
  README.md         protocol contract, config table, GPU-droplet
                  deployment recipe (SGLang launch, snapshot, warm pool)
```

## Database (milestones 2 + 2.5)

**Postgres is the database of record — the only store.** (Milestone 2
kept state in a file event log; milestone 2.5 replaced it with
Postgres behind the same persist interface. There is no fallback: if
Postgres is unreachable at boot, the gateway refuses to start.)

Local setup, reproducible from scratch:

```sh
db/setup-local.sh   # installs Postgres if missing, starts the
                    # cluster, creates role + dev database, applies
                    # db/schema.sql; safe to re-run any time
```

Connection is configured by `STANDBY_DATABASE_URL` (libpq conninfo or
URI). Local default when unset:

```
postgresql://standby:standby@127.0.0.1:5432/standby
```

(role `standby` / password `standby`, database `standby` — local dev
only; the role has CREATEDB so test tooling can make throwaway
databases.)

Schema lives in `db/schema.sql` and is **additive**: sections are
appended, existing tables are never rewritten in place. Section 1 is
the gateway store:

- `standby_events(seq bigint PK, body text)` — one row per durable
  mutation (queue created, key revoked, job submitted/pulled/
  completed, controller tick), inserted before the mutation's response
  goes out. The body is the tab-separated, backslash-escaped event
  format; streamed chunks are not events — the completion event
  carries the final gateway-counted totals and result.
- `standby_snapshots(seq bigint PK, state text)` — full-state
  snapshot every `STANDBY_SNAPSHOT_EVERY` events (default 128),
  written with the prune of covered events in one transaction. Events
  carry sequence numbers and replay skips anything at or below the
  snapshot's seq, so a crash between snapshot and prune is harmless.
  The gateway also applies this section's `CREATE TABLE IF NOT
  EXISTS` at boot, so a fresh empty database just works.

Section 2 is the portal identity schema — real relational tables,
deliberately NOT part of the event model:

- `users(id bigint PK, email unique nullable, display_name,
  created_at)` — ids are assigned by the gateway (counters seeded
  from `MAX(id)` at boot, the same pattern as job ids).
- `oauth_identities(user_id FK, provider, provider_subject,
  email_at_provider)`, unique on `(provider, provider_subject)` —
  identity is keyed by the provider's stable subject id, never email.
- `sessions(id bigint PK, user_id FK, token_hash unique,
  expires_at, last_seen_at, ...)` — only the BLAKE2b-512 hash of the
  session token is stored; expiry is sliding (+30 days, touched at
  most hourly).
- `queue_members(queue_id, user_id FK, role owner|admin|viewer)`.

The gateway loads all four tables into its runtime cache at boot
(`oauth_pg_load`, called from `persist_load`) and writes every
mutation through (`oauth_pg_apply`); a failed write-through logs a
loud warning and the in-memory change stands. Timestamps cross the
SQL boundary as `timestamptz` at microsecond precision (stored
session timestamps can shorten by <1µs on reload, never lengthen).

Boot = newest snapshot, replay newer events, then recover: jobs that
were RUNNING at kill time return to QUEUED with their partial metering
discarded, so they re-run and are charged exactly once (a ledger entry
is written only by a completion event, which a killed job never
emitted). Completed jobs, queue accounts, budgets, served totals, key
hashes and revocations all survive a restart bit-identically.

One connection per gateway process (the reactor is single-threaded,
so it is never contended). Inspecting the database:

```sh
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d standby
standby=> SELECT seq, left(body, 60) FROM standby_events ORDER BY seq;
standby=> SELECT seq, length(state) FROM standby_snapshots;
```

`gateway/check.sh` uses two throwaway databases, dropped and
recreated on every run: `standby_test` (the `blood test` Postgres
integration test runs against it, with `STANDBY_REQUIRE_DB=1` so a
missing database fails instead of skipping) and `standby_smoke` (the
smoke test's database; smoke asserts snapshot rows and event pruning
directly in SQL).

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

1. local Postgres — `db/setup-local.sh` ensures Postgres is installed
   and running, then `standby_test` is dropped, recreated, and given
   `db/schema.sql` (the smoke test does the same for `standby_smoke`)
2. `blood check` — type + ownership + linear-resource checking
3. `blood test` — the full unit suite (35 tests): solvency bound (a flooding queue can
   never cost more than 0.95 x net revenue), maintenance whole-job gate,
   floor fairness (max-min), liar-provider metering, idempotent reattach,
   score burn/regen, key-hash known answer + hash-only storage +
   revocation, recovery-never-double-charges, the persistence suite
   (f64 round-trip exactness, snapshot round-trip, event replay
   reproducing live state), the Postgres integration tests (gateway:
   append + snapshot + reload; OAuth: login state syncs to the
   section-2 tables and reloads), the Stripe suite (RFC 4231 HMAC
   vectors, header parsing, tamper/stale rejection, deposit
   provisioning + replay dedupe + snapshot round-trip), and the OAuth
   suite (RFC 7636 PKCE vector, URL encoding, provider payload
   parsing, login/linking/expiry/logout, session-vs-key separation)
4. `blood build` — produces `gateway/standby_gateway`
5. `tools/smoke.sh` — boots the real server (on Postgres) and asserts 25 phases, in order:
   phases 1-14, the core: auth negatives (no key / bad key /
   admin-token misuse -> 401), provisioning through the admin
   endpoint, the milestone-1 round trip (bounded-hold 429 +
   Retry-After, provider pull/stream with gateway-side counting,
   reattach by Idempotency-Key, async job lifecycle, SSE keepalives +
   [DONE], ledger integrity — a provider reporting 999,999 tokens is
   recorded as 7), cross-queue isolation (404) and revocation (401),
   then `kill -9` with one job queued and one in-flight: after reboot,
   queue state, served totals, the ledger, API keys and the revocation
   must be identical, the in-flight job must be queued again (not lost,
   not stuck), and both surviving jobs complete with exactly one ledger
   entry each; phase 14 repeats the reboot at a tiny snapshot cadence
   and asserts the snapshot row and event pruning in SQL. Phases
   15-19, Stripe: webhook disabled without the secret (404), a signed
   deposit event provisions a queue end-to-end (key lands in the
   mode-600 operator outbox and works), redelivery dedupes, tampered /
   stale / wrong-product / wrong-type events are refused, and
   deposits + dedupe survive `kill -9`. Phases 20-24, OAuth: a full
   GitHub login through the mock provider (302 chain, HttpOnly
   SameSite=Lax cookie, /portal/me), state mismatch and code replay
   are hard 403s, verified-email account linking (unverified never
   links), queue provisioning with an OAuth owner, and a session that
   survives `kill -9` (loaded back from the section-2 tables) until
   logout revokes it. Phase 25, portal: the three pages and the
   stylesheet return 200 from the booted server, the login page links
   the real /auth/* routes, and path escapes get 404.

Prerequisite: the Blood toolchain (`~/.blood/bin/blood`, v0.0.29) and
python3 for the stub provider. Postgres is handled by step 1. No other
manual steps.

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
`STANDBY_DATABASE_URL` (local default above), `STANDBY_ADMIN_TOKEN`
(unset = admin surface disabled), `STANDBY_SNAPSHOT_EVERY` (128 events),
`STANDBY_STRIPE_WEBHOOK_SECRET` (unset = webhook route disabled),
`STANDBY_STRIPE_DEPOSIT_PRODUCT` (the live deposit product id),
`STANDBY_DATA_DIR` (`./data`, operator outbox), the OAuth variables in
the OAuth section below, and `STANDBY_PORTAL_DIR` (`../portal`).

## Provisioning queues and API keys

There is no seed queue. With `STANDBY_ADMIN_TOKEN` set:

```
curl -X POST localhost:8795/admin/queues \
  -H "Authorization: Bearer $STANDBY_ADMIN_TOKEN" \
  -d '{"id": "acme"}'
# -> 201 {"queue": "acme", "api_key": "sk-standby-<48 hex>"}
```

The plaintext key is returned **once**, in that response. The gateway
stores only its BLAKE2b-512 hash (in memory and in the Postgres
event/snapshot store — the key itself is never written anywhere). Clients send it
as `Authorization: Bearer <key>` (or `X-Api-Key`); each key maps to
exactly one queue, and one queue's key cannot read another queue's jobs
(404). Unknown or revoked keys get 401. Revoke with:

```
curl -X POST localhost:8795/admin/queues/acme/revoke \
  -H "Authorization: Bearer $STANDBY_ADMIN_TOKEN"
# -> 200 {"ok": true, "queue": "acme"}
```

Revocation is durable (it is an event) and survives restarts.

Provisioning may also name a portal owner: pass
`"owner_user_id": <id>` with an existing OAuth user's id and that
user becomes the queue's first `owner` in `queue_members` (an unknown
id is a 400). The response then echoes `owner_user_id`.

## Stripe deposit provisioning (milestone 3)

`POST /webhooks/stripe` turns a paid founding deposit into a queue.
The route exists only when `STANDBY_STRIPE_WEBHOOK_SECRET` is set
(unset = 404, so the surface is dark until configured).

- Signature: Stripe's `t`/`v1` header, HMAC-SHA256 over
  `"<timestamp>.<raw body>"`, constant-time comparison, 300-second
  tolerance. Verification runs over the exact request bytes before
  any JSON parsing. Tampered bodies, wrong secrets and stale
  timestamps get 400; a missing header gets 400; an unparseable body
  gets 400 (never a 500 a retry storm could wedge on).
- On `checkout.session.completed` whose line items contain the
  deposit product (`STANDBY_STRIPE_DEPOSIT_PRODUCT`, default the live
  founding-deposit product), exactly one queue is provisioned. The
  queue id is derived deterministically from the Stripe event id, and
  the queue + deposit record + seen-marker are written as ONE durable
  deposit event in the Postgres event store — so Stripe's at-least-
  once redelivery dedupes even across a `kill -9` restart (smoke
  phases 16-19). Other event types are acknowledged (200) and
  ignored; other products are ignored.
- Delivery of the new API key: appended as one JSON line to
  `<STANDBY_DATA_DIR>/outbox.jsonl`, a file the gateway forces to
  mode 0600 (it refuses to boot if it cannot). This is a DEV delivery
  mechanism until email exists; the key is shown nowhere else.
- `tools/stripe_fixture.py` mints correctly-signed test events
  (deposit / other product / other type) for the smoke test.

Still stubbed on this path: registering the webhook endpoint with
Stripe against a public URL, and email delivery replacing the
outbox.

## OAuth portal login (milestone 3)

Spec: `docs/OAUTH-DESIGN.md`. Humans sign in to the portal with
OAuth; machines use API keys. The two credentials never cross: a
session cookie gets 401 on `/v1/*`, an API key gets 401 on
`/portal/*` (both asserted in smoke phase 20).

- Providers: GitHub and Google at launch (the provider table in
  `oauth.blood` is data — Apple/Microsoft slot in the same way).
  Authorization code flow + PKCE (S256), `state` bound to an HttpOnly
  cookie, 10-minute flow expiry, codes are single-use (replay = 403).
- Identity is keyed by `(provider, provider_subject)`. A second
  provider links to the same user ONLY when both sides present the
  same verified email; an unverified email is never stored and never
  links.
- Sessions: opaque 256-bit tokens, stored only as BLAKE2b-512 hashes
  in the `sessions` table, 30-day sliding expiry (touch writes are
  throttled to hourly), logout revokes immediately. Cookie:
  `standby_session`, HttpOnly, SameSite=Lax, Path=/ (+ Secure when
  `STANDBY_PUBLIC_URL` is https).
- Routes: `GET /auth/{provider}/start`, `GET /auth/{provider}/callback`,
  `POST /auth/logout`, `GET /portal/me` (user + identities + queue
  memberships as JSON).
- Configuration (per provider X in {GITHUB, GOOGLE}):
  `STANDBY_OAUTH_X_CLIENT_ID` / `STANDBY_OAUTH_X_CLIENT_SECRET`
  enable the provider (unset = its start route 404s);
  `STANDBY_OAUTH_X_AUTHORIZE_URL` / `_TOKEN_URL` / `_USERINFO_URL`
  override endpoints (the smoke test points them at
  `tools/mock_oauth.py`); `STANDBY_PUBLIC_URL` is the base for
  redirect URIs (default `http://127.0.0.1:<port>`).

Still stubbed: the live GitHub/Google OAuth app registrations, and
TLS for the provider token/userinfo calls — the reactor's provider
HTTP is plain `http://` (see the HTTPS-SWAP note in `oauth.blood`);
production terminates/exchanges over TLS via the `tls.awslc` stack
or a local TLS proxy before real providers are configured.

## Portal API

The portal's data plane (`gateway/portal.blood`): a session-
authenticated JSON API under `/portal/api/`. The dashboard and
settings pages are shells — every value on them is fetched from
these endpoints at load time; there is no sample data left.

**Auth rule, no exceptions:** the `standby_session` cookie, and
only the cookie. API keys are never consulted here (a request
carrying one and no cookie gets 401), and a session cookie never
authorizes `/v1/*` (the client surface looks up key hashes; a
cookie is not a key). Both directions are asserted in the smoke
(phases 20 and 30). Auth is resolved once, before routing, in
`handle_portal_api`.

| Route | Returns / does |
|---|---|
| `GET /portal/api/me` | `{user: {id, email, display_name, created_at}, identities: [{provider, linked, email}], sessions: [{id, created_at, last_seen_at, current}]}` — both providers always listed, linked or not. |
| `GET /portal/api/queues` | Every queue the caller is a member of (`queue_members`), each with the caller's `role` and the derivations below. Never a full key or a key hash — keys appear as `{id: "1", suffix, created_at, revoked}`. |
| `GET /portal/api/status` | The Now Serving ticket: `{burst_tok_per_sec, floor_tok_per_sec, median_wait_secs, queues}`. |
| `POST /portal/api/queues` | Creates a queue owned by the caller (owner membership), name from the JSON body; `201` with the queue plus its first API key, shown **once** (same rule as admin/Stripe provisioning). |
| `POST /portal/api/queues/{id}/keys/{key_id}/revoke` | Owner/admin only — a viewer gets 403, a non-member 404 (no existence leak). Revokes through the store's existing revocation path; the key then fails `/v1` auth. |
| `POST /portal/api/sessions/{id}/revoke` | Revokes one of the caller's OTHER sessions (another user's session is a 404). The current session is refused with 400 — that is what `POST /auth/logout` is for. |

**Derivations** (all computed from live store state at request
time; where the data does not exist the API returns `null` and the
page renders a dash — it never invents a number):

- **status** — from controller state (TRD §2.4): `maintenance`
  when the queue has served its whole monthly budget
  (`served >= budget` — new work is refused until rollover);
  else `at floor` when the priority score is in the floor-only
  band (`score < 10`); else `serving`.
- **speed_now** — `mode: "floor"` for at-floor/maintenance queues:
  the per-model guaranteed floor in tok/s, i.e. the queue's value
  floor (monthly budget ÷ 720 h) converted at the model's list
  price — a value rate, so it is mix-proof (TRD §2.5 amendment).
  For the hero model at the default ratio that is ≈91 tok/s, NOT
  the ~180 tok/s marketing figure (which assumes cache-hit
  economics the gateway does not meter). `mode: "burst"` for
  serving queues: the fleet's current delivered rate (below),
  `null` when no live provider reports telemetry.
- **burst** (`/status` and burst-mode `speed_now`) — the sum of
  `telemetry.delivered_tok_s_ewma` over providers whose heartbeat
  is ≤15 s old AND that actually report the field. A live provider
  whose heartbeat carries no telemetry contributes nothing; if no
  live provider reports a rate, burst is `null`.
- **tokens_served_this_month** — the sum of gateway-counted tokens
  in the ledger for the current controller month (completions
  whose tick falls in the current 720-tick block; the controller
  month and the calendar month roll together at deploy time).
- **median_wait_secs** — the median submit→complete time of jobs
  on the CALLER's queues completed in the last hour, from runtime
  submit/done stamps the handlers record (monotonic clock; jobs
  are not stamped across restarts, so the window simply has less
  data after one). `null` when nothing completed in the window.
- **model** — the model of the queue's most recent job; the hero
  model (`deepseek-flash`) before the queue has run anything.
- **concurrent_streams** — the per-queue cap (`CONCURRENCY_CAP`)
  and the live in-flight count.

**Key metadata.** Each queue has exactly one key (the store's key
model). At provisioning time — all three paths: admin, Stripe,
portal — the gateway records the key's last-4 suffix and creation
time on the queue (`Queue.key_suffix` / `created_ns`, persisted as
trailing fields on the queue event and snapshot line, so older
records load with empty/0). That is display metadata only; auth
still uses the hash, and neither the key nor the hash ever leaves
the server after the one-time reveal.

**Billing gating — OPEN launch decision.** Portal queue creation
is the portal's own provisioning path and is currently ungated:
any signed-in user can create a queue and get a working key. The
deposit/Stripe flow remains the paying-customer path. Whether
portal-created queues require a deposit (or are capped, or are
disabled) before launch is Lundin's call, still open — do not
treat the current ungated behavior as the launch policy.

Checks: unit tests pin the status bands, the month-sum rollover,
the median wait, the floor conversion, and the burst telemetry
rule; smoke phases 30–36 exercise the whole API over real HTTP
(mock-OAuth login, portal + admin provisioning, an exact +7-token
completion, second-user isolation, viewer 403, key death after
revoke, session revocation scoping, no-sample-data pages).

## Portal pages

The gateway serves `portal/` same-origin (allowlist of the five
assets; anything else under `/portal/` falls through to the auth
routes and 404s): `GET /portal/login.html`, `/portal/dashboard.html`,
`/portal/settings.html`, `/portal/portal.css`, `/portal/portal.js`,
read from `STANDBY_PORTAL_DIR` (default `../portal` relative to the
gateway working directory). The pages are shells over the Portal
API above: `portal.js` fetches on load, renders loading and empty
states, and redirects to the login page on any 401. The login
page's sign-in buttons link `/auth/github/start` and
`/auth/google/start` on the same origin, and an already-signed-in
visitor is forwarded straight to the dashboard. Elements the API
does not back were removed rather than left as placeholders —
identity Unlink, Invite member, Edit profile, a standalone Create
key (keys are minted with their queue), the settings Plan row, and
the keys' Last used column; see `portal/INVENTORY.md`.

## Inference service (Provider #0)

`inference/` is the house inference service (TRD §1 principle #4,
§4.3, §4.4): a standalone component that integrates with the gateway
only through the provider pull protocol — heartbeat, pull, chunk,
complete. It shares no database and no code with the gateway; the
gateway could be replaced, or this service sold separately, without
either side noticing.

- `provider_agent.py` runs beside the serving backend (SGLang
  preferred — RadixAttention prefix caching is a §4.4 conformance
  requirement — or vLLM) on the GPU box. It pulls only when the
  backend health check passes and a local concurrency slot is free,
  passes the gateway's prompt to the backend byte-for-byte (no
  re-templating — §4.4 prefix discipline), forwards chunks as they
  arrive (the gateway meters them itself), and reports the backend's
  usage as advisory only. Backend death mid-job = abandon, never
  complete; gateway loss = abandon and keep heartbeating.
- `mock_backend.py` stands in for SGLang/vLLM in development: a
  deterministic OpenAI-compatible streaming backend with an explicit
  block prefix-cache model. E2E only.
- Verify: `inference/check.sh` boots Postgres, the real gateway, the
  mock backend, and the agent, and asserts the full path end-to-end —
  streaming + non-streaming completions with gateway-side metering,
  cached-token advisory telemetry on a repeated prefix, backend death
  mid-job (no completion; gateway-restart requeue completes it with a
  clean count), and gateway kill -9 (agent reconnects and resumes).
- Two protocol gaps found while building it are recorded in
  `inference/README.md`: the gateway has no lease-expiry yet (TRD
  §2.2 specifies one; today recovery happens on gateway restart), and
  `/complete` has no per-job cached-token field (§4.4) — the agent
  reports cached tokens in its log + heartbeat aggregates until the
  gateway grows one.

## Product decisions (2027-01-01)

- **OAuth is ON HOLD.** Portal OAuth login was built and integrated
  at milestone 3 (GitHub + Google, PKCE, Postgres section-2 tables)
  and stays as-is; there will be no live OAuth app registrations and
  no further OAuth work until Lundin resumes it.
- **Email delivery will use Postmark over SMTP, the Weft way.**
  When email is wired at deploy time — API-key delivery for
  Stripe-provisioned queues and the weekly depositor updates — it
  goes through Postmark via SMTP with `WEFT_SMTP_URL`-style
  configuration, following Weft's own email decision, replacing the
  dev outbox file (`outbox.jsonl`) at that point.
