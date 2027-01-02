# GPU-TEST.md — DigitalOcean GPU serving test runbook

Prepared 2027-01-02. Operator: whoever holds Lundin's DO credentials on
test day. This runbook executes top-to-bottom; every measurement has a
pass/fail line and the decision it informs. Fill in the Results table
(§9) as you go — the founding cohort cap is *published from those
numbers*, not from this document's expectations.

Companion docs: TRD §4.1/§4.4/§13.6/§13.9 (design + spike baselines),
PHASE0-MODEL addendum (single-GPU launch economics), inference/README.md
(provider agent contract + config).

---

## 0. Read this first — the finding that reshapes the test

The launch decision on file (TRD, Jan 1, 2027) says "a DigitalOcean GPU
droplet (single H100-class)". **The pinned hero model does not fit on a
single GPU, and never did:**

- `deepseek-ai/DeepSeek-V4.1-Flash-1214` is a 763B-parameter MoE
  (552B backbone + ~196B Engram lookup tables, ~16.8B active/token).
- Official weights (FP4 experts + FP8 dense, as released): **≈470–475
  GiB on disk** — 48 safetensors shards totalling 510,296,708,312 bytes
  (≈475.25 GiB) measured on the base snapshot; 468 GiB per the VRAM
  reference. BF16 would be ~1.5 TB. There is no smaller official
  precision; the compression is already spent.
- The reference serving footprint is **8× 80 GB GPUs, tensor-parallel**
  ("tight" per the AxForge catalog). KV cache is *not* the problem —
  this architecture's cache is ~0.9–3.2 KB/token, so even 128K-token
  contexts cost ~0.1–0.4 GiB per request. Weights are the wall.

Consequences, stated plainly:

1. The cheapest DigitalOcean configuration that can serve the pinned
   model is the **8×H100 GPU Droplet at $35.28/hr on-demand** — a
   single *droplet* (one node, NVLink, cache stays warm — the spirit of
   the launch decision), but **8× the hourly rate** the Phase 0 model
   assumed ($1.50–2.50/GPU-hr, ~$1,100–1,800/mo). Run 24/7 on-demand it
   is **$25,401.60/mo** (720 h). TRD already demands the launch math be
   re-run on the real DO number before the cohort cap is published;
   §8 of this runbook is that re-run, and it may return a **no-go on
   the launch configuration** (not on the test — the test is how we
   find out). Do not soften this in the results report.
2. Substituting a smaller/pruned community build (e.g. REAP-pruned
   variants at ~150–340 GiB) is **not** an operator decision: TRD §11
   risk 4 pins the snapshot because 1214 ≠ 1017 under one name, and
   §5 canary/precision honesty exists precisely to stop silent model
   substitution. If the economics force that conversation, it is
   Lundin's, with the canary implications on the table.
3. The test itself is still cheap (~$210 expected, §10) and every
   measurement below is still the measurement the launch needs.

---

## 1. SKU decision

Prices: DigitalOcean documentation, Droplet pricing page
(docs.digitalocean.com/products/droplets/details/pricing/, last
verified by DO 2026-12-21, read 2027-01-02), cross-checked against
digitalocean.com/pricing/gpu-droplets as read 2027-01-02 by
askgpu.com — both agree.

| Option | Config | On-demand | Fits 475 GiB weights + KV? | Verdict |
|---|---|---|---|---|
| 1× H100 | 1× 80 GiB HBM, 20 vCPU, 240 GiB RAM | $4.41/hr | **No** — 80 GiB ≪ 475 GiB | Insufficient at any price |
| **8× H100** | 8× 80 GiB HBM (640 GiB), NVLink node | **$35.28/hr** | Yes — ~544 GiB usable at mem-fraction 0.85, ~69 GiB spare for KV/activations | **Primary** |
| 8× H200 | 8× 141 GiB HBM (1,128 GiB) | $35.76/hr | Yes, with large KV headroom | **Fallback** if H100 has no capacity, or if M3/M5 show KV pressure |
| 8× MI300X | 8× 192 GiB | $20.72/hr | Fits on paper | Not chosen: SGLang's V4.1 path (DSV4 attention, FlashInfer MXFP4 MoE) is NVIDIA-first; AMD support for this arch is unverified. Revisit only as a cost investigation, never mid-test. |

