# EXP-001 Results — Multilingual Reasoning Benchmark `full1` (2026-12-14)

> Mission: does reasoning in Chinese/English/mixture improve token efficiency,
> speed, or quality for Oscar's agent workload while user-facing responses stay
> English? **Measured, not assumed.** Data: `benchmark/results/full1/`
> (calls.jsonl 144 records, summary.md, props.json, meta.json).
> *Revision 2 (2026-12-14): corrected after independent verification found two
> precision defects (ratio-method label, failure counts) — directional findings
> and the decision are unchanged; see verifier report in session evidence.*

## 1. Run configuration

- Model `swift-qwen4` (resident; Swift-Qwen4-35B-A3B Q4_K_XL, basalt 0.7.3),
  server defaults recorded at run start: **temperature 1.0, top_p 0.95, top_k 20**
  (no seed control — sampling variance is part of the measured reality).
- 16 tasks × 3 modes × 3 trials = **144 calls**; 0 cap hits; 0 retries; 0 errors.
- Modes: `english` (explicit EN instruction), `chinese` (strong-explicit mandatory
  ZH instruction — treatment changed pre-run on pilot evidence
  EXP-001-pilot-compliance.md), `adaptive` (permissive mixture permission).
- Identical task prompts/context across modes; metrics from server `usage`
  (real tokenizer counts; reasoning tokens included) — never character counts.
  Language detection = CJK char ratio of `reasoning_content` (detection only).

## 2. Headline results (n=48 per mode)

| mode | success | completion tokens med [mean] | total s med | reasoning CJK mean |
|---|---|---|---|---|
| english | 40/48 (0.83) | 718 [1047] | 8.3 | 0.000 |
| chinese | 41/48 (0.85) | **1050 [1299]** | 9.2 | 0.066 |
| adaptive | **44/48 (0.92)** | **501 [1046]** | **4.6** | 0.000 |

Paired CN/EN completion-token ratio — primary method (as in committed
`summary.md`): per-trial ratio CN/EN, median across the 3 trials per task, then
median across the 16 task medians = **1.123** (all-48-pair median 1.150).
Ratio > 1 = Chinese used MORE tokens. Task-median range 0.376–2.130; **11/16
tasks ≥ 1**; the 5 below 1 (multi-step-02 0.376, debugging-02 0.389,
coordination-02 0.664, codegen-01 0.884, coordination-01 0.972) are
tiny-output tasks (32–2856 tokens; the three smallest are noise-scale).
Sensitivity: ratio-of-medians method (median CN ÷ median EN per task) gives
median 1.168, 13/16 ≥ 1 — same direction under both methods.

## 3. Findings

