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
gateway/          the Standby gateway app (Blood)
  package.blood
  config.blood      controller constants + model/price table (TRD §2.4-2.6),
                    API-key hashing (BLAKE2b-512)
  core.blood        job store, queues, two-tranche controller, floor-first
                    scheduler, gateway-side metering, ledger + unit tests
  persist.blood     durability: append-only event log + snapshots, replay
                    and crash recovery (milestone 2)
  stripe.blood      Stripe webhook signature verification (HMAC-SHA256,
                    RFC 4231 known-answer tests) + event extraction
                    (milestone 3)
  main.blood        async-reactor HTTP layer (client + provider + admin
                    surfaces, Stripe webhook)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
    stripe_fixture.py signed Stripe webhook events for the smoke test
                      (valid + tampered/stale/wrong-product variants)
    smoke.sh          end-to-end smoke: provision -> submit -> pull ->
                      stream -> ledger -> kill -9 -> restart recovery ->
                      stripe webhook provisioning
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
   reproducing live state), and the Stripe suite (RFC 4231 HMAC
   known-answer vectors, signature accept/reject/staleness, field
   extraction, deposit record-once + replay + snapshot round-trip)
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
   cadence to exercise the snapshot path end to end. Phases 15-19 then
   exercise the Stripe webhook over real HTTP (signed fixtures from
   `tools/stripe_fixture.py`): 404 while disabled, one queue + one
   deposit + one 0600 outbox line per valid deposit, redelivery
   deduped, tampered/stale/wrong-secret signatures rejected 400,
   wrong-product and other event types acknowledged-and-ignored, and
   deposit state surviving another `kill -9`.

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
surface disabled), `STANDBY_SNAPSHOT_EVERY` (128 events),
`STANDBY_STRIPE_WEBHOOK_SECRET` (unset = webhook route disabled),
`STANDBY_STRIPE_DEPOSIT_PRODUCT` (default `prod_Vv1006Q5ezbk8u`).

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

## Stripe deposit provisioning (milestone 3)

The landing page sells the $50 founding-queue deposit through a Stripe
Payment Link. When `STANDBY_STRIPE_WEBHOOK_SECRET` is set, the gateway
exposes `POST /webhooks/stripe` and turns a paid deposit into a queue
automatically (without the secret, the route answers 404):

1. **Verify.** The `Stripe-Signature` header is checked with
   HMAC-SHA256 over `<timestamp>.<raw body>` (any matching `v1` value
   authenticates, so secret rotation works), compared in constant
   time, with a 5-minute timestamp tolerance. Bad signature or stale
   timestamp -> `400`, no state change. (`gateway/stripe.blood`; the
   HMAC primitive is stdlib `std.crypto.hmac_sha256`, pinned by RFC
   4231 known-answer tests.)
2. **Filter.** Only `checkout.session.completed` whose payload names
   the deposit product (`STANDBY_STRIPE_DEPOSIT_PRODUCT`, default
   `prod_Vv1006Q5ezbk8u` — matched in session metadata or line-item
   price) provisions anything. Everything else is acknowledged with
   `200` and ignored, so Stripe does not retry it.
3. **Provision + record, idempotently.** One queue is created through
   the same store path as the admin endpoint (queue id derived from
   the Stripe event id), and the deposit is recorded — customer email,
   `amount_total`, currency, the `client_reference_id` angle tag, and
   the raw `custom_fields` checkout answers — as a single persisted
   `deposit` event. Processed event ids are persisted with it, so a
   redelivered event provisions nothing twice and returns `200`
   (`{"duplicate": true}`), even across restarts.

**Key delivery — DEV mechanism.** The one-time plaintext API key is
appended as a JSON line to `<STANDBY_DATA_DIR>/outbox.jsonl`, created
with mode `0600`. That file holds live credentials: read it only as
the operator, deliver the key to the buyer out of band, and treat the
file as secret (it is never part of the repo or the event log; at rest
in the gateway the key is still only its BLAKE2b-512 hash). Email
delivery replaces the outbox in a later milestone.

**Dashboard registration (once the gateway is deployed at a public
HTTPS URL — not done yet):** Stripe Dashboard -> Developers ->
Webhooks -> Add endpoint, URL `https://<gateway host>/webhooks/stripe`,
event `checkout.session.completed`; then reveal the endpoint's
signing secret (`whsec_...`) and set it as
`STANDBY_STRIPE_WEBHOOK_SECRET`. Local development and the smoke test
use `tools/stripe_fixture.py` with a local test secret only — nothing
is registered in the live Stripe account.