Reserved/commit pricing exists (12-month H100 reserved listed at
$3.26/GPU-hr ≈ $26.08/hr for 8×, via DO sales) — a launch decision
lever, irrelevant to a one-day test. Spot GPU Droplets do not list an
8×H100 configuration and can be reclaimed; not used.

**Regions** (DO GPU availability doc, last verified 2026-12-17):
on-demand H100 exists only in **NYC2, AMS3, TOR1**; H200 in NYC2, ATL1.
Use **NYC2** (US, closest to the operator and to the eventual Weft
deployment). Availability tables show where plans are *offered*, not
live capacity — §3 step 1 verifies capacity before anything else.

**Account constraint (plan around it):** DO caps GPU Droplets per
account tier — reporting consistently shows Tier 1 = 0 GPUs, rising to
16 at Tier 5 — and new accounts have reported being blocked from large
GPU Droplets pending billing history or prepayment. An 8-GPU Droplet
needs a GPU limit ≥ 8. **The limit-increase request goes in days
before test day** (see §11); discovering a limit of 1 at 09:00 on test
day wastes the day.

**Billing trap:** GPU Droplets **bill at full rate while powered off**
(capacity stays reserved). Only *destroying* the Droplet stops the
meter. §10 teardown is written accordingly — "power off and sort it
out tomorrow" is a $35.28/hr decision.

Per-GPU plan contents (DO pricing page): 20 vCPU, 240 GiB RAM,
720 GiB NVMe boot disk, 5 TiB NVMe scratch disk, 15,000 GiB transfer
included. Confirm the 8× node's totals in the console at creation and
record them in §9 (third-party listings disagree on node RAM:
960 GiB–1,920 GiB; the weights + Engram host tables fit either way).

---

## 2. Topology — everything on the droplet

```
                 ┌───────────────────── DO droplet (NYC2) ─────────────────────┐
                 │                                                             │
  operator ──SSH─┼──> bench driver ──> gateway :8795 ──pull──> provider agent │
                 │                          │                        │         │
                 │                     Postgres :5432               v         │
                 │                                              SGLang :30000 │
                 │                                              8×H100, TP8   │
                 └─────────────────────────────────────────────────────────────┘
```

All four processes on the droplet, all traffic on loopback. Why:

- **Zero config change.** The provider agent's defaults *are* this
  topology: gateway `http://127.0.0.1:8795`, backend
  `http://127.0.0.1:30000/v1`, model map
  `{"deepseek-flash": "deepseek-v4.1-flash-1214"}`. Verified locally
  2027-01-02 (§12): the full path runs against a dummy backend on a
  non-default port with a renamed model id using env vars alone — and
  with SGLang launched per §5, not even the env vars are needed.
- **Measurement purity.** TTFT and tok/s are the product being
  measured; routing chunk traffic over the public internet would
  corrupt both with WAN latency and jitter.
- **No public attack surface.** The gateway's `/internal/*` provider
  endpoints never leave the box. The only inbound port is SSH.
- The gateway is a single static Blood binary + local Postgres; the
  droplet (160 vCPU class) won't notice it next to SGLang.

Firewall (DO cloud firewall on the Droplet): inbound **22/tcp from
the operator's IP only**; everything else denied. SGLang binds
`127.0.0.1` (§5). After bring-up, `ss -tlnp` must show no
0.0.0.0 listener except sshd — record the check in §9.

---

## 3. Provisioning

Pre-flight (before creating anything):

