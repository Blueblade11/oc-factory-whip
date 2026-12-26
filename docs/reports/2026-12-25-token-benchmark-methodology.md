# Token benchmark methodology & acceptance thresholds (T513, issue #666)

## Workload categories
Drawn from the task board: docs-only, tooling, tests. Each category is exercised with a
fixed task set representative of real harness work. The concrete task IDs for each arm are
enumerated in the benchmark run record (docs/reports/ or .harness/evidence/<task>/) BEFORE
the run starts; the same IDs are used in both arms. Selection rule: tasks completed within
the measurement window whose board records list files in the category, sampled to >=3 tasks
per category, same file-claim shape (docs vs .ps1/.py vs tests/).

## A/B protocol
- Arm A (baseline): current context handling (no reduction).
- Arm B (treatment): context reduction enabled (tool_output caps, prompt trims, memory carriers trimmed).
- Same task set, same model, same verification gates; only the context-reduction flag differs.
- Run each arm 3 times; report median. Outlier handling: any run whose wall time deviates
  >2x the arm median is recorded and excluded from the median with a written reason.

## Metrics
- Paid input tokens (cache-miss input tokens on billable providers).
- Cache-miss vs cache-hit split.
- Total tokens incl. local (basalt/qwen4-local).
- Wall-clock total execution time.
- Verification pass rate (acceptance criteria retained).

Token-to-task attribution: per-task tokens come from the harness journal events recorded for
each run (dispatch/verify/complete events with -Tokens/-Usage where populated); where the
-Tokens/-Usage wiring is not yet populated (see baseline report "Harness telemetry gap"),
attribution falls back to the audit tool's session aggregates scoped to the benchmark session
window (time-bounded snapshot diff), and the fallback is stated in the run record.

## Acceptance thresholds
- Paid input tokens down >= 15% (Arm B vs Arm A).
- Total execution time <= +10%.
- Zero loss of acceptance criteria (verification pass rate >= Arm A).

## Wall-clock measurement
End-to-end wall time per task: from dispatch event timestamp to completion event timestamp in
.harness/journal.jsonl (includes queue time), summed over the task set; reported both as sum
and as median per task. Queue-only time is reported separately so gate HOLD effects are visible.

## Reproducibility
- Snapshot DB read-only before run; copy db + -wal + -shm.
- Use tools/deepseek-usage-audit.py --out <dir> to aggregate.
- Record harness journal events for every dispatch/verify/complete in the run.
- Per-task token totals: use harness -Tokens/-Usage telemetry once wired (epic #658 follow-up);
  until then use the audit-tool session-window fallback described above. Do NOT cite
  `harness.ps1 stats` for token totals while the -Tokens/-Usage wiring gap is open.
- Baseline numbers in docs/reports/2026-12-25-token-baseline.md.