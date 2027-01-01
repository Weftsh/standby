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
| `POST /internal/heartbeat` | `{provider_id, models[], telemetry{...}}` every 5s (TRD §3.1: active requests, local queue depth, delivered tok/s EWMA, resident models, backend cache stats when exposed). Advisory — used for dashboards/anomaly detection, never routing truth (§3.2). The gateway currently stores the body opaquely. |
| `POST /internal/pull` | `{provider_id, models[]}` → `200 {job_id, model, queue, prompt, max_tokens}` or `204` when nothing is dispatchable. |
| `POST /internal/jobs/{id}/chunk` | `{text}` per streamed chunk → `{counted_total}`. **The gateway counts tokens itself** from this stream (TRD §2.6); that count is the only one that reaches the ledger. |
| `POST /internal/jobs/{id}/complete` | `{reported_tokens}` — the backend's completion-token count. Advisory/fraud-signal only; a wild mismatch against the gateway count degrades trust, it never changes billing. |
| `GET /internal/metrics` | Gateway snapshot (queues, jobs, ledger entries, providers). |

**Job payload note:** the gateway currently flattens a client request to
a single `prompt` string (its chat handler takes the request's `prompt`
field, else the first `content` in the body). The agent therefore sends
the backend exactly one user message whose content is that prompt,
**byte-for-byte**: no system prompt injected, no re-templating, no
reordering. That discipline is §4.4's — the backend's prefix cache keys
on byte-stable prompts, and mutating them would silently zero the hit
rate that Phase 0 economics rest on.

**Failure semantics:**
- Backend dies mid-job → the agent stops, never completes. Partial
  chunks already forwarded are the gateway's problem to discard, and it
  does — on recovery (below).
- Gateway unreachable mid-job → the agent abandons the job cleanly and
  keeps heartbeating/reconnecting; one bad job never kills the loop.
- Graceful drain: SIGTERM/SIGINT stops pulling, finishes in-flight
  jobs, and heartbeats `draining: true` (TRD §3.1) before exiting.

## Protocol notes — gaps found while building this (2027-01-01)

Reported, not patched (gateway changes are out of this component's
scope):

1. **No lease expiry in the gateway yet.** TRD §2.2/§3 specifies a 30s
   lease, heartbeat-extended, whose expiry returns a job to QUEUED.
   The implemented gateway has no lease timer: a job leased by a
   provider that vanishes stays RUNNING until the gateway restarts, at
   which point its recovery pass (`store_recover`) returns RUNNING jobs
   to QUEUED with partial metering discarded. Consequence for this
   service: a backend crash strands its in-flight job until the next
   gateway restart. The e2e check (phase d) exercises exactly that
   path. A lease timer in the gateway is the fix when it becomes one.
2. **No per-job cached-token field.** TRD §4.4 has providers "report
   cached-token counts per job", but `/internal/jobs/{id}/complete`
   accepts only `reported_tokens`. Until the gateway grows the field,
   this agent reports cached tokens per job in its own structured log
   (`job_complete` lines) and as cumulative aggregates in heartbeat
   telemetry — visible, auditable, just not yet gateway-ingested.
3. **Gateway crash on chat completions without an `Idempotency-Key`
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
   protocol note 2 above) and the advisory `cached_tokens` field on
   `/complete` (TRD §4.4 — protocol note 4 above). This repo's e2e
   client still sends an explicit `Idempotency-Key` on chat calls,
   now as a belt-and-braces choice rather than a workaround.

## Configuration

| Env | Default | Meaning |
|---|---|---|
| `STANDBY_GATEWAY_URL` | `http://127.0.0.1:8795` | Gateway base URL. |
| `STANDBY_BACKEND_URL` | `http://127.0.0.1:30000/v1` | Local backend's OpenAI-compatible base. |
| `STANDBY_PROVIDER_ID` | `provider-0` | Identity in heartbeats/pulls. |
| `STANDBY_MODEL_MAP` | `{"deepseek-flash": "deepseek-v4.1-flash-1214"}` | JSON: gateway model name → backend model id. Launch hero is DeepSeek V4.1 Flash (TRD §9: one hero model on the single launch GPU). |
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
  `cached_tokens: 0`, the second reports the shared prefix as cached
  (advisory telemetry from the agent's log);
- **(d)** the mock backend is killed mid-job (real process death): the
  agent abandons the job, no ledger entry appears, the job stays
  leased; after backend restart + gateway restart (recovery requeue)
  it completes with exactly the clean re-run's token count — partial
  metering provably discarded;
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
