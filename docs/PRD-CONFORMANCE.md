# PRD Conformance Audit — Standby

**Date:** 2027-01-01 · **Tree audited:** main @ `99d0a60` (branch `docs/prd-conformance`, read-only audit — no code was changed)

**Reconciliation (2027-01-01, integrations 2 + 3):** this audit is a point-in-time record of the tree above. Since it was written, main has merged PRD fix pass 1 + portal wiring (integration 2), then the global floor rate, canary/trust v1, and recurring billing (integration 3). Rows updated in place: §9.1–9.5 and §16.2 (canary, updated on `feat/canary-trust`), §15.5 (flipped to MET, below) with §16.5 and ranked gap #5 annotated. Rows §13.1 (ZDR), §15.4 (refund revocation), §11.7 (dashboard wiring), and the founding-tier rows were superseded by integration 2's merges and are pending a full re-audit — do not read their statuses as current. The summary counts below are the audit's original counts and have NOT been recomputed. Current suite state on the integrated tree: `gateway/check.sh` **ALL CHECKS PASSED** (66 unit tests, 54 smoke phases), `inference/check.sh` **ALL ASSERTIONS PASSED**.
**Scope:** `docs/PRD.md` v0.2 in full, plus the TRD / PHASE0-MODEL / VALIDATION-PLAN sections the PRD defers to, audited against `gateway/` (Blood), `inference/` (Python), `portal/`, `db/`, and the live landing page (`index.html`).
**Method:** every requirement below was checked against the actual code (file/symbol cited), and against deterministic evidence where it exists (Blood unit test names, `gateway/tools/smoke.sh` phase numbers, `inference/check.sh` assertion letters). Marketing claims on the landing page were audited as requirements — depositors will hold us to them.

**Status legend:** MET — implemented and evidenced · PARTIAL — mechanism exists but is incomplete, reduced-fidelity, or unenforced · MISSING — no implementation found · DEFERRED-BY-DECISION — not built, by a recorded decision (decision + date given).

## Baseline verification state (run on this tree, 2027-01-01)

| Suite | Result |
|---|---|
| `gateway/check.sh` | **ALL CHECKS PASSED** — Postgres setup + fresh `standby_test`, source-integrity guard, `blood check`, `blood test` **39/39 passed**, `blood build`, smoke **29/29 phases passed** |
| `inference/check.sh` | **ALL ASSERTIONS PASSED** — phases (a) streaming metering, (b) non-streaming, (c) prefix-cache advisory, (d) backend death + clean requeue, (e) gateway kill -9 + agent reconnect |

The suites prove what they cover. This audit's job is the rest: several PRD requirements have *no* test, smoke phase, or code at all, and two live landing-page claims are contradicted by the implementation. Green checks ≠ conformance.

## Summary counts

| Status | Count |
|---|---|
| MET | 25 |
| PARTIAL | 30 |
| MISSING | 36 |
| DEFERRED-BY-DECISION | 5 |
| **Total requirements audited** | **96** |

The pattern matters more than the totals: the **solvency core is genuinely built and proven** (§3–4: scheduler, two-tranche controller, leases, gateway metering — nearly all MET with named tests), while **everything the PRD promises around that core is thin or absent** — metering fidelity (§5), the entire verification/trust system (§9), the payout engine (§8), the public status surface (§14), the wired dashboard (§11.7), recurring billing (§15.5), and one outright contradiction of the flagship privacy promise (§13.1). Several gaps are invisible to the current test suites because the suites were built feature-by-feature, not claim-by-claim.

---

## 1. Gateway API & drop-in compatibility (PRD §7, TRD §2.1)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 1.1 | `POST /v1/chat/completions`, streaming + non-streaming, OpenAI-compatible | `gateway/main.blood` `begin()` chat handler; smoke 3, 5, 7, 26; inference e2e (a), (b) | MET |
| 1.2 | `GET /v1/models` | `main.blood` — hardcoded 3-model list | MET |
| 1.3 | `GET /v1/queue/status`: position, priority score, current network burst estimate | `main.blood` returns queue, score, served_cents, budget_cents, in_flight, jobs_done — **no queue position, no burst estimate**. Also exposes `budget_cents`, which contradicts the 2027-01-01 customer-language decision (budget dollars never shown to customers; `portal/INVENTORY.md`) | PARTIAL |
| 1.4 | Namespaced request fields `standby: {max_wait_ms, preemptible_ok, min_provider_trust}` | Never parsed anywhere (`grep standby:` in gateway = 0 hits) | MISSING |
| 1.5 | Admission control: reject only on invalid key / interactive-class cap / malformed or oversize context | Invalid key → 401 ✓; unknown model → 400 ✓; **no context-size or body-size limit exists**; concurrency cap gates *dispatch* (`store_tranche`), never admission — background jobs queue instead of rejecting, which matches §2.1's intent | PARTIAL |
| 1.6 | Full OpenAI `messages` semantics (multi-turn history, roles, system prompt) | Chat handler takes `prompt` field else the **first `content` field in the body** (`main.blood`, "Milestone-1 prompt extraction"); the rest of the conversation is silently discarded before the job is stored. The inference agent then sends that fragment as a single user message | PARTIAL |

