# Token benchmark methodology & acceptance thresholds (T513, issue #666)

## Workload categories
Drawn from the task board: docs-only, tooling, tests. Each category exercised with a fixed
task set representative of real harness work.

## A/B protocol
- Arm A (baseline): current context handling (no reduction).
- Arm B (treatment): context reduction enabled (tool_output caps, prompt trims, memory carriers trimmed).
- Same task set, same model, same verification gates; only context-reduction flag differs.
- Run each arm 3 times; report median.

## Metrics
- Paid input tokens (cache-miss input tokens on billable providers).
- Cache-miss vs cache-hit split.
- Total tokens incl. local (basalt/qwen4-local).
- Wall-clock total execution time.
- Verification pass rate (acceptance criteria retained).

## Acceptance thresholds
- Paid input tokens down >= 15% (Arm B vs Arm A).
- Total execution time <= +10%.
- Zero loss of acceptance criteria (verification pass rate >= Arm A).

## Reproducibility
- Snapshot DB read-only before run; copy db + -wal + -shm.
- Use tools/deepseek-usage-audit.py --out <dir> to aggregate.
- Record harness journal events; harness.ps1 stats for per-task token totals.
- Baseline numbers in docs/reports/2026-12-25-token-baseline.md.