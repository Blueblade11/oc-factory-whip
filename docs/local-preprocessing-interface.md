# Local preprocessing interface (T512, issue #668 / epic #658)

## Status / default

- **Default: OFF.** The wrapper (`tools/local-preprocess.ps1`) requires explicit `-Enabled` to consider invoking a local model. Without `-Enabled` it records `decision=skip reason=disabled-default-off` and returns a deterministic fallback result.
- **Revisit condition (explicit):** enable by default only after a real, measured A/B preprocessing run on the T513 task set shows `>=15%` paid input-token reduction (`cache_miss_input_tokens` Arm B vs Arm A), wall-clock delta `<= +10%`, and zero acceptance-criteria loss, using the methodology in `docs/reports/2026-12-25-token-benchmark-methodology.md`. Until that measured run exists, keep OFF.

## Purpose

Provide a backend-independent, **optional** local-inference preprocessing interface that uses Qwen4 only when it is already resident and only on bounded artifacts, with deterministic fallback when unavailable, and a measured cost/benefit gate. It must never become a mandatory serial bottleneck.

Deterministic fallback input is the T511 compiler output (`tools/context-compiler.ps1` / `.harness/evidence/context/<id>/CONTEXT.md`) or the bounded tool-output artifact summary (`tools/tool-output-artifact.ps1`). Both share `tools/context-never-compress.json`.

## Operations

| Operation | Purpose | Input | Output (fixed schema) |
| --- | --- | --- | --- |
| `summarize` | Summarize a bounded artifact for downstream context | bounded text/file | `t512.summary.v1` (`source{ref,sha256,bytes}`, `head`, `tail`, `omitted_lines`, `note`, plus `model_summary`/`model_protected` when a valid model response is normalized) plus never-compress protected lines verbatim |
| `extract-constraints` | Extract acceptance criteria / constraints into fixed schema with source pointers | issue/task/artifact text | `t512.constraints.v1` (`acceptance_criteria[]`, `hard_rules[]`, `issue_board_mapping[]`, `constraints[]`; each entry carries `text`, `source`, `sha256`, `categories[]`) |
| `classify` | Semantic classification of tool output | tool output text | `t512.classify.v1` (`kind` enum: `issue-or-task-spec`, `tool-output`, `policy-or-rule`, `mixed-protected`, `unclassified`, plus `protected_category_counts`, `protected_line_count`, `total_lines`, `source`) |

All outputs include source provenance (`ref` + `sha256`) and a `never_compress.protected_verbatim` block. Never-compress categories (`tools/context-never-compress.json`) pass through untouched.

## Input / output contracts

### Input
- `-Operation summarize|extract-constraints|classify`
- `-Text` / `-InFile` / pipeline: bounded artifact text. Callers should bound large tool output with `tools/tool-output-artifact.ps1`; the wrapper also enforces a hard fail-closed cap `-MaxInputBytes` (default `1048576`, LF-normalized UTF-8 bytes). Input over the cap is rejected with exit code 2 and no block is written (never silently truncated).
- `-Id`: task id (accounting / evidence path).
- `-Project`: repo root.
- `-FallbackPath` (optional): deterministic T511 compiler/summary output to use as fallback basis for all operations (summarize head/tail basis; extract-constraints/classify deterministic parse basis). Source provenance still points at the original artifact.
- `-NeverCompressPath` (default `tools/context-never-compress.json`).

### Output (appended block, never replaces originals)
- `*.md` appended block: starts/ends with `T512 PREPROCESS APPENDED BLOCK` markers; includes source ref + SHA-256 + bytes, fallback ref/hash when used, decision/reason, result JSON, and a `Never-compress lines (verbatim, preserved)` section.
- `*.json` machine record: full gate/result/accounting/provenance.
- `telemetry.jsonl` (append-only): one record per invocation/skip/fallback for T513-format accounting.

The appended block is injected **after the stable prefix** in a dedicated block. Originals are never rewritten, truncated, or replaced.

## Gating (non-blocking, fail-closed)

Invoke a local model only when **all** are true:

1. **Explicitly enabled** (`-Enabled`). Default OFF.
2. **Availability probe (status endpoint only):** read-only GET to `-StatusUrl` (default `http://127.0.0.1:8080/v1/status`). The probe treats the model as available only when a status field reports `loaded=true` (or an equivalent ready/loaded model entry). No load/unload/start/stop is ever issued. Any probe error/ambiguity => fail closed (`local-model-unavailable`).
3. **Benefit gate:** estimated downstream prompt bytes (`UTF-8 byte count` of the bounded artifact) exceed `-MinPromptBytes` (default `20000`, aligned with the 20KB tool-output cap and the T513 finding that prompt mass/cache-miss concentration makes large injected artifacts the reduction target; tokens estimated as `bytes/4` for accounting). Below threshold => `skip`.
4. **Per-task budget:** `budget.calls < -MaxCallsPerTask` (default 3) and `budget.tokens < -MaxTokens * -MaxCallsPerTask` (default 1024 * 3). Budget is tracked in a per-task JSON file (`.harness/evidence/preprocess/<id>/budget.json`). Exceeded => `skip`.