## 2. Job store & lifecycle (TRD §2.2)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 2.1 | States QUEUED → LEASED → RUNNING → (PREEMPTED → QUEUED) → COMPLETED \| FAILED \| EXPIRED \| CANCELLED | `gateway/core.blood`: only QUEUED / RUNNING / DONE exist in practice; `JOB_FAILED` is a defined constant that is never assigned; no EXPIRED or CANCELLED state, no cancel endpoint, **no attempt counter** (requeues are invisible) | PARTIAL |
| 2.2 | Leases: default 30s, heartbeat-extended; expiry → QUEUED | `core.blood` `store_pull` / `store_expire_leases` / `store_heartbeat`; unit tests "lease: an expired lease requeues the job…" and "lease: chunk posts and heartbeats extend…"; smoke 27, 28 | MET |
| 2.3 | Idempotency: `Idempotency-Key` retries return the same job | `store_submit` per-(queue, key) dedupe; unit test "reattach: same idempotency key lands on the same job"; smoke 5 | MET |
| 2.4 | Reattach by request fingerprint when no key is sent (§2.7) | `fingerprint()` in `main.blood` with `@overflow(wrap)`; unit test "fingerprint: FNV-1a-64 known answers"; smoke 26 | MET |
| 2.5 | `max_wait_ms` (default none); expired jobs return `job_expired` with queue stats | No `max_wait` parsing, no expiry path (grep = 0) | MISSING |
| 2.6 | Job record: messages hash, content encrypted + TTL'd, weighted-value estimate, priority snapshot, lease info, attempt count | `Job` struct (`core.blood`): prompt stored **in plaintext**, no hash, no estimate (value set only at completion; dispatch estimate reuses `max_tokens`), no priority snapshot, no attempt count. Lease info ✓ | PARTIAL |

## 3. Scheduler (TRD §2.3)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 3.1 | Effective priority = priority score × aging boost | `store_pull` burst tier: `second = q.score * aging`, aging = 1 + Δtick/50 | MET |
| 3.2 | Floor guarantee before burst; deficit over trailing window; max-min tiebreak (§13.6 finding) | `store_pull` floor tier (deficit vs `FLOOR_WINDOW` = 60h ring, capped at 10h of floor rate, ordered by −window_sum); unit test "floor fairness: light queue behind a heavy queue gets floor service" | MET |
| 3.3 | Burst allocation proportional to priority scores | Pull-by-pull winner-take-all ordering by score×aging; proportionality emerges only statistically over many pulls, it is not allocated | PARTIAL |
| 3.4 | Provider selection: lowest utilization → highest trust → best TTFT, weighted by delivered performance | Pull model: providers self-select by pulling; the gateway holds **no** utilization, trust, or TTFT data per provider (see §8.3) | MISSING |
| 3.5 | Anti-gaming: linked accounts share a regeneration pool (billing-identity level) | No account/billing-identity concept exists in the store (see §11.5) | MISSING |
| 3.6 | At score < 10, floor-only service (§2.4) | No explicit gate: a score-6 queue still competes in the burst tier (it merely sorts low). The floor *tier* is deficit-driven, not score-driven | PARTIAL |

## 4. Priority score & solvency controller (TRD §2.4–2.5, PRD §8)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 4.1 | Burn proportional to weighted value served | `store_complete`: `score −= BURN_PER_DOLLAR × value` (2.5 pts/$); unit test "controller: score burns with served value and regenerates with rest" | MET |
| 4.2 | Regeneration ≈ full recovery in 20–24h | `REGEN_PER_HOUR` = 100/22h (`config.blood`); same unit test | MET |
| 4.3 | Two-tranche budget: ALL service (burst + floor) draws against B | `store_tranche` dispatch gate; unit test "solvency: a flooding queue can never cost more than 95% of net" | MET |
| 4.4 | Maintenance tranche: whole-job gate, sized ≤15% of net at worst-case ratio | `store_tranche` tranche 1 requires the whole job estimate ≤ maint bucket; bucket refills hourly, capped at 2h; unit test "maintenance gate: an oversized job can never dispatch past budget" | MET |
| 4.5 | Provable worst case ≤ 0.95 × net revenue per queue | Holds in the solvency unit test — **for a $250 queue**. See 4.6 | MET |
| 4.6 | Founding queues ($200) get founding economics: B ≈ $282, maintenance sized on $193.90 net (TRD §2.5 worked example; PHASE0-MODEL) | **Bug.** `NET_PER_QUEUE` is a single constant (242.45, the $250 net) in `config.blood`; `store_budget()` / `store_maint_rate()` derive from it for *every* queue, and the Stripe deposit path (`handle_stripe_event`) provisions with exactly those numbers. The deposit product is the *founding* deposit — so every deposit-provisioned queue gets B ≈ $352.65 instead of ≈ $282 and a maintenance rate sized on $242.45. Worst case per founding queue ≈ 0.95 × $242.45 ≈ **$230 against $193.90 of actual net revenue (≈1.19×)**. The 0.95× proof does not cover the founding cohort as provisioned. `Queue` has no price/tier field at all | MISSING |
| 4.7 | Burn pacing vs linear monthly pace curve | `store_tick`: regen multiplier 1.0 / 0.5 / 0.25 at served-vs-expected pace bands. (The §2.5 "weight decays toward floor" half is realized through the score itself, since burst ordering is score-driven) | MET |
| 4.8 | B recomputed whenever the measured blended cost ratio moves | Ratio is a **static boot-time env var** (`STANDBY_RATIO`, default 0.55); nothing measures a cost ratio (ledger "cost" = value × the same configured ratio — an assumption, not a measurement); B is fixed at queue creation | PARTIAL |
| 4.9 | Global difficulty adjustment: published, bounded ±20%, at most weekly | No mechanism, no config, no publication surface (grep `difficulty` in code = 0) | MISSING |
| 4.10 | Safety margin: targets at 80% of ceiling | `SAFETY_FACTOR` = 0.80 in `store_budget` | MET |
| 4.11 | Controller observability: per-queue score/pace/served-vs-B; network ratio windows; pace & drift alerts (§2.5.7) | `/internal/metrics`: tick, counts, worst_cost_fraction, cached-token aggregates. No per-queue pace deviation, no ratio windows (1h/24h/7d), **no alerting of any kind** | PARTIAL |

