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
  PRD-CONFORMANCE.md  the 2027-01-01 audit: 96 PRD/TRD requirements
                    scored against the implementation, gaps ranked;
                    fix pass 1 + the portal wiring closed the top
                    launch-blockers (see its ranked list for what
                    remains)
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
  portal.blood      the portal data plane: session-authenticated JSON
                    API under /portal/api/* (me, queues, status,
                    queue creation, key/session revocation) with all
                    customer-facing derivations (see "Portal API")
  main.blood        async-reactor HTTP layer (client + provider + admin
                    surfaces, Stripe webhook, OAuth routes, portal
                    static files)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
    stripe_fixture.py signed Stripe webhook events for the smoke test
    stripe_convert.py operator tool: converts a deposit into a Stripe
                      subscription (see "Recurring billing")
    fake_stripe.py    fake Stripe API responder for the billing smoke
    canary_provider.py configurable canary/trust stub provider for the
                      smoke test (honest / cache-liar / needle-fail /
                      claim-inflation behaviors)
    mock_oauth.py     mock OAuth provider (GitHub/Google shapes) for smoke
    smoke.sh          end-to-end smoke, phases 1-54: core lifecycle and
                      crash recovery, Stripe provisioning, OAuth login,
                      portal serving, the hardening fixes, PRD fix
                      pass 1, the portal API, and recurring billing
    smoke-evidence.log  captured output of the last smoke run
  check.sh          THE verify entry point (see below)
portal/           customer portal pages (live shells over the Portal API)
  login.html        GitHub/Google sign-in (buttons hit the real /auth/*
                    routes when served by the gateway)
  dashboard.html    queues, usage, members — rendered from /portal/api/*
  settings.html     account/identity/sessions — rendered from /portal/api/*
  portal.css/js     shared styling + the data plane (fetch + render)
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
  carries the final gateway-counted totals. **Zero data retention:
  events and snapshots carry counts and a BLAKE2b-512 hash of the
  content — never the prompt or result text itself** (the product
  promises "we meter counts, never content"; the pre-fix format
  embedded both texts and is the audit's gap 13.1). Job content lives
  only in gateway memory: the prompt until completion, the result
  until completion + `STANDBY_RESULT_TTL_SECS` (default 24h), then it
  is pruned. Snapshot format is v3 — v1 (which embedded content)
  and v2 (the fix-branch interim field layout) no longer parse,
  deliberately; a dev database holding one must be reset (the local
  `standby` dev database was dropped and recreated for this
  integration; check.sh databases are always fresh).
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

Boot = newest snapshot, replay newer events, then recover: **jobs
that were unfinished (QUEUED or RUNNING) at kill time are marked
FAILED.** Their prompts were never persisted (zero data retention),
so they cannot be re-served — requeueing them would strand jobs whose
content no longer exists. The client sees a failure and retries
fresh; exactly-once charging is preserved because a ledger entry is
written only by a completion event, which a killed job never emitted.
This narrows TRD §2.7: its "in-flight jobs are requeued" now holds
only for connection/provider loss inside one process (lease expiry —
the prompt still exists there), not for gateway restarts. A completed
job whose result the client never fetched answers its reattach with
410 Gone after a restart (or after the retention TTL), never a
fabricated empty completion. Completed jobs' metadata, queue
accounts, budgets, served totals, key hashes and revocations all
survive a restart bit-identically.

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
3. `blood test` — the full unit suite (66 tests): solvency bound (a flooding queue can
   never cost more than 0.95 x net revenue — at BOTH price tiers,
   including a founding queue flooded under the global floor rate),
   maintenance whole-job gate,
   floor fairness (max-min), liar-provider metering, input-token
   pricing (TRD §4.4 weighted value incl. the capped cached class),
   idempotent reattach,
   score burn/regen, key-hash known answer + hash-only storage +
   revocation, recovery-fails-unfinished-and-never-charges, content
   retention (prompt dropped at completion, result at completion +
   TTL), the persistence suite
   (f64 round-trip exactness, snapshot round-trip, event replay
   reproducing live state — counts + hashes only), the Postgres integration tests (gateway:
   append + snapshot + reload; OAuth: login state syncs to the
   section-2 tables and reloads), the Stripe suite (RFC 4231 HMAC
   vectors, header parsing, tamper/stale rejection, the
   constant-time compare pinned against XOR-cancellation pairs, deposit
   provisioning at the founding tier + replay dedupe + snapshot
   round-trip, refund revocation), the OAuth
   suite (RFC 7636 PKCE vector, URL encoding, provider payload
   parsing, login/linking/expiry/logout, session-vs-key separation),
   and the portal derivation suite (status bands, month-sum
   rollover, median wait from real stamps, global floor
   conversion — one rate for both tiers, burst telemetry rule),
   the canary/trust suite (verdict scoring, eligibility gate,
   cross-check penalty, trust persistence through replay +
   snapshot), and the subscription lifecycle suite (conversion
   requested once, post-back, paid / past_due-grace / canceled +
   revoke, idempotent replay)
4. `blood build` — produces `gateway/standby_gateway`
5. `tools/smoke.sh` — boots the real server (on Postgres) and asserts 54 phases, in order:
   phases 1-14, the core: auth negatives (no key / bad key /
   admin-token misuse -> 401), provisioning through the admin
   endpoint, the milestone-1 round trip (bounded-hold 429 +
   Retry-After, provider pull/stream with gateway-side counting,
   reattach by Idempotency-Key, async job lifecycle, SSE keepalives +
   [DONE], ledger integrity — a provider reporting 999,999 tokens is
   recorded as 7), cross-queue isolation (404) and revocation (401),
   then `kill -9` with one job queued and one in-flight: after reboot,
   queue state, served totals, the ledger, API keys and the revocation
   must be identical, and both unfinished jobs must be FAILED (their
   prompts were never persisted — zero data retention — so they
   cannot be re-served; they are charged nothing, and fresh
   resubmissions complete with exactly one ledger entry each);
   reattaching to a pre-crash completed job answers 410 (its result
   text is gone by design); phase 14 repeats the reboot at a tiny
   snapshot cadence and asserts the snapshot row and event pruning in
   SQL, plus that the restored job's result reads null. Phases
   15-19, Stripe: webhook disabled without the secret (404), a signed
   deposit event provisions a queue end-to-end (key lands in the
   mode-600 operator outbox and works; the queue carries the FOUNDING
   budget), redelivery dedupes, tampered /
   stale / wrong-product / wrong-type events are refused, and
   deposits + dedupe survive `kill -9`. Phases 20-24, OAuth: a full
   GitHub login through the mock provider (302 chain, HttpOnly
   SameSite=Lax cookie, /portal/me), state mismatch and code replay
   are hard 403s, verified-email account linking (unverified never
   links), queue provisioning with an OAuth owner, and a session that
   survives `kill -9` (loaded back from the section-2 tables) until
   logout revokes it. Phase 25, portal: the three pages and the
   stylesheet return 200 from the booted server, the login page links
   the real /auth/* routes, and path escapes get 404. Phases 26-29:
   the no-Idempotency-Key fingerprint path, lease expiry and lease
   extension, and cached-token pricing (claim capped at prompt
   tokens, priced at 10%). Phases 30-35, the PRD fix pass: a
   4-message chat conversation reaches the provider whole and in
   order; a 20,000-token prompt is priced into the job's value; a
   canary string planted in a prompt and its result appears NOWHERE
   in `standby_events`, `standby_snapshots`, or gateway data files
   after a snapshot cycle + restart; `/internal/*` refuses requests
   without the provider secret (401) and serves the stub that carries
   it; a `charge.refunded` webhook revokes the deposit queue's key
   (redelivery deduped, unknown payment intent ignored); and admin
   provisioning pins founding vs standard budgets (28204 vs 35265
   cents). Phases 36-42, the portal API (on the plain server variant
   — the provider-secret gate was already proven in 33-35, and all
   state persists in Postgres across the restart): mock-OAuth login
   into /portal/api/me with credential separation in both
   directions; portal queue creation returning the key once, with an
   honest listing (suffix only, never a full key); a real completion
   moving tokens_served_this_month by exactly the gateway count
   (+7) and the status ticket showing the derived floor (91) with
   burst null until a telemetry heartbeat makes it 813; second-user
   isolation; a viewer membership inserted in SQL surviving a
   restart, the viewer's revoke refused (403), the owner's revoke
   killing the key; session revocation scoped to the owner; and the
   served pages carrying no sample data. Phase 43, the global floor:
   the deposit-provisioned FOUNDING queue and a fresh standard queue
   are both driven into the floor band with real served value
   (kimi-pro burns, so both queues quote the kimi-pro conversion),
   and their portal floor figures must be identical (15) — the
   founding queue no longer shows the 12 of the old per-queue
   derivation — while the status ticket keeps the hero-model 91.
   Phases 44–48, canary/trust: an honest provider earns trust and
   eligibility through a probe round (probes never bill a queue);
   a cache liar is caught by measurement, drained, and keeps
   receiving canaries; a needle failure hard-fails; sustained
   over-claiming is penalized by the cross-check and honest rounds
   restore eligibility; trust scores survive a kill -9 restart.
   Phases 49–54, recurring billing: the admin convert endpoint is
   token-guarded, 404s an unknown deposit, and returns the exact
   subscription parameters (founding price id, deposit-credit
   coupon, the customer recorded from the checkout session); the
   operator tool converts against a fake Stripe API — exactly one
   subscription create across two runs, coupon attached, result
   posted back and readable through the gateway; the portal Plan
   row shows founding / 20000 cents / active / the recorded
   renewal; invoice.paid advances the period (redelivery deduped,
   unknown subscription ignored); invoice.payment_failed flags
   past_due in the portal while the key keeps serving (grace);
   customer.subscription.deleted cancels and revokes the key.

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
`STANDBY_STRIPE_PRICE_FOUNDING` / `STANDBY_STRIPE_PRICE_STANDARD` /
`STANDBY_STRIPE_COUPON_ID` (the recurring-billing parameters the
admin convert endpoint hands to the operator tool; defaults are the
live ids in `config.blood`),
`STANDBY_DATA_DIR` (`./data`, operator outbox),
`STANDBY_PROVIDER_SECRET` (unset = `/internal/*` provider routes are
unauthenticated, local dev only; when set, every provider route
requires the `X-Provider-Secret` header, constant-time compared),
`STANDBY_RESULT_TTL_SECS` (86400, how long a completed job's result
text is kept in memory for reattach before pruning; 0 = drop at
completion), the OAuth variables in
the OAuth section below, and `STANDBY_PORTAL_DIR` (`../portal`).

## Provisioning queues and API keys

There is no seed queue. With `STANDBY_ADMIN_TOKEN` set:

```
curl -X POST localhost:8795/admin/queues \
  -H "Authorization: Bearer $STANDBY_ADMIN_TOKEN" \
  -d '{"id": "acme"}'
# -> 201 {"queue": "acme", "api_key": "sk-standby-<48 hex>", "tier": "standard"}
```

Provisioning takes an optional `"tier": "founding"` — the queue's
budget and maintenance rate are derived from its tier's net revenue
(standard $242.45 → B ≈ $352.65 at ratio 0.55; founding $193.90 →
B ≈ $282.04), so the controller's 0.95×-net worst case holds per
tier. Anything else (or absent) provisions the standard tier.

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
  founding-deposit product), exactly one queue is provisioned — at
  the FOUNDING tier (deposits are the $200/mo cohort; provisioning
  them at the standard budget would break the cohort's solvency
  bound). The session's payment intent is recorded on the deposit.
  The queue id is derived deterministically from the Stripe event id,
  and the queue + deposit record + seen-marker are written as ONE
  durable deposit event in the Postgres event store — so Stripe's
  at-least-once redelivery dedupes even across a `kill -9` restart
  (smoke phases 16-19). The session's customer id is recorded on the
  deposit too — recurring conversion bills that customer (next
  section). Subscription lifecycle events (`invoice.*`,
  `customer.subscription.*`) are handled there; any other event type
  is acknowledged (200) and ignored, as are other products.
- On `charge.refunded` for a recorded deposit's payment intent, the
  deposit is marked refunded and the provisioned queue's key is
  REVOKED (a refunded buyer keeps no live queue), as one durable
  refund event — redelivery dedupes like everything else. A refund
  for an unknown payment intent is acknowledged and ignored
  (unlogged, so a refund that beat its deposit can still match on
  redelivery). Smoke phase 34.
- Delivery of the new API key: appended as one JSON line to
  `<STANDBY_DATA_DIR>/outbox.jsonl`, a file the gateway forces to
  mode 0600 (it refuses to boot if it cannot). This is a DEV delivery
  mechanism until email exists; the key is shown nowhere else.
- `tools/stripe_fixture.py` mints correctly-signed test events
  (deposit / other product / other type) for the smoke test.

Still stubbed on this path: registering the webhook endpoint with
Stripe against a public URL, and email delivery replacing the
outbox.

## Recurring billing

The deposit is one-time; the queue it provisions is a subscription.
This closes PRD-conformance row 15.5 (audit launch-blocker #5).

**Stripe objects (live, Weft account).** Created once, as catalog
objects (no charges):

| Object | ID | Terms |
|---|---|---|
| Product — Standby — Queue (Founding) | `prod_Vv62COFS32zvvB` | metadata `{project: standby, tier: founding}` |
| Price — founding | `price_1UtFqZLCbIzBqriMXar98jbT` | $200.00 USD, recurring monthly |
| Product — Standby — Queue (Standard) | `prod_Vv62Q1K4CAGBir` | metadata `{project: standby, tier: standard}` |
| Price — standard | `price_1UtFqdLCbIzBqriMZkSYSBpy` | $250.00 USD, recurring monthly |
| Coupon — `standby-deposit-50` | `standby-deposit-50` | $50.00 off, duration once — the deposit credit |

The ids also live in `gateway/config.blood` (`STRIPE_PRICE_FOUNDING`,
`STRIPE_PRICE_STANDARD`, `STRIPE_COUPON_DEPOSIT`) and can be
overridden at boot with `STANDBY_STRIPE_PRICE_FOUNDING`,
`STANDBY_STRIPE_PRICE_STANDARD`, `STANDBY_STRIPE_COUPON_ID`. No
tax code is set on the products — the same no-tax choice Lundin made
for the deposit link.

**Conversion: the operator-tool seam.** The gateway holds NO Stripe
API credential — it verifies webhook signatures with the webhook
secret and never calls Stripe. Conversion is therefore two halves:

1. `POST /admin/deposits/{id}/convert` (admin token; `{id}` is the
   deposit's Stripe event id or its queue id) marks the deposit
   conversion-requested — a durable `subreq` event — and returns the
   exact subscription parameters: the recorded customer id (from the
   checkout session) and email, the tier-matching price id, and the
   deposit-credit coupon. If the deposit already has a subscription,
   it returns that instead: converting twice never creates a second
   subscription.
2. `tools/stripe_convert.py` — run by the operator, reading
   `STANDBY_STRIPE_SECRET_KEY` from the environment (never logged,
   never stored) — resolves the customer (recorded customer →
   checkout-session lookup → search by email → create), scans the
   customer's subscriptions for one already tagged
   `metadata[standby_deposit]` (a second idempotency guard, in case
   a run died between creating and posting back), creates the
   subscription on the tier price with the $50 coupon applied to
   the first invoice, and posts the result to
   `POST /admin/deposits/{id}/subscription`, which records
   subscription id, status and current period end on the deposit as
   a durable `substate` event. A post-back naming a different
   subscription than the one recorded is a 409.

The $50 deposit is applied to month one as the one-time coupon
above (a subscription discount on the first invoice) — the
mechanism Stripe supports cleanly for "deposit counts toward the
first month," preferable to a customer balance credit because it is
visible on the invoice the customer sees.

**Lifecycle webhooks.** All handled by `POST /webhooks/stripe`,
idempotent through the same seen-event store as deposits; state
changes are durable `substate` events:

| Event | Effect |
|---|---|
| `invoice.paid` | status → `active`; current period end advances from the invoice's `period_end`; the queue keeps serving |
| `invoice.payment_failed` | status → `past_due` — FLAG ONLY (see grace policy); nothing is revoked |
| `customer.subscription.updated` | status + period end synced verbatim from the subscription object |
| `customer.subscription.deleted` | status → `canceled` AND the queue's key is revoked (the same rule as a refund: a cancelled subscription keeps no live queue) |

An event for a subscription the gateway does not know is
acknowledged (200) and ignored UNLOGGED — not joined to the seen
set — so one that merely beat the operator tool's post-back can
still match when Stripe redelivers it.

**Grace policy.** `past_due` never cuts service in this build: the
queue keeps serving while Stripe's own retry schedule (Smart
Retries) works the failed payment, and recovery arrives as
`invoice.paid` (status returns to `active`). The terminal event is
`customer.subscription.deleted` — which Stripe sends when retries
are exhausted and the subscription is cancelled per the account's
billing settings — and only that revokes. The portal shows
`past_due` from the moment the failure lands, so the state is
visible to the customer and the operator throughout the grace
window; there is no separate dunning surface yet.

**Portal.** `GET /portal/api/queues` carries an additive `plan`
object per queue: `{tier, price_cents, subscription}` where
`subscription` is `{id, status, next_renewal}` from the deposit
record, or null before conversion. The dashboard renders it as the
Plan and Subscription stats on each queue card. `price_cents` is
the product price ($200/$250) — a customer-facing price, not a
budget figure; no budget dollars appear in the portal, per the
standing customer-language rule.

**Checks.** Unit tests pin the store-level lifecycle (convert once,
unknown subscription ignored + unlogged, redelivery no-op, grace,
delete-revokes, full event replay) and the snapshot round-trip of
the subscription fields. Smoke phases 43-48 run the whole path over
HTTP against a fake Stripe API (`tools/fake_stripe.py`) — no live
charges anywhere in the checks.

**What a real first conversion still needs.** An operator run of
`tools/stripe_convert.py` with the live `STANDBY_STRIPE_SECRET_KEY`,
and a customer with a reusable payment method on file in Stripe:
the $50 deposit was collected through a payment-mode Payment Link,
which does not by itself guarantee a saved card for subscription
billing, so a real first subscription may start `incomplete` until
the customer adds a card (Stripe Checkout / the customer portal
handles that). The gateway records whatever status Stripe returns,
verbatim.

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
(phases 20 and 36). Auth is resolved once, before routing, in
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
  the per-model guaranteed floor in tok/s (derivation below).
  `mode: "burst"` for serving queues: the fleet's current delivered
  rate (below), `null` when no live provider reports telemetry.
- **Floor derivation (the honest math).** The controller's floor is
  a VALUE rate, not a token rate: the STANDARD tier's monthly
  budget B ÷ 720 per hour (TRD §2.5 amendments), charged against
  each queue's OWN tier budget (fix pass 1: B ≈ $352.65 standard,
  ≈ $282.04 founding, at ratio 0.55). The rate is GLOBAL — the
  same for every queue, whatever its tier (Jan 1, 2027 amendment):
  a founding queue at the floor draws its smaller budget down
  faster and reaches the maintenance tranche sooner, but the
  guaranteed speed never differs by tier. Converted at a model's
  list price with NO cache assumption — floor_tok/s = (B_std / 720)
  × 1e6 / price / 3600 — that is ≈91 tok/s for the hero model on
  standard AND founding queues alike, and the `/status` ticket
  quotes the same figure. Because metering is weighted
  (Fix D: cached input tokens consume budget at 0.1× weight), the
  RAW tok/s actually delivered at the floor rises with the cache
  hit rate — the displayed figure is therefore the guaranteed
  minimum, and the portal labels it exactly that ("floor ·
  guaranteed"). It is deliberately NOT the ~180 tok/s of the early
  marketing drafts, which assumed a cheaper supply ratio and
  cache-hit economics rolled together.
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
rule; smoke phases 36–42 exercise the whole API over real HTTP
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
  forwards the conversation byte-for-byte (a chat job's serialized
  messages array goes to the backend AS the messages array — no
  re-templating, §4.4 prefix discipline), forwards chunks as they
  arrive (the gateway meters them itself), and completes with the
  backend's usage as advisory data: `reported_tokens` plus
  `cached_tokens`, which the gateway caps at the job's prompt
  tokens and prices at 0.1× (Fix D). When the gateway is configured
  with `STANDBY_PROVIDER_SECRET`, the agent presents it as
  `X-Provider-Secret` on every `/internal/*` call (from its own
  `STANDBY_PROVIDER_SECRET` env var; `gateway_call` is the single
  choke point). Backend death mid-job = abandon, never complete;
  gateway loss = abandon and keep heartbeating.
- `mock_backend.py` stands in for SGLang/vLLM in development: a
  deterministic OpenAI-compatible streaming backend with an explicit
  block prefix-cache model. E2E only.
- Verify: `inference/check.sh` boots Postgres, the real gateway, the
  mock backend, and the agent — the gateway provider-secret-gated
  for the whole run — and asserts the full path end-to-end:
  streaming + non-streaming completions with gateway-side metering;
  cached-token advisory on a repeated prefix, asserted in the
  agent's log AND in the gateway's `cached_tokens_total`; backend
  death mid-job (agent abandons, no charge; the gateway restart
  then FAILS the job under zero-retention recovery, and a fresh
  resubmission completes with exactly one ledger entry); and
  gateway kill -9 (agent reconnects and resumes). A phase-0 unit
  check pins `job_messages` (the Fix C forwarding rule).
- The two protocol gaps found while building it — no provider
  lease expiry (TRD §2.2) and no per-job cached-token field on
  `/complete` (§4.4) — were both closed gateway-side (hardening
  pass, then fix pass 1); `inference/README.md`'s protocol notes
  record the findings and their resolutions, including the ZDR
  recovery change and the provider-secret gate.

## Canary probes & provider trust (TRD §5, §4.4)

The gateway verifies providers by measurement, not by their own
reports. This is the system that makes the landing page's promise
true: "Daily canary checks verify every provider — failures get
deranked."

**Enabling.** Set `STANDBY_CANARY_INTERVAL_SECS` (e.g. `86400` for
the daily cadence the page promises; the smoke test uses `1`).
Default `0` disables the prober entirely — no probes, no gating,
behavior identical to the pre-canary gateway.

**Probe rounds.** Per (provider, model), at most one round per
interval, dispatched through the normal pull protocol with priority
over customer jobs. A round is three probes, advanced one per pull
as the previous completes: (1) a cache send of a fixed ~870-token
synthetic prefix, (2) the same prefix again, (3) a capability
needle — a prompt requiring one exact token (`NDL-<hash of
provider|model|round>`, so each round's needle differs and a canned
answer fails). The gateway stamps dispatch and first-chunk times
itself; a probe's verdict is judged from those measurements plus
the provider's advisory `cached_tokens` claim:

- second send's TTFT ≤ ½ the first's = a measured cache hit → pass;
- claimed hit (≥ ½ the prompt) with no measured hit → **hard fail**
  (the §13.9 lie: the ledger cannot catch it — its claims price
  identically to an honest node's — but the repeat-send probe can);
- no hit and no such claim → fail (the cache is simply off);
- no timing evidence at all → a claim cannot be refuted and passes.

**Trust score.** Per (provider, model), persisted as `trust`
events + snapshot lines (durable fields only; round state is
runtime-only). Starts at `TRUST_START` 0.5 — probationary. Pass
+0.1, fail −0.2, hard fail −0.2 **and** capped at 0.2. At or over
`TRUST_SERVE_MIN` 0.6 a pair may serve customer jobs; below it, the
scheduler skips it for customer work but canary rounds keep flowing
— that is the only path back, and clean rounds (+0.2 per round)
restore eligibility. Constants live in `gateway/config.blood`.
Probe completions also maintain a per-pair perf profile: EWMA
(α 0.3) of measured TTFT and delivered tok/s.

**Where canary cost lands.** Probe jobs live on a reserved system
queue (`__canary__`, created lazily, key hash empty so no client
credential can ever resolve to it). Their completions write **no
ledger entry** and move no queue's served/burn/score: verification
is the gateway's own operating cost (real GPU time on the provider,
at house-fleet scale today), never a charge against a customer's
budget. Probe jobs are runtime-only — never event-logged, never
snapshotted; a restart loses an in-flight round and resumes
probing from the persisted score.

**Cross-check (§4.4, v1 form).** Every real job's raw advisory
`cached_tokens` claim is banked per (provider, model). When a cache
verdict fails and the banked window holds ≥ 3 jobs claiming ≥ 50%
cached in aggregate, the pair takes an extra −0.1
(`TRUST_XCHECK_PENALTY`) and its record is flagged
`cross_check_failed`; the window resets at every cache verdict.

**Surfaces.** `GET /internal/metrics` gains a `trust` array
(provider, model, score, eligible, probe counters, TTFT/tok-s
EWMAs, last verdicts, cross-check flag). `GET /portal/api/status`
gains an additive `trust: {tracked, eligible}` summary (counts
only — no dollars, per the portal's customer-language rule).

**Checks.** Unit tests pin the score arithmetic, the full
cache-verdict matrix, the honest/liar/needle flows at store level,
cross-check firing and non-firing, disabled-mode equivalence, and
both persistence round-trips. Smoke phases 43–47 run the real
gateway against `tools/canary_provider.py` (honest / cache-liar /
needle-fail / behavior-flipping variants): an honest provider earns
eligibility with zero ledger movement from probes; the liar is
hard-failed by measurement, drained from customer traffic, and
still probed; sustained over-claiming takes the cross-check
penalty; recovery restores eligibility; scores survive kill -9.

**v2 remainder.** Logprob/distribution fingerprinting of model
identity (TRD §4.4's stronger form), TTFT-distribution profiling
beyond the EWMA, tool-calling / chat-template conformance probes
(§11 risk 4), and retention probes.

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
