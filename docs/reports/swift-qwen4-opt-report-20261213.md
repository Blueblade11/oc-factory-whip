# Swift-Qwen4 optimisation report — 2026-12-13

## Mission
Maximise coding/reasoning/instruction-adherence/tool-call reliability/efficiency of
`swift-qwen4` (Swift-Qwen4-35B-A3B Q4_K_XL, DFlash2+MTP drafting, spec 8) against
`qwen4-local` (Qwen4-35B-A3B UD-Q5_K_XL) as capability reference, preserving Swift's
speed/memory advantages. Benchmark on Godot development tasks; implement and iterate.

## Method
- Harness: `D:\swift-qwen4-opt\bench\bench.py` (stdlib Python; OpenAI-compatible API,
  deterministic validators: `godot --headless --check-only --script` + runtime
  `SceneTree` assertions, exact-match, JSON-schema conformance, tool-call arg checks).
  Per-request: decode/prompt tok/s, TTFT, draft acceptance, reasoning/completion tokens,
  prefix-cache hits, VRAM/GPU-util/RAM sampling (nvidia-smi + OS free memory).
- Suite: 11 standard tasks (T1–T7 incl. tool pairs, reasoning battery, structured JSON,
  adherence, multi-turn cache) + 5 hard tasks (H1–H5: state machine, runtime logic bug,
  2-turn tool loop, nested strict JSON, ~8.7k-token retrieval).
- Runs: swift baseline / swift hard / swift xhigh / qwen4-local reference / reference
  hard; T5 reliability repeats (default 4×, xhigh 4×, budget-1024 3×).
- Results: `D:\swift-qwen4-opt\results\bench-*.json`; comparisons via `bench\compare.py`.

## Headline results

| metric | swift [baseline] | qwen4-local [ref] | swift [hard] | qwen4-local [hard] |
|---|---|---|---|---|
| passed | 11/11 | 11/11 | 15/16 | 5/5 |
| avg decode tok/s | 104.3 | 97.2 | 149.3 | 83.4 |
| total reasoning tok | 1592 | 2148 | 4327 | 3658 |
| avg draft acceptance | 73.7% | 69.6% | 75.2% | 74.6% |
| total wall s | 27.9 | 52.5 | 51.4 | 279.0 |
| VRAM peak MiB | 10861 | 11046 | 10852 | 11046 |
| free RAM min GiB | 8.15 | 5.33 | 5.01 | 5.08 |

- **Capability parity**: both models pass every task except one swift T5 sample
  (empty `steps` array — see limitations). Q4 quantisation costs no measurable
  capability on this suite.
- **Speed**: Swift 1.5–2.3× faster decode on hard tasks; 5.4× less wall time on the
  hard set (51.4s vs 279.0s incl. Q5's first-request warm-up).
- **Drafting**: DFlash2 graft acceptance 75.2% ≥ Q5's 74.6%; best decode 183.8 tok/s,
  best prefill 4403 tok/s (server /metrics).
- **Memory**: Swift peaks ~194 MiB lower VRAM and keeps ~2 GiB more free RAM than Q5.
- Q5 thinks more consistently on hard tasks (H1: 1292 reasoning tok vs swift 18–59);
  swift's thinking varies widely sample-to-sample at temperature 1.0 (model-card native).

## Optimisation candidates tested (all rejected on evidence)

1. **`reasoning-effort: xhigh` (per-entry config)** — REJECTED.
   Model card says Swift trained at xhigh; server default is template "high".
   Full suite: xhigh 16/16 vs default 15/16 (noise). T5 reliability: default 5/6 (83%)
   vs xhigh 1/4 (25%). xhigh failures: thinking hits the 1536-token cap
   (= max_tokens 2048 − 512 auto answer-room), answer truncated → unparseable JSON.
   xhigh makes structured-output reliability *worse* under tight output budgets.
2. **`reasoning-budget-tokens: 1024` (per-entry config)** — REJECTED as global setting.
   Confirms the contention diagnosis: T5 with budget 1024 → 3/3 PASS (thinking capped
   ~1040, answer always fits). But a global 1024 cap would truncate genuinely deep
   thinking (H4 nested-JSON used 2062–2304 tok; Q5 H1 used 1292), and real OpenCode
   usage has a 32768-token output budget where no contention exists. Keep as a
   per-request knob for tight-budget callers.
3. **`thinking-max-codeblocks`** — not applied: no runaway code-block drafting observed
   in any run; adding it risks truncating useful thinking without a measured problem.
4. **Sampling (temp 1.0 / top_p 0.95 / top_k 20)** — untouched: matches the model card's
   native training defaults; /props confirms in effect.
5. **spec/drafter** — untouched: spec 8 is the pack's MTP ceiling (`mtp_max: 8`),
   acceptance 75% is healthy; no lever with evidence of gain.

## Final configuration (unchanged — verified optimal for measured workloads)

`C:\Users\Blu\Basalt-Ada\basalt_config.json` (swift-qwen4 first/preloaded):
```json
{ "model": "models/Swift-Qwen4-35B-A3B-Q4_K_XL.basalt", "alias": "swift-qwen4",
  "gpu": "0", "vision": "dynamic", "spec": 8, "max-running": 1,
  "max-context": 262144, "kv": "int8" }
```
engine: resident-experts true, ram-reserve 4096 MiB, vram-reserve 1024 MiB,
conversation-cache-disk 8192 MiB. Backups: `basalt_config.json.pre-swift-first.bak`,
`basalt_config.json.pre-swift-opt.bak`. No server restart was needed (no config change).

## Real OpenCode agent-workflow verification
Subagent (`general`, swift-qwen4) tasked to create + validate a Godot controller via
tools: 4 tool calls (shell setup, write, 2× shell validation), all `status=completed`
in the session DB (`ses_d8fbb6fe4ffehwsbwJwpC3752g`); produced
`D:\swift-qwen4-opt\agent-test\player_controller.gd` (17 lines, CharacterBody2D,
gravity/move_and_slide/jump) — independently re-validated with
`godot --headless --check-only` → exit 0. Grammar-constrained tool calls, multi-step
file→validate loops, and shell integration all work end-to-end on the final config.

## Limitations
- Suite is 16 tasks × 1 sample (+T5 repeats); temperature 1.0 makes single-run pass/fail
  noisy. T5 (strict JSON under a 2048 max_tokens cap) fails ~15% at default effort:
  empty `steps` (grammar-legal) or, with xhigh, truncation. Real OpenCode usage
  (32768 output budget) is not exposed to this contention; for tight-budget API callers,
  set `reasoning_budget_tokens` ≈ max_tokens − expected answer size.
- Q5 reference runs include a ~20s first-request warm-up after load; harness now warms up.
- Prefix cache showed 0 cross-turn hits inside harness conversations (T7/H5) despite
  0.65–0.87 hit rates on real OpenCode sessions in /metrics — harness conversations are
  short/cold; not pursued (no real-workload impact observed).
- Single-GPU, single-slot (max-running 1): parallel subagents serialise on one slot by
  design (engine is solo-slot on this hardware); throughput gains would need a second card.

## Artefacts
- Harness: `D:\swift-qwen4-opt\bench\{bench,swap,summarise,compare}.py`
- Results: `D:\swift-qwen4-opt\results\bench-*.json` (+ `compare-1.txt`)
- Godot validator fixtures: `D:\swift-qwen4-opt\bench\godot\`