## 5. Metering & weighted value (TRD §2.6, PRD §3)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 5.1 | Gateway meters tokens itself; provider-reported counts are never booked | `store_chunk` counts from the stream; `store_complete` books only gateway counts, reports kept as a fraud signal; unit test "metering: a provider that over-reports tokens cannot move the ledger"; smoke 4; inference e2e (a), (d) | MET |
| 5.2 | Gateway tokenizes with the model's own tokenizer per model family | `count_tokens` is a **whitespace stub** — the code comment says so ("Tokenizer stub for milestone 1… Production uses each model's own tokenizer"). Counts differ materially from real tokenizers on code/JSON | MISSING |
| 5.3 | Counts: input, cached-input, output — priced separately in weighted value | Only streamed **output** is counted and valued. Input tokens are never metered (`completion_json` even computes `prompt_tokens` for display and the ledger ignores it); the price table is a single blended $/1M per model (`config.blood model_price`); there is no cached-input class in accounting (only the advisory claim, §7.5) | MISSING |
| 5.4 | List-price table is versioned config with an audit log of changes | Table lives in `config.blood` source (3 models); versioned only by git; no runtime config, no audit log | PARTIAL |
| 5.5 | Discrepancy rule: provider-vs-gateway divergence >2% sustained → trust drop + payout-review log | Per-provider reported totals accumulate (`Store.reports`) but are never compared to gateway counts; no trust score exists to drop (§8) | MISSING |

## 6. Connection & timeout model (TRD §2.7)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 6.1 | Mode 1: streaming hold, headers flushed immediately, SSE keepalives every 10–15s | Chat handler flushes headers + first keepalive on submit; reactor tick re-sends every `STANDBY_KEEPALIVE_SECS` (default 12s); smoke 7 | MET |
| 6.2 | Streaming is SSE *passthrough*: tokens flow as the provider generates | **Buffered, not passthrough.** Provider chunks accumulate in the job's `result`; the held connection receives nothing until the job completes, then `finish_hold` emits the entire text as a single content chunk + `[DONE]`. Time-to-first-token = full generation time | PARTIAL |
| 6.3 | Mode 2: bounded hold ≈240s, then 429 + `Retry-After` = estimated wait, with jitter (§11 risk 7) | Hold default 240s ✓ (`STANDBY_HOLD_SECS`); smoke 3. But `expire_hold` sets `Retry-After` to a **constant 5–9s unrelated to any wait estimate**, and the "jitter" is `(wall_seconds % 5)` — identical for every client expiring in the same second, i.e. a synchronized retry cohort, the exact failure §11.7 warns about | PARTIAL |
| 6.4 | Mode 3: async API — `POST /v1/jobs` → 202 + id; poll `GET /v1/jobs/{id}`; webhook on completion as an option | Submit + poll ✓ (smoke 6); **no webhook callback** anywhere | PARTIAL |
| 6.5 | Mode 4: local sidecar proxy for strict harnesses | Not built | MISSING |
| 6.6 | Stream body actually terminates after `[DONE]` (§10 build note) | `finish_hold` writes `[DONE]` and closes (`Connection: close`) | MET |

