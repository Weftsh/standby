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
  main.blood        async-reactor HTTP layer (client + provider + admin
                    surfaces)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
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
   revocation, recovery-never-double-charges, and the persistence suite
   (f64 round-trip exactness, snapshot round-trip, event replay
   reproducing live state)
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
   cadence to exercise the snapshot path end to end.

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
