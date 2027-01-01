# Phase 0 Cost Model — Gateway on Fireworks Flex
**Date:** Dec 31, 2026 · **Price:** $250/queue/mo standard, $200 founding (updated Dec 31) · **Companion:** PRD.md §8–9, TRD.md §9

## Addendum — $250 standard price (Dec 31, 2026)
Net revenue per queue at $250 = $250 − $7.55 Stripe = **$242.45**. Everything below was modeled at $200 and still applies to founding-cohort queues; at $250 the same scenarios improve by ~$49/queue:
- Solvent served-value budget B @ 55% cost ratio, 80% safety: **~$353** (vs $282 at $200) — operating target can rise to **$250–300 served/queue**.
- Contribution at $250 served / 55%: **+$105/queue** (vs +$56). At $300 served: **+$77**. At $350 served: **+$50**.
- Break-even vs $500 fixed costs: **5 queues** at $250 served, **7 queues** at $300 served.
- Paid acquisition becomes viable: ~$105/mo contribution × ~10-month expected lifetime ≈ $1,050 lifetime contribution → **CAC ceiling ~$200–300** at ~3-month payback. At $200 pricing the ceiling was ~$100, below real dev-tool CAC — the core reason for the $250 price.

## The headline finding

Phase 0 does **not** break even by serving the PRD base-case usage ($520 average list value per queue) through Fireworks Flex alone. Flex is *discounted retail* (~50–75% of list depending on model and token mix), while the product's payout design assumes *idle-capacity* supply (~34% of list). The queue throttle is therefore not just an anti-abuse feature in Phase 0 — **it is the cost ceiling that makes Phase 0 solvent.** Served value per queue must be capped by priority decay/floor speed at roughly **$250–320 of list value per queue per month** on Flex-only supply, or supply must be blended down to a ≤35–50% cost ratio with Spot / Flex-Spot / direct off-peak routes.

## Fixed costs (monthly, Phase 0, founder-operated)

| Item | Est. |
|---|---|
| Gateway hosting (2 small servers + DB/Redis, on weft) | $150–250 |
| Monitoring, status page, domain, misc SaaS | $50–100 |
| Buffer / misc | $100–150 |
| **Total fixed (model uses $500)** | **~$500/mo** |

Excluded: founder time, taxes, legal. Stripe is variable (below).

## Per-queue economics

Net revenue per queue = $200 − $6.10 Stripe (2.9% + $0.30) = **$193.90**
Contribution per queue = $193.90 − (served list value × supply cost ratio)