On any failure / timeout / unavailability / non-JSON model response / schema-invalid model response: **deterministic fallback** (T511 compiler output when `-FallbackPath` is supplied, otherwise deterministic local extraction/summary), record `decision=fallback` with reason (`model-response-not-json`, `model-response-invalid-schema`, `invoke-error:*`, or availability reason). Invalid invoked model output is fail-closed: it is never surfaced as the fixed-schema result. An invoked `extract-constraints` response must have all four documented array keys present and normalize to at least one entry across them; an all-empty (but schema-shaped) response fails closed to deterministic fallback with `model-response-invalid-schema`. For an unavailable model the reason is `local-model-unavailable:<probe-reason>` (for example `local-model-unavailable:status-loaded-false`); the probe reason is appended verbatim after the colon.

Attempt vs completed-invoke semantics: `invoked=true` (result/telemetry `Invoked`/`invoked`) means a model call completed and returned a response; a timed-out or errored invoke attempt reports `invoked=false` with `decision=fallback` (`invoke-error:*`) yet still charges one budget call (`budget.calls` is charged on invoke attempt). Impossible/hung local calls are bounded by `-TimeoutSec` (default 15s); the wrapper never blocks and always emits the appended block (deterministic fallback content on timeout/error).

## Backend independence

- Status probe: HTTP GET JSON (Basalt/llama-swap style). Configurable `-StatusUrl`. `loaded` is interpreted explicitly (bool true or string `true`/`1`/`yes` => loaded; `false`/`0`/`no`/absent/unknown => not loaded, fail closed).
- Invocation: OpenAI-compatible `POST /v1/chat/completions` (`-ChatUrl`, `-Model`). Configurable.
- Hermetic seams for tests/CI: `-StatusJsonPath`, `-ChatResponsePath`, `-HttpGetOverride`, `-HttpPostOverride`. No real network required.

## Cache-prefix discipline

- Compiled/appended content is a **separate appended block**; it is never inserted into or used to rewrite the stable prefix.
- Originals are never replaced; every summary/result carries content hashes + source paths.
- Identical inputs + same decision path produce deterministic block content except the telemetry timestamp (telemetry is append-only accounting, not prompt content). The appended block itself carries no wall-clock timestamp.
- Reuse T511 invalidation/provenance conventions (`sha256` over exact UTF-8 bytes, relative paths).

## Never-compress / safety

- Protected categories come from `tools/context-never-compress.json` (issue/board mapping, acceptance criteria, verify-stage declarations, hard rules, decision entries, git identity, exact paths/commands/errors).
- The appended block always contains a `Never-compress lines (verbatim, preserved)` section listing every protected line found in the source, with category + source + sha256.
- Extracted constraints preserve matched lines verbatim with source pointers.
- No Basalt restart/terminate/load/unload. No live global config edits. No model pinned in `agents/**` or factory-core.

## Cost/benefit accounting (T513 format)

Per invocation/skip/fallback the wrapper appends a JSONL telemetry record:

```json
{"ts":"...","taskId":"T512","operation":"summarize","decision":"invoke|skip|fallback","reason":"...","model":"qwen4-local","source_ref":"...","source_sha256":"...","source_bytes":N,"local_tokens_in":N,"local_tokens_out":N,"local_tokens_total":N,"est_source_tokens_chars4":N,"downstream_savings_bytes_est":N,"downstream_savings_tokens_est_chars4":N,"invoked":true|false,"fallback":true|false,"skipped":true|false}
```

This maps to T513 metrics as follows: local preprocessing cost = `local_tokens_*` (local, not billable); downstream savings estimate = `downstream_savings_*_est` (chars/4 estimator, same convention as T513 tool-part estimate). Real paid-token deltas require the T513 A/B methodology (session-window audit diff / harness telemetry once wired).

## Hermetic testing

`tools/local-preprocess-tests.ps1` (pwsh 7 only) covers: disabled-default-off skip; loaded=false fallback (including string `"false"` fail-closed); loaded=true below-threshold skip; budget-exceeded skip; loaded=true invoke success (stubbed) with schema-valid normalized output; invoked-path fixed-schema normalization for extract-constraints (`t512.constraints.v1` top-level arrays + per-entry `text/source/sha256/categories`) and classify (`t512.classify.v1` enum kind); invalid/mismatched invoked model JSON => deterministic fallback (`model-response-invalid-schema`); timeout/error invoke fallback with budget call charged; model non-JSON fallback; fidelity zero-loss (marker set: acceptance criteria, hard rule, scope statement, issue<->board mapping, decision entry, verify-stage declaration, exact path, command, error string, git identity) preserved verbatim in appended block with original unchanged; appended-block invariant (markers + source sha256 + never-compress config sha); cache-prefix unchanged (stable prefix hash equal before/after); deterministic extract/classify/summarize schemas; FallbackPath basis for extract/classify fallbacks; all-empty (schema-shaped) extract-constraints model response failing closed to fallback; over-cap input (`-MaxInputBytes`) rejected with exit 2.

No real Basalt endpoint is called. No network.