### F1 — Chinese reasoning shows NO token advantage on this workload (H1 rejected, H2 confirmed)
The literature's math-domain advantage (EfficientXLang ~0.6 ratios; Qwen3
replication 0.612) **does not transfer** to Oscar-style agent tasks: median task
ratio 1.123 (11/16 tasks ≥ 1), worst tasks architecture-01 (2.13),
tool-selection-02 (1.81), codegen-02 (1.76). This independently corroborates the
coding-domain counter-evidence (arXiv 2604.14210: "Chinese is not more efficient
in vibe coding"). **Do not assume Chinese efficiency — it is domain-dependent,
and on agent/coding work it is negative here.**

### F2 — Instruction compliance is unreliable even when forced (new finding)
With the *mandatory* wording ("You must conduct your ENTIRE internal reasoning…
in Chinese"): **6/48 calls (12.5%)** reached CJK ≥ 0.3; 3/48 partial (0.16–0.18);
**39/48 (81%) pure English**. The pilot's single compliant sample (0.565) was
not representative — temperature-1.0 sampling makes compliance lottery-like
(e.g. architecture-01: t2=0.47 compliant, t1/t3=0.0). Hub-language default
(arXiv 2505.17407) dominates without per-call enforcement.

### F3 — When the model DID comply, Chinese cost MORE tokens
The 6 compliant calls vs same-task/trial english: ratios 1.76, 1.79, 1.07,
1.21, 2.54, 2.61 — **all ≥ 1**. Chinese reasoning on these tasks was more
verbose, not terser (cf. literature's *math* traces being terse). Combined with
F2: the chinese strategy is both rarely followed and expensive when followed.

### F4 — Adaptive: no spontaneous switching; best success + lowest median tokens
All 48 adaptive calls reasoned in English (CJK ≈ 0.000; two nonzero values
0.0003/0.0004) — the model does not opportunistically switch languages when
merely permitted (H5 confirmed: natural-language retention). Adaptive achieved
the best success (44/48) and the lowest median completion (501) and median
total time (4.6 s). The saving is a **conciseness effect of the permissive
framing, not a language effect** — honest attribution matters. (H3 partially
supported: adaptive ≈ best-of-both, via a different mechanism than hypothesised.)

### F5 — Quality: no mode shows a genuine deficit; planning category indeterminate
19 raw failures (en 8 / zh 7 / ad 4) decompose as: **16 keyword-artifact
failures** ("missing keywords: tests/backup/empty" — 15 on planning tasks + 1
code-analysis; mode-independent: english 6, chinese 6, adaptive 4 → checker
strictness, not model failure; rubric checks are documented weak evidence),
**3 explained residuals**: 1 genuine english failure (codegen ValueError —
invalid Roman numeral), 1 exact-JSON strictness case (tool-selection:
semantically plausible call), 1 markdown-formatting artifact (`**2**` vs `2`).
16 + 3 = 19 ✓. Excluding artifacts, executable-check success is ~equal across
modes; adaptive has zero genuine failures. **H4 (style trade-off at capability
edge) untested**: most tasks were solvable in all modes (ceiling effect — the
same limitation the Qwen3 replication self-declared).

## 4. Confounds & limitations (honest list)

1. **Prompt-cache warming**: trials 2–3 reuse trial-1 prompts (TTFT medians
   0.02–0.08 s = cache hits); english ran first so its codegen TTFT median
   (3.04 s) is a cold-start artifact. Latency comparisons across modes are
   therefore weak; total-time medians only directionally meaningful.
2. **Ceiling effect**: few tasks at capability edge → F5's quality comparison
   is shallow; the interesting regime (50–75% accuracy) is unmeasured.
3. n=3/cell at temperature 1.0 without seed control → sampling variance is real
   (F2 demonstrates it); medians reported, no significance claims.
4. Rubric checks (8/16 tasks) are weaker evidence; planning failures show why.
5. API-level only: single-turn calls, no multi-turn agentic tool loops, no
   real repo context — a proxy for, not a substitute for, Oscar workload.
6. Single model (swift-qwen4), single language pair (EN/ZH).

## 5. Hypothesis verdicts

| # | Hypothesis | Verdict |
|---|---|---|
| H1 | Chinese reduces tokens at equal success on planning/analysis-like tasks | **REJECTED** (ratio 1.168; architecture worse) |
| H2 | Coding/agent tasks show no CN advantage | **CONFIRMED** |
| H3 | Adaptive ≈ best-of-both with small overhead | **PARTIAL** (best success+tokens, but via conciseness, not language selection) |
| H4 | Direct-CN style misses edge cases at capability edge | **UNTESTED** (ceiling effect) |
| H5 | Model stays in one language naturally (no collapse) | **CONFIRMED** for english/adaptive; chinese mode shows unstable partial adoption (F2) |

## 6. Decision (mission DoD #6: configurable, disabled by default)

- **Feature stays experimental, disabled by default.** Production behaviour
  unchanged (english default = no injection).
- **`chinese` strategy: REJECTED for production on this workload** (F1+F2+F3:
  no benefit, unreliable compliance, higher cost when complied). Recorded in
  `IMPROVEMENT_BACKLOG.md` retired section. The module + fragment remain in the
  repo for future re-evaluation on different workloads/models.
- **`adaptive`: retained as an opt-in option** pending a capability-edge follow-up
  (EXP-001b candidate: harder tasks where success rates land in 50–75%, plus
  multi-turn agentic traces). No production enablement on current evidence.
- **`english` remains the default** — the benchmark's explicit-EN arm also
  validates that nothing regressed.

## 7. Reproduce

```powershell
# from repo root (Python 3.12, stdlib only; Basalt-Ada must be running)
python tools\reasoning-language\benchmark\runner.py --run-id <id> --modes english,chinese,adaptive --trials 3
python tools\reasoning-language\benchmark\summarize.py --run-id <id>
python tools\reasoning-language\tests\run-tests.py   # 12/12
```
Raw data: `tools/reasoning-language/benchmark/results/full1/` (committed).