1. **Capacity + limit check.** With the API token (§11):
   `curl -s -H "Authorization: Bearer $DO_TOKEN" https://api.digitalocean.com/v2/sizes | jq '.sizes[] | select(.slug|test("gpu-h100x8"))'` —
   confirm the 8×H100 size exists, its `price_hourly`, and that `nyc2`
   is in its regions. If the account's GPU limit blocks creation,
   stop: the limit increase (§11) is the critical path, not a
   workaround item.
2. Record start time **T0** — billing runs from Droplet creation to
   destruction, and §10's cost math reads this clock.

Create (console or doctl; slugs confirmed in step 1):

```
doctl compute droplet create standby-gpu-test \
  --region nyc2 \
  --size gpu-h100x8-80gb \
  --image gpu-h100x8-base \
  --ssh-keys <Lundin's key fingerprint> \
  --tag-names standby-gpu-test
```

- Image: DO's AI/ML GPU base image for multi-GPU NVIDIA
  (`gpu-h100x8-base`) ships the NVIDIA driver preinstalled. If the
  exact slug differs in the console, pick the AI/ML-ready Ubuntu image
  for 8-GPU NVIDIA — the requirement is: `nvidia-smi` works on first
  login with no driver install.
- Attach the §2 firewall at creation.

Verify on first SSH:

```
nvidia-smi        # must show 8× H100 80GB, driver + CUDA versions — record them
df -h             # 720 GiB boot + 5 TiB scratch NVMe
free -g           # host RAM total — record (Engram host-table lever, §5 note)
```

**T1 = SSH-ready time.** (Cold-start segment 1: T1 − T0.)

### 3.1 Weights download

Weights go on the **scratch NVMe** (5 TiB), not the boot disk — the
§7 snapshot story cares about the configured stack, and scratch is
the fast tier:

```
mkdir -p /mnt/scratch/models
pip install -U "huggingface_hub[hf_transfer]"
HF_HUB_ENABLE_HF_TRANSFER=1 hf download deepseek-ai/DeepSeek-V4.1-Flash-1214 \
  --local-dir /mnt/scratch/models/DeepSeek-V4.1-Flash-1214
du -sh /mnt/scratch/models/DeepSeek-V4.1-Flash-1214   # expect ≈475 GiB, 48 shards
```

**T2 = download complete.** 475 GiB is the long pole of setup: at
datacenter-to-HF speeds expect 15–60 min. If it projects past 90 min,
note it in §9 — download time is a real input to the node-recovery
story (a dead node re-images from snapshot; it does not re-download).

### 3.2 Serving runtime — verify support BEFORE the download finishes

Do this while §3.1 runs; it fails fast and cheap. V4.1 support landed
in SGLang in late 2026 (native checkpoint loading from 2026-11-04 per
the NVIDIA model card; the `deepseek_v41` architecture is **not** in
older/stable images). Pin a V4.1-capable build and record the exact
image digest in §9:

```
docker pull lmsysorg/sglang:dev-cu13-dsv41   # or the current V4.1-capable tag
docker run --rm lmsysorg/sglang:dev-cu13-dsv41 \
  python3 -m sglang.launch_server --help | grep -E 'dsv4|deepseek' 
```

Confirm the build lists the `dsv4` attention backend and a
DeepSeek-V4.1 tool-call parser (spelling varies by build:
`deepseekv41`, `deepseek_v41_1214` — use what the installed build
actually lists, and write down what you used). If no available SGLang
build passes this check, stop and report — do not improvise a runtime
swap to vLLM mid-test without noting it as a deviation (vLLM needs its
own MXFP4-Engram-capable build for this checkpoint).

### 3.3 Gateway + Postgres + agent on the droplet

```
git clone https://github.com/Weftsh/standby && cd standby
git checkout <the commit recorded in §9 — start from main 005605e or later>
bash db/setup-local.sh            # installs/starts Postgres, creates role+db
# Blood 0.0.29 toolchain: install per ~/docs or copy ~/.blood from the dev VM
cd gateway && blood load . && blood build     # produces ./standby_gateway
openssl rand -hex 32              # STANDBY_PROVIDER_SECRET — same value both sides
```

Run order is §5 (SGLang) → gateway → agent. Gateway env for the test:
`STANDBY_PORT=8795`, `STANDBY_DATABASE_URL` (the setup-local URL),
`STANDBY_PROVIDER_SECRET`, `STANDBY_ADMIN_TOKEN` (operator-chosen).
Create the throwaway `standby_inference` database the same way
inference/check.sh does if you run the §6 variant.

---

## 4. Startup sequence (after §3.3 install, §5 engine)

Run in this order — engine, gateway, agent — each in its own tmux
pane so logs survive the operator's SSH session:

```
# 1. SGLang (§5 command) — wait for GET /v1/models to answer (T4)
curl -s http://127.0.0.1:30000/v1/models

# 2. Gateway
cd ~/standby/gateway
STANDBY_PORT=8795 \
STANDBY_DATABASE_URL=postgresql://standby:standby@127.0.0.1:5432/standby \
STANDBY_PROVIDER_SECRET=<the §3.3 value> \
STANDBY_ADMIN_TOKEN=<operator-chosen> \
./standby_gateway &
curl -s http://127.0.0.1:8795/health

# 3. Provider agent — NO env overrides; the defaults are the contract
cd ~/standby/inference
STANDBY_PROVIDER_SECRET=<the §3.3 value> python3 provider_agent.py
# agent log must show: backend_healthy: true,
# resident_models: ["deepseek-v4.1-flash-1214"]
```

(The one env var the agent does need is the provider secret, because
the gateway is secret-gated per Fix E; URL and model map stay at
their shipped defaults.) Then the §2 listener check:
`ss -tlnp` — only sshd faces 0.0.0.0.

## 5. SGLang serve command

Synthesized from the measured day-0 8-card recipe for this checkpoint
(SGLang, TP8/EP8, DSV4 attention, FlashInfer MXFP4 MoE) and the
1214-specific launch guidance, adapted to Standby's contract:

```
docker run --gpus all --network host --ipc host \
  -v /mnt/scratch/models:/models \
  lmsysorg/sglang:dev-cu13-dsv41 \
  python3 -m sglang.launch_server \
    --model-path /models/DeepSeek-V4.1-Flash-1214 \
    --served-model-name deepseek-v4.1-flash-1214 \
    --tp 8 --ep-size 8 \
    --context-length 131072 \
    --max-running-requests 32 \
    --mem-fraction-static 0.85 \
    --attention-backend dsv4 \
    --moe-runner-backend flashinfer_mxfp4 \
    --reasoning-parser deepseek_v41 \
    --tool-call-parser deepseek_v41_1214 \
    --enable-metrics \
    --host 127.0.0.1 --port 30000
```

Flag-by-flag, the ones that matter:

- `--served-model-name deepseek-v4.1-flash-1214` + `--port 30000`:
  these two make the provider agent's **defaults** correct — no env
  overrides, no code change (§12).