## 7. Provider system (TRD §3.1–3.2, PRD §3/§6)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 7.1 | Pull protocol: providers pull/claim jobs; gateway never pushes | `POST /internal/pull` (204 when nothing dispatchable), `/internal/heartbeat`, `/internal/jobs/{id}/chunk|complete`; smoke 4; inference e2e (a)–(e) | MET |
| 7.2 | Provider registration: models + versions + precision, max concurrency, availability windows, reserve %, region, ZDR attestation | No registration endpoint or record. The agent declares only `provider_id` + model list; the gateway's heartbeat handler passes the **raw request body** into `Provider.models` unparsed. No precision/windows/reserve/region/ZDR fields exist on either side | PARTIAL |
| 7.3 | Heartbeat every 5s: active requests, local queue depth, GPU util, KV-cache occupancy, current tok/s — advisory, for dashboards/anomaly detection | Agent sends every 5s: active requests, local waiting (0 by construction), delivered tok/s EWMA, jobs completed/abandoned, cache advisory totals, draining flag, backend health/cache counters (`provider_agent.py Stats.snapshot`, `heartbeat_loop`). **No GPU util, no KV occupancy** (best-effort prefix-cache counters only). And the gateway **discards all of it** — telemetry is never parsed, stored, or exposed | PARTIAL |
| 7.4 | Local admission: agent pulls only when a real slot is free (respecting reserve) | Agent gates pulls on backend health + `STANDBY_MAX_CONCURRENCY` free slots; no reserve-% concept (single-tenant house backend, reserve is meaningless until external providers) | MET |
| 7.5 | Graceful drain: provider signals `draining`, finishes RUNNING jobs, stops pulling; preemption scored | Agent: SIGTERM/SIGINT → drain (stops pulling, finishes in-flight, heartbeats `draining: true`). Gateway never reads the flag (7.3), and mid-job preemption is handled only by lease expiry — no trust scoring exists to score it with | PARTIAL |
| 7.6 | Capacity layer 3 (authoritative): EWMA of delivered tok/s / completed-job rate drives routing weights + payout eligibility | Agent *computes* a delivered tok/s EWMA; the gateway stores nothing and routes nothing by it (see 3.4) | MISSING |
| 7.7 | Stale pull requests expire in 10s (§3.2) | Pull is a synchronous request/response (204 or a job) — there are no outstanding pull requests to expire. Satisfied by construction | MET |

## 8. Payout engine (TRD §3.3, PRD §4)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 8.1 | Per-queue pool = $175 × queue-months; split pro-rata by weighted value served *for that queue*; $25 minimum with rollover; per-provider payout report | **No payout code exists.** `grep payout` in `gateway/` + `inference/` returns only comments saying accounting ignores advisory fields. No pool ledger, no split computation, no report | MISSING |
| 8.2 | Floor monitor: trailing 7-day blended payout % per model; <15% of list → alert + provider auto-pause right engages | No monitor, no blended-rate computation, no auto-pause mechanism | MISSING |
| 8.3 | Provider floor protection (PRD §4): providers may auto-pause a model whose blended rate stays below the published floor | Nothing published, nothing to pause against (agent has no per-model pause control) | MISSING |

## 9. Verification & trust (TRD §5, §4.4, §11 risk 4)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 9.1 | Canary probes at ~0.5–1% of traffic per provider/model: fingerprint prompts, capability needles, performance profiles | **v1 built** (branch `feat/canary-trust`): probe rounds through the normal pull protocol per (provider, model) — cache pair + capability needle + gateway-measured perf profile (TTFT / delivered tok-s EWMA) on every probe. Fingerprint prompts in the logprob sense remain v2 (see 9.4). Cadence is time-based (`STANDBY_CANARY_INTERVAL_SECS`), not a traffic fraction | PARTIAL |
| 9.2 | Trust score 0–1: starts 0.5, gates traffic share, hard fail → share to near-zero | **Built**: per-(provider, model) score starts at 0.5, +0.1 pass / −0.2 fail / hard fail caps at 0.2; below 0.6 the scheduler serves the pair canary traffic only (a binary gate — v1 has no partial traffic shares to grade). Persisted via trust events + snapshot lines; smoke 44–48 (merged numbering) | MET |
| 9.3 | Cache-behavior canary: same long prefix twice; second request must show hit profile; cache-off providers scored down (§4.4) | **Built**: fixed ~870-token prefix sent twice per round; the second send is judged on gateway-measured TTFT vs the first (≤ ½ = hit) against the advisory claim — claimed hit + no measured hit = hard fail (the §13.9 lie), no hit + no claim = fail. Smoke 45 catches a cache-liar stub by measurement | MET |
| 9.4 | Tool-calling / format-conformance canaries per provider + model + template hash; model snapshots pinned (§11 risk 4) | Not implemented (v2). v1's needle covers exact-format instruction following only; no tool-call probes, no template hash, no snapshot pinning | MISSING |
| 9.5 | Providers report cached tokens per job, cross-checked against canaries + TTFT distributions; over-reporting degrades trust | Report path ✓ (as before). Cross-check ✓ **v1 form**: real-job raw claims are banked per (provider, model); a failed cache verdict with ≥ 3 banked jobs claiming ≥ 50% cached in aggregate costs an extra −0.1 and flags the record (`cross_check_failed`, smoke 47). TTFT-distribution comparison beyond the EWMA remains v2 | PARTIAL |

