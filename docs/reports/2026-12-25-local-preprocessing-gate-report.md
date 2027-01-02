# Local preprocessing gate report (T512, issue #668 / epic #658) - 2026-12-25

## Gate decision

- **Default: OFF** (`tools/local-preprocess.ps1` requires explicit `-Enabled`; default path records `skip/disabled-default-off`).
- **Reason:** No real A/B preprocessing run against live local inference was executed (and none may be executed in CI). Per T512 acceptance, the gate report is produced with the T513 methodology + measured inputs where available, and the default is OFF with an explicit revisit condition.
- **Revisit condition (explicit):** flip default to ON (or enable per-task) only after a real measured A/B run on the T513 task set shows:
  - paid input tokens (`cache_miss_input_tokens`, billable providers) down >= 15% (Arm B vs Arm A), median of 3 runs;
  - total wall-clock execution time <= +10% (median of 3; >2x outliers excluded with reason);
  - zero acceptance-criteria loss (verification pass rate >= Arm A).
  The run must follow `docs/reports/2026-12-25-token-benchmark-methodology.md` (same task IDs in both arms, recorded before run; token attribution via harness telemetry when wired, else audit-tool session-window diff).

## T513 measured inputs (available, used for gate design)

Source: `docs/reports/2026-12-25-token-baseline.md` (read-only DB snapshot 2026-12-17..2026-12-25, 84,355 requests).

- Prompt size: p50 84,137 / p90 196,505 / max 229,477 tokens (mean 104,214).
- Cache: ~93.6% hit overall (7,704.3M hit / 8,232.1M total input); miss concentrated (top 10% requests carry 92.1% of miss tokens).
- DeepSeek metered: 158 req, 16.47M prompt, 2.37M miss, 14.10M hit, $0.4633; 17 cache breaks = 2.25M miss (94.8% of DeepSeek miss).
- Tool parts (DeepSeek sessions): 148 calls, 277,063 chars (~69,266 tokens est @ chars/4).
- Harness telemetry gap: no real `usage=` / `-Tokens` records in journal; real per-task attribution requires the T513 wiring follow-up (epic #658).

Gate implication: preprocessing is only worth invoking on bounded artifacts large enough to move miss-token mass (default benefit threshold `MinPromptBytes=20000`, aligned with the 20KB `tool_output` cap and the observed tool-part size). Small artifacts skip deterministically.

## Hermetic gate measurements (no live Basalt, no network)

Measurement method: `tools/local-preprocess.ps1` run against local fixture status/chat JSON and a synthetic 55,091-byte bounded artifact (600 lines containing acceptance-criteria/issue/path markers). Chat fixture reported `usage.total_tokens=480` per invoke. No live Basalt endpoint was called.

| Scenario | Decision | Reason | Invoked | Local tokens (total) | Source bytes |
| --- | --- | --- | ---: | ---: | ---: |
| Default (no -Enabled) | skip | disabled-default-off | no | 0 | 55,091 |
| Enabled, status loaded=false | fallback | local-model-unavailable:status-loaded-false | no | 0 | 55,091 |
| Enabled, loaded=true, below threshold (14 B < 20000 B) | skip | below-benefit-threshold | no | 0 | 14 |
| Enabled, loaded=true, above threshold (summarize) | invoke | gates-passed | yes | 480 | 55,091 |
| Enabled, loaded=true, above threshold (extract-constraints) | invoke | gates-passed | yes | 480 | 55,091 |
| Enabled, loaded=true, invoke throws timeout | fallback | invoke-error:simulated-timeout | no (attempt charged) | 0 | 55,091 |

Invoked semantics: `Invoked=yes` means a model call completed and returned a response. A timed-out or errored invoke attempt reports `Invoked=no` with `decision=fallback` (`invoke-error:*`), but the attempt is still charged in `budget.calls` (one call per invoke attempt, including timeout/error). Reasons for unavailable models are `local-model-unavailable:<probe-reason>` (for `loaded=false` the probe reason is `status-loaded-false`).

Aggregate (6 scenarios): **invoke=2, skip=2, fallback=2**, local_tokens_total=960 (in=800, out=160), source_bytes_total=220,378.

Downstream savings estimate (chars/4): not claimed as a real reduction. The hermetic invoke used a stubbed model response; real downstream delta must be measured by the T513 A/B protocol. The wrapper records `downstream_savings_bytes_est`/`downstream_savings_tokens_est_chars4` per record for future real runs.

## Safety / invariant confirmation

- No Basalt restart/terminate/load/unload (status probe is GET-only; no load endpoint called).
- No live global config edits (`C:\Users\<user>\.config\opencode\**` untouched).
- No model pinned in `agents/**` or factory-core.
- No `.github/**` changes.
- Never-compress protected lines (acceptance criteria, hard rules, issue<->board mappings, decision entries, verify-stage declarations, exact paths/commands/errors, git identity) preserved verbatim in appended block; originals never rewritten (hermetic fidelity test).
- Unavailable/hung local path falls back deterministically and is bounded by timeout (hermetic test).

## Corrective fix (2026-12-25, round 2)

- Invoked model responses are now validated/normalized to the documented fixed schemas per operation (`t512.constraints.v1` / `t512.summary.v1` / `t512.classify.v1`). Missing/mismatched/invalid model JSON fails closed to deterministic fallback with reason `model-response-invalid-schema` (never surfaces raw mismatched `model_output` as the fixed-schema result).
- Status probe treats `loaded` explicitly (bool true or string `true`/`1`/`yes` = loaded; `false`/`0`/`no`/absent/unknown = not loaded, fail closed).
- Budget call is charged on invoke attempt (including timeout/error); budget JSON write is atomic (temp + move).
- `-FallbackPath` is used as deterministic fallback basis for all operations (source provenance remains the original artifact).
- Hermetic tests extended for invoked-path schema normalization, invalid-schema fallback, string-`"false"` status, budget charge on timeout, and FallbackPath extract/classify basis.

## Follow-up cleanup (T580, issue #764)

- Scenario table wording aligned with actual wrapper output: unavailable reason now shown as `local-model-unavailable:status-loaded-false`; the timeout row notes the attempt is charged in `budget.calls` (attempt vs completed-invoke semantics stated above).
- Invoked `extract-constraints` with all four arrays present but normalizing to empty now fails closed to deterministic fallback (`model-response-invalid-schema`); documented in `docs/local-preprocessing-interface.md`.
- Wrapper enforces a fail-closed `-MaxInputBytes` cap (default 1 MiB, exit 2 over cap); `Write-Budget` temp file suffix is now PID + unique token; dead `-Patterns` parameter removed from the extract normalizer.

## Evidence

- Spec: `docs/local-preprocessing-interface.md`
- Wrapper: `tools/local-preprocess.ps1`
- Tests: `tools/local-preprocess-tests.ps1` (hermetic, pwsh 7, no network)
- T511 fallback/design: `docs/context-compiler-design.md`, `docs/workflow/deterministic-context-reduction.md`, `tools/context-compiler.ps1`, `tools/context-never-compress.json`
- T513 baseline/methodology: `docs/reports/2026-12-25-token-baseline.md`, `docs/reports/2026-12-25-token-benchmark-methodology.md`
