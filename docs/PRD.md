# PRD — Queue-Based Unlimited Inference Gateway (Working Title: "Standby")
**Version:** 0.2 — consolidated Jan 1, 2027 (v0.1 Dec 31, 2026; v0.2 folds in the Dec 31 spike results, the resale-terms findings, and the solvency-controller amendment so the document reads as one consistent whole)
**Owner:** Lundin Matthews
**Status:** Concept / pre-MVP — design complete and spike-validated Dec 31, 2026. All pre-build technical checks are DONE: harness timeout behavior (OpenCode + OpenAI SDK survive 120–180s queue holds), proxy/keepalive behavior through stock nginx, 429 reattach limits of stock clients, connection load tests (Go and Blood), the async-Blood re-test, and a solvency simulation of the throttle controller — which FAILED as originally designed and was amended (two-tranche budget, TRD §2.5 amendment, §13.5). Fireworks and OpenRouter resale terms are CHECKED: barred on standard terms, so Phase 0 supply is our own deployment on serverless GPU (TRD §11). Remaining gates are commercial, not technical: demand validation per VALIDATION-PLAN.md (landing on a public domain, Stripe $50 deposit link, ads/deposit test, ≥10 deposits) and a real-supply GPU serving test. **Launch is HELD as of Dec 31, 2026 at Lundin's direction** — the launch kit is prepared and parked until he says go. Go-vs-Blood implementation language remains Lundin's open decision (TRD §10 build notes).

---

## 1. Problem

Inference subscriptions cap what matters (tokens / model allowances) and give away what doesn't (speed). OpenCode Go at $10 rations its best writer models to ~$15/mo of usage. Claude/Grok Ultra at $200 are excellent but exhaustible, so professionals burn expensive flagship capacity on bulk first-draft code that a cheap open model could write.

Meanwhile, the supply side wastes money: inference providers and GPU owners provision for peak and sit idle off-peak. Idle GPU capacity has an opportunity cost of ~$0, but there is no clean market to sell it as *preemptible, background-class* capacity.

**Gap:** Nobody sells truly unlimited inference where the limiting resource is *throughput / queue priority* instead of tokens, and nobody runs an open marketplace where third-party providers supply that idle capacity.

## 2. Product in One Sentence

A gateway that sells **work queues, not tokens**: $250/month buys one queue ("lane") with unlimited job submissions, a concurrency cap, and a decaying priority score — jobs are executed by a marketplace of inference providers who *pull* work when they have open capacity, and who are paid from each user's fee pro-rata to the weighted value they served.

## 3. Core Concepts

| Concept | Definition |
|---|---|
| **Account** | A customer organization. One billing owner (accountable admin), unlimited free portal members (Owner/Admin/Viewer roles, SSO). Portal access is never metered. |
| **Queue / Lane ("seat")** | The billable unit. $250/mo per queue ($200 founding). Each queue has: its own API key cluster, concurrency cap (default 4 streams), priority score, and provider-pool contribution. |
| **Priority score** | Per-queue, regenerating. Burns with usage, restores with rest. High score = jobs pulled first and burst into idle capacity. Low score = guaranteed floor speed only. |
| **Provider** | Any inference operator who connects capacity: registers models, concurrency, availability windows, and a reserve %. Providers *pull* jobs; they never receive pushed traffic beyond what they pull. |
| **House Provider** | Our own supply arm (see §9 Bootstrap). At launch, the marketplace's anchor provider is us. |
| **Weighted token value** | Tokens × the model's standard list price (input/cached/output priced separately). The unit for payout splits, usage accounting, and dilution measurement. Raw token counts are never used for money. |

## 4. Pricing & Money Flow