- **RadixAttention stays ON** (it is SGLang's default). The published
  day-0 stress recipe for this model passed `--disable-radix-cache`;
  do **not** copy that flag. Prefix caching is a TRD §4.4 conformance
  requirement and the entire Phase 0 margin; M4 (§6) exists to
  measure it.
- `--context-length 131072`: the architecture's max is 1,048,576, but
  the test measures agent-class work; 128K holds the §13.9 session
  pattern (~40K cached tokens/session) with headroom, and KV at 128K
  is ~0.4 GiB/request worst case. Production context length is a
  separate decision informed by M3's prefill numbers.
- `--max-running-requests 32`: matches the reference recipe and gives
  M3 a ceiling to probe against.
- `--mem-fraction-static 0.85`: 0.85 × 640 GiB ≈ 544 GiB — weights
  (~475 GiB) + ~69 GiB for KV/activations. If the engine OOMs at load,
  the lever is the Engram host table
  (`SGLANG_ENABLE_DSV41_ENGRAM_HOST_TABLE=1` moves the ~189 GiB of
  Engram shards to host RAM; NVIDIA's card documents ~97 GiB/node
  host footprint for its layout) — record any use of it in §9, it
  changes the recovery profile.
- Parsers: use the exact names the installed build lists (§3.2).
  Wrong/absent parsers don't fail loudly — they fail as broken tool
  calls (§11 risk 4), which is why §6 smoke includes a tool call.
- **Speculative decoding (DSpark) is OFF for the baseline.** The
  reference recipes enable it; it changes output distribution
  behavior and throughput shape. Run all §6 measurements without it,
  then repeat M2/M3 with `--speculative-algorithm DSPARK
  --speculative-dspark-block-size 5` as **variant B** if time
  remains. Never mix A and B numbers in one row of §9.

**T3 = engine process start** (weights already local). **T4 = engine
ready** (`GET /v1/models` answers and lists
`deepseek-v4.1-flash-1214`). Cold-start segment: T4 − T3 is the pure
load time (weights from local NVMe + CUDA graph capture) — the
number the §13.7 loader work and the snapshot-recovery story care
about.

---

## 6. Smoke, then measurements

Smoke first, in this order, all must pass before measuring:

1. Direct: one streaming `/v1/chat/completions` against SGLang with a
   tool-calling prompt — assert a well-formed tool call comes back
   (parser conformance, §11 risk 4).
2. Full path: start the gateway, then the provider agent **with no
   env overrides** (`python3 inference/provider_agent.py`). Agent log
   must show `backend_healthy: true` and
   `resident_models: ["deepseek-v4.1-flash-1214"]`.
3. Provision a queue via `/admin/queues`; run
   `inference/tools/e2e_client.py stream` through gateway → agent →
   SGLang; assert text returns and the gateway ledger gains exactly
   one entry. (Optionally: run inference/check.sh phases (a)–(c)
   pointed at the real backend instead of the mock — same client,
   real engine.)

### M1 — Cold start (segments)

Record T0 (create), T1 (SSH), T2 (weights local), T3 (engine start),
T4 (engine ready), T5 (first token through the full gateway path).
Report both the from-scratch total (T5 − T0) and the recovery-relevant
segment (T4 − T3 with weights already on disk).

- **Pass:** T4 − T3 ≤ 15 min. **Informs:** the dead-node recovery
  story (snapshot + local weights). A slow load is not a launch
  blocker; a *surprising* one rewrites the failover narrative.

### M2 — Single stream

One request, short prompt (~100 tokens in, 512 out), then one with an
8K-token prompt. Record tok/s and TTFT for each, 5 runs, report
median.

- **Pass:** ≥ 90 tok/s output on the short prompt — a single stream
  alone must be able to satisfy one queue's guaranteed floor, or the
  floor is unmeetable for a lone active queue. **Informs:** floor
  feasibility, full stop.

### M3 — Aggregate throughput and the concurrency knee

Sustained generation at 4, 8, 16, 32 concurrent streams (4 = the
§13.6 per-queue in-flight cap; 32 = the engine ceiling set in §5).
Per level: aggregate output tok/s, per-stream tok/s, TTFT p50/p95.
Then hold test: keep adding long-context (32K) held requests until
degradation — defined as TTFT p95 > 2× the single-stream value or
per-stream tok/s < 45 (half the floor).

- **Pass:** a clean knee identified (aggregate still climbing or
  flattening gracefully, no cliff), and max-held recorded.
  **Informs:** STANDBY_MAX_CONCURRENCY for the house provider, and
  the aggregate ceiling M5's cohort math divides.

### M4 — Prefix cache: the §13.9 pattern on real iron

Replay an agent session against the engine (directly, then once
through the gateway): a shared ~40K-token system/tool prefix plus a
growing per-session history, ≥20 sequential turns, each turn resending
the full history and appending a small delta — the §13.8/§13.9
workload shape that produced 93.9% under affinity in simulation.
Measure from the engine's usage reports and the agent's advisory
`cached_tokens`:

- hit rate h = cached prompt tokens ÷ total prompt tokens across
  turns 2..N;
- TTFT warm vs cold (turn 2+ median vs turn 1);
- implied cost ratio = 1 − h × 0.9 × 0.55 (the PHASE0-MODEL formula).

- **Pass:** h ≥ 85% (the planning assumption) **and** implied ratio
  ≤ 0.32 (the planning figure the spike beat at 0.294). h in
  70–85%: launch math re-runs at the measured ratio before any cap
  is published. h < 70%: **no-go** for single-node economics until
  explained — check the agent's byte-stability discipline first
  (README: no re-templating, ever), then engine cache settings.
  **Informs:** whether the 0.294 spike figure survives contact with
  the real engine; on a fixed-cost node the hit rate *is* capacity
  (prefill avoided ≈ 16× at 85%+).

### M5 — Floor capacity through the gateway (the cohort number)

With the full stack running: create K queues, drive all of them
simultaneously with floor-demand work (long generations, per-queue
concurrency cap 4 per §13.6), and measure each queue's served tok/s
as a **trailing-window** rate (§2.3/§13.6: instantaneous measurement
is too noisy to enforce or to certify). Raise K until some queue's
trailing rate falls below 90 tok/s. The largest K that holds is
**queues-per-GPU at the floor**.

- **Pass:** K is measured, not estimated — any K is a "pass" for the
  test; the *decision* it feeds is §8. **Informs:** the founding
  cohort cap directly (publish cap ≤ K, minus operator headroom —
  suggest 80% of K for the published number).

### M6 — Unit economics at the measured numbers

Compute from M3/M5, don't estimate:

- cost per 1M output tokens at sustained aggregate =
  $35.28 ÷ (aggregate tok/s × 3600) × 1,000,000;
- the same at floor-only load (K × 90 tok/s);
- §8's break-even table with the measured K filled in.

---

## 7. Snapshot (the TRD recovery image)

After §6 smoke passes and before M3 (so the image holds a *working*
stack): snapshot the Droplet per TRD's operating note ("snapshot the
configured droplet once the serving stack is built, so a dead node
recovers by re-imaging"). Note the limits honestly in §9: a DO
snapshot captures the boot disk, and DO snapshots are billed
(~$0.06/GiB-month — a ~720 GiB image ≈ $43/mo). The weights live on
scratch; record whether the snapshot actually contains them, and if
it doesn't, the recovery path is snapshot + §3.1 re-download (T2 is
then part of recovery time — M1's segments already price this).
Decide at teardown (§10): keep the snapshot (ongoing ~$43/mo, Lundin's
call) or delete it.

---

## 8. The launch math, re-run on real DO numbers

Fill in with measured values; the structure is fixed:

| Line | Value |
|---|---|
| Droplet, 8×H100 on-demand, 24/7 | $35.28/hr → **$25,401.60/mo** (720 h) |
| Net revenue per queue (after Stripe) | founding $193.90 / standard $242.45 |
| Break-even queues, GPU alone | **131 founding / 105 standard** |
| Aggregate tok/s those queues draw at floor only | 131 × 90 ≈ **11,800 tok/s** |
| Measured queues-per-GPU at floor (M5) | _K = ___ |
| Measured aggregate ceiling (M3) | ___ tok/s |

**Decision rules:**

- **K ≥ break-even queues** → the single-node DO launch clears its
  own bar at on-demand pricing; publish cohort cap per M5.
- **K < break-even queues** (the expected outcome — M3's ceiling
  would need to exceed ~11.8K tok/s of *floor-grade* service) → the
  launch configuration as priced is a **no-go at DO on-demand
  rates**, and the test has done its job: the supply decision goes
  back to Lundin with measured numbers and these levers priced:
  DO reserved (~$26.08/hr → ~$19,000/mo, still 98 founding queues to
  break even), alternate hosts in the TRD's $1.50–2.50/GPU-hr range
  (8× ≈ $12–20/hr → $8,600–14,400/mo), part-day scheduling (conflicts
  with the at-any-hour floor promise — say so), a higher launch
  price, or a smaller serving target (Lundin's decision, §0.2).
- Either way: **no cohort cap is published off this test until Lundin
  has seen this table filled in.**

---

## 9. Results (fill in during the test)

| Item | Value |
|---|---|
| Date / operator | |
| Repo commit under test | |
| SGLang image (tag + digest) | |
| Parser names used (reasoning / tool-call) | |
| Driver / CUDA versions (`nvidia-smi`) | |
| Droplet size slug / region / node RAM | |
| Engram host table used? ( §5 lever) | |
| T0 create → T1 SSH | |
| T1 → T2 weights download (475 GiB) | |
| T3 engine start → T4 ready | |
| T4 → T5 first token via gateway | |
| M2 single-stream tok/s (short / 8K prompt) | |
| M2 TTFT (short / 8K) | |
| M3 aggregate tok/s @ 4 / 8 / 16 / 32 | |
| M3 max held requests before degradation | |
| M4 hit rate h / warm-vs-cold TTFT | |
| M4 implied cost ratio (vs 0.294 spike, 0.32 plan) | |
| M5 queues-per-GPU at 90 tok/s floor (K) | |
| M6 $ per 1M output tokens @ aggregate | |
| Variant B (DSpark) deltas, if run | |
| Snapshot taken? ID / contains weights? | |
| Total droplet billed hours × $35.28 | |
| Deviations from this runbook | |

## 10. Teardown — stop the meter

GPU Droplets bill while powered off. Teardown means **destroy**:

1. Stop SGLang, agent, gateway (any order; nothing is production).
2. Copy §9's evidence off the box (engine logs, bench outputs) —
   after destroy, they're gone.
3. Snapshot decision (§7): keep (record the ID and the ~$43/mo) or
   delete.
4. **Destroy the Droplet** (console or
   `doctl compute droplet delete standby-gpu-test`). Deleting a
   snapshot is separate from deleting the Droplet — check both.
5. Verify: DO billing page shows no running GPU Droplets and no
   orphaned volumes/snapshots you didn't intend to keep.
6. Total spend check against §11's budget: billed hours × $35.28.

## 11. What Lundin provides, cost, and duration

Needed from Lundin before test day:

1. **A DigitalOcean account with a payment method on file** (GPU
   Droplets bill postpaid to the card). State needed: does the
   account exist yet, and is a card attached?
2. **The GPU limit increase — the long pole.** Default account tiers
   cap concurrent GPUs (Tier 1 = 0); an 8× Droplet needs a limit ≥ 8.
   Request it in the control panel (Settings → Profile / support
   ticket) **days ahead**; DO may ask for billing history or a
   prepayment. Nothing else in this runbook can start until this
   clears.
3. **Access for the operator**, either:
   - a DO **API token with read+write scopes** (created at
     cloud.digitalocean.com/account/api/tokens) + an **SSH public
     key** on the account — the runbook's assumed path (doctl/API), or
   - console access for the operator to create the Droplet by hand.
   The token is a credential: hand it over via the Secure Vault, not
   chat, and revoke it after teardown.
4. **Budget approval: ~$210 expected, $300 hard cap** (below).
5. A ~6-hour window; Lundin reachable in case DO requests account
   verification mid-provisioning.

**Expected cost** (8×H100 on-demand, $35.28/hr, billed per second
from creation to destruction):

| Phase | Droplet time |
|---|---|
| Create + verify (§3) | ~15 min |
| Weights download (§3.1) | 15–60 min |
| Runtime verify + stack bring-up (§3.2–3.3, §5) | 30–45 min |
| Smoke (§6) | ~15 min |
| Measurements M1–M6 (§6) | 2–3 h |
| Snapshot + teardown (§7, §10) | ~20 min |
| **Total** | **~5–6 h → ≈ $175–$212** |

Budget **$210 expected, $300 hard cap** (≈8.5 billed hours): if the
test is not done at 8 hours, snapshot what's configured, destroy the
Droplet, and write up what remains — do not let it idle overnight
(that's $35.28/hr for zero data). Bandwidth is inside the plan's
15,000 GiB included transfer (the 475 GiB weight download is ingress
and does not bill). The only tail cost is a kept snapshot (~$43/mo,
§7) — Lundin's explicit call.

**Expected wall clock:** ~6 hours including the §9 write-up, once
the §11 items (especially the GPU limit) are in hand.

## 12. Local verification performed with this runbook (2027-01-02)

No DO access was used. On this branch's base (main @ 005605e):

- `inference/check.sh` — **ALL ASSERTIONS PASSED** (phases a–e:
  streaming + non-streaming through gateway → agent → backend,
  prefix-cache advisory telemetry, backend-death/ZDR recovery,
  gateway kill -9 reconnect). The suite wires the agent to its
  backend purely by env (`STANDBY_BACKEND_URL` at a non-default
  port), which is itself the config-only evidence.
- **Config-only proof, explicit:** the repo's mock backend was run on
  port 30099 serving a renamed model id (`standin-sglang-1214`), and
  the provider agent was pointed at it with nothing but
  `STANDBY_BACKEND_URL=http://127.0.0.1:30099/v1` and
  `STANDBY_MODEL_MAP={"deepseek-flash":"standin-sglang-1214"}`. The
  agent reported the backend healthy with the renamed model
  resident, registered with a real gateway, and served a full
  streaming job whose text matched the dummy backend's output
  exactly. **No code patch is required to point the agent at
  SGLang** — and per §5, with `--served-model-name
  deepseek-v4.1-flash-1214 --port 30000`, even the env overrides are
  unnecessary: the agent's shipped defaults are the SGLang launch
  configuration.

## Sources (read 2027-01-02 unless noted)

- DO Droplet pricing (H100 $4.41/GPU-hr; H100 8× $35.28/hr; H200 8×
  $35.76/hr; per-GPU plan contents): docs.digitalocean.com/products/
  droplets/details/pricing/ (DO last-verified 2026-12-21);
  cross-check askgpu.com/tools/digitalocean-gpu/ (checked 2027-01-02
  against digitalocean.com/pricing/gpu-droplets).
- DO GPU regional availability (H100: NYC2/AMS3/TOR1; H200: NYC2/ATL1):
  docs.digitalocean.com/products/droplets/details/gpu-availability/
  (DO last-verified 2026-12-17).
- GPU Droplets bill while powered off; account GPU limits by tier:
  DO billing documentation via spheron.network/blog/
  digitalocean-gpu-pricing-2026 and fogerlogtech.com (Oct 2026);
  new-account GPU restrictions: saaskly.com review (Sep 2026).
- Model size/architecture: llmanatomy.com/model/deepseek-v4.1-flash/
  (763.2B HF total, ~16.8B active, 1.5 TB BF16, 374 GB 4-bit);
  studiotvai.com VRAM requirements (official weights FP4+FP8 =
  468 GiB; released 2026-09-10; MIT license).
- Measured 8-card serving recipe + checkpoint bytes (48 shards,
  510,296,708,312 B): aik8s.run DeepSeek-V4.1-Flash day-0 deployment
  (2026-09-11). Serving footprint cross-check: catalog.axforge.ai
  (smallest setup 8× H100 80 GB TP, "tight").
- SGLang V4.1 support + parsers: NVIDIA DeepSeek-V4.1-Flash NVFP4
  model card (native SGLang loading from 2026-11-04; Engram host
  placement ~97 GiB/node) via newruntime.com (2026-12); 1214 launch
  commands: deepseekv4.space deploy guide (Dec 2026).