## 10. Caching & session affinity (TRD §4.4, §11 risk 1)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 10.1 | Prefix caching ON in the house engine (SGLang RadixAttention / vLLM APC) — conformance requirement | Engine is external (SGLang/vLLM on the droplet); launch configuration with prefix caching is *documented* in `inference/README.md`. Nothing has run on a GPU yet | DEFERRED-BY-DECISION — GPU serving test pending Lundin's DigitalOcean account (2027-01-01) |
| 10.2 | Session affinity: a session is pinned to one provider for its life; LPM only for recovery | The gateway has **no session concept**: `Job` carries no session id, the chat handler discards all but the first message (1.6), and pulls are session-blind. (Launch impact is nil under the single-GPU decision — one node is its own affinity domain — but the gateway mechanism the TRD assigns to the gateway does not exist) | MISSING |
| 10.3 | Session & prefix discipline: stable session identity; gateway never mutates/reorders/re-templates a session's prompt | Agent side ✓: prompt forwarded byte-for-byte as one user message (`run_job`, §4.4 comment). Gateway side ✗: no session identity exists, and the prompt is *truncated* to the first content field before the agent ever sees it | PARTIAL |
| 10.4 | Tiered KV residency (HBM → DRAM → NVMe); warm pool sized to trailing floor demand; scale-down drains sessions first | Engine/droplet-side; nothing implemented or measurable pre-GPU | DEFERRED-BY-DECISION — GPU serving test pending Lundin's DigitalOcean account (2027-01-01) |
| 10.5 | Cache hit rate published on the status page | No status page exists (§13.1); metrics expose raw advisory totals only | MISSING |
| 10.6 | Session quantum: a started session gets a time-boxed burst window for follow-up turns (§11 risk 1) | Not implemented; depends on 10.2 | MISSING |

## 11. Accounts, portal & roles (PRD §3/§6/§7, OAUTH-DESIGN.md)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 11.1 | Portal login: OAuth (GitHub + Google), PKCE, hashed sessions, session/API-key separation | `gateway/oauth.blood` + `handle_auth`; smoke 20–24 (mock provider e2e: login, linking, kill -9 session survival, logout); unit tests incl. PKCE vector and hashed-token known answers | MET |
| 11.2 | Live OAuth app registrations so real users can log in | Providers configure from env only; no GitHub/Google apps registered | DEFERRED-BY-DECISION — OAuth on hold (Lundin, 2027-01-01) |
| 11.3 | Roles Owner/Admin/Viewer on queue memberships | Data layer ✓: `queue_members` role CHECK constraint, `oauth_add_member`, `/portal/me` returns memberships with roles, unit test asserts `oauth_member_role == "owner"` (smoke 23 provisions an owner). **Enforcement ✗: no route anywhere checks a role** — there is no member-facing queue API for a role to gate | PARTIAL |
| 11.4 | Portal members free and unlimited, forever | No member metering or member charge exists anywhere in the system | MET |
| 11.5 | Account: one billing owner per customer organization; queues belong to accounts | No Account entity exists. Ownership is per-queue (`queue_members`); there is no organization aggregate, no billing-owner record, no cross-queue account view | MISSING |
| 11.6 | Queue packs (5/10/25) with per-queue project/cost-center tags (PRD §6 story; §7 puts packs *UI* out of v1, "manual setup OK") | No pack concept, **no tag field on `Queue`** — even manual tagged setup is impossible today. Provisioning creates one bare queue at a time (admin API or one deposit = one queue) | MISSING |
| 11.7 | Customer dashboard: queue status (position, current burst speed, priority score), usage in weighted value, job history — live data | `portal/dashboard.html` is a static skeleton with SAMPLE-tagged hard-coded numbers; every action (`New queue`, `Create key`, `Revoke`, `Invite member`, logout) is a `data-placeholder` toast (`portal/portal.js`). It never calls `/portal/me`, `/v1/queue/status`, or any API. There is also **no job-list endpoint** for it to call (only `GET /v1/jobs/{id}`) | MISSING |
| 11.8 | API keys: rotatable, scopeable, multiple keys per queue sharing the queue's caps (§2.1) | One key hash per queue (`Queue.key_hash`); rotation = revoke + reprovision under a *new* queue id (documented milestone-2 simplification; revocation is terminal for the id); no scoping beyond queue binding | PARTIAL |
| 11.9 | Settings surface: identities linked/unlinkable, session list/revocation | `portal/settings.html` renders sample identities/sessions; Unlink buttons are placeholders; no unlink or session-list API routes exist (`POST /auth/logout` only) | PARTIAL |

