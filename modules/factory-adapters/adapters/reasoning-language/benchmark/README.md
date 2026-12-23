# EXP-004 — Reasoning-language benchmark harness

Measures whether reasoning in English vs Chinese vs adaptive (mixed) changes
token efficiency / speed / quality on the resident Basalt-Ada model while keeping
user-facing responses English. Design: `docs/experiments/EXP-001-design.md` §2;
hypotheses: `docs/research/MULTILINGUAL-REASONING.md` §3. Python 3.12 stdlib
only (`urllib` SSE streaming).

> **D-211 subject change (2026-12-21):** the runner was retargeted from the legacy
> `swift-qwen4` profile (no longer exists) to the current resident Basalt-Ada model
> `qwen4-local`. EXP-001 / full1 results were measured on `swift-qwen4`; EXP-001b
> calibration uses `qwen4-local`. Cross-run comparisons are confounded by model change.

## Prerequisites

- Basalt-Ada server running at `http://127.0.0.1:8080` with model
  `qwen4-local` resident (read-only inference; the harness never calls
  `/v1/load` or `/v1/unload` and never changes server config). The runner
  probes `/v1/models` read-only and **refuses to run** if the requested model
  is not resident (it never forces a swap).
- API key at `%LOCALAPPDATA%\Basalt-Ada\api-key.txt` (read at runtime; never
  printed or logged).
- `pytest` installed for the executable checks (optional: the runner falls
  back to a plain import-and-call runner when pytest is absent).

## How to run

```powershell
# smoke: first task x 3 modes x 1 trial (3 calls)
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py --run-id smoke1 --smoke

# full run: 16 tasks x 3 modes x 3 trials = 144 calls (resumable)
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py --run-id exp004-full

# subset
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py --run-id exp004-sub `
    --tasks codegen-01,multi-step-01 --modes english,chinese --trials 3

# EXP-001b edge calibration (english only, 3 trials, resumable)
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py `
    --run-id exp001b-pilot --tasks-file modules/factory-adapters/adapters/reasoning-language/benchmark/tasks-edge.json `
    --modes english --trials 3 --model qwen4-local

# tool-selection with JSON schema grammar (structured output)
python modules/factory-adapters/adapters/reasoning-language/benchmark/runner.py `
    --run-id exp004-toolsel-schema --tasks tool-selection-01,tool-selection-02 `
    --modes english --trials 1 --response-format json_schema `
    --schema-file path/to/tool-selection.schema.json

# summarize any run
python modules/factory-adapters/adapters/reasoning-language/benchmark/summarize.py --run-id smoke1
```

Outputs land in `results/<run-id>/`:

- `calls.jsonl` — one record per completed call (appended; resumable — on
  restart, already-done `(mode, task, trial)` pairs are skipped). Each record
  includes the applied `response_format` type (`none`, `json_object`, or
  `json_schema`) for that call.
- `props.json` — server `/props` snapshot (effective sampling defaults) taken
  once at run start.
- `meta.json` — python version, git commit, modes/trials/task ids, plus
  `response_format` and `schema_sha256` (SHA-256 of the schema file bytes, or
  `null` when no schema is used).
- `summary.md` — written by `summarize.py`.

## Tasks & checks (`tasks.json`)

16 tasks, 2 per category: codegen, debugging, code-analysis, planning,
architecture, multi-step, tool-selection, coordination. The prompt text is
identical across modes; only the system-message strategy fragment differs
(plus the task-independent baseline preamble).

Check types:

- **pytest_file** (codegen, debugging): generated/fixed code is extracted
  (markdown fences stripped), written to a per-call temp dir, compiled with
  `compileall`, then exercised by a hidden test file authored for that task.
  Executable check.
- **exact** (multi-step, tool-selection): expected final string, or expected
  tool-call JSON (first JSON object in the response, parsed and compared).
  Executable check.
- **rubric** (code-analysis, planning, architecture, coordination): required
  keyword/phrase coverage of the response. **Weaker evidence** than executable
  checks — keyword presence is not behavioural correctness; samples should be
  spot-reviewed before drawing conclusions.

## Structured output (grammar)

The runner supports OpenAI-compatible structured output via `--response-format`:

- `none` (default): payload is unchanged (no `response_format` field is sent).
- `json_object`: sends `"response_format": {"type": "json_object"}`.
- `json_schema`: sends `"response_format": {"type": "json_schema", ...}` using the
  JSON schema loaded from `--schema-file` (required). The schema file's SHA-256
  is recorded in `meta.json` for reproducibility.

**Grammar on by default (server-side):** when a structured format is selected,
the server enforces the constraint via its built-in grammar/decoding support.
The runner does **not** ship or request custom GBNF grammars — keep schema-driven
constraints in the `response_format` payload and let the server apply grammar.

**Scope / free-text tasks:** structured formats are applied only to JSON-targeted
tasks (`exact` checks with `mode: "json"`, e.g. tool-selection). Rubric tasks
stay free text (no `response_format` is attached), because rubric scoring
expects natural-language prose. Plain-text exact tasks and pytest tasks also
remain unchanged.

**Errors:** a server rejection (e.g. HTTP 400 for an unsupported schema) is
recorded in the call record (`ok: false`, error detail including the response
body) and the run continues without crashing. This makes format compatibility
issues visible in `calls.jsonl` rather than aborting a resumable run.

## Metric definitions (per call)

- `prompt_tokens` / `completion_tokens` / `total_tokens` — server `usage`
  (final SSE chunk, `stream_options.include_usage`). Reasoning tokens count
  toward completion usage. **Token metrics come from usage only, never
  character counts.**
- `ttft_s` — seconds from request start to the first SSE delta containing
  `content` or `reasoning_content`.
- `total_s` — request start to stream end.
- `cjk_reasoning` / `cjk_content` — ratio of `[\u4e00-\u9fff]` chars over
  non-whitespace chars in `reasoning_content` / final `content`. Language
  detection only.
- `cap_hit` — `finish_reason == "length"` (max_tokens cap reached).
- `retries` — connection-error retries (max 2, backoff 2s/4s).
- `request_id` — `X-Request-Id` response header.
- `success` — task check outcome (see above).

## Reproducing

1. Fresh worktree/checkout at the recorded git commit (`meta.json`).
2. Confirm `/props` sampling defaults match `results/<run-id>/props.json`
   (temperature etc. come from server defaults; record actual params — do not
   pass explicit sampling params).
3. Run the same command line; the run is deterministic only insofar as the
   server is (sampling temperature is the server default).

## Limitations

- **Rubric checks are weak evidence** (keyword coverage ≠ correctness);
  planning/architecture/analysis/coordination results need human spot-review.
- **Single model per run** (default `qwen4-local` after D-211; EXP-001/full1
  used legacy `swift-qwen4`). No cross-model claims; cross-run comparisons are
  confounded by model change.
- **Temperature from server defaults** (recorded in `props.json`); runs are
  not bit-reproducible across server config changes.
- **n is small** (3 trials/task): medians and spread only, no significance
  claims beyond paired ratios; treat as exploratory.
- CJK ratio is a character-based language proxy, not a tokenizer-level
  language measurement; it flags compliance, it does not measure "language".
- `max_tokens` cap: cap-hit calls are flagged (`cap_hit`); policy is to
  re-run or exclude them, never to count capped completions as full answers.