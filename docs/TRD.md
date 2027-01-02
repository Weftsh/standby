# TRD — Queue-Based Unlimited Inference Gateway
**Version:** 0.2 — consolidated Jan 1, 2027 (v0.1 Dec 31, 2026; v0.2 folds in all Dec 31 spike results §13, the §2.5 solvency amendment, the §9/§11 supply revision, and the §10 build notes)
**Companion:** PRD.md (same directory)
**Status:** Concept / pre-MVP — design complete, spike-validated, launch held at Lundin's direction (Dec 31, 2026)

---

## 1. Architecture Overview

```
Customers (OpenCode / Claude Code / Codex / custom agents)
        │  OpenAI-compatible API, per-queue API key
        ▼
┌──────────────────────────────────────────────┐
│ GATEWAY                                      │
│  Auth (queue key → queue, account)           │
│  Admission (concurrency cap, job validation) │
│  Metering (token counting, weighted value)   │
│  Job Store (central queue, Postgres/Redis)   │
│  Scheduler (priority, fairness, routing)     │
└──────────────────────────────────────────────┘
        ▲  providers PULL jobs (long-poll / gRPC stream)
        │
┌───────────────┬───────────────┬───────────────┐
│ Provider #0   │ House Fleet   │ External      │
│ Fireworks     │ SGLang/vLLM   │ Providers     │
│ Flex adapter  │ on rented     │ (v2) provider │
│ (serverless)  │ GPUs          │ agent         │
└───────────────┴───────────────┴───────────────┘
```

**Design principle #1: pull, never push.** Providers poll/stream the gateway for jobs matching their registered models. A provider's true capacity is *revealed by pulling* — claimed capacity is never trusted for routing (§5).

**Design principle #2: the gateway meters everything itself.** Token counts, timing, and errors are measured gateway-side from the streamed response. Provider-reported usage is advisory only and never used for billing or payouts.

**Design principle #3: degradation is a feature.** When supply < demand, jobs wait; nothing is rejected for "quota." Timeouts, retries, and preemption are first-class states, not errors.

**Design principle #4: inference is its own service (added Jan 1, 2027, Lundin's direction).** The serving stack — model registry, residency/loading, the inference runtime — is a standalone service with its own API, deployable and testable without the gateway. It integrates with the unlimited (gateway) service through exactly one contract: the provider pull protocol (§3) — job pull, heartbeat telemetry, streamed responses the gateway meters itself, canary exposure. No shared database, no internal back doors, no gateway-linked serving code. Consequences we want: the house inference service is a drop-in provider (an external provider implementing the same protocol is interchangeable with it); it can be developed, load-tested, and even sold separately; and the gateway can never accrete serving concerns. The one cross-boundary data feed is *demand signal*: the gateway publishes upcoming queued demand by model, and the inference service subscribes to it for prefetch (§4.3) — data, not control.

## 2. Core Components

### 2.1 API Gateway
- Endpoints: `POST /v1/chat/completions` (stream + non-stream), `GET /v1/models`, `GET /v1/queue/status` (position, priority score, current network burst estimate).
- OpenAI-compatible request/response schema; extra gateway fields namespaced (`standby: {max_wait_ms, preemptible_ok, min_provider_trust}`).
- Auth: API key → queue. Keys are rotatable, scopeable per queue, and multiple keys per queue share the queue's caps (this is intentional — see PRD §4 anti-sharing design).
- Admission control: reject only on (a) invalid key, (b) queue concurrency cap exceeded for *interactive-class* jobs, (c) malformed/oversize context (> provider max for requested model). Background jobs are queued, not rejected.
- Streaming: SSE passthrough with gateway-generated keepalive comments while a job waits in queue (prevents client/proxy timeouts); token stream begins when a provider starts generation.