## 12. Inference service (TRD §1 principle #4, §4.3, §9 launch configuration)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 12.1 | Inference service is standalone; integrates with the gateway only through the pull protocol | `inference/provider_agent.py` (stdlib-only Python); inference e2e (a)–(e) run the real gateway + agent + mock backend over HTTP | MET |
| 12.2 | Tiered residency (HBM → DRAM → NVMe → network) + fast loader (mmap shards, parallel fault-in, WillNeed) for model swaps | Not implemented — the agent delegates all serving to an external SGLang/vLLM process; no loader exists in the repo (only the §13.7 bench from the spike phase, not in this tree) | MISSING |
| 12.3 | Queue-aware prefetch: inference service subscribes to the gateway's demand signal (queued jobs by model) | No demand-signal feed exists on either side; the pull loop is the only demand channel | MISSING |
| 12.4 | Single-GPU launch: one hero model (DeepSeek V4.1 Flash), droplet snapshot recovery, warm cache | Model map defaults to the one hero model ✓; droplet recipe + snapshot procedure documented in `inference/README.md`; no droplet exists yet | DEFERRED-BY-DECISION — GPU serving test pending Lundin's DigitalOcean account (2027-01-01) |
| 12.5 | Models at launch (PRD §7): DeepSeek V4.1 Flash, GLM 5.3 Flash, GLM 5.3, Kimi K3.1 Pro, Qwen flagship | Gateway price table has 3 of 5 (`deepseek-flash`, `glm-5.3`, `kimi-pro`); **GLM 5.3 Flash and Qwen are absent**. Consistent with the Jan 1 single-hero-model decision and the DeepSeek-only page copy, but the PRD §7 list itself is not fully represented even as config | PARTIAL |

## 13. Data, privacy & security (TRD §6, PRD §10)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 13.1 | **ZDR by default:** prompt/response content held only in memory / encrypted job store for the job's lifetime + short TTL (default 24h, configurable to 0); after completion, metadata only | **Violated.** `persist.blood ev_submit_body` writes the **full prompt** into the Postgres event log; `ev_complete_body` writes the **full response text**; `snapshot_text` (line 206) serializes every job's prompt *and* result into every snapshot. Events/snapshots are retained indefinitely, unencrypted, and completed jobs are never pruned from the store. Content outlives the job forever — the opposite of the requirement | MISSING |
| 13.2 | API keys hashed at rest | BLAKE2b-512 only; unit test "auth: key hash is BLAKE2b-512 (known answer…)"; plaintext shown once at provisioning / written to the 0600 outbox on deposit | MET |
| 13.3 | Full audit log of key use | Job events carry queue + idempotency key + outcomes (an audit trail of *jobs*); there is no distinct key-use log (auth failures, admin actions beyond queue create/revoke events) | PARTIAL |
| 13.4 | Per-queue / per-account submission rate limits (runaway-agent protection) | None — a client can submit unbounded jobs; the store's jobs vector grows without limit (grep `rate.limit` = 0) | MISSING |
| 13.5 | Encryption in transit everywhere | Gateway is plaintext HTTP bound to 127.0.0.1 by design (TLS terminates at the Weft edge/proxy per TRD §10); provider traffic is localhost at launch. True only once the deploy topology is in place | PARTIAL |
| 13.6 | Provider routes are internal-only and safe to expose to provider agents | `/internal/pull`, `/internal/heartbeat`, `/internal/jobs/*` have **no authentication at all** — any process that can reach the port can pull jobs (and read customer prompts), fake completions, or impersonate a provider. Localhost binding is the only barrier today | PARTIAL |

## 14. Observability & public status (TRD §7, PRD §10)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 14.1 | Public status page: network burst speed estimate, median queue wait by priority band, per-model supply status, updated every 60s | **No status page or status endpoint exists.** The landing page's ticket is a static mock, honestly labeled PREVIEW / "Not live traffic" (`index.html` lines 313–333) — but nothing live stands behind it | MISSING |
| 14.2 | Internal observability: per-queue burn/regen, per-provider effective capacity, trust events, payout dilution monitor, house margin per weighted-$ | `/v1/queue/status` (per-queue score/served) + `/internal/metrics` (counts, worst-cost fraction, cache aggregates) only. No per-provider capacity view (7.3), no trust events (none exist), no dilution monitor (8.2), no margin reporting | PARTIAL |
| 14.3 | Alerting: blended payout <20% (7d), canary hard fail, Provider #0 error rate >2%, median wait > SLA band 30m | No alerting code or config anywhere | MISSING |

## 15. Billing, deposits & validation mechanics (PRD §4/§7, VALIDATION-PLAN)

| # | Requirement | Where / evidence | Status |
|---|---|---|---|
| 15.1 | $50 refundable deposit → exactly one founding queue provisioned, idempotent under Stripe redelivery | Stripe webhook (`stripe.blood` HMAC verification with RFC 4231 vectors; `handle_stripe_event`); `store_record_deposit` keys idempotency on the event id; smoke 15–19 (incl. kill -9 dedupe) | MET |
| 15.2 | API key delivered to the depositing customer | Dev mechanism only: plaintext key appended to `<data dir>/outbox.jsonl` (mode 0600) for manual operator handoff | PARTIAL |
| 15.3 | Email delivery of keys + weekly depositor updates | Not built | DEFERRED-BY-DECISION — email via Weft/Postmark at deploy time (Lundin, 2027-01-01) |
| 15.4 | Refundability: refundable any time before launch; automatically refunded if we don't launch (page promise, `index.html` line 390) | No refund path in code: the webhook acknowledges and ignores every event except `checkout.session.completed` — **a refunded deposit does not revoke its queue**, and there is no auto-refund mechanism. (The one real test-deposit refund still waits on a manual Stripe-dashboard approval click) | PARTIAL |
| 15.5 | Stripe subscriptions per queue ($250/mo; $200 founding locked 12 months), deposit applied to month one (PRD §7 billing) | **Built** (branch `feat/recurring-billing`, merged in integration 3): live Stripe catalog (founding $200/mo and standard $250/mo products/prices + `standby-deposit-50` coupon); deposits record the checkout customer; `POST /admin/deposits/{id}/convert` + operator tool (`tools/stripe_convert.py`) create the subscription exactly once with the deposit-credit coupon attached; lifecycle webhooks (`invoice.paid` / `invoice.payment_failed` → past_due grace / `customer.subscription.updated` / `deleted` → cancel + revoke) tracked per deposit (`subreq`/`substate` events); portal shows the plan per queue. Store lifecycle unit test + smoke phases 49–54 (merged numbering) | MET |
| 15.6 | Split accounting: $175 of each fee forms that queue's provider pool; $75 gateway keep (PRD §4) | No pool/keep ledger exists; the only money constants are the controller's `NET_PER_QUEUE` (see 4.6, 8.1) | MISSING |
| 15.7 | Payments-fraud mitigations: 3-D Secure, first-month served-value ramp for new accounts (§11 risk 8) | Neither exists in gateway or checkout configuration (the Payment Link is a stock Stripe link; no ramp concept in provisioning) | MISSING |

