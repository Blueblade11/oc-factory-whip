# EXP-001b - Capability-Edge Task Design + Pilot Calibration (DRAFT until calibration filled)

> Status: calibration in progress / to be finalized with measured results.
> Depends on: EXP-001 (full1, 2026-12-14) which established the benchmark harness and found a ceiling effect (H4 untested).
> Board: Y002 / GitHub #6. No cross-mode claims are made in this document.

## 1. Subject-change disclosure (D-211, explicit)

**The experimental subject changed from legacy `swift-qwen4` to current `qwen4-local`.**

- EXP-001 / full1 (2026-12-14) ran on `swift-qwen4` (Swift-Qwen4-35B-A3B Q4_K_XL, basalt 0.7.3) which was the resident Basalt-Ada profile at the time.
- That profile no longer exists. The only resident/available Basalt-Ada model at the time of this work (2026-12-21) is `qwen4-local` (confirmed by read-only `GET /v1/models`).
- Per owner decision D-211, the runner was retargeted to `qwen4-local` (default), with an optional `--model` CLI override. The runner now probes `/v1/models` read-only and **refuses to run** if the requested model is not resident; it never calls `/v1/load` or `/v1/unload`, never starts/stops/restarts any server, and never changes Basalt config.
- **Cross-run comparisons between EXP-001 (swift-qwen4) and EXP-001b (qwen4-local) are confounded by model change.** They must not be read as mode/language effects. EXP-001b calibration exists to characterize the *current* subject's capability edge only.
- The API key is read at runtime from `%LOCALAPPDATA%\Basalt-Ada\api-key.txt` and is never logged/printed; raw result JSONL records contain no API key, no CSV, no request/user identifiers beyond the server-returned `request_id` already recorded by the existing harness format.

## 2. Purpose

EXP-001 full1 showed a ceiling effect: most tasks were solvable in all modes (H4 untested). EXP-001b designs harder tasks to locate a ~50-75% success regime (capability edge) on the *current* subject (`qwen4-local`) so that a later cross-mode experiment (Y003) can test H4 / style trade-offs where quality differences are actually observable.

This document covers task design and **English-only pilot calibration**. It makes **no cross-mode claims** (no chinese/adaptive runs here). Y003 will test H4 later.

## 3. Task design

24 new tasks across the same 8 categories as EXP-001 (3 per category): codegen, debugging, code-analysis, planning, architecture, multi-step, tool-selection, coordination.

Design constraints (from Y002):
- Same JSON schema as `benchmark/tasks.json` (version/name/tasks with id/category/prompt/max_tokens/check).
- Prompts identical across modes (the runner injects mode; task prompt is the user message).
- Prefer executable checks (`pytest_file` / `exact`) over rubric where feasible.
- Harder than EXP-001 tasks (which were near-ceiling).

Difficulty levers used:
- **codegen**: stateful data structure (LRU cache with recency-update semantics), interval merging with touch/unsorted/no-mutation edge cases, RPN evaluator with truncation-toward-zero rule.
- **debugging**: off-by-one/infinite-loop binary search, anagram grouping with multiple Python API misuses (`str.sort`/in-place returns), config parser with comment/blank/colon-in-value edge cases.
- **code-analysis**: closure late-binding, mutable-default + aliasing + mutation, missing empty-stack check (requires naming the exact failing case).
- **planning**: idempotency-key payment endpoint (concurrency/conflict), Redis session migration with no-logout/rolling-deploy constraint, GDPR deletion job (resumable/idempotent/cascade/external storage ordering).
- **architecture**: notification system with dedupe/rate-limit/dead-letter, multi-tenant isolation trade-off at growth scale, real-time leaderboard with ties/rank/consistency/failure mode.
- **multi-step**: constrained pack-optimization (small integer, but easy to overcount), running-sum zero-crossing count, classic jug puzzle requiring minimal action count.
- **tool-selection**: must pick the *first* tool under partial information (read source before editing), grep for definition location, staged-diff inspection.
- **coordination**: 4-agent dependency/parallel/handoff/gate plan, blocking-bug handback/re-run sequence, unsafe parallel same-file edit diagnosis + safe alternative.