- **Price:** $250 / queue / month. No token caps, no per-token billing for customers. **Founding cohort:** first 25 queues at $200/mo locked for 12 months, secured with a $50 refundable deposit (see VALIDATION-PLAN.md) — the early-believer discount and the demand test in one.
- **Split (per user, fan-powered):** $175 of each $250 (70%) forms *that queue's* provider pool for the month; $75 (30%) is gateway revenue. (At the founding $200 price the split is $175 / $25 for the lock-in year.) The $250 price exists for three reasons: Phase 0 contribution per queue roughly doubles (~$105 vs ~$56 at $250 served / 55% supply cost), creating a viable paid-acquisition budget (CAC ceiling ~$200–300 at ~3-month payback vs ~$100 at the $200 price — below real dev-tool CAC); the gateway keep becomes a real margin instead of being consumed by Stripe + infra; and the higher price filters for business/factory customers over unlimited-plan farmers.
- **Payout:** Each queue's $175 is distributed to providers pro-rata by share of **weighted token value** served *for that queue*. A provider serving many queues sees a blended rate; target blended payout band is **25–40% of list price** (see §8 guardrails).
- **Gateway take at launch is larger than 12.5% in practice**, because the House Provider earns pool payouts on traffic it serves (see §9). External-provider share of the pool grows as the marketplace opens.
- **Provider floor protection:** If the blended payout rate for a model falls below a published floor (default 15% of list) for a sustained window, providers may auto-pause that model. Degradation = longer queues, never negative provider margin.
- **Portal members:** free and unlimited, forever. Seats are lanes, not humans.

### Why sharing / key abuse is a non-issue by design
A shared key adds jobs to the *same* queue: same concurrency cap, same priority score, same floor. Sharing divides throughput; it never multiplies it. Enforcement is the scheduler, not a policy team. No IP-based limits (legit factories run distributed CI). Soft signals only (24/7 ceiling usage, no rest cycles) may trigger a human review and a "your average wait is X — add a queue" nudge, which is also the upsell.

## 5. Target Customers (v1)

1. **Software factories / agent-heavy dev shops** — run background coding agents (drafting, refactoring, tests, docs) overnight and between flagship-model reviews. Buy queue packs (5/10/25).
2. **Solo pros like the founder** — already pay $200 × 2 (Claude Ultra for one business, Grok Ultra for another) and use a cheap tier to *offload drafting* so flagship models only review. Our queue is that offload tier, without the rationing.
3. **Not** interactive chat users. Latency-sensitive human-in-the-loop chat is explicitly out of scope for the scavenger tier.

