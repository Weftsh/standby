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
  config.blood      controller constants + model/price table (TRD §2.4-2.6)
  core.blood        job store, queues, two-tranche controller, floor-first
                    scheduler, gateway-side metering, ledger + unit tests
  main.blood        async-reactor HTTP layer (client + provider surfaces)
  tools/
    stub_provider.py  canned provider for the smoke test (pull/stream/complete)
    smoke.sh          end-to-end smoke: submit -> pull -> stream -> ledger
    smoke-evidence.log  captured output of the last smoke run
  check.sh          THE verify entry point (see below)
```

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
   score burn/regen
3. `blood build` — produces `gateway/standby_gateway`
4. `tools/smoke.sh` — boots the real server and asserts the round trip:
   bounded-hold 429 + Retry-After, provider pull/stream with gateway-side
   counting, reattach by Idempotency-Key, async job lifecycle, SSE
   keepalives + [DONE], and ledger integrity (a provider reporting
   999,999 tokens is recorded as 7 — the gateway-counted value)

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
per virtual controller hour), `STANDBY_RATIO` (0.55 blended cost ratio).

Milestone-1 seed queue (stub auth — the API key is the credential):
`Authorization: Bearer sk-standby-dev` for queue `dev`.