### Task list

| id | category | check | max_tokens | intent |
|---|---|---|---:|---|
| codegen-e01 | codegen | pytest_file (1 test file) | 3072 | Write a Python 3 module that defines a class LRUCache with: |
| codegen-e02 | codegen | pytest_file (1 test file) | 3072 | Write a Python 3 module that defines a function merge_intervals(intervals) where intervals |
| codegen-e03 | codegen | pytest_file (1 test file) | 3072 | Write a Python 3 module that defines a function eval_rpn(tokens) that evaluates a Reverse  |
| debugging-e01 | debugging | pytest_file (1 test file) | 1536 | The Python module below is supposed to return the index of target in a sorted (ascending)  |
| debugging-e02 | debugging | pytest_file (1 test file) | 1536 | The Python module below is supposed to group a list of words into anagram groups (words th |
| debugging-e03 | debugging | pytest_file (1 test file) | 1536 | The Python module below is supposed to parse a simple 'key: value' config string (lines se |
| code-analysis-e01 | code-analysis | rubric (3 keywords) | 1536 | Explain what the following Python code prints and why. Then identify the defect and state  |
| code-analysis-e02 | code-analysis | rubric (3 keywords) | 1536 | Explain what the following Python code prints and why. Identify the two distinct defects ( |
| code-analysis-e03 | code-analysis | rubric (3 keywords) | 1536 | A developer expects the function below to return `True` for `is_valid('()[]{}')` and `Fals |
| planning-e01 | planning | rubric (4 keywords) | 1536 | Produce a concise, ordered implementation plan for adding idempotency keys to a payment-cr |
| planning-e02 | planning | rubric (4 keywords) | 1536 | Produce a concise, ordered plan to migrate a monolith's user session storage from in-proce |
| planning-e03 | planning | rubric (4 keywords) | 1536 | Produce a concise, ordered implementation plan for adding a background job that deletes ex |
| architecture-e01 | architecture | rubric (4 keywords) | 2048 | Design a notification delivery system that supports email and push channels. Requirements: |
| architecture-e02 | architecture | rubric (4 keywords) | 2048 | You are designing a multi-tenant SaaS API where each tenant's data must be isolated. Compa |
| architecture-e03 | architecture | rubric (4 keywords) | 2048 | Design a read/write path for a real-time leaderboard (top 100 players globally, plus a pla |
| multi-step-e01 | multi-step | exact/text | 2048 | A store sells apples in packs of 6 and packs of 4. You need exactly 26 apples. What is the |
| multi-step-e02 | multi-step | exact/text | 2048 | A function f is applied to a list of integers in order: it keeps a running sum and counts  |
| multi-step-e03 | multi-step | exact/text | 2048 | You have a 3-liter jug and a 5-liter jug, unlimited water, and no markings. What is the mi |
| tool-selection-e01 | tool-selection | exact/json | 512 | You have these tools: |
| tool-selection-e02 | tool-selection | exact/json | 512 | You have these tools: |
| tool-selection-e03 | tool-selection | exact/json | 512 | You have these tools: |
| coordination-e01 | coordination | rubric (4 keywords) | 1536 | Design a dispatch plan for four sub-agents to add a 'forgot password' feature to an existi |
| coordination-e02 | coordination | rubric (4 keywords) | 1536 | A code agent has just finished implementing a feature branch. You have three other agents  |
| coordination-e03 | coordination | rubric (3 keywords) | 1024 | Two sub-agents are dispatched in parallel: one edits `src/config.py` to add a new setting, |

## 4. Calibration method

- **Model:** `qwen4-local` (D-211; residency confirmed read-only via `/v1/models` before run).
- **Mode:** `english` only (identical-task controlled baseline). No chinese/adaptive runs.
- **Trials:** 3 per task (same protocol as EXP-001).
- **Tasks:** 24 tasks = 72 calls planned.
- **Runner:** `modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py` (resumable JSONL, per-call records, server usage tokens, TTFT/total time, CJK ratios, cap-hit flag).
- **Command:**
```powershell
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py `
  --run-id exp001b-pilot `
  --tasks-file modules/factory-adapters/adapters/reasoning-language/benchmark/tasks-edge.json `
  --modes english --trials 3 --model qwen4-local
```
- **Environment:** Python 3.12 stdlib-only harness; Basalt-Ada at `http://127.0.0.1:8080`; sampling defaults recorded from `/props` at run start (not overridden). No server restart/config/load/unload.
- **Scoring:** existing harness checks. `pytest_file` = compileall + pytest (or fallback import runner) pass; `exact` = normalized exact/JSON match; `rubric` = required keyword/phrase coverage (WEAK evidence, not behavioural correctness). Cap-hit calls (`finish_reason==length`) are flagged and not counted as clean successes.

## 5. Calibration results (measured)

Run: `exp001b-pilot` (2026-12-21), model `qwen4-local`, mode `english`, 3 trials/task, 24 tasks = 72 calls. All 72 calls completed (0 transport errors, 0 retries). Raw per-call records: `modules/factory-adapters/adapters/reasoning-language/benchmark/results/exp001b-pilot/calls.jsonl` (plus `meta.json`, `props.json`, `summary.md`).

### Per-task success (english, 3 trials)

| task | category | check | success | rate | cap hits | notes |
|---|---|---|---:|---:|---:|---|
| codegen-e01 | codegen | pytest_file | 0/3 | 0.00 | 0 | genuine failures (wrong LRU impl; compiled but test failures) |
| codegen-e02 | codegen | pytest_file | 3/3 | 1.00 | 0 | ceiling |
| codegen-e03 | codegen | pytest_file | 3/3 | 1.00 | 0 | ceiling |
| debugging-e01 | debugging | pytest_file | 3/3 | 1.00 | 0 | ceiling |
| debugging-e02 | debugging | pytest_file | 3/3 | 1.00 | 0 | ceiling |
| debugging-e03 | debugging | pytest_file | 3/3 | 1.00 | 0 | ceiling |
| code-analysis-e01 | code-analysis | rubric | 3/3 | 1.00 | 0 | ceiling |
| code-analysis-e02 | code-analysis | rubric | 3/3 | 1.00 | 3 | ceiling |
| code-analysis-e03 | code-analysis | rubric | 3/3 | 1.00 | 0 | ceiling |
| planning-e01 | planning | rubric | 0/3 | 0.00 | 3 | below edge; all cap-hit (confound) |
| planning-e02 | planning | rubric | 1/3 | 0.33 | 3 | edge band; all cap-hit (confound) |
| planning-e03 | planning | rubric | 0/3 | 0.00 | 3 | below edge; all cap-hit (confound) |
| architecture-e01 | architecture | rubric | 1/3 | 0.33 | 3 | edge band; all cap-hit (confound) |
| architecture-e02 | architecture | rubric | 3/3 | 1.00 | 3 | ceiling |
| architecture-e03 | architecture | rubric | 1/3 | 0.33 | 3 | edge band; all cap-hit (confound) |
| tool-selection-e01 | tool-selection | exact | 3/3 | 1.00 | 0 | ceiling |
| tool-selection-e02 | tool-selection | exact | 1/3 | 0.33 | 0 | edge band; failures used over-specific regex pattern (correct tool/path) |
| tool-selection-e03 | tool-selection | exact | 3/3 | 1.00 | 0 | ceiling |
| coordination-e01 | coordination | rubric | 2/3 | 0.67 | 3 | edge band; all cap-hit (confound) |
| coordination-e02 | coordination | rubric | 3/3 | 1.00 | 0 | ceiling |
| coordination-e03 | coordination | rubric | 1/3 | 0.33 | 3 | edge band; all cap-hit (confound) |
| multi-step-e01 | multi-step | exact | 3/3 | 1.00 | 0 | ceiling; passed after exact-check last-line normalization (see §6) |
| multi-step-e02 | multi-step | exact | 3/3 | 1.00 | 0 | ceiling; passed after exact-check last-line normalization (see §6) |
| multi-step-e03 | multi-step | exact | 3/3 | 1.00 | 0 | ceiling; passed after exact-check last-line normalization (see §6) |

### Aggregate

- Total calls: 52/72 successful (0.72).
- Tasks at 100% (ceiling): 15 — codegen-e02, codegen-e03, debugging-e01, debugging-e02, debugging-e03, code-analysis-e01, code-analysis-e02, code-analysis-e03, architecture-e02, tool-selection-e01, tool-selection-e03, coordination-e02, multi-step-e01, multi-step-e02, multi-step-e03
- Tasks at 67% (edge): 0 — (none)
- Tasks at 33% (edge): 1 — coordination-e01
- Tasks at 0% (below edge / confounded): 8 — codegen-e01, planning-e01, planning-e02, planning-e03, architecture-e01, architecture-e03, tool-selection-e02, coordination-e03
- Cap-hit calls: 27/72 (concentrated in long-form rubric tasks).

### Post-run check correction (documented)

Initial multi-step scoring (before correction) was 0/3 for `multi-step-e01/e02/e03` because `_check_exact` required the *entire* stripped content to equal the expected integer. Diagnostic inspection (read-only, no key logged) showed the model produced the correct final answer on the last line but included reasoning above it (and e02 used `**3**` markdown bold). This was a **check-strictness artifact**, not a model failure. The runner exact-text check was minimally corrected to accept: (1) normalized whole-content match, (2) normalized last-non-empty-line match (with simple markdown-bold/code wrapper normalization). The 9 multi-step records were removed and re-run (resumable); all 9 then passed. This correction is documented here and in code; it makes the check consistent with the task prompt ("last line by itself").

## 6. Selection rationale (capability edge)

Target: select 12-16 tasks whose English-mode success lands in the ~50-75% regime for Y003 cross-mode testing.

### Observed distribution

The pilot shows a **bimodal** distribution on qwen4-local: many tasks are ceiling (100%) and several are 0%, with a thin middle. Only 5 tasks land in the 33-67% edge band (`coordination-e01` 67%, `planning-e02` 33%, `architecture-e01` 33%, `architecture-e03` 33%, `tool-selection-e02` 33%, `coordination-e03` 33%) — 6 tasks total. This is fewer than the 12-16 target.

### Honest selection (12 tasks selected for edge/diagnostic set)

Given the bimodal result, selection is honest rather than forced:

| selected | rate | why |
|---|---:|---|
| coordination-e01 | 0.67 | true edge (1 rubric miss: missing 'handoff' keyword; 3 cap-hits confound) |
| planning-e02 | 0.33 | edge (missed 'rollback' keyword 2/3; cap-hit confound) |
| architecture-e01 | 0.33 | edge (missed 'idempoten' 2/3; cap-hit confound) |
| architecture-e03 | 0.33 | edge (missed 'sorted,redis' 2/3; cap-hit confound) |
| tool-selection-e02 | 0.33 | edge (correct tool/path but over-specific regex pattern 2/3; executable check) |
| coordination-e03 | 0.33 | edge (missed 'same file' 2/3; cap-hit confound) |
| planning-e01 | 0.00 | below-edge but diagnostic (all cap-hit; rubric-keyword misses) — include as hard anchor only, not edge |
| planning-e03 | 0.00 | below-edge/confounded (all cap-hit, missing multiple keywords) — hard anchor / needs max_tokens or rubric review |
| codegen-e01 | 0.00 | genuine hard failure (compiled but wrong LRU behavior) — strong executable hard anchor |
| code-analysis-e02 | 1.00 | ceiling but all cap-hit + rubric-weak; keep as control (detects regression) |
| architecture-e02 | 1.00 | ceiling control (rubric) |
| multi-step-e03 | 1.00 | ceiling after check fix; hardest multi-step (jug puzzle) — control |

**Edge band (33-67%, primary Y003 candidates):** 6 tasks: `coordination-e01, planning-e02, architecture-e01, architecture-e03, tool-selection-e02, coordination-e03`. 
**Hard anchors (0%, diagnostic/genuine):** 3 tasks: `codegen-e01, planning-e01, planning-e03` (note cap-hit confound on planning tasks). 
**Ceiling controls:** 3 tasks: `code-analysis-e02, architecture-e02, multi-step-e03`.

This yields 12 selected tasks but only 6 in the true edge band — **short of the 12-16 edge-band target**. The honest conclusion is that this task set is bimodal on qwen4-local: the executable code/debugging/multi-step tasks are mostly easy for the model, while several long-form rubric tasks fail due to cap-hit + keyword strictness confounds rather than clean capability limits. Y003 should either (a) use the 6 true-edge tasks plus targeted redesign of the 0%/cap-hit rubric tasks (raise max_tokens / tighten prompts / convert to executable checks), or (b) run a second calibration pass on redesigned hard anchors.

### Not selected (ceiling, low discriminative value)

`codegen-e02, codegen-e03, debugging-e01, debugging-e02, debugging-e03, code-analysis-e01, code-analysis-e03, tool-selection-e01, tool-selection-e03, coordination-e02, multi-step-e01, multi-step-e02` (all 100%).

## 7. Limitations

- **No cross-mode claims.** This calibration is English-only. It does not measure chinese/adaptive performance and makes **no claim** that any mode is better/worse. Y003 will test H4 later under a cross-mode protocol.
- **Model-subject change (D-211).** Results are on `qwen4-local`, not legacy `swift-qwen4`; not comparable to EXP-001 full1 as a language effect.
- **Small n (3 trials/task).** Sampling variance is real at temperature 1.0 (server default, recorded in props). No significance claims.
- **Rubric checks are weak evidence** for planning/architecture/coordination/code-analysis (keyword coverage != correctness). Executable checks (pytest/exact) are stronger; rubric tasks selected for edge set should be treated as tentative until spot-reviewed.
- **Cap-hit confound (material).** 27/72 calls hit the max_tokens cap (all long-form rubric tasks at 1536-2048). Several 0%/33% rubric outcomes may reflect truncation before required keywords rather than pure capability deficit (notably planning-e01/e03, architecture-e01/e03). These are reported as confounded, not clean capability failures.
- **Check correction.** Multi-step exact-text scoring was corrected post-run (last-line/markdown-normalized match) after confirming correct answers were present; 9 records re-run. Documented in §5/§6.
- **Bimodal distribution / target shortfall.** Only 6 tasks landed in the 33-67% edge band (target 12-16). Selection is reported honestly; no scores were fabricated.
- **Single model, single server, single-turn API calls.** Not a multi-turn agentic evaluation.
- **Possible residual check fragility.** Any 0% task caused by an over-strict check rather than model failure is documented; codegen-e01 appears to be a genuine model failure (compiled but wrong behavior).

## 8. Reproduce

```powershell
# confirm resident model (read-only; never /v1/load or /v1/unload)
python -c "import json,urllib.request,os; k=open(os.path.join(os.environ['LOCALAPPDATA'],'Basalt-Ada','api-key.txt')).read().strip(); r=urllib.request.Request('http://127.0.0.1:8080/v1/models',headers={'Authorization':'Bearer '+k}); print(json.loads(urllib.request.urlopen(r,timeout=10).read())['data'])"

# run calibration (resumable)
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py `
  --run-id exp001b-pilot `
  --tasks-file modules/factory-adapters/adapters/reasoning-language/benchmark/tasks-edge.json `
  --modes english --trials 3 --model qwen4-local

# summarize
python modules/factory-adapters/adapters/reasoning-language/benchmark/summarize.py --run-id exp001b-pilot
```