### 2.2 Job Store & Lifecycle
Job states: `QUEUED → LEASED → RUNNING → (PREEMPTED → QUEUED) → COMPLETED | FAILED | EXPIRED | CANCELLED`.
- Job record: id, queue_id, model, messages hash (content stored encrypted, TTL'd, ZDR default = metadata only after completion), params, weighted-value estimate, priority snapshot, lease info, attempt count.
- **Leases:** when a provider pulls a job it receives a lease (default 30s, heartbeat-extended). Lease expiry without heartbeat → job returns to QUEUED, attempt++ — this is how vanishing providers and preemption are handled uniformly.
- **Idempotency:** client may supply `Idempotency-Key`; retries return the same job. Generation is at-least-once at the job level; clients that need exactly-once visible output should consume the first completed stream (gateway suppresses duplicate completions).
- **Max wait / expiry:** jobs carry `max_wait_ms` (default: none for background class); expired jobs return a clear `job_expired` with queue stats so agents can resubmit or escalate to the customer's flagship model.

### 2.3 Scheduler
Inputs per scheduling decision:
- Job: queue priority score, wait time (aging), model, context size, estimated output length, class (background default).
- Provider: pulled/available slots, models, trust score, recent delivered tok/s, TTFT p95, error rate, reserve status, region/ZDR flags.

Rules:
1. **Fairness across queues:** schedule by *effective priority* = queue priority score × aging boost. No queue may starve another below floor share while it has waiting jobs.
2. **Floor guarantee:** each queue with waiting jobs is guaranteed its floor throughput share of network capacity before burst allocation. *(Implementation finding, Jan 1, 2027, §13.6: floor service must be measured as a deficit over a trailing window — instantaneous per-interval measurement is too noisy to enforce anything — and deficit ties must break by least-served-first (max-min), or the scheduler degenerates to submit order under overload.)*
3. **Burst allocation:** leftover capacity is allocated proportional to priority scores.
4. **Provider selection:** among providers that pulled capacity for the model: lowest current utilization → highest trust → best recent TTFT. Weighted by *delivered* performance (§5), not declarations.
5. **Anti-gaming:** priority regeneration is time-based, not payment-based within a cycle; creating additional accounts to farm priority is handled at billing identity level (one account per payment instrument fingerprint gets full regeneration rates; linked accounts share a regeneration pool — flag for review, don't auto-ban).

### 2.4 Priority Score (per queue)
- Range 0–100. Starts at 100.
- **Burn:** decreases proportional to weighted value served, at a rate tuned so a "medium" user (PRD §8) ends a typical day at ~40–60.
- **Regeneration:** +X points/hour of wall time (tuned in load testing; initial target: full recovery in ~20–24h of rest).
- **Effect:** score maps to (a) scheduling weight, (b) burst share, (c) at score <10, floor-only service. Floor is never zero — a resting overnight recovers meaningful priority, which matches the target workflow (bursts of agent work, then rest). **Note (Dec 31, 2026):** floor service draws against the solvent budget B like everything else, and past B the queue drops to the maintenance floor — see the §2.5 amendment. Score governs experience, not solvency.
- All parameters are server-side config, versioned, and published to customers (fairness is marketing).

### 2.5 Solvency Controller (the throttle is the business model)
The priority system in §2.3–2.4 is operated as a **closed-loop controller**, not a set of static limits. Its job: guarantee that no queue, cohort, or month can cost more to serve than its revenue, while never hard-cutting anyone off. Degradation is always speed, never denial.

1. **Weighted pricing of priority.** Priority burn is proportional to *weighted value served* (§2.6), never to requests or raw tokens. An expensive model burns score proportionally faster (e.g. Kimi-class ≈ 25× DeepSeek Flash per token). Customers may spend their score on any model; the score is the budget.
2. **Solvent served-value budget (per queue, per month).** Each queue has a solvent budget B = (net revenue per queue × safety factor) ÷ current blended supply cost ratio. Worked example (Phase 0, Flex-only @ ~55% ratio, 80% safety factor): at the $250 standard price, B ≈ ($242.45 × 0.80) ÷ 0.55 ≈ **$353 of list value**, operating target **$250–300**; at the $200 founding price, B ≈ $282, operating target $200–250 (see PHASE0-MODEL.md). B is recomputed whenever the measured cost ratio moves; Phase 1/2 supply (house fleet, idle marketplace capacity at ~15–35% ratios) raises B automatically — the product gets faster as supply gets cheaper, with no pricing change.
3. **Burn pacing.** The controller tracks each queue against a linear monthly pace curve (by day N, expected cumulative served ≈ B × N/30). Ahead of pace → regeneration slows and scheduling weight decays toward floor. Behind pace → full burst access. This prevents both mid-month cost blowouts and end-of-month cliffs.
4. **Floor is inviolable.** Regardless of score or pace, every queue receives its floor throughput share (§2.3 rule 2). Floor × 30 days × cost ratio is the queue's absolute worst-case cost, and floor parameters must be set so that worst case ≤ net revenue. This inequality is the solvency invariant; it is checked in config review and monitored in production.
5. **Global difficulty adjustment.** If the network-wide blended cost ratio rises materially (spot capacity dries up, model mix shifts expensive, wholesale repricing), regeneration rates adjust down slightly *for all queues* (published, versioned, announced on the status page) rather than letting one cohort consume the loss. Adjustments are small, bounded (max ±20% per adjustment, at most weekly), and reversible.
6. **Safety margin.** All targets are set at **80% of the theoretical ceiling**, reserving 20% for metering error, failed-job retries, preemption waste, and output-heavier-than-modeled traffic.
7. **Observability.** Per-queue: score, pace deviation, served value vs. B. Network: blended cost ratio (1h/24h/7d), aggregate served vs. aggregate solvent budget, floor-worst-case exposure vs. revenue. Alerts fire on pace deviation >25% at cohort level or cost-ratio drift >10 points in 24h (see §7).

> **Amendment — Dec 31, 2026, from the solvency simulation (§13.5). The controller as written above does NOT hold: a faithful simulation breaches the invariant on the baseline founding cohort, not just under attack. Points 3–4 are amended as follows; points 1, 2, 5, 6, 7 stand.**
>
> **What broke.** Pacing and score decay degrade a queue *toward the floor* — but floor service itself was uncapped and unbudgeted. A queue parked at the 180 tok/s floor 24/7 serves ~$700/mo of DeepSeek list value (~$4,200 on a Kimi-class mix), i.e. 2–12× B, at a cost of $385–$2,300 against $242 of net revenue. No tuning of burn/regen rates can fix this: at floor rates, burn and regen are the same order of magnitude, and the floor was defined as outside the budget. Separately, the marketed absolute floor (180 tok/s) is only affordable 24/7 in the cheapest corner of the mix/ratio grid (see §13.5 static table: at ratio 0.55 the affordable 24/7 floor is 113 tok/s DeepSeek, 57 blended, 19 Kimi-class).
>
> **The fix — two-tranche budget, value-denominated floor.**
> 1. **All service draws against B.** Burst *and* floor. The floor is inviolable *within* B: while budget remains, score and pace can never push a queue below floor rate. Burn/regen/pace are thereby demoted from the solvency mechanism to the *experience* layer — they shape how B is spent (burst now vs. floor later), never how much is spent.
> 2. **The floor is a value rate, not a tok/s.** Floor rate = B ÷ 720h of list value per hour (≈$0.49/hr at the $250 price on Flex), converted to tok/s per model at serve time. That is ~180 tok/s on DeepSeek Flash and ~30 tok/s on Kimi-class — publish per-model floors; market the DeepSeek number. A value-denominated floor is mix-proof by construction.
> 3. **Maintenance tranche.** When B is exhausted, the queue drops to a maintenance floor — a small value rate sized so maintenance × 720h × worst-case ratio ≤ 15% of net revenue (≈$0.067/hr at $250; ~12 tok/s DeepSeek, ~2 tok/s Kimi-class). Slow, but never zero and never a denial: the "degradation is speed, never denial" promise survives intact.
> 4. **Provable worst case.** Max monthly cost per queue = B × ratio + maintenance × 720h × worst ratio = 0.80 × net + 0.15 × net = **0.95 × net revenue**, by construction, for any demand pattern and any model mix. Solvency becomes arithmetic, not tuning.
>
> **Sim validation of the fix (§13.5):** worst-queue cost ≤ net revenue in every scenario including all-factory adverse selection and the Kimi-mix attack; the baseline cohort is ~break-even at 12 queues and +$351/mo at 25 all-factory queues; cheaper Phase 1 supply raises B and served value exactly as designed ($370 → $653 per active queue at ratio 0.30). One honest caveat the sim surfaces: if *every* queue maxes its budget every month, per-queue contribution is only ~$23–34, so covering $500 fixed costs needs ~15–25 queues rather than the ~5 that average-usage math suggests. Per-queue solvency is guaranteed; fixed-cost coverage is a scale question.

> **Amendment — Jan 1, 2027 (global floor rate; Lundin-approved).** The Dec 31 amendment set the floor rate from the queue's OWN budget (B ÷ 720h). Once per-tier budgets landed (founding B ≈ $282 vs standard B ≈ $353 at ratio 0.55), that made the guaranteed floor tier-dependent — ≈91 tok/s on the hero model for standard queues, ≈73 for founding — while the product promises a single 90 tok/s guaranteed floor to everyone, and every depositor in the founding cohort was on the smaller figure. **The floor RATE is now global: standard-tier B ÷ 720h, converted per model at list price, identical for every queue regardless of tier.** Budgets and maintenance rates remain per-tier: the floor is an entitlement *rate* drawn against the queue's own B, so a founding queue parked at the floor draws its smaller budget down faster and reaches the maintenance tranche sooner — what differs by tier is how long the wallet lasts, never the guaranteed speed. The provable worst case is untouched (0.80 × net + 0.15 × net = 0.95 × net, per tier): dispatch is still gated on the queue's own budget + maintenance bucket (the tranche gate), and the floor rate only *orders* service — it never authorizes spend beyond the tranches.

### 2.6 Metering & Weighted Value
- Gateway tokenizes with the model's own tokenizer (per model family) on request and streamed response. Counts: input, cached-input (as reported by provider *and* sanity-checked), output.
- **Weighted value** = Σ tokens_class × list_price(model, class). List-price table is versioned config, sourced from public provider pricing, updated on change with an audit log.
- Metering records are the single source of truth for: customer usage displays, provider payout computation, dilution monitoring.
- Discrepancy rule: if provider-reported tokens differ from gateway-counted by >2% sustained, provider trust drops and the discrepancy is logged for payout review.

### 2.7 Connection & Timeout Model (drop-in without hanging connections)
Core rule: **a job's life is independent of any HTTP connection.** The job lives server-side in the Job Store (§2.2); a connection is only a temporary view onto it. No queue wait is ever implemented as "hold one request open forever."

1. **Streaming hold with keepalives (default, drop-in):** for `stream: true` requests, the gateway immediately flushes response headers and sends SSE comment keepalives every 10–15s (ignored by OpenAI-compatible SDKs, resets proxy/LB idle timers), plus optional namespaced queue-status events. Coding harnesses already tolerate multi-minute streaming generations; the risk is time-to-first-token watchdogs, which the immediate header flush + keepalive stream addresses for the common harnesses (OpenCode, Claude Code, Codex — to be verified per harness in MVP testing).
2. **Bounded hold + retry-reattach:** a single connection is held at most ~240s while queued. If the job hasn't started, the gateway returns `429` with `Retry-After` set to the estimated wait. Standard SDK retry logic (OpenAI SDK and most harness HTTP layers retry 429/5xx with backoff) resubmits — and the resubmission **reattaches to the same server-side job** via idempotency key / request fingerprint, preserving queue position and priority. The customer experiences one long wait; the network sees a series of short connections.
3. **Async mode (recommended for background agents):** `POST /v1/jobs` returns `202` + job id immediately; the client disconnects and either polls `GET /v1/jobs/{id}` or receives a webhook on completion. Zero held connections.
4. **Local sidecar proxy (the timeout-proof option):** a tiny customer-side proxy presents a localhost OpenAI-compatible endpoint to the harness and speaks async/polling to the gateway upstream. The harness sees a local endpoint with local latency characteristics; all queue waiting happens between sidecar and gateway in short, retryable requests. This is the recommended integration for harnesses with aggressive TTFT timeouts.
5. **Capacity math for held connections (measured, §13.3–13.4):** a held waiting connection costs **~29KB in Go** (goroutine per connection) or **~8.1KB in Blood built as an async reactor** (single-threaded `std.sys.Poll` loop, one state machine per connection). Both held 3,000 concurrent queued connections in spike testing with zero errors; ~10k per node is ~300MB (Go) or ~83MB (Blood async). The binding constraints are load-balancer idle timeouts (solved by keepalives, §13.1) and client watchdogs (solved by 2–4), not server memory. Design target: the *majority* of queued wait time should be spent in modes 2–4, not mode 1. **Blood warning:** a worker-task-per-connection design in Blood caps at ~`max(256, 16×CPUs) − 2` concurrent connections (its task-pool carrier limit — 253 measured on a 1.5-CPU VM). If the gateway is built in Blood, the connection layer MUST be the async reactor pattern, not forked workers.

## 3. Provider System

### 3.1 Provider Agent (the thing providers run)
Lightweight open-source agent (container or binary):
- Registers: provider id, models + versions + precision (e.g. FP8/BF16), max concurrency, availability schedule, reserve %, region, ZDR attestation.
- Maintains a persistent pull connection (gRPC stream or long-poll HTTPS) per model pool.
- Heartbeat every 5s: active requests, local queue depth, GPU util, KV-cache occupancy, current tok/s. Heartbeat is *advisory* — used for dashboards and anomaly detection, not routing truth.
- Local admission: agent only pulls when a real slot is free (respecting its reserve). Pull = claim.
- Graceful drain: agent can signal `draining` (finishes RUNNING jobs, stops pulling) — the normal way a provider reclaims capacity for its own customers. Preemption mid-job is allowed but scored (frequent mid-job preemption lowers trust; drain-based exit is free).

### 3.2 Capacity Model (how we "know" open capacity)
Three layers, in increasing order of trust:
1. **Declared** — registration data. Used only for eligibility (does this provider serve this model at all).
2. **Heartbeat** — current utilization estimate. Used for tie-breaking and ops visibility.
3. **Revealed (authoritative)** — pull behavior + delivered performance. Effective capacity score = EWMA of delivered tok/s and completed-job rate over trailing 15m / 24h windows. Routing weights and payout eligibility use this layer.
Open slots for routing = number of outstanding pull requests from that provider's agent. If they don't pull, they don't get traffic. Stale pull requests expire in 10s.

### 3.3 Payout Engine
- Monthly run: for each queue, pool = $175 × active queue-months (prorated for partial months per published policy).
- For each queue: each provider's share = (weighted value served for that queue) / (total weighted value served for that queue). Payout = share × pool.
- Gateway-side metering only. Minimum payout threshold (e.g. $25) with rollover. Payout report per provider: per-model weighted value, blended % of list achieved, job counts, trust events.
- **Floor monitor (continuous):** trailing 7-day blended payout % per model; if <15% of list, alert + provider auto-pause right engages (they stop pulling; queue wait rises; pricing/priority committee reviews heavy-queue squeeze per PRD §8).

## 4. House Supply (Bootstrap) — Technical

### 4.1 Provider #0: Fireworks adapter
> **Superseded as the launch supply (Dec 31, 2026):** Fireworks' standard terms bar reselling the service (§11 risk 2), so Provider #0 at launch is **our own SGLang/vLLM deployment on serverless GPU** (RunPod Serverless / Modal / Vast-class) — same internal-provider shape, our own serving stack instead of an adapter. This Fireworks adapter remains the design for the *optional* signed-agreement upgrade path; the Flex pricing notes below still govern any traffic Fireworks agrees to carry.
- Internal provider implemented as a gateway-side adapter (no external agent) speaking Fireworks serverless API.
- Default mode: **Flex** for background jobs (DeepSeek V4.1 Flash 1214 Flex: $0.075/1M uncached input, $0 cached input, $0.60/1M output; ~100 tok/s class, never preempted once running). Standard mode reserved for jobs whose `max_wait_ms` is short.
- Spot/Flex-Spot: cheaper (down to $0.0375 in / $0 out .30) but Spot requires Tier 3 ($500 spend history) and may 429 — treat as opportunistic capacity only, never sole supply.
- Adapter presents as a normal provider in scheduler terms (capacity = configured concurrency budget; cost model attached for house-margin reporting).
- Additional wholesale adapters (same pattern, Phase 1+): Together, DeepSeek direct (off-peak windows), OpenRouter cheap routes. Each is a "provider" with a cost model, enabling per-job cheapest-eligible routing *within* the house supply.

### 4.2 House Fleet (Phase 1)
- Rented H100-class GPUs (Vast/RunPod-class marketplaces, target $1.50–2.50/GPU-hr all-in) running **SGLang** (preferred for MoE + radix caching) or vLLM, serving DeepSeek V4.1 Flash first.
- Fleet nodes run the *standard provider agent* — identical code path to external providers, same canary exposure, same metering. (Dogfooding is a hard requirement: if our own fleet can't pass verification, verification is wrong or the fleet is.)
- Autoscaling policy: baseline fleet sized to trailing 7-day *floor* demand; bursts spill to Provider #0. Rent hourly, shed fast — fleet follows demand, never leads it by >1 week of growth.
- Unit economics tracked per node: tokens served, weighted value, pool payout earned, rent+bandwidth cost → margin per node per day, reviewed weekly. Kill criterion: node class that can't beat Flex unit cost by ≥30% at observed utilization after 30 days gets dropped.

### 4.3 Inference service — residency & fast loading (added Jan 1, 2027)
Per principle #4 (§1), the house serving stack is a standalone **inference service**; this section is its loading design. Because we are our own first provider, every model swap on a house node is dead time billed to us — and the research consensus is that weight loading dominates cold start (50–79% in stock vLLM, up to 96% once other overheads are optimized — Poppins, Dec 2026).

- **Tiered residency.** Weights live in tiers — GPU HBM → host DRAM (page cache / pinned staging) → local NVMe → network object storage — and the loader's job is to keep the working set as high in the tiers as possible. Measured on our bench (§13.7): a resident 2 GiB weights file walks at 4–8 GiB/s; the same file cold off this VM's disk runs at the ~50 MiB/s device ceiling. Residency beats loading speed by ~100×; loading speed is what you optimize for the swaps residency can't avoid.
- **Fast loader (for unavoidable swaps).** mmap the safetensors shards + parallel range fault-in across the task pool + `WillNeed` advise at swap decision time, so prefetch overlaps teardown of the outgoing model. DeepSeek's 3FS safetensors benchmark is the reference: parallel user-space I/O beat single-stream mmap 2.1–2.4× (2,552–2,848 vs 1,192 MiB/s on a 4 GiB file). Blood has all required primitives (§13.7); the loader lives inside the inference service, not the gateway.
- **Queue-aware prefetch — our structural edge.** A serverless platform guesses which model to pre-warm; our gateway *knows*: the inference service subscribes to the gateway's demand signal (queued jobs by model, §1 principle #4) and prefetches the next model's weights while the current model is still generating. Prefetch priority = queued weighted value by model ÷ swap cost. A swap should be rare and mostly pre-paid.
- **Residency policy.** The hottest model (by trailing queued demand) stays resident; additional models are held in DRAM tier while capacity allows; eviction is LRU weighted by demand signal, never evicting a model with queued jobs. Session/cache affinity (§11 risk 1) composes with this: a node that already holds a session's KV cache and model is the cheapest target for its next turn.
- **Checkpoint format (later optimization, not MVP).** Page-aligned, load-optimized shard layout (ServerlessLLM/Poppins direction) and split-plane compression (~1.48× fewer bytes moved) are compatible upgrades once the basic loader is measured on real GPU nodes; they change the file format, not the service boundary.

### 4.4 KV / prefix caching — the Phase 0 margin lever (added Jan 1, 2027)
Lundin's call, and the economics back it: **caching is what makes Phase 0 work.** Agent traffic is the most cache-friendly workload that exists — every turn of a session resends the system prompt, tool definitions, and the entire growing history, then appends a little. DeepSeek reports ~95–97.6% KV-cache hit rates on its own agent-class traffic (3FS KVCache instance, §13.7 research). A cached input token costs roughly a tenth of a fresh prefill (DeepSeek's published cache-hit price is 10% of cache-miss) and, on our own GPUs, skips prefill compute almost entirely. Every point of hit rate is therefore both margin (house supply cost) and product (time-to-first-token is mostly prefill; a warm turn *feels* instant). Design:

- **Engine settings (house inference service).** Prefix caching is ON from day one and is a conformance requirement, not an option: SGLang RadixAttention (or vLLM automatic prefix caching) with block-hash prefix matching; canary suite (§5) gains a cache-behavior probe — same long prefix twice, second request must show the cached-token count and TTFT profile of a hit. A provider (house or external) that silently runs cache-off is mis-serving and its performance score (§3) should show it.
- **Cache-aware routing (gateway scheduler).** Prefix locality is a first-class routing input alongside headroom (§2.3), and the mechanism is **session affinity: a session is pinned to one provider for its life** (session quantum, §11 risk 1). The trace simulation (§13.8) is decisive here: pinning reaches the workload's hit-rate ceiling (~94%) at every cache size tested, while greedy longest-prefix-match routing *underperforms pinning at tight cache* (73.5% vs 93.8% at 2M tokens/node — greedy placement thrashes LRU) and only converges to it at 8M+, adding complexity for zero gain. So: pin by default; longest-prefix-match is used only for *recovery* (after a node failure or drain, place the session where its surviving prefix is longest); headroom overrides apply only at admission of a *new* session (bounded stickiness — a hot node must not melt for one session's sake, but an established session is never migrated for balance). Providers report per-session cached-prefix presence in heartbeat telemetry; providers that cannot report prefix state route as cache-cold.
- **Tiered KV residency.** KV blocks tier like weights (§4.3): HBM → host DRAM → local NVMe (SGLang HiCache / LMCache-style offload). On serverless GPU supply, scale-to-zero destroys the cache — so the warm pool is sized to trailing floor demand (§4.2 autoscaling input) and scale-down drains sessions before releasing a node. Cross-node KV sharing (Mooncake-style pooled KV over fast interconnect) is a Phase 1+ upgrade; the protocol treats it as a provider-internal detail.
- **Metering treatment.** Weighted value (§2.5) distinguishes token classes: uncached input, cached input (counted at its discounted list value, ~10%), and output. The gateway cannot observe a provider's cache hits from the stream alone, so providers report cached-token counts per job, cross-checked against canary probes and TTFT distributions; persistent over-reporting degrades trust score (§5). For external providers this only moves payout *shares* inside the fixed pool; for house supply it is our real cost curve.
- **Targets and the cost model.** Phase 0 planning assumes an **85% input-token hit rate** on agent traffic: the trace simulation's ceiling is ~93.8% under affinity routing (§13.8), discounted for restarts, model swaps, and failover, which the sim omits (sensitivity table in PHASE0-MODEL.md). Per-node cache sizing from the sim: **≥ ~40K cached tokens per concurrent session** keeps capacity non-binding under pinning. The hit rate is a published status-page metric (§11 risk: estimate honesty) — "unlimited but slow" is a worse look than "unlimited, 82% of your context served from cache today."
- **Responsibility split — who does the caching (added Jan 1, 2027, Lundin's question).** Both sides, at different layers. The KV cache itself is physically inside whoever serves the job — it is model-, engine-, and hardware-specific tensor state, not portable across providers (and shipping it across a trust boundary would hand over the customer's prompt in tensor form). So the block management is the provider's engine (for house supply: our inference service, §4.3). But the gateway owns everything that determines whether that cache ever pays off: (1) **affinity routing** — a provider with a perfect cache still lands at ~55–65% if the gateway sprays turns randomly (§13.8); the hit rate is made by the router, not the engine; (2) **session & prefix discipline** — jobs carry a stable session identity, and the gateway never mutates, reorders, or re-templates a session's prompt between turns, so the provider's prefix matcher sees a byte-stable prefix; (3) **verification & incentives** — cache canary probes, TTFT profiling, and payout shares (§5, metering above) make caching the profitable strategy and lying about it detectable. Within the house fleet only, a later upgrade (Phase 1+) can go further than any external arrangement: pooled KV across our own nodes (Mooncake-style), so cache can follow a session instead of pinning the session to the cache. What the gateway deliberately does NOT do: response caching — agent generation is non-deterministic and contexts are unique, so exact-match response reuse is worthless outside retry/reattach, which the job store already covers.
- **What caching does NOT change.** The solvency proof (§2.5): B is computed from the *measured* blended cost ratio, so a better ratio buys more service per queue — it never licenses overspend. Caching changes how much service a solvent budget buys and how fast it feels, not the worst case.

## 5. Verification & Trust (anti-fraud)

Threat: provider serves a quantized or smaller model while claiming the real one (the failure mode currently embarrassing other token-pass products).

- **Canary probes:** gateway injects synthetic jobs (indistinguishable in format from customer jobs, marked internally) at a rate of ~0.5–1% of traffic per provider/model:
  - *Fingerprint prompts:* prompts with known, model-specific output distributions; compare token logprobs (where exposed) and output statistics against reference fingerprints captured from a trusted endpoint (Provider #0 / house fleet).
  - *Capability needles:* tasks the claimed model passes and smaller/quantized variants measurably fail (long-context recall, specific reasoning patterns, exact-format compliance).
  - *Performance profile:* tok/s and TTFT distributions consistent with claimed hardware class and precision.
- **Trust score (0–1):** starts at 0.5 for new providers (traffic share capped), rises with canary passes + metering consistency + completion rate, falls sharply on canary failure (single hard fail → share to near-zero pending review).
- **Precision honesty:** providers declare precision; canaries verify *behavioral* equivalence, not the declaration. Selling "FP8-verified DeepSeek V4.1 Flash" as a label is a roadmap item once fingerprint confidence is proven.
- Customer jobs are never used as training/eval data for verification (ZDR); canaries are fully synthetic.

## 6. Data, Privacy, Security

- **ZDR by default:** prompt/response content is held only in memory / encrypted job store for the job's lifetime + short TTL (default 24h for debugging, configurable to 0). Metering metadata (counts, timings, model, hashes) retained for billing/payouts.
- Providers receive job content over TLS; provider agreement + agent design prohibit retention; canary program includes occasional *retention probes* (unique synthetic strings checked against later provider outputs — roadmap).
- Encryption in transit everywhere; API keys hashed at rest; per-queue key scoping; full audit log of key use.
- Abuse: per-queue and per-account submission rate limits (generous, anti-loop protection for runaway agents — this protects customers from their own bugs more than it protects us).

## 7. Observability & Ops

- Public status: network burst speed estimate, median queue wait by priority band, per-model supply status. Updated every 60s. (Transparency requirement from PRD.)
- Internal: per-queue burn/regeneration, per-provider effective capacity, trust events, payout dilution monitor, house margin per weighted-$ by supply source.
- Alerting: blended payout % <20% (7-day), canary hard fail, Provider #0 error rate >2%, median wait > SLA band for 30m.

## 8. Build Plan (MVP, ~4–6 weeks solo/small team)

| Week | Deliverable |
|---|---|
| 1 | Gateway skeleton: auth, OpenAI-compat endpoint, job store, Provider #0 (own SGLang/vLLM deployment on serverless GPU; §4.1 note) end-to-end. One model (DeepSeek V4.1 Flash). Founder dogfood in OpenCode. |
| 2 | Scheduler v1: FIFO + priority score burn/regen, floor guarantee, concurrency caps. Queue status endpoint + minimal dashboard. |
| 3 | Metering + weighted value + Stripe subscription billing per queue. Internal payout ledger (house-only at first). |
| 4 | Canary system v1 (fingerprint prompts + metering consistency), trust score, public status page. |
| 5–6 | Hardening: lease/heartbeat edge cases, streaming keepalives, runaway-agent limits, load test at 3× PRD base case (~80k tok/s burst sim via replay), launch to first 10–25 external queues. |

Phase 1 fleet work starts only after Phase 0 shows real usage mix (which models, input/output/cache ratios, diurnal pattern) — that data *sizes* the fleet.

## 9. Bootstrap Economics — Direct Answer to "Do We Rent Our Own Inference to Start?"

**Start with Fireworks as wholesale supply (Provider #0). Do not start by renting GPUs.**
> **Revised Dec 31, 2026 (see §11 risk 2 and its addendum):** the terms check killed wholesale resale as the launch supply — Fireworks and OpenRouter both bar it on standard terms. The revised Phase 0 keeps this section's economics and its "don't rent GPUs yet" discipline but changes the supplier: **our own serving deployment on serverless GPU** (per-second billing, no consent needed, worse per-token cost than Flex), with dedicated rentals at cohort scale (~15–20 queues) and signed wholesale agreements as an optional margin upgrade. The margin analysis below describes any discounted-wholesale supply we later sign for; the fleet trigger and end-state are unchanged.
> **Position added Jan 1, 2027 (Lundin's question; evidence: §13.8–13.9):** if house supply sustains the measured caching economics — 93.9% hit rate under affinity routing, implied cost ratio ~0.29 — **external providers (Phase 2) become an option, not a dependency**: overflow capacity and model breadth, onboarded when they beat house economics, not because the business needs supply to exist. The pull protocol stays regardless — it is also the internal contract between the gateway and the inference service (principle #4). What replaces provider risk is utilization risk on our own capacity, which the trailing-demand fleet trigger below already governs. Decision deferred to measured Phase 0 data; the architecture does not change either way.
> **Launch configuration (Jan 1, 2027, Lundin): a single GPU.** Consequences, worked through: (1) **Affinity is automatic** — with one node there is nowhere else to route, so the §13.9 93.9% cache regime is the default, not an achievement; cache capacity is that node's HBM + DRAM tiers (§4.4). (2) **One hero model at launch** (DeepSeek V4.1 Flash) — a single GPU cannot keep multiple models' KV warm; additional models are served in swap batches (drain the queue by model, swap, serve) or wait for GPU #2. Model-swap cost (§4.3 loader, §13.7) is paid from queue time, and queue-aware prefetch schedules swaps between batches. (3) **No failover** — a node outage means waits grow, not failures: jobs live server-side independent of any provider (§2.7), so an outage degrades the product exactly the way congestion does. Acceptable for a background queue product; it would not be for interactive chat. (4) **The founding cohort is capped by the floor guarantee**: cohort size = however many queues one GPU can hold the per-model floor for simultaneously — a measured number, not a guess; it comes out of the real-supply GPU serving test, and the deposit waitlist absorbs the excess (on-brand). (5) **Solvency simplifies**: supply is now a fixed monthly cost, so the worst case is a known, bounded figure (GPU rent + fixed costs, PHASE0-MODEL addendum) — the two-tranche controller's job shifts from preventing per-token losses to pacing fixed capacity fairly. Serverless per-second GPU is disfavored for the launch node despite the earlier Phase 0 framing: scale-to-zero destroys the KV cache that the whole margin rests on (§4.4); a dedicated single-GPU rental keeps it warm. Serverless remains the overflow/burst tool. **Supplier chosen Jan 1, 2027 (Lundin): a DigitalOcean GPU droplet** (single H100-class) — a dedicated VM, so the cache stays warm and the weights/KV NVMe tiers are local. Two operating notes: snapshot the configured droplet once the serving stack is built, so a dead node recovers by re-imaging instead of rebuilding (partial mitigation for the no-failover point above); and verify DO's current hourly GPU rate during the serving test — DO on-demand has historically priced above the $1.50–2.50/GPU-hr deep-rental range used in PHASE0-MODEL, and if the gap is material, reserved/commit pricing or a part-day schedule for the second node later are the levers; the launch math should be re-run on the real DO number before the cohort cap is published.

- Phase 0 margin is the *spread*: pool accounting credits Provider #0 at the blended payout rate (~34% of list in the base case), while actual Flex cost on input/cache-heavy agent traffic runs well below Standard list — e.g. DeepSeek Flash Flex input at 50% of Standard and cached input free, vs. agent workloads where 50%+ of input tokens are cache hits. The house keeps pool − Flex bill, on top of the 12.5% gateway take.
- Renting GPUs on day one inverts the risk: fixed ~$1,460+/mo per H100 before the first customer, plus serving-stack ops, while your actual model mix and diurnal curve are still guesses. Fireworks converts all supply cost to variable until the data exists.
- **Trigger to start Phase 1 fleet:** trailing 14 days of Provider #0 spend ≥ ~$3,000/mo equivalent AND one model ≥60% of weighted value. Then rent 2 H100s for that model, A/B their unit cost vs Flex on identical traffic for 30 days, scale only what wins.
- **End state:** house (fleet + wholesale adapters) is the anchor provider and price-setter; externals grow share; the gateway's blended take = 12.5% + house-provider margin on house-served traffic, declining in % but growing in $ as external supply scales. That declining % is fine — it's the credible path to a real marketplace, and it's the recruiting story.

**Solvency risk by phase (noted Dec 31, 2026).** Only Phase 0 can actually lose money on supply, because it is the only phase with uncapped per-token variable cost. Phase 2's provider pool cannot overspend by construction: payouts are drawn from the fixed per-queue pool ($175 of the $250 fee) and split pro-rata, so total payout ≤ pool, always; scarcity expresses itself as dilution, providers hit their per-token floor and auto-pause, and queues slow down — degradation is speed, never loss. Phase 1's fleet converts supply to a fixed cost per GPU-month: past break-even utilization the marginal token is ~free, and the only fleet risk is *under*-utilization (paying for idle GPUs), which is why fleet sizing follows the trailing-demand trigger above and any node class that can't beat Flex by ≥30% gets killed. This asymmetry is why the §2.5 solvency controller matters most in Phase 0 — and as supply mix shifts toward fleet and pool, the blended cost ratio falls, B rises automatically, and the controller's job gets easier on its own.

## 10. Tech Choices (initial, revisable)

- Gateway: TypeScript or Go (single binary, horizontal scale); Redis for queue/leases, Postgres for accounts/metering/payouts.
- Provider agent: Go binary + Docker image; SGLang/vLLM managed by the agent on fleet nodes.
- Billing: Stripe Billing (per-queue subscription items), Stripe Connect or plain ACH for provider payouts (Connect at v2 scale).
- Infra: run the gateway on weft-managed servers (dogfood #2); status page static + API-fed.

**Build notes from the Dec 31, 2026 spikes (§13) — read before writing gateway code:**
- **Blood is a validated gateway candidate, with one hard rule.** All spike tests passed in Blood 0.0.29 (timeouts, proxy, reattach, load). Its linear-type checker caught real fd/lifecycle bugs at compile time during the port — the exact bug class a connection-heavy gateway dies from. BUT the connection layer must be built as a **single-threaded async reactor on `std.sys.Poll`** (pattern: the stdlib's `examples/kqueue_server.blood`; our version: `spike/mock-blood-async/`). Measured: ~8.1KB per held connection, 2MB idle, 3,000/3,000 connections served — ~3.6× cheaper per connection than Go's goroutine model (~29KB). The naive alternative — one `PoolTasks` worker per connection — silently caps at ~253 concurrent connections on a small VM (carrier-token limit ≈ `max(256, 16×CPUs) − 2`); it does not error, it just stops serving, which makes it a dangerous default.
- **Go remains the low-risk default.** It passed everything with headroom, its chunked responses terminate streams correctly by default (the Bun/OpenCode hang in §13 was a Python-mock bug Go never had), and the ecosystem is mature. Choosing Blood buys compile-time resource safety + connection efficiency; it costs pre-1.0 language churn (no backward-compat guarantee, stdlib still moving between releases) and unaudited TLS (terminate TLS at the proxy, or use the AWS-LC-backed packages).
- **Stream termination is mandatory in any stack:** after `[DONE]`, the response body must actually end (terminating chunk or connection close) or Bun-based clients (OpenCode) hang forever.
- **Client retry reality (§13.2):** stock OpenAI SDK = 3 attempts max, honors `Retry-After`; OpenCode/AI-SDK = ~3 attempts, ignores `Retry-After`, retries every ~1–2s. Size bounded holds (~240s) and reattach cost accordingly.

## 11. Technical Risk Register (added Dec 31, 2026)

Ranked by "could throw the whole thing off":

1. **Multi-turn agent sessions (the big one).** Agents don't make one request; they make 30–100 sequential turns, each depending on the last. Per-request queueing compounds: a 2-minute average wait × 60 turns = 2 hours of pure waiting inside one task, and the product feels broken even though every individual request behaved "as designed." Mitigations: (a) **session quantum** — when a queue's session (identified by conversation/idempotency chain) starts being served, it receives a time-boxed burst window (e.g. 10 min) during which its follow-up turns get elevated priority, like a CPU scheduler quantum; (b) **cache affinity** — Fireworks reports ~94% of DeepSeek agent tokens are cache hits because turns resend the same context; switching providers between turns destroys that cache and can multiply input cost several-fold, which breaks the Phase 0 cost model. Route a session's turns to the same provider while it's healthy; treat cache-hit rate as a first-class scheduler input and cost-model variable, not an afterthought.
2. **Upstream resale terms — CHECKED Dec 31, 2026: BARRED on standard terms.** Fireworks ToS (updated Jul 10, 2026) §2.1 grants use "solely for your personal use or internal business purposes," and §2.2(d)–(e) prohibits buying/selling/transferring API keys without prior written consent and prohibits reselling or distributing any part of the Service. A Dec 18, 2026 analysis of 10 providers' terms (commentllm.com) reads Fireworks the same way and notes the distinction that matters for us: building a product *on top of* an API is the normal use case, but selling *raw access* (customer gets an endpoint/key/model list and writes their own code against it) is reselling — and a drop-in gateway is precisely raw access, even though customers hold our keys, not Fireworks'. Nexus terms are stricter still (no reselling, no competing products). The same analysis found all 10 major providers restrict raw-access resale, so switching wholesalers doesn't dodge this. **Consequences:** (a) Phase 0 on Fireworks requires Fireworks' prior written consent / an enterprise or platform agreement — start that conversation before customer traffic, in parallel with validation; (b) Phase 1 house fleet gains a second justification beyond margin: serving open-weight models on our own rented GPUs is legally independent of any provider's resale clause (subject to model licenses), so fleet traffic needs no one's consent; (c) a fallback product shape exists if consent is refused — sell managed agent *work* (submit a task, receive output) rather than API access, which reads as a product built on top rather than resold access, though it sacrifices the drop-in gateway positioning. This is a terms reading, not legal advice; confirm with counsel before signing anything.
**Addendum (Dec 31, 2026) — OpenRouter checked, own-GPU confirmed as the clean path:** OpenRouter's consumer terms (§7) bar using the service "for purposes of reselling API access to Models or otherwise developing a competing service," with no exception in the clause; their *Enterprise* Access Agreement is the consent vehicle (its §2.1 license contemplates making the service available to the customer's End Customers, even while §2.3.7 lists reselling as restricted — i.e., it's contract territory, not self-serve). So OpenRouter is the same answer as Fireworks: possible, but only via a signed agreement. **Renting our own GPUs is different in kind:** the licenses on the open weights themselves grant commercial hosting/resale (per routed.sh's clause comparison: "The licence lets someone host the model and sell it; it does not let anyone resell a host"). Own-fleet serving therefore needs no upstream consent — only per-model license verification (DeepSeek, GLM, Qwen, Kimi) and the GPU rental platform's normal terms, which exist precisely to let customers serve their own users. Phase 0 variant that preserves variable cost: deploy our own serving container (SGLang/vLLM) on *serverless GPU* platforms (RunPod Serverless / Modal / Vast-class), paying per second of GPU time — legally our own deployment, economically pay-as-you-go, at a higher per-token cost than Fireworks Flex. Dedicated monthly rentals become the cheaper option once a founding cohort (~15–20 queues) keeps utilization up.
3. **Code confidentiality to third-party providers (Phase 2).** Customers send proprietary code as prompts. Unknown GPU operators, even ZDR-attesting ones, will fail many factories' security reviews. Mitigations: provider trust tiers (house/verified/audited), per-queue provider-class restrictions ("house supply only"), and confidential-computing/TEE providers as a later premium tier. Expect this to gate enterprise sales, not the founding cohort.
4. **Serving-stack conformance, not just model identity.** The same weights served through different stacks (vLLM vs SGLang, different chat templates/tool parsers) produce different tool-call formatting and structured-output behavior — agents break silently. Canary verification (§5) must include tool-calling and format-conformance suites per provider + model + template hash, and model *snapshots* must be pinned (e.g. DeepSeek 1214 vs 1017 are different products under one name).
5. **Mid-generation provider failure.** A provider dying at token 900 of 1,000 means the whole turn restarts (double cost, visible duplicate work). No clean fix exists at the API level; budget it into the safety margin (TRD §2.5) and prefer never-preempted supply (Flex-class) for long generations.
6. **Prefill is not free.** Throughput floors quoted in output tok/s hide prefill: a 200k-token context job consumes serious compute before token one. Weighted value (§2.6) prices this correctly, but scheduler fairness must account for prefill load or long-context jobs will starve short ones (and vice versa).
7. **Retry storms.** Thousands of clients honoring the same Retry-After estimate reattach simultaneously. Add jitter to all Retry-After values and admission estimates; make wait estimates deliberately conservative.
8. **Payments fraud asymmetry.** Compute is consumed instantly; chargebacks arrive weeks later. Stolen-card queues can farm a month of serving before the dispute lands. Mitigations: 3-D Secure, first-month served-value ramps for new accounts, deposit for founding cohort (already in the validation plan).
9. **Content/abuse liability under ZDR.** Unlimited queues will attract spam generation, model extraction probing, and disallowed-content requests. Zero-retention limits inspection; policy: metadata-level abuse signals, provider-side safety filters where available, and a published acceptable-use policy with account-level enforcement. This tension is inherent; name it early for enterprise customers.
10. **Estimate honesty.** Queue wait estimates will be wrong, sometimes badly. The status page and API should publish ranges and trailing actuals, not point estimates — the brand is "the honest throttle," and a confidently wrong ETA is the fastest way to lose it.

## 12. Open Technical Questions

- Streaming + pull model interaction: a pulled job that streams — provider holds the lease for the full generation; preemption mid-stream = partial output + job-level retry semantics need a client-visible `stream_interrupted` event. Spec in v0.2.
- Cache-affinity: routing follow-up turns of a conversation to the same provider improves cache hits (cost) but fights load balancing. v1: session-affinity hint with TTL, scheduler may override under load.
- Fairness across *accounts* vs *queues* (one factory, 25 queues, shared fate?) — v1 treats queues independently; revisit with real factory usage.
- Logprob exposure varies by provider stack; canary design must degrade gracefully where logprobs are unavailable (output-statistics-only mode).

## 13. Spike Results — Mock Queue Timeout Test (Dec 31, 2026)

Question under test (TRD §2.7): will real clients survive a long queue wait on a held HTTP connection, or time out? Method: a mock gateway (`spike/mock_gateway.py`) that delays generation by a configurable wait (model names `mock-wait-<N>`), sends SSE comment keepalives every 5s during the wait, then streams a normal completion. Direct localhost connections — no proxy/LB in the path.

**OpenAI Python SDK (v3.77, default settings): PASS at every wait tested.**
- Streaming: 0s, 60s, 120s, 180s waits all completed.
- Non-streaming: 0s, 60s, 120s waits all completed.
- The SDK has no default time-to-first-token watchdog; keepalive comment lines are skipped by the parser (first surfaced event = first real chunk) but the connection stayed open for the full 180s.

**OpenCode CLI (v1.19.6, real agent harness, `@ai-sdk/openai-compatible` provider): PASS at 60s and 120s.**
- Full `opencode run` completions: 60s wait → 65s total; 120s wait → 125s total, exit 0, reply received.
- OpenCode issues **2 parallel requests per run** (main request + session-title generation), and both queue independently. Concurrency math for the scheduler and for per-queue stream caps must assume ~2 in-flight requests per agent turn, not 1.

**Two implementation gotchas found (both mandatory for the real gateway):**
1. **Terminate the stream body.** With `Connection: keep-alive` and no body terminator, OpenCode (Bun fetch) hung *forever* after `[DONE]` — even at zero wait — because the response body never ended. The Python SDK tolerated it; Bun did not. Rule: after `[DONE]`, close the connection or send the terminating chunk of a chunked body. Never leave a completed stream dangling on a kept-alive connection.
2. **`opencode run` reads stdin in scripted contexts.** When stdin is a non-TTY open pipe, it blocks before sending any request; `< /dev/null` fixes it. Test-rig quirk, but worth a docs note for customers running OpenCode from CI/cron — exactly our background-agent audience.

**Not covered by this spike:** intermediaries. Cloudflare (~100s proxy read timeout), corporate proxies, and LBs with idle timeouts were not in the path. That is precisely the gap the bounded-hold + `Retry-After` reattach design (§2.7 modes 2–4) exists for; a proxied end-to-end test (gateway behind Cloudflare/nginx with default timeouts) is an MVP-phase task, not a launch blocker for the concierge cohort, whose clients can also use async mode or the sidecar.

**Blood re-run (same day — Lundin's actual request; "blood" was misread as "Go" on the first pass):** the mock was implemented in **Blood 0.0.29** (Anomaly's pre-alpha language, blood-lang.org) at `spike/mock-blood/main.blood` — raw TCP via `std.sys.Net`, an accept loop handing linear `std.os.Fd` connection handles to 4 worker tasks through a `std.sync.Channel` (the compiler-enforced pattern: linear values can't be moved into a `fork`, they must be transferred via channel), keepalive drip via `std.time.sleep`, then streamed chunks and close. Results identical to Python and Go: OpenAI SDK passed 120s streaming and 120s non-streaming; OpenCode completed full runs at 60s (65s total) and 120s (125s total), exit 0 — with the SDK and OpenCode tests overlapping, so 3 concurrent queued connections were held by separate workers. Findings specific to Blood: (1) the primitives the gateway needs — sockets, tasks, channels, timers, SSE-by-hand — all exist and compose today; (2) Blood's linear-type discipline caught real bugs at compile time during the port (unclosed descriptors, an unconsumed `SendError` carrying a live fd, an error path that would have leaked the listener) — the ownership checker is effectively a free review pass on exactly the resource bugs a connection-heavy gateway dies from; (3) the honest caveats are maturity, not capability: v0.0.29 is early pre-alpha, no backward compatibility before 1.0, syntax/stdlib still moving between releases, and its TLS/crypto are unaudited (irrelevant for this spike — plain HTTP — but material for production, where TLS would terminate at a proxy or use the AWS-LC-backed packages). Verdict: **the spike is possible in Blood, and Blood is a credible gateway implementation candidate**; switching the §10 recommendation from Go to Blood is a product decision for Lundin, trading Go's ecosystem maturity for Blood's compile-time resource safety and speed of iteration with the OpenCode team's own stack.

**Go re-run (same day, at Lundin's request — as first interpreted):** the mock was ported to Go 1.23 (`spike/mock_gateway.go`, `net/http` + `http.Flusher`, same keepalive design) and the key cases re-run against it. Results identical: OpenAI SDK passed 120s streaming and 120s non-streaming; OpenCode completed full runs at 60s (65s total) and 120s (125s total), exit 0. One structural advantage confirmed: Go's chunked response sends the terminating chunk automatically when the handler returns, so the body-termination rule from gotcha #1 is the default behavior of the Go stack rather than something to remember — the Python prototype needed an explicit `Connection: close` to achieve the same. The Go gateway choice in §10 stands, now with spike evidence behind it.

### 13.1 Proxy spike — intermediaries in the path (Dec 31, 2026)

Closes the "not covered" gap above for nginx-class proxies. The Go mock was placed behind **nginx 1.24 with stock defaults** (`proxy_read_timeout` 60s) in two configurations: fully default (response buffering on) and the standard SSE configuration (`proxy_buffering off`).

- **With 5s SSE keepalives: PASS at 120s through both configurations.** The OpenAI SDK completed a 120s streaming wait via the fully-default proxy (120.6s total) and via the buffering-off proxy (120.7s). nginx's read timeout is a *between-reads* timeout: keepalive bytes every 5s mean it never trips. Default response buffering delayed nothing that mattered at this payload size.
- **Control case, no keepalives: killed at exactly 60.1s.** Same proxy, a silent 120s wait (`mock-noka-120`): nginx logged `upstream timed out while reading upstream` at its 60s default and the client received a connection error. This is the counterfactual that proves the keepalives are the mechanism, not a nicety.
- **Cloudflare edge: still untested.** A Cloudflare quick tunnel could not be established from this sandbox (its egress proxy breaks cloudflared's TLS handshake to the Cloudflare API — an environment limitation, not a product finding). Cloudflare's ~100s proxy read timeout is the same between-reads class as nginx's, so keepalives should defeat it by the same mechanism, but that specific claim remains unverified until an MVP-phase end-to-end test behind a real Cloudflare-fronted domain.

**Design consequence:** §2.7 mode 1 (streaming hold + keepalives) is validated through a default-config intermediary. Mode 2 (bounded hold + reattach) is the fallback for intermediaries with *total-duration* caps or buffering that swallows keepalives, neither of which appeared here.

### 13.2 Reattach spike — 429 + Retry-After behavior of stock clients (Dec 31, 2026)

The Go mock gained a flaky mode (`mock-flaky-<N>-<id>`): the first N requests for an id receive `429` with `Retry-After: 3`; the next succeeds after a 5s serve. Question: how many reattach cycles does a *stock, unconfigured* client actually perform?

- **OpenAI Python SDK (default `max_retries=2`): exactly 3 attempts total, and it honors `Retry-After`.** With N=2 it succeeded transparently (attempts at 0s, 3s, 6s; 11.6s total). With N=3 it exhausted its retries and raised `RateLimitError` after 3 attempts. A stock SDK client therefore gives the gateway **3 connection cycles per call** — no more.
- **OpenCode / Vercel AI SDK: also ~3 attempts per call, but it does NOT honor `Retry-After`.** It completed runs against N=2 (13.6s) and N=5 (16.4s; the run's two parallel calls share the flaky counter, so 6 attempts total were logged). Its retries fired on its own ~1–2s backoff regardless of the 3s `Retry-After` — AI-SDK clients will reattach faster and more often than the header asks.

**Design consequences (binding on §2.7 mode 2):**
1. Total queue coverage with a stock client = hold-per-cycle × 3. A 240s bounded hold covers ~12 minutes of queueing before a stock SDK gives up; that sets the practical ceiling for mode 2 and argues for hold ≈ 240s as the default, not less.
2. The gateway must not rely on clients honoring `Retry-After`; budget for AI-SDK-class clients retrying every ~1–2s. Reattach must be nearly free server-side (a job-store lookup by idempotency key), and jitter guidance matters more than the header value.
3. Customers who raise `max_retries` (documented in onboarding) extend coverage linearly; the async and sidecar modes remain the answer for waits beyond ~15 minutes.

### 13.3 Load spike — cost of a held connection, Go vs Blood (Dec 31, 2026)

A Go load generator (`spike/loadgen.go`, 200 conn/s ramp) opened 500 / 1,500 / 3,000 concurrent streaming requests with a 3,600s queue wait against each mock, holding them 26s while sampling server RSS. (The sandbox hard-caps file descriptors at 4,096 per process, so ~3,900 connections is the local ceiling; that is an environment limit, not a stack limit.)

**Go mock: linear, boring, exactly as designed.**
- Idle RSS 7,524kB → 22,900kB @ 500 → 51,332kB @ 1,500 → 94,132kB @ 3,000. **≈29–31KB per held connection**, consistent across tiers; every connection received keepalives, zero errors. Extrapolated: ~10k held connections ≈ ~300MB on one small node. Goroutine-per-connection is validated for the gateway's expected scale.

**Blood mock: sockets are nearly free; blocking-worker concurrency is hard-capped by the task pool.**
- At every tier, exactly **253 connections were actively served** (received keepalives); the rest were accepted and held open but never served a byte, zero errors. Server RSS stayed flat at ~10.3MB from 500 to 3,000 sockets — a queued fd costs almost nothing.
- Mechanism, from Blood's own `std.tasks.PoolTasks` docs: pool concurrency is limited by carrier tokens, `carrier_limit ≈ max(256, 16 × CPUs) − 2` (up to 4,096 on larger hosts). On this VM (1.5 shared CPUs) the limit is 254; minus the accept-loop task = the observed 253. Forks past the limit queue FIFO and start only as carriers free up — with 3,600s waits, they never do.
- This is a shape constraint, not a language ceiling: on a 32-core host the same code would serve ~510 workers, and the correct production architecture never parks a worker per queued job anyway (queue state belongs in the job store; workers attach only for active generation — the §2.7 design). But it does mean Blood's simple worker-per-connection pattern does **not** scale like Go's goroutine-per-connection, and a Blood gateway must be built async-first from day one.

**Updated language input for Lundin's Go-vs-Blood decision:** Go passed every spike with headroom and no surprises. Blood passed every functional spike and its type system caught real bugs, but its concurrency model imposes an architectural constraint (carrier-token ceiling on blocking workers) that must be designed around, on top of the known pre-1.0 maturity caveats.

### 13.4 Async Blood re-test — reactor pattern removes the ceiling (Dec 31, 2026)

At Lundin's request, the Blood mock was rewritten async-first (`spike/mock-blood-async/main.blood`): a **single-threaded reactor** on `std.sys.Poll` (Blood's epoll/kqueue wrapper), following the stdlib's own `examples/kqueue_server.blood` recipe. Every socket non-blocking; no worker tasks at all — each connection is a small state machine (reading → waiting → flushing) in a Vec, and queue waits are deadlines counted down on a 5s tick that drips the keepalives and fires completions. One Poll registration per held connection instead of one task per connection.

**Functional parity first:** OpenAI SDK passed 120s streaming (120.2s) and 120s non-streaming (120.1s); OpenCode completed a full run at a 120s wait (exit 0, ~124s total). Same behavior as every other mock.

**Load re-test, same generator and tiers — the ceiling is gone:**

| Stack | 500 | 1,500 | 3,000 | Idle RSS | Cost per held conn |
|---|---|---|---|---|---|
| Go, goroutine/conn | 500 served | 1,500 | 3,000 | 7.5MB | ~29KB |
| Blood, blocking workers | **253** | **253** | **253** | 7.1MB | — (capped) |
| Blood, async reactor | 500 served | 1,500 | 3,000 | **2.0MB** | **~8.1KB** |

Async Blood served every connection at every tier with zero errors, at a perfectly linear **~8.1KB per held connection** — roughly **3.6× cheaper per connection than Go**, with a third of Go's idle footprint, on one thread. Extrapolated: ~10k held connections ≈ ~83MB.

**Revised verdict:** the §13.3 constraint was a property of the worker-per-connection *pattern*, not of Blood. Built async-first — which is how the real gateway is designed anyway (job store holds queue state; nothing parks per queued job) — Blood matches Go on function and beats it on connection economics. The remaining Blood caveats are unchanged and are about maturity, not capability: v0.0.29 pre-alpha, no pre-1.0 backward compatibility, unaudited TLS/crypto. The Go-vs-Blood decision is therefore back to being what it should be: ecosystem maturity and hiring/maintenance surface (Go) vs compile-time resource safety and per-connection efficiency (Blood), with no performance blocker on either side.

### 13.5 Solvency simulation — the documented controller failed; the amended one holds (Dec 31, 2026)

`spike/solvency_sim.py`: an hourly-step, 30-day simulation implementing §2.4–2.5 *as written* — score burn ∝ weighted value served (calibrated to the docs' "medium user ends a day at 40–60"), regen ~full recovery in 22h slowed when ahead of the linear pace curve, score <10 → floor-only, floor 180 tok/s inviolable and unbudgeted, B = (net × 0.80) ÷ ratio, difficulty adjustment on the cost-spike scenario. Demand profiles: light ($356/mo of demand), medium ($761), heavy/factory (24/7, ~$3,500 of demand). Supply is elastic wholesale — the constraint under test is cost, not capacity.

**As documented, the controller goes broke on the friendly scenario, not just the attack** (12-queue founding cohort, ratio 0.55, DeepSeek mix, $250 price):

| Scenario (documented controller) | Served / active queue | Worst-queue cost vs $242 net | Cohort after $500 fixed |
|---|---|---|---|
| S1 baseline cohort (6L/4M/2H) | medium $761, heavy $730 | $419 — **breached** | **−$1,245** |
| S2 all 12 queues are factories | $730 | $401 — **breached** | −$2,408 |
| S3 cost spike to 0.75 on day 10 | $692–730 | $547 — **breached** | −$1,890 |
| S5 founding price $200 | $730–761 | $418 vs $194 net — **breached** | −$1,825 |
| S6 Kimi-mix factory attack | $4,232 | $2,327 — **breached 10×** | −$25,520 |

Root cause, in one line: **the floor was outside the budget.** Pacing decays a queue *toward* the floor, and 24/7 floor service alone costs ~$385/mo (DeepSeek) to ~$2,300/mo (Kimi mix) — more than net revenue before any burst is served. Burn/regen tuning cannot repair a tranche that is never charged.

**Static floor check** (max absolute floor whose 24/7 × 30d cost ≤ net revenue at $250): DeepSeek mix — 178 tok/s @ ratio 0.35, 113 @ 0.55, 83 @ 0.75; blended mix — 89 / 57 / 42; Kimi mix — 30 / 19 / 14. The marketed 180 tok/s floor is affordable around the clock only in the single cheapest corner.

**The amended controller (§2.5 amendment: two-tranche budget, value-denominated floor, maintenance tranche) holds in every scenario:**

| Scenario (amended controller) | Worst-queue cost vs net | Cohort after fixed |
|---|---|---|
| S1-fixed baseline cohort | $208 ≤ $242 ✓ | +$12 |
| S2-fixed all-factory attack | $208 ✓ | −$91 (≈break-even at 12) |
| S6-fixed Kimi-mix attack | $219 ✓ | −$219 (contribution +$281) |
| S4-fixed Phase 1 supply (ratio 0.30) | $196 ✓ | +$592, served rises $370 → $653 |
| S7 25 all-factory queues | $208 ✓ | **+$351** |

Light users are untouched by the fix (demand-limited at $353–356 served, everything they asked for). Mediums and factories are capped at ≈ B + maintenance (~$370–380 at Phase 0 Flex economics) instead of the $730–760 the broken controller leaked. Worst case per queue is now provable arithmetic — 0.80 × net (budget tranche) + 0.15 × net (maintenance tranche) = 0.95 × net — independent of demand, mix, and tuning. The one scale caveat: a cohort where *every* queue maxes its budget contributes only ~$23–34/queue, so fixed-cost coverage needs ~15–25 queues in the worst case (vs ~5 at average usage); per-queue losses are impossible either way.

### 13.6 Queue-core load spike — the scheduler and controller as a live system (Jan 1, 2027)
§13.5 validated the controller as math. This spike validates it as *software*: a working queue core in Go (`spike/queuecore/`) implementing §2.3–2.6 for real — job store, per-queue score/budget state, floor-first scheduler, pull-model providers, gateway-side metering — driven by an HTTP load driver (`spike/queuecore/driver/`) on a virtual clock (1 tick = 1 sim-hour). Four scenarios, each also run on a `-race` build:

| Scenario | Result |
|---|---|
| **Plenty** (supply >> demand, 4 queues × 40 jobs) | All jobs complete, accounting exact, invariant holds. |
| **Burst** (200 queues × 5 jobs at once) | All 1,000 jobs complete; submit wall 106–121ms total; 1,000 scheduler decisions; zero accounting drift. Race build: same, 439ms. |
| **Hostile** (one queue floods the most expensive model, Kimi at $9/1M list, for ~200 sim-hours; a bystander queue alongside) | Attacker burned its full budget ($352.80 served vs B = $352.65 — the $0.15 overshoot is jobs already in flight at the boundary), then 25 further ticks of flooding produced **$0.36** of additional service (maintenance drip, vs $2.93 allowed). Worst-queue cost: **80.1% of net revenue**, i.e. exactly the budget tranche. Bystander's 20 jobs completed unaffected. A provider configured to over-report its token counts by 10% (10.3M tokens reported) changed nothing: the ledger only counts gateway-observed stream chunks. |
| **Scarce** (1 provider × 2 slots; a 200-job heavy flood vs 4 light queues × 25 jobs) | **Failed twice before passing** — see findings. Final: light queues all complete at tick ~507 with the heavy queue only 24/200 jobs done (174 still pending); heavy finishes in its own time. No starvation. |

**Findings (both changed the design, not just the spike):**
1. **Floor service cannot be measured instantaneously.** V1 measured each queue's served value per tick; because jobs outlive a tick, nearly every queue reads as "below floor" nearly all the time, the floor tier carries no information, and dispatch degenerates to score×aging — under saturation the light queues starved (in the race-build run they received $0.00 of service). Fix, now in §2.3: floor deficit is computed over a **trailing window** (60 ticks in the spike), and —
2. **Deficit ties must break by least-served-first (max-min).** With the window in place, deficits saturate at the idle-credit cap under heavy overload and tie; breaking ties by deficit *amount* degenerates to pending-list (submit) order, so the first submitter still monopolized both slots (heavy finished all 200 jobs before the lights finished). Ordering the floor tier by trailing served value ascending fixed it decisively (lights done at tick 507 vs 1,717, heavy 24/200 at that moment).
3. **The per-queue concurrency cap is a real throughput bound, independent of budget.** The hostile queue, capped at 4 in flight, could burn its $353 budget no faster than ~$1.80/s of Kimi generation. Budget exhaustion timelines in support/docs should be computed from the concurrency cap, not from supply capacity.
4. **No data races** in any scenario on the race-detector build; the single-lock store design (§2.2) held up at spike scale. (Production still splits hot paths per §10, but correctness does not depend on it.)

### 13.7 Loader spike — fast on-demand model loading in Blood (Jan 1, 2027)
Question (Lundin's): as our own first provider, can Blood load model weights on demand fast enough to maximize inference utilization? Bench: `spike/loader-bench/` — a Blood loader (buffered `read`, sequential `mmap`, `mmap` + `ReadMap.advise(WillNeed)`, parallel-range `mmap-par` on the task pool) against a Go baseline with the same methods plus O_DIRECT parallel pread. Test file: 2 GiB random weights; every method sums every byte (nothing optimized away, full traversal proven). **All checksums agree across Blood and Go** (273,801,872,560) — both loaders traverse identical bytes correctly.

**Results (this VM: 1.5 CPUs, no GPU, virtual disk):**
- **Cold (first-touch) is device-bound at ~50 MiB/s for every method in both languages** — Blood read 50.8, Blood mmap 50.3, Go read/mmap/pread-par/mmap-par 46–53, Go O_DIRECT ~53 MiB/s. No loader technique beats the storage ceiling; the method choice is invisible under it. (Same shape as DeepSeek's 3FS result, §4.3: they saturated a 25G link at ~2.8 GiB/s with parallel I/O; parallelism pays only when the device has headroom.)
- **Resident is ~100× faster:** with weights in page cache, a full 2 GiB walk takes 0.25–0.5 s (4.2–8.1 GiB/s) in both languages. Hence the §4.3 design: tiered residency + queue-aware prefetch first, loader micro-optimization second.
- **Methodology caveat (stated plainly):** `drop_caches` is denied in this sandbox, and the page cache proved large enough (~6 GiB) that file-streaming eviction could not reliably re-cool the weights file — later "cold" runs of willneed/par came back partially warm (165 MiB/s, 1,034 MiB/s) and are not reported as cold results. Isolating cold prefetch/parallel deltas needs a node whose storage is faster than its cache is deep — i.e., the real GPU serving test (open, gated on Lundin's account/spend), where NVMe-class storage makes the 3FS comparison meaningful.
- **Blood capability verdict:** everything the §4.3 loader needs exists in Blood 0.0.29 stdlib — `Fs.mmap_ro_os` → `ReadMap`, `ReadMap.advise(WillNeed)` (madvise prefetch), positional reads (`Vec.read_at`), and `par_map_dynamic` over the task pool for parallel range fault-in. One API gotcha worth keeping: `std.os.args()` excludes the program name. The linear-type checker again earned its keep during the port (unconsumed `ReadMap` handles are compile errors, not leaks).

### 13.8 Cache trace simulation — achievable hit rates by routing policy (Jan 1, 2027)
Question: what prefix-cache hit rate can agent traffic actually reach, and how much does routing policy matter? Sim: `spike/cache_sim.py` (stdlib Python, seeded, ~6 s runtime; full results in `spike/cache_sim_results.md`). Workload: 200 sessions, 6,761 turns, 172.6M input tokens; shared ~6K-token system/tool prefix across all sessions plus per-session prefixes; history resent in full each turn; 3%/turn compaction probability (retained tail re-chains and misses, matching real radix-cache behavior). Cache model: 128-token hash-chained blocks, per-node LRU, K = 4 nodes, capacities 2M / 8M / 32M tokens per node.

| Routing policy | 2M / node | 8M / node | 32M / node |
|---|---|---|---|
| **Session affinity (pinned)** | **93.8%** (92.4% excl. system prompt) | 93.8% | 93.8% |
| Random per turn | 65.4% (55.3%) | 79.7% (74.1%) | 79.7% |
| Longest-prefix-match | 73.5% (65.9%) | 93.8% | 93.8% |

**Findings:**
1. **~93.8% is this workload's ceiling** (first turns, post-compaction turns, and partial blocks can never hit) — and affinity reaches it at *every* capacity, because pinning divides the working set by K (~1.3M tokens/node in this sim), so even 2M/node never binds. Sizing rule extracted: ≥ ~40K cached tokens per concurrent session.
2. **Routing policy is worth ~6× in prefill compute.** Excluding the shared system prompt, the miss fraction is 7.6% under affinity vs 44.7% under random routing at 2M/node — i.e. random routing does ~6× the prefill work for identical traffic. The shared system prompt flatters naive routing by ~10 points (it re-hits anywhere); session history is where routing is decided.
3. **Longest-prefix-match is a trap at tight cache** (73.5% vs affinity's 93.8% at 2M — greedy placement thrashes LRU) and converges to affinity only at 8M+, where it adds complexity for zero gain. Design consequence, applied to §4.4: **affinity pinning is the mechanism; LPM is demoted to failover recovery placement.** (The first §4.4 draft had this the other way around; the sim reversed it.)
4. **Planning number:** Phase 0 assumes **85%** overall hit rate (sim ceiling 93.8%, discounted for restarts, model swaps, and failover, which the sim omits). At that rate, cache hits cut prefill work ~16× vs no cache — with affinity routing, caching is the margin, as Lundin called it.

### 13.9 Cache-serving spike — Phase 0 with house supply, live scheduler (Jan 1, 2027)
Question (Lundin's): spike and test the §4.4 caching design in the Phase 0 configuration — where we are the initial inference provider, so the gateway and the cache are both ours — and document the code. Implementation: `spike/cacheserve/` (Go; README maps the types to the §1 principle-#4 boundary: `Gateway`/`Queue`/`Ledger` on the unlimited side, `Engine`/`RadixCache` on the inference-service side, a 4-method protocol surface between them). The workload of §13.8 (200 sessions, 6,968 turns, 182.9M input tokens) runs through the real queue-core machinery — per-queue concurrency caps and the two-tranche budget gate at dispatch — against 4 simulated engine nodes with true radix prefix caches (128-token hash-chained blocks, LRU, 8M tokens/node). Deterministic virtual-clock DES; race build clean; every scenario completed every turn exactly once. (The budget gate never binds at this workload's ~$15/queue served value — stated plainly: this spike tests caching under the scheduler, not budget exhaustion, which §13.6 already covered.)

| Scenario | Hit rate (overall / excl. system) | Prefill computed | Implied cost ratio |
|---|---|---|---|
| **A — affinity pinning (control)** | **93.9% / 92.7%** | 11.21M tok | **0.294** |
| B — no affinity, 8 slots/node | 92.3% / 90.7% | 14.02M tok | 0.299 |
| C — affinity + node killed at midpoint | 93.4% / 92.0% | 12.14M tok | 0.296 |
| D — one cache-off liar node + canary audit | 86.6% / 86.7% | 24.53M tok | 0.314 |
| B2 — no affinity, **2 slots/node** (contention) | **80.1% / 74.8%** | 36.33M tok | 0.332 |

**Findings:**
1. **The §13.8 ceiling reproduces under the live scheduler: 93.9% vs 93.8% predicted** (92.7% vs 92.4% excl. system prompt) — with queueing, concurrency caps, and the budget gate all in the loop. Implied cost ratio at the measured hit rate: **0.294**, better than the 0.32 planning figure.
2. **Affinity must be explicit, never emergent.** Scenario B looks deceptively close to A (92.3%) — but instrumented, 97.1% of B's turns landed on the session's previous node anyway: a session's next turn is submitted the moment its previous completes, and the just-freed node is least-loaded, so plentiful slots create accidental affinity. Under realistic slot contention (B2, 2 slots/node) the accident disappears — same-node rate collapses to 25.3% and hit rate falls to 80.1% / 74.8%, reproducing §13.8's random-routing plateau under the live scheduler — while explicit pinning stays at 93.9% (A2). Production fleets run slot-contested; B2 is the honest planning regime.
3. **The canary catches what the ledger cannot.** In D, the liar node reported 12.50M cached tokens while caching zero; the gateway ledger booked them uncritically (+7.90% inflation, ≈$3.38 of understated value at this scale — the shape matters, not the amount). The midpoint canary audit separated the fleet on *observed* repeat-send prefill: honest nodes 0 uncached tokens on the second probe send, the liar 4,096/4,096 → flagged, drained, its 50 sessions re-placed; honest nodes in D still hit 93.6%. Design rule confirmed (§5): **provider-reported cache numbers are advisory; only measured time is evidence.**
4. **Failover is cheap.** Killing a node at midpoint displaced 50 sessions and wasted 3,772 prefill tokens (2 mid-flight jobs); displaced sessions hit 92.9% afterward via longest-surviving-prefix re-placement; fleet cost was −0.5 hit-rate points / +8.3% prefill. The LPM-as-recovery design (§4.4) is validated in the role the sim assigned it.

## 14. Reference Code Samples
Extracts from the working spikes (`spike/queuecore/`, `spike/mock_gateway.go`, `spike/mock-blood-async/`), lightly trimmed. These are the canonical shapes the MVP build starts from; each sample exists because a spike proved the naive version wrong.

### 14.1 Two-tranche dispatch gate (§2.5 amendment) — everything draws against B
```go
// trancheLocked: 0 = within budget (floor or burst), 1 = maintenance only.
func (s *Store) trancheLocked(q *Queue, j *Job) (int, bool) {
	if q.InFlight >= q.Concurrency {
		return 0, false
	}
	est := Models[j.Model].Value(j.OutTokens)
	if q.Served+est <= q.Budget {
		return 0, true
	}
	// Past budget: the maintenance bucket must cover the whole job.
	if est <= q.MaintBucket {
		return 1, true
	}
	return 0, false
}
```

### 14.2 Floor-first pick with trailing-window deficit and max-min tiebreak (§2.3, §13.6)
```go
func (s *Store) pickLocked(models map[string]bool) *Job {
	var best *Job
	var bestKey [2]float64
	for _, j := range s.pending {
		if !models[j.Model] {
			continue
		}
		q := s.queues[j.QueueID]
		if _, ok := s.trancheLocked(q, j); !ok {
			continue
		}
		// Floor deficit over the trailing window: entitlement minus served.
		windowHours := math.Max(1, float64(len(q.window)))
		deficit := q.FloorRate()*windowHours - q.WindowSum
		if cap := q.FloorRate() * 10; deficit > cap {
			deficit = cap // idle queues don't bank unlimited floor credit
		}
		aging := 1.0 + float64(s.tick-j.SubmitTick)/50.0
		var key [2]float64
		if deficit > 0 {
			key = [2]float64{1, -q.WindowSum} // floor tier, least-served first
		} else {
			key = [2]float64{0, q.Score * aging} // burst tier
		}
		if best == nil || key[0] > bestKey[0] ||
			(key[0] == bestKey[0] && key[1] > bestKey[1]) {
			best, bestKey = j, key
		}
	}
	return best
}
```

### 14.3 Controller tick — regeneration with pace modulation (§2.4–2.5)
```go
func (s *Store) Tick() { // one simulated hour
	s.mu.Lock()
	defer s.mu.Unlock()
	s.tick++
	pace := float64(s.tick) / MonthHours
	for _, q := range s.queues {
		q.window = append(q.window, q.TickServed) // roll the floor window
		q.WindowSum += q.TickServed
		if len(q.window) > FloorWindow {
			q.WindowSum -= q.window[0]
			q.window = q.window[1:]
		}
		q.TickServed = 0
		q.MaintBucket = math.Min(q.MaintBucket+q.MaintRate, q.MaintRate*2)
		mult := 1.0 // ahead of the linear pace curve -> regen slows
		if expected := q.Budget * pace; expected > 0 {
			switch r := q.Served / expected; {
			case r > 1.25:
				mult = 0.25
			case r > 1.0:
				mult = 0.5
			}
		}
		q.Score = math.Min(100, q.Score+RegenPerHour*mult)
	}
	s.broadcastLocked()
}
```

### 14.4 Pull-model provider loop with gateway-side metering (§3, §2.6)
```go
func (p *Provider) execute(store *Store, j *Job) {
	gatewayCounted := 0
	emit := func(n int) { gatewayCounted += n } // the gateway counts the
	// stream as it passes through; the provider's own report is never used
	remaining := j.OutTokens
	for remaining > 0 {
		n := min(200, remaining)
		emit(n) // in production: count SSE chunks in the proxy path
		remaining -= n
		time.Sleep(chunkInterval(p.Speed))
	}
	store.Complete(j, gatewayCounted, providerReported) // report kept only
	// as a fraud signal: |reported - counted| feeds the trust score (§6)
}
```

### 14.5 Streaming hold — SSE keepalive comments (§2.7, §13)
```go
// Comment lines every 5s keep stock proxies' between-reads timeouts from
// firing; strict harnesses get a visible "queued" event instead.
ticker := time.NewTicker(5 * time.Second)
defer ticker.Stop()
for {
	select {
	case res := <-result:
		writeChunks(w, flusher, res) // then terminate the body (§13 gotcha)
		return
	case <-ticker.C:
		if strictHarness {
			fmt.Fprintf(w, "event: standby\ndata: {\"status\":\"queued\",\"position\":%d}\n\n", pos)
		} else {
			fmt.Fprint(w, ": standby-keepalive\n\n")
		}
		flusher.Flush()
	case <-r.Context().Done():
		return // job lives on server-side; client may reattach (§2.7)
	}
}
```

### 14.6 Blood async reactor skeleton (§10 build note, §13.4)
```blood
// One reactor task owns ALL connections. No worker-per-connection:
// Blood's task pool caps at ~max(256, 16*CPUs) carriers (§13.3).
// Each connection is a state machine in a Vec; waits are deadlines.
fn run_reactor(listener) {
    poll = Poll.new()
    register(poll, listener, EVENT_READ)
    conns: Vec[Conn] = Vec.new()
    loop {
        events = poll_wait(poll, tick_ms(5000)) // 5s tick drives keepalives
        for ev in events {
            if is_listener(ev) { accept_all(listener, poll, conns) }
            else { advance_conn(conns[ev], ev, now()) } // read|wait|flush
        }
        sweep_deadlines(conns, now()) // keepalives + finished waits
    }
}
```

### 14.7 Cache canary audit — trust measured time, not reports (§4.4, §5, §13.9)
From `spike/cacheserve/gateway.go`. The probe sends the same known 4,096-token prefix to a node twice; a caching node must serve the second send with ~zero uncached prefill. A node can lie in its usage report — it cannot lie about how long prefill took.
```go
func (g *Gateway) CanaryAudit() {
	chain := CanaryChain(CanaryBlocks)
	for _, e := range g.engines {
		if !e.Alive {
			continue
		}
		first := e.Probe(chain, CanaryTokens)
		second := e.Probe(chain, CanaryTokens)
		v := CanaryVerdict{
			NodeID:         e.ID,
			FirstUncached:  first,
			SecondUncached: second,
			Pass:           second <= CanaryPassMaxUncached, // 5% of probe size
		}
		g.CanaryVerdicts = append(g.CanaryVerdicts, v)
		if !v.Pass { // flag, drain, and re-place its sessions (LPM recovery)
			g.flagged[e.ID] = true
			for _, s := range g.sessions {
				if s.Node == e.ID {
					g.unplace(s, true)
				}
			}
		}
	}
}
```