**Supply cost ratio** = what we actually pay upstream ÷ list value of what we served.
- Fireworks Flex, blended model mix: **~50–60%** (GLM Flex ≈ 50% across the board; DeepSeek V4.1 Flash 1214 Flex ≈ 75% on output-heavy traffic because output isn't discounted, ~50–60% on input/cache-heavy agent traffic where cached input is free)
- Fireworks Flex Spot (where available/eligible): **~25–37%**
- Blended target for a solvent Phase 0: **≤50%, ideally ~35%**

### Contribution per queue by served value and cost ratio

| Served list value / queue | @ 35% cost | @ 50% cost | @ 60% cost | @ 75% cost |
|---|---|---|---|---|
| $150 (light) | +$141 | +$119 | +$104 | +$81 |
| $250 | +$106 | +$69 | +$44 | +$6 |
| $300 | +$89 | +$44 | +$14 | −$31 |
| $400 | +$54 | −$6 | −$46 | −$106 |
| $520 (PRD base-case avg) | +$12 | −$66 | −$118 | −$196 |
| $600 (medium user) | −$16 | −$106 | −$166 | −$256 |
| $2,500 (heavy user, unthrottled) | −$681 | −$1,056 | −$1,306 | −$1,681 |

### Max served list value per queue before a queue loses money (before fixed costs)

| Supply cost ratio | Ceiling |
|---|---|
| 35% | $554 / queue / mo |
| 50% | $388 |
| 60% | $323 |
| 75% | $259 |

## Break-even queue count (covering $500/mo fixed costs)

| Scenario | Contribution / queue | Queues to break even |
|---|---|---|
| Flex-only @ 60%, served capped at $200 avg | $74 | **7** |
| Flex-only @ 60%, served capped at $250 avg | $44 | **12** |
| Flex-only @ 60%, served capped at $300 avg | $14 | 36 |
| Flex-only @ 50%, served capped at $250 avg | $69 | **8** |
| Flex-only @ 50%, served capped at $300 avg | $44 | **12** |
| Blended @ 35%, served $300 avg | $89 | **6** |
| Blended @ 35%, served $400 avg | $54 | **10** |
| Blended @ 35%, served $520 avg (full base case) | $12 | 43 |
| Any ratio ≥50%, served ≥$400 avg | ≤ −$6 | **Never — each queue loses more** |

## Addendum — solvency simulation (Dec 31, 2026)

A simulation of the TRD §2.4–2.5 controller (`spike/solvency_sim.py`, results in TRD §13.5) found that rule 1 below was **not achievable as originally mechanized**: burn/regen pacing decays a queue toward the floor, but floor service was unbudgeted, and 24/7 floor service alone costs more than net revenue — the baseline cohort lost ~$1,245/mo in simulation. The mechanism is now the **two-tranche budget** (TRD §2.5 amendment): all service including the floor draws against B; past B, a small maintenance floor applies; worst case per queue is provably 0.95 × net revenue. Under the amended controller the sim validates this model's conclusions: Phase 0 served value caps at ≈ B (~$353 at $250/Flex, operating range $250–300 as targeted), the baseline cohort is ~break-even at 12 queues, and cheaper supply raises served value automatically. The rest of this model is unchanged.

## Conclusions & operating rules for Phase 0

1. **Cap Phase 0 served value with the throttle, by design:** set priority burn/regeneration so the *average* queue serves ≈ **$200–250 of list value/month** on Flex-only supply. That's still a lot of drafting (at DeepSeek Flash list prices, $250 ≈ 300M+ tokens) — the founding cohort gets a genuinely useful product; it just isn't the full $520 base case yet. *(Mechanism updated by the addendum above: the cap is enforced by the two-tranche budget, with burn/regen shaping how the budget is spent.)*
2. **Blend supply from day one, not Phase 1:** route eligible jobs to Flex Spot / Spot and DeepSeek direct off-peak whenever available; keep Flex Standard-class routes for short-wait jobs only. Every point of cost ratio is worth ~$5/queue per $100 served.
3. **Founding cohort size: 10–15 queues.** At 12 queues, $250 avg served, 50–60% ratio, Phase 0 covers its fixed costs and generates the usage data (model mix, cache ratios, diurnal curve) that sizes the Phase 1 fleet. Treat anything beyond that as subsidized R&D, knowingly.
4. **Phase 1 is where the base case unlocks:** house-fleet unit cost at idle-capacity economics (~15–30% of list at good utilization) is what allows served value per queue to rise toward $520+ while keeping contribution positive. The fleet trigger in the TRD (Provider #0 spend ≥ ~$3k/mo, one model ≥60% of value) stands — this model says it will arrive at roughly 15–25 queues.
5. **Do not market "no limits" numbers in Phase 0.** Market the queue, the floor speed, and overnight completion. Served-value ceilings live in the scheduler (priority decay), exactly as the PRD promises — the throttle was always the product.

## Addendum — cache sensitivity (Jan 1, 2027)

The base model treats the blended cost ratio as a supply-side number only. It omits the largest demand-side lever: **prefix/KV cache hit rate** (design: TRD §4.4). Assumptions, stated so they can be replaced by measurements: agent input tokens are resent history, so at hit rate *h*, the share of GPU prefill work avoided is ≈ *h*; prefill is assumed to be ~55% of house serving cost for agent mixes (decode is the rest and is not cacheable); a cache hit costs ~10% of a miss (DeepSeek's published cache-hit price ratio) rather than zero. Effective cost multiplier ≈ 1 − h × 0.9 × 0.55:

| Input-token hit rate | Cost multiplier | Ratio 0.55 becomes | B (0.8 × $242.45 ÷ ratio) |
|---|---|---|---|
| 0% (no caching) | 1.00 | 0.55 | $353 |
| 50% | 0.75 | 0.41 | $470 |
| 75% | 0.63 | 0.35 | $559 |
| **85% (planning assumption, per TRD §13.8 sim)** | **0.58** | **0.32** | **$609** |
| 90% | 0.55 | 0.30 | $641 |

Read: at the 85% planning assumption (trace-sim ceiling 93.8% under affinity routing, discounted for restarts/swaps/failover — TRD §13.8), the same solvent budget buys ~72% more served value per queue — or, at unchanged service levels, fixed-cost coverage needs roughly two-thirds as many queues in the worst case. The solvency proof is untouched (B is computed from the *measured* ratio, TRD §4.4). These are scenario numbers, not measurements: the two inputs (achievable hit rate under our routing, prefill cost share) are exactly what the cache trace simulation and the real-supply GPU serving test exist to pin down.

## Addendum — single-GPU launch configuration (Jan 1, 2027)

Lundin: launch supply is **one GPU**. That changes the shape of this model more than its conclusions. Supply stops being a per-token variable cost and becomes a fixed monthly line: a dedicated single H100-class rental at ~$1,100–1,800/mo (at the $1.50–2.50/GPU-hr range in the TRD) plus the ~$500/mo fixed costs = **$1,600–2,300/mo total, known in advance**. Against founding pricing: 10 queues at $200 net ≈ $1,939/mo after Stripe (break-even-ish); 15 queues net ≈ $2,908 (modestly positive). The worst case is no longer a ratio scenario — it is the fixed bill itself, capped and knowable before launch, and it shrinks to zero the moment the GPU is cancelled. Marginal cost per additional served token on an already-rented GPU is ~zero until capacity binds, so the cache-sensitivity table above now reads differently: hit rate no longer buys margin per token, it buys **capacity** — at 93.9% hits (§13.9), one GPU serves roughly 16× the prefill-bound workload it otherwise could, which is what makes a one-GPU launch plausible at all. The binding constraint becomes the floor guarantee: cohort size = queues one GPU can hold the floor for at once. That number is measured by the real-supply GPU serving test, not estimated here; the deposit waitlist absorbs demand beyond it.