**Workflow we optimize for:** cheap open model writes → flagship model (customer's own Claude/Grok/etc.) reviews the diff. Reviewer traffic never touches our gateway.

## 6. User Stories

- As a factory admin, I buy 10 queues, tag each to a project/cost center, hand API keys to my agent runners, and see per-queue wait time, throughput, and burn in one dashboard — my whole team can log in to watch without costing seats.
- As a solo dev, I point OpenCode / Claude Code at the gateway endpoint with my queue key, submit an overnight refactor, and in the morning it's done — my Claude Ultra pool is untouched.
- As a provider, I install the agent, declare "DeepSeek V4.1 Flash + GLM 5.3 Flash, 40 concurrent, 60% of fleet, nights only, preempt anytime," and get paid monthly for capacity that earned $0 before. I can pause instantly when my own customers need the GPUs.
- As a provider, I trust the payout because the gateway meters tokens itself and publishes my blended rate vs. list.

## 7. MVP Scope

**In (v1):**
- OpenAI-compatible gateway API (`/v1/chat/completions`, streaming + non-streaming) — drop-in for OpenCode, Claude Code (via env), Codex, Cursor.
- Queue system: per-queue API keys, concurrency cap, priority score with decay/regeneration, central job queue, pull-based provider dispatch.
- One upstream supply source at launch: our own serving deployment (SGLang/vLLM) on serverless GPU, registered internally as Provider #0 (see §9). Fireworks/OpenRouter are usable only under a signed resale/enterprise agreement (TRD §11) and are an optional later margin upgrade, never a launch dependency.
- Models at launch (open-weight coding only): DeepSeek V4.1 Flash (primary writer), GLM 5.3 Flash, GLM 5.3, Kimi K3.1 Pro (limited, premium weighted), Qwen flagship coding model.
- Customer dashboard: queue status (position, current burst speed, priority score), usage in weighted value, job history. **Transparency is a feature**: show current network speed honestly.
- Provider console (internal-only at first): capacity declaration, heartbeat status, weighted value served, projected payout.
- Billing: Stripe subscriptions per queue; monthly provider payout run with per-queue pool accounting.
- Verification: canary probes per provider/model (see TRD §6).

**Out (v1):** interactive/low-latency tier, closed models (Claude/GPT/Gemini are BYO on the customer's side), fine-tuning, provider self-serve onboarding (v2), team queue packs UI (manual setup OK), annual billing.

## 8. Economics & Guardrails (base case)

Assumptions (to validate in MVP): blended list value ≈ $0.75 per 1M tokens across the model mix; usage distribution per 100 queues: 60 light ($150 list value), 30 medium ($600), 10 heavy ($2,500, queue-throttled ceiling).

- Revenue at 100 queues: $25,000/mo at the $250 standard price; provider pools: $17,500; gateway gross: $7,500 − ~$755 Stripe − ~$300–500 infra ≈ **$6,200–6,400/mo** before support/time. (At the $200 founding price the same 100 queues gross $2,500 before Stripe/infra.) Scales ~linearly; fixed costs stay flat.
- Total list value served ≈ $52,000 → blended provider payout ≈ **34% of list** — inside the 25–40% target band, competitive with spot-market economics (Spot ≈ 50% off list to the *buyer*; Flex Spot ≈ 25% of list) for capacity that otherwise earns nothing.
- Supply required ≈ 69B tokens/mo ≈ ~27k tok/s average; queues flatten peaks, which is the point of the product.
- **Dilution guardrail:** if blended payout trends <20% of list, heavy-queue throughput is squeezed (lower floor, slower priority regeneration) before provider economics break. Degrade speed, never provider margin or the "unlimited" promise.
- **Abuse ceiling (amended Dec 31, 2026):** a queue's max monthly cost is bounded by its **solvent budget, not by its floor**. All served value — burst and floor alike — draws against the per-queue budget B; past B only a small maintenance floor applies. Worst case per queue is provably **0.95 × net revenue** (see below). Unlimited submissions ≠ unlimited *served* tokens; served volume is bounded by the budget and priority.
- **Solvency controller (TRD §2.5, as amended Dec 31, 2026):** the throttle is a closed loop, not static limits — priority burns in proportion to weighted value served, and each queue has a solvent monthly served-value budget B = (net revenue × 80%) ÷ blended supply cost ratio, paced linearly across the month. **Simulation finding:** the original design, in which floor service sat outside the budget, lost money even on the baseline cohort (24/7 floor service alone costs more than net revenue), so the controller was amended to a **two-tranche budget**: everything draws against B; the floor is denominated as a *value rate* ($/hr of list value, converted to per-model tok/s — ~180 tok/s on DeepSeek Flash, ~30 on Kimi-class at launch economics) and is inviolable *within* B; past B, a maintenance floor (sized ≤15% of net revenue at worst-case cost) keeps service slow but never zero. A small published global "difficulty adjustment" to regeneration absorbs network-wide cost-ratio changes. The amended controller held in every simulated scenario, including all-factory adverse selection and an expensive-mix attack (TRD §13.5). It also loosens automatically as cheaper supply (Phase 1 fleet, Phase 2 marketplace pool) lowers the blended cost ratio — and in the pool/fleet phases losses are structurally impossible anyway (pool payouts are capped by the pool; fleet cost is fixed past break-even utilization — TRD §9).

## 9. Bootstrap Strategy — House Provider First (see also TRD §9)

**Decision: do NOT open as a two-sided marketplace. Launch as a gateway with our own supply, in three phases.**

- **Phase 0 — Own deployment on serverless GPU (weeks 0–4):** Gateway + our own SGLang/vLLM serving container on serverless GPU platforms (RunPod Serverless / Modal / Vast-class, per-second billing), registered internally as "Provider #0." **Terms correction (Dec 31, 2026, see TRD §11):** the original plan — reselling Fireworks Flex — is barred by Fireworks' standard terms (and OpenRouter's); raw-access resale requires a signed agreement, so wholesale resale is an optional later upgrade, not the launch supply. Open-weight licenses themselves permit hosting and selling inference, so our own deployment needs no upstream consent (per-model license verification still required). **Cost-model correction (Dec 31, 2026, see PHASE0-MODEL.md):** discounted-retail wholesale (Flex-class, ~50–60% of list) is not idle-capacity pricing (~34%), and serverless-GPU self-serving prices worse than Flex per token (no free cached input) — so Phase 0 only breaks even because the solvency controller caps served value at the budget B (~$250–300 of list per queue/month at $250 pricing; break-even ~5–7 queues at target served levels). The full $520 base-case served value unlocks in Phase 1 with house-fleet economics. Founding cohort: 10–15 queues. Zero owned capacity, near-zero ops, ship fast, learn real usage distributions; dedicated GPU rentals replace serverless once a cohort of ~15–20 queues keeps utilization up (~19 queues cover one H100 + fixed costs).
- **Phase 1 — Own fleet (months 1–3):** Rent a small GPU fleet (marketplace rentals, e.g. Vast/RunPod-class H100s at ~$1.50–2.50/GPU-hr vs. $8/GPU-hr on-demand at Fireworks) running SGLang/vLLM for the #1 model only (DeepSeek V4.1 Flash). Register it as a normal provider under the same pull/verification rules as everyone else — dogfood the provider experience. Route baseline traffic in-house when its unit cost beats Flex; keep Fireworks as elastic overflow and peak insurance. House fleet captures the pool payout *and* replaces the wholesale bill — this is where the take compounds: gateway 12.5% + provider share on in-house traffic.
  - *Illustrative unit math (assumption, validate in Phase 0):* one rented H100 at ~$2/hr ≈ $1,460/mo sustaining ~3,000 tok/s blended ≈ 7.8B tokens/mo ≈ $5,800 list value ≈ ~$1,950 pool payout at the 34% blended rate — positive against rent before power/ops (rental is all-in). At 1,500 tok/s it roughly breaks even; throughput engineering *is* the margin.
- **Phase 2 — Open the marketplace (month 3+):** Recruit external providers with the only pitch that works: "paying traffic is already flowing; plug in and earn from day one." Self-serve onboarding, published floor rates, canary verification. House fleet stays as anchor/baseline supply and price-setter, shrinking as % of network as externals grow.

**Why this order:** supply follows revenue, never the reverse. An empty marketplace is a dead product; a gateway with house supply is a working product on day one that happens to become a marketplace.

## 10. Risks & Mitigations

| Risk | Mitigation |
|---|---|
| Provider model fraud (quantized/swapped models sold as full precision) | Gateway-side metering only; canary fingerprinting + logprob/benchmark probes; trust score gates traffic share (TRD §6). |
| Adverse selection (farmers run queues 24/7) | Throughput is the cap: priority decay + floor speed make farmed hours near-worthless; per-queue cost is bounded by the two-tranche budget — provably ≤0.95 × net revenue (TRD §2.5 amendment, §13.5). |
| Provider payout dilution → provider churn | Published floor + auto-pause right; blended-rate transparency; squeeze heavy queues first. |
| Queue waits feel like a scam | Public network status: current burst speed, avg wait by priority band. Sell it as standby, honestly. |
| Upstream terms / wholesale dependency | Standard terms at Fireworks, OpenRouter, and all majors bar raw-access resale (checked Dec 31, 2026, TRD §11) — so launch supply is our own deployment on serverless GPU; wholesale adapters only under signed agreements; Phase 1 fleet removes the dependency entirely. |
| Latency variance kills agent frameworks (timeouts) | Spike-validated Dec 31, 2026 (TRD §13): streaming keepalives defeat stock proxy timeouts, bounded hold + reattach covers the rest, async mode + sidecar for strict harnesses. Stock-client retry budgets are measured, not assumed. |
| Data trust (customer code in prompts) | Zero data retention default; prompts never logged beyond metering metadata; providers contractually + technically ZDR; US-only routing option later. |

## 11. Success Metrics (first 90 days)

- ≥25 paying queues; ≥40% from multi-queue accounts.
- Blended provider payout rate stays within 25–40% of list.
- Median overnight job completion: submitted by 8pm → done by 7am ET.
- House supply unit cost per weighted $ served: beats Fireworks Flex by ≥30% by end of Phase 1.
- Zero verified model-fraud incidents served to customers (canary catch rate is the metric).
- Founder dogfood: gateway absorbs ≥50% of the drafting load currently burning Claude/Grok Ultra pools in his own businesses.

## 12. Open Questions

- Name. ("Standby" is a placeholder; category language: "standby compute, by the queue.")
- Floor throughput per queue: **substantially answered Dec 31, 2026** — the floor is a value rate, not a tok/s (TRD §2.5 amendment): ~180 tok/s DeepSeek-equivalent at launch economics is the marketed number, with per-model floors published. Remaining question is experiential, not financial: does ~180 tok/s (and ~12 tok/s maintenance) *feel* like a product? To be judged in concierge-cohort use.
- Premium queue tier ($400, 2× priority regeneration + higher concurrency) in v1.1?
- Provider payout cadence: monthly is standard; weekly payouts are a recruiting weapon.
