# Standby inference service (Provider #0)

The house serving stack: a standalone inference service that happens to
be Standby's first provider. Per TRD §1 principle #4 it is deployable
and testable **without** the gateway, and integrates with the gateway
through exactly one contract — the provider pull protocol. No shared
database, no gateway internals, no back doors. An external provider
implementing the same protocol is interchangeable with this service.

```
customer ──> gateway (Blood) ──pull protocol──> provider_agent.py ──> SGLang / vLLM ──> GPU
                    ^                                    |
                    └──── chunks (gateway meters) ───────┘
```

## Components

| File | What it is |
|---|---|
| `provider_agent.py` | The provider agent (TRD §3.1). Heartbeats telemetry, pulls jobs only when the backend is healthy and a local slot is free (pull = claim), executes each job as a streaming completion against the local backend, forwards every chunk to the gateway as it arrives, and completes with an advisory token report. Python 3 stdlib only. |
| `mock_backend.py` | Deterministic OpenAI-compatible backend for development on GPU-less machines: word-tokenized canned generation derived from the prompt, an explicit block prefix-cache model (repeat prefixes report cached tokens + lower simulated TTFT), configurable tok/s, and a control endpoint that can kill the process mid-stream. **Dev/test only — never production.** |
| `check.sh` | The verify entry point (see below). |
| `tools/e2e_client.py` | Client-side helper the check drives the gateway with. |

## The protocol contract (as implemented by the gateway today)

| Call | Shape |
|---|---|
| `POST /internal/heartbeat` | `{provider_id, models[], telemetry{...}}` every 5s (TRD §3.1: active requests, local queue depth, delivered tok/s EWMA, resident models, backend cache stats when exposed). Advisory — used for dashboards/anomaly detection, never routing truth (§3.2). The gateway currently stores the body opaquely. All `/internal/*` calls require the `X-Provider-Secret` header when the gateway has `STANDBY_PROVIDER_SECRET` configured (Fix E). |
| `POST /internal/pull` | `{provider_id, models[]}` → `200 {job_id, model, queue, prompt, max_tokens}` or `204` when nothing is dispatchable. Pulling grants a lease (30s default, extended by chunks/heartbeats). |
| `POST /internal/jobs/{id}/chunk` | `{text}` per streamed chunk → `{counted_total}`. **The gateway counts tokens itself** from this stream (TRD §2.6); that count is the only one that reaches the ledger. |
| `POST /internal/jobs/{id}/complete` | `{reported_tokens, cached_tokens}` — the backend's completion-token count and its KV-cache-hit input count. Both advisory: the gateway caps `cached_tokens` at the job's gateway-counted prompt tokens and prices the capped count at 0.1× list (Fix D); `reported_tokens` is a fraud signal only. Neither changes the gateway-counted metering. |
| `GET /internal/metrics` | Gateway snapshot (queues, jobs, ledger entries, providers, cached-token totals). |

**Job payload note:** for chat completions the gateway serializes the
client's FULL messages array (Fix C) into the job's `prompt` field —
`[{"role": ..., "content": ...}, ...]`, byte-faithful and in order;
async `/v1/jobs` submissions carry a raw prompt string there instead.
The agent forwards a serialized array to the backend **as** the
messages array, and a raw prompt as one user message: no system
prompt injected, no re-templating, no reordering. That discipline is
§4.4's — the backend's prefix cache keys on byte-stable prompts, and
mutating them would silently zero the hit rate that Phase 0 economics
rest on.

**Failure semantics:**
- Backend dies mid-job → the agent stops, never completes. Partial
  chunks already forwarded are discarded by the gateway: the job's
  lease expires and it returns to QUEUED uncharged — or, if the
  gateway restarts first, ZDR recovery FAILS it uncharged (protocol
  note 3). The client resubmits as a fresh job.
- Gateway unreachable mid-job → the agent abandons the job cleanly and
  keeps heartbeating/reconnecting; one bad job never kills the loop.
- Graceful drain: SIGTERM/SIGINT stops pulling, finishes in-flight
  jobs, and heartbeats `draining: true` (TRD §3.1) before exiting.

## Protocol notes — gaps found while building this, and their resolutions

