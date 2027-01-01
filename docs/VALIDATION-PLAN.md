# Demand Validation Plan — Ads & Deposits Before Build
**Date:** Dec 31, 2026 · **Rule:** No gateway code gets written until strangers pay deposits.
**Companion:** PRD.md, PHASE0-MODEL.md

## 1. The sequence (in order, no skipping)

1. **Landing page (1 day, no product).** One page, honest pitch, live-looking queue status mock, pricing, founding cohort terms, Stripe deposit link. This is the only thing built before validation.
2. **Paid + creator traffic test (2–3 weeks, $1,500–3,000 total budget).** Small, instrumented, three message angles (below). Goal is *deposits*, not clicks or emails.
3. **Founder interviews (parallel).** Every depositor gets a 20-min call: what do you run overnight, what do you pay now, what wait is acceptable, what model must it be.
4. **Decision gate (§5).** Deposits ≥ threshold → build the Phase 0 gateway (TRD §8 plan). Below threshold → fix message/audience once and retest, or kill.
5. **Concierge fulfillment (first 2–4 weeks after gate).** Founding queues are fulfilled semi-manually on our own deployment on serverless GPU (scripts + a thin internal queue, not the product) while the real gateway is built. NOTE (Dec 31 update): the original "our own Fireworks account" wording is superseded — Fireworks and OpenRouter standard terms bar reselling raw API access, so concierge supply is own-hosted open-weight models, same as revised Phase 0. Customers experience real waits and real output from day one; we learn the true served-value and wait-tolerance numbers before the scheduler is finalized.

**Why ads first:** the code is minor (weeks) and copyable; distribution is the business. Spending $2k to learn whether a stranger pays is cheaper than spending 6 weeks building to learn the same thing. The deposit is the validation instrument — a waitlist email proves curiosity, a $50 refundable deposit proves intent at a $200–250 price point.

## 2. The offer on the page

- **Product framing:** "Standby compute, by the queue. Unlimited background inference for your coding agents — $250/month per queue. No token caps. Your jobs run on idle capacity; when the network is busy, you wait in line instead of getting cut off."
- **Honesty block (required, it's the brand):** how the throttle works, floor speed guarantee, overnight completion framing, current founding-cohort network status. Never advertise raw "unlimited" without the queue explanation on the same page.
- **Founding cohort:** first 25 queues, **$200/mo locked 12 months** (standard price $250), **$50 refundable deposit** today, applied to the first month. Deposit refundable on request any time before launch, and automatically if we don't launch by the stated date.
- **The workflow hook (primary angle):** the approved carrier framing — "Unlimited tokens. No caps. No overages." with the deprioritization line as the product, not fine print. NOTE (Dec 31 update): the earlier writer/reviewer hook ("agents write all night, Claude only reviews") was rejected by Lundin on the landing page and scrubbed from it; do not revive it in ads.

## 3. Message angles to test (one variable at a time)

| # | Angle | Headline draft | Audience signal |
|---|---|---|---|
| A | Offload / protect your flagship pools | "Unlimited tokens. No caps. No overages." (carrier framing; writer/reviewer line rejected Dec 31, do not use) | Claude/Grok Ultra, Cursor, OpenCode users |
| B | Standby / price disruption | "Unlimited inference. You pay with patience, not tokens." | Cost-burned agent builders, indie hackers |
| C | Factory / throughput | "Buy queues, not seats. 10 lanes of background agents, one flat rate." | Dev shops, agency/factory operators |

Each angle gets its own landing variant (same page, swapped hero) and its own tracking. Kill an angle after ~$400 spend with zero deposits; don't spread the budget evenly out of fairness.

## 4. Channels & budget

| Channel | Budget | Why |
|---|---|---|
| X/Twitter ads (dev/agent-builder targeting) | $600–900 | Where agent builders actually live; cheap iteration on angles |
| Creator posts (2–3 dev creators, from the weft creator playbook) | $600–1,200 | A 60-second "my agents ran all night for a flat fee" demo outperforms any ad copy; this is the unfair-advantage channel |
| Google Search (high-intent only: "unlimited LLM API", "OpenCode Go alternative", "cheap DeepSeek API for agents") | $300–600 | Expensive clicks ($5–20); small budget, exact match, measures raw intent |
| Reddit / HN / Discord communities (organic, founder-posted) | $0 | Founder story angle: "I pay $410/mo for AI, so I'm building standby inference" — no astroturfing, post as the founder |

Total test: **$1,500–3,000**, hard stop. No retargeting empire, no brand campaign.

## 5. Metrics & the decision gate

Funnel math at founding economics (contribution ~$56/mo at $200 founding, ~$105 at $250 standard):

- **Cost per deposit target: ≤ $150.** Above $300/deposit, paid acquisition never works even at $250 — channel or message is wrong.
- **Landing → deposit conversion: ≥ 2%** of targeted visits. Below 0.5% after angle fixes = the offer itself is unclear or unwanted.

| Outcome after full test budget | Decision |
|---|---|
| **≥ 10 deposits** (esp. any multi-queue intent) | **BUILD.** Start TRD Phase 0, begin concierge fulfillment, interview all depositors. |
| 5–9 deposits, CAC ≤ $150, strong interview enthusiasm | Build the concierge version only; sell manually to 25 queues before writing the full gateway. |
| < 5 deposits, or CAC > $300 across all 3 angles | **STOP / rethink.** Either the speed-for-unlimited trade is unwanted, or the buyer is someone else. Do not build and hope. |
| Deposits but interviews reveal interactive/low-latency expectations | Reposition or kill — that customer churns in week 1 and poisons word of mouth. |

## 6. What the concierge phase must measure (feeds the TRD)

- Real served list value per queue per week → validates the $250–300 operating target and the 55% cost-ratio assumption.
- Wait tolerance in practice: at what median wait do users complain, escalate to their own flagship models, or churn?
- Model mix + cache-hit ratio on real agent traffic (sizes the Phase 1 fleet decision).
- Reviewer split in the wild: are customers actually using us for drafting and their own Claude/Grok for review, as designed?

## 7. Risks specific to ads-first

- **Ad policy / claim risk:** "unlimited" claims draw platform scrutiny — the honesty block and queue explanation stay on the landing page; ad copy uses "no token caps" language, not bare "unlimited everything."
- **Deposit trust:** refunds must be one-click and instant, stated on the page. A single "they kept my $50" post kills the founding cohort.
- **Competitor fast-follow:** a landing page is public. Accept it — speed of validation matters more than secrecy for a marketing-led product, and the deposit list is the head start.
- **Collecting money pre-product:** keep deposits in Stripe, clearly refundable, launch date stated, update depositors weekly. Boring and clean.