## 16. Landing-page claims vs implementation (index.html — audited as requirements)

| # | Claim (verbatim) | Reality | Status |
|---|---|---|---|
| 16.1 | "Zero data retention. Prompts pass through to the provider running your job. We meter counts, never content." (line 368) | False today — see 13.1: full prompts and full responses persist indefinitely in Postgres events + snapshots | MISSING |
| 16.2 | "The model you asked for is the model you get. Daily canary checks verify every provider — failures get deranked." (line 369) | Canary checks + deranking now exist (9.1–9.3, 9.5 on `feat/canary-trust`); the claim becomes operationally true when the prober is enabled in production with a daily interval (`STANDBY_CANARY_INTERVAL_SECS=86400`). "The model you asked for is the model you get" is verified only to needle depth in v1 — identity fingerprinting is v2 (9.4) | PARTIAL |
| 16.3 | "The throttle rules are published. Burn rates, regeneration, and floor speed live on the public status page." (line 367) | No public status page exists (14.1); the rules live in `config.blood` and the TRD, neither of which is a public page | MISSING |
| 16.4 | Status ticket: burst ~812 tok/s, floor 180 tok/s, median wait ~15 sec | Labeled PREVIEW / "Illustrative launch configuration… Not live traffic" — honest as a mock. But the gateway cannot currently *produce* any of these numbers (no burst estimate, no wait tracking, floor exists only as a $ value rate) | PARTIAL |
| 16.5 | Deposit copy: "$50, applied to month one, refundable any time before launch; if we don't launch, it's refunded automatically" (line 390) | Deposit + provisioning ✓ (15.1); "applied to month one" now has its mechanism — the `standby-deposit-50` coupon attached at conversion (15.5); "refunded automatically" still has no mechanism (15.4) | PARTIAL |

---

## Gaps ranked

### Launch-blocking (fix before real customers / before the claims behind them collect money)

1. **ZDR is violated by the persistence layer** (§13.1, claim §16.1). Full prompts and full responses are written to Postgres events and every snapshot, retained forever, unencrypted — while the landing page sells "We meter counts, never content." *Fix:* stop persisting content — submit events carry a prompt hash + token counts only, completion events carry counts only; results live in memory for delivery/reattach within a short TTL; prune completed job records; add a regression test asserting a canary prompt string never appears in the events/snapshots tables.
2. **Founding-cohort solvency bug** (§4.6). Deposit-provisioned queues are founding ($200) but receive the $250 budget and maintenance sizing; worst case ≈1.19× founding net revenue — the 0.95× guarantee does not cover the only customers who can currently exist. *Fix:* add a price tier to queue provisioning (deposit product → founding B ≈ $282, maintenance from $193.90 net), thread it through `store_add_queue_full`, and pin it with a unit test on the founding numbers.
3. **Canary/trust system does not exist, but the landing page promises it** (§9.1–9.4, claim §16.2). "Daily canary checks verify every provider — failures get deranked" is currently untrue, and TRD §5 is the product's stated defense against the exact fraud that embarrassed competitors. *Fix:* either build canary v1 (synthetic fingerprint jobs through the pull protocol + a trust field that gates `store_pull` eligibility) or remove the claim from the page until it exists. **Status: canary v1 built on `feat/canary-trust`** (probe rounds + trust gating + §4.4 cross-check; rows 9.1–9.5, 16.2 updated above; identity fingerprinting remains v2).
4. **Dashboard is not wired** (§11.7). The PRD §7 customer dashboard renders hard-coded sample data; no page calls any API; no job-list endpoint exists. A depositor who logs in after launch sees fiction. *Fix:* session-guarded portal API (queue status + jobs list, reusing `/portal/me` identity), dashboard fetches it, sample tags removed.
5. **No recurring billing** (§15.5, §15.6). The $200/$250-per-month charge — the entire revenue model — has no implementation; only the $50 one-time deposit exists, and "applied to month one" has nothing to apply to. *Fix:* Stripe Billing subscription per queue created at launch conversion (deposit as credit), with subscription state driving queue activation/suspension. **Status: §15.5 built on `feat/recurring-billing` and merged in integration 3** (live catalog, conversion + lifecycle, portal plan; smoke 49–54). §15.6 (the $175/$75 pool/keep split ledger) remains open — it belongs to the payout engine (§8).
6. **Chat completions silently truncate conversations** (§1.6, §10.3). Only the first `content` field survives; a real OpenCode/Claude Code multi-turn request loses its system prompt and history before serving. This breaks the PRD §7 drop-in promise in the most common real request shape. *Fix:* carry the full messages array (roles + contents, byte-stable) through the job record to the provider payload.