Originally reported 2027-01-01 (gateway changes were out of this
component's scope); all three were fixed gateway-side the same day,
and fix pass 1 changed two more pieces of protocol reality. Current
state:

1. **Leases exist (gateway hardening).** A pulled job carries a 30s
   lease by default (`STANDBY_LEASE_SECS`), extended by chunk posts
   and by heartbeats from the lease holder. On expiry the job returns
   to QUEUED with partial metering discarded — a vanished provider's
   job is reclaimed without a gateway restart (gateway smoke phases
   27–28). This agent's obligation is unchanged: keep heartbeating
   and streaming, or lose the job.
2. **`cached_tokens` is a first-class field on `/complete`
   (hardening + fix pass 1 Fix D).** The gateway caps the advisory
   claim at the job's gateway-counted prompt_tokens and prices the
   capped count at 0.1× list in the job's weighted value; totals are
   exposed in `/internal/metrics` (`cached_tokens_total`,
   `cached_tokens_by_queue`). This agent sends the backend's
   cache-usage figure on every completion (0 when the backend
   reported none) — integration 2 caught it logging the number
   without sending it; e2e phase (c) now asserts the gateway-side
   total too.
3. **Recovery FAILS unfinished jobs — by design (fix pass 1, ZDR).**
   Prompts and results are never persisted (events/snapshots carry
   hashes + counts only), so after a gateway restart any job that was
   not DONE is marked FAILED and charged nothing; reattaching to a
   completed job whose result TTL has passed returns 410. The client
   retries as a fresh submission. E2E phase (d) asserts exactly this:
   backend death → abandon → gateway restart → job `failed`,
   uncharged → fresh resubmission completes, charged once.
4. **Chat jobs carry the full conversation (fix pass 1, Fix C).**
   The pull payload's `prompt` field holds the gateway's canonical
   serialization of the client's whole messages array for chat
   completions (`[{"role": ..., "content": ...}, ...]`), or a raw
   prompt string for async submissions. This agent forwards a
   serialized array to the backend AS the messages array
   (`job_messages` in provider_agent.py) — wrapping it in a single
   user message again broke e2e phase (a) on the first merged run;
   a unit check in check.sh phase 0 pins the behavior.
5. **`/internal/*` is secret-gated when configured (fix pass 1,
   Fix E).** With `STANDBY_PROVIDER_SECRET` set on the gateway,
   heartbeat/pull/chunk/complete/metrics all require the
   `X-Provider-Secret` header. This agent sends it from its own
   `STANDBY_PROVIDER_SECRET` env var on every gateway call
   (`gateway_call` is the single choke point). The e2e runs fully
   gated, so a header regression fails phase 1.
6. **Gateway crash on chat completions without an `Idempotency-Key`
   header — FOUND by this component's e2e check (phase b) on
   2027-01-01, FIXED the same day on main (feat/gateway-hardening).**
   When the header was absent, the gateway computed a request
   fingerprint (`fingerprint()` in `gateway/main.blood`) — an FNV-1a
   hash whose multiply must wrap, but Blood traps on integer
   overflow, and the whole reactor died on a single ordinary request.
   Stock OpenAI clients do not send `Idempotency-Key`, so the first
   real customer request would have taken the gateway down. (The
   gateway smoke missed it because every smoke chat call sent an
   explicit key.) The fix: `@overflow(wrap)` on `fingerprint()` and
   the offset-basis constant corrected to FNV-1a-64's
   `14695981039346656037`; regression coverage is gateway unit tests
   pinning independent FNV-1a vectors plus smoke phase 26 (no-key
   streaming + non-streaming completions and fingerprint reattach).
   The same hardening pass added provider lease expiry (TRD §2.2 —
   protocol note 1 above) and the advisory `cached_tokens` field on
   `/complete` (TRD §4.4 — protocol note 2 above). This repo's e2e
   client still sends an explicit `Idempotency-Key` on chat calls,
   now as a belt-and-braces choice rather than a workaround.

## Configuration

| Env | Default | Meaning |
|---|---|---|
| `STANDBY_GATEWAY_URL` | `http://127.0.0.1:8795` | Gateway base URL. |
| `STANDBY_BACKEND_URL` | `http://127.0.0.1:30000/v1` | Local backend's OpenAI-compatible base. |
| `STANDBY_PROVIDER_ID` | `provider-0` | Identity in heartbeats/pulls. |
| `STANDBY_MODEL_MAP` | `{"deepseek-flash": "deepseek-v4.1-flash-1214"}` | JSON: gateway model name → backend model id. Launch hero is DeepSeek V4.1 Flash (TRD §9: one hero model on the single launch GPU). |
| `STANDBY_PROVIDER_SECRET` | _(unset)_ | Shared secret for the gateway's `/internal/*` gate (Fix E): sent as `X-Provider-Secret` on every gateway call when set. Must match the gateway's value. |
| `STANDBY_HEARTBEAT_SECS` | `5` | Heartbeat interval (TRD §3.1). |
| `STANDBY_MAX_CONCURRENCY` | `2` | Local admission slots; the agent pulls only into a free slot. |
| `STANDBY_POLL_SECS` | `0.5` | Idle delay between empty pulls. |
| `STANDBY_LOG_HEARTBEATS` | `1` | `0` silences per-heartbeat log lines. |

## Verifying: `inference/check.sh`

The definition of done for this component. It boots local Postgres, the
real gateway (built from `../gateway`), the mock backend, and this
agent, then asserts end-to-end over real HTTP:

- **(a)** a streaming chat completion completes through the full path;
  the assembled text equals the backend's deterministic output, and the
  gateway ledger gains exactly one gateway-metered entry;
- **(b)** a non-streaming completion completes, content equal, and
  `usage.completion_tokens` equals the gateway's own word count;
- **(c)** two jobs sharing a 200-token prefix: the first reports
  `cached_tokens: 0`, the second reports the shared prefix as cached —
  asserted in the agent's log AND in the gateway's
  `cached_tokens_total` (the claim is sent on `/complete`);
- **(d)** the mock backend is killed mid-job (real process death): the
  agent abandons the job, no ledger entry appears, the job stays
  leased; after backend restart + gateway restart, ZDR recovery has
  FAILED the job (uncharged, zero value), and a fresh resubmission
  completes with exactly the clean run's token count — exactly one
  ledger entry across the whole sequence;
- **(e)** the gateway is killed `-9` and restarted: the agent
  reconnects by itself and a fresh job completes.

## Deploying on the GPU droplet

Launch shape (TRD §9): a single DigitalOcean GPU droplet (H100-class),
one hero model, dedicated rental so the KV cache stays warm —
scale-to-zero is disfavored precisely because it destroys the cache the
margin rests on (§4.4).

Serving stack: **SGLang preferred** (RadixAttention prefix caching is a
conformance requirement, not an option — §4.4), vLLM with automatic
prefix caching as the fallback. Documented launch command for the hero
model (do not run this on a GPU-less box; it is the droplet recipe):

```bash
# SGLang — DeepSeek V4.1 Flash (1214), prefix caching on (RadixAttention
# is on by default; do NOT pass --disable-radix-cache).
python3 -m sglang.launch_server \
  --model-path deepseek-ai/DeepSeek-V4.1-Flash-1214 \
  --host 127.0.0.1 --port 30000 \
  --tp-size 1 \
  --context-length 131072 \
  --mem-fraction-static 0.90
# vLLM equivalent:  vllm serve deepseek-ai/DeepSeek-V4.1-Flash-1214 \
#   --host 127.0.0.1 --port 30000 --enable-prefix-caching \
#   --max-model-len 131072
```

Then the agent beside it:

```bash
STANDBY_GATEWAY_URL=https://api.onstandby.dev \
STANDBY_BACKEND_URL=http://127.0.0.1:30000/v1 \
STANDBY_PROVIDER_ID=provider-0-do-h100-1 \
python3 inference/provider_agent.py
```

Notes that matter on the box:

- **Bind the backend to localhost.** The agent is its only customer;
  the pull protocol is the only externally reachable surface.
- **Snapshot the configured droplet** once the stack is built (TRD §9):
  with one GPU there is no failover, so a dead node recovers by
  re-imaging from the snapshot instead of rebuilding — and while it is
  down, jobs simply wait server-side (§2.7); waits grow, nothing fails.
- **Warm pool / scale-down:** keep the node up to keep the cache warm.
  If the node must be released, drain first (SIGTERM the agent; let
  sessions finish) — scale-down drains sessions before releasing a
  node, never the reverse (§4.4 tiered KV residency).
- **Cache stats:** SGLang/vLLM expose prefix-cache counters on
  `/metrics`; the agent reads them best-effort into heartbeat
  telemetry. The per-request truth is the `usage` block
  (`prompt_tokens_details.cached_tokens`), which the agent logs per job.