### Should-fix (before or shortly after launch)

7. **Metering fidelity** (§5.2, §5.3): whitespace token counter, output tokens only, one blended price. Weighted value — the unit for budgets, payouts, and dilution — currently prices the minority of agent-traffic tokens (input is the bulk and is free in our accounting). *Fix:* per-family tokenizers, meter prompt tokens at submit, split the price table into input/cached/output classes.
8. **Streaming is buffered, not passthrough** (§6.2): clients get one giant chunk at completion; TTFT equals full generation time. *Fix:* forward provider chunks to held streaming connections as they arrive (the reactor already tracks held conns per job).
9. **No public status page** (§14.1, claims §16.3–16.4): the transparency centerpiece of the brand has no endpoint and the gateway computes none of its numbers (burst estimate, median wait by band, per-model floors). *Fix:* a `/status` JSON + page fed from store aggregates; add wait-time tracking per job to make median-wait real.
10. **Refunds don't propagate** (§15.4): a refunded deposit leaves a live, funded queue; no refund webhook handling; the promised automatic no-launch refund has no mechanism. *Fix:* handle `charge.refunded` / refund events → revoke the queue + record the refund; add the no-launch auto-refund job once a launch date is set.
11. **Retry-After is decorative** (§6.3): constant 5–9s, second-quantized pseudo-jitter that synchronizes retries. *Fix:* estimate from the queue's current position/pace and add per-request random jitter.
12. **`/v1/queue/status` is both incomplete and over-exposed** (§1.3): missing position + burst estimate (its TRD §2.1 spec), and it leaks `budget_cents` to customers against the customer-language decision. *Fix:* add position/burst fields; drop the budget field from the customer surface.
13. **Provider telemetry is generated and then thrown away** (§7.3, §7.6, §5.5): the gateway stores the raw heartbeat body as a string; delivered-performance EWMA, discrepancy checks, and per-provider capacity views are all absent. *Fix:* parse heartbeat telemetry into the `Provider` record; compute the §2.6 discrepancy flag; expose per-provider aggregates in `/internal/metrics`.
14. **No submission rate limits** (§13.4): runaway-agent protection (TRD §6) is unimplemented; unbounded submissions grow the in-memory job store forever (compounding §13.1). *Fix:* per-queue submit rate + outstanding-job caps with a clear 429.
15. **`/internal/*` provider routes are unauthenticated** (§13.6): localhost binding is the only control; anything that reaches the port can pull jobs and read prompts. *Fix:* per-provider bearer token issued at provisioning, checked on internal routes (deploy proxying stays as a second layer, not the only one).

### Later-phase (designed, sequenced, not launch scope)

16. **Difficulty adjustment** (§4.9) — needs a measured cost ratio first (§4.8); the mechanism is small once ratio telemetry exists.
17. **Payout engine + floor monitor + auto-pause** (§8.1–8.3) — with house-only supply this is internal accounting; it becomes load-bearing the day an external provider is onboarded (Phase 2).
18. **Session affinity + session quantum** (§10.2, §10.6) — nil impact under the single-GPU launch configuration; required before multi-node Phase 1 routing.
19. **Account aggregate, queue packs, cost-center tags** (§11.5, §11.6) — factory customers will ask; the schema change is small if done before real accounts exist.
20. **Async completion webhooks + sidecar proxy** (§6.4, §6.5) — harness-compatibility upgrades once real harness timeout data arrives.
21. **Residency manager, fast loader, queue-aware prefetch** (§12.2, §12.3) — Phase 1 fleet work; the demand signal can ride the existing heartbeat channel when built.
22. **Multiple keys per queue + true rotation** (§11.8) — current revoke-and-reprovision is workable at founding scale.
23. **`max_wait_ms`, job expiry, namespaced `standby:` fields** (§1.4, §2.5) — API completeness; no customer has asked yet because no customer has connected.
24. **Linked-account anti-gaming regen pool** (§3.5) and **first-month served-value ramp** (§15.7) — abuse economics that matter at open signup, not for a 25-queue founding cohort.
25. **Per-model license verification record** (PRD §9) — no artifact exists in the repo for DeepSeek/GLM/Kimi/Qwen license checks; a one-page ops record closes it before the GPU test serves real traffic.

*End of audit. No code was changed on this branch; the two check suites were re-run as the baseline and their results are recorded at the top.*
