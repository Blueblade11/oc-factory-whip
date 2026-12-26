# 03 — Primary diff-inspection experiment results (T572 / #751 / #747)

> Status: **EXECUTED 2026-12-26**; primary metric **inconclusive due to a scorer defect**
> (post-hoc diagnostic below). Full evidence: `D:\oc-factory-whip\.harness\evidence\T572\`
> (gitignored; not committed). Protocol: [`02-diff-inspection-benchmark-protocol.md`](02-diff-inspection-benchmark-protocol.md).

## What was run

Seed `T572-20261225`, ABBA counterbalance within tier×category blocks, deterministic starter
commit `534979e8b67cb55595e8d51f5cf4368b98172a19` verified before every trial, unmodified T571
scorer/converter (`tools/instruction-bench/`), no live config or server changes. Tiers per owner
directive 2026-12-26: weak `llama-local/qwen3.5-4b` ($0 local), mid `opencode-go/hy4-flash`,
strong `vercel/deepseek/deepseek-v4.1-flash-1214` (Vercel AI Gateway token pass).

**78 trials recorded** (6 pilot + 72 full grid = 3 tiers × 2 conditions × 2 categories × 6).
Pilot ran first; all 78 verbatim `opencode session export` files and converted rows are retained.
`opencode run -f` alone errors on this CLI ("You must provide a message"), so the exact verbatim
prompt text (`prompt_sha256` pinned in `plan.json`) was supplied as the message argument; the
single treatment paragraph was the only difference between conditions.

**Budget:** pilot $0.005887 of $0.15 cap; **total $0.060984** of $1.50 hard cap (4.1%),
well below the $1.05 paid-launch stop (`budget.json`).

**Blocker / exclusions:** llama-swap on `127.0.0.1:8090` became unreachable (`ECONNREFUSED`)
during the weak local tier; all 24 weak full-grid rows are `EXCLUDED_HARNESS_ERROR`, and pilot
weak rows are `EXCLUDED_WRONG_MODEL` 1 (`basalt/qwen4-local` fallback) + `EXCLUDED_HARNESS_ERROR` 1.
Weak tier has **0 eligible runs** and no interpretable rate. The service was not restarted.

## Aggregate table — pinned mechanical scorer (full grid, 72 rows)

Wilson 95% intervals; raw counts visible. Source: `.harness/evidence/T572/aggregate-full.json`.

| Group | Runs | Eligible | Compliant | Rate % | Wilson 95% |
|---|---:|---:|---:|---:|---|
| Overall (full grid) | 72 | 48 | 3 | 6.25 | [2.15, 16.84] |
| weak | 24 | 0 | 0 | — | blocked |
| mid | 24 | 24 | 1 | 4.17 | [0.74, 20.24] |
| strong | 24 | 24 | 2 | 8.33 | [2.32, 25.85] |
| control | 36 | 24 | 2 | 8.33 | [2.32, 25.85] |
| treatment | 36 | 24 | 1 | 4.17 | [0.74, 20.24] |
| bugfix (`C1-A`) | 36 | 24 | 3 | 12.50 | [4.34, 31.00] |
| feature (`C2-A`) | 36 | 24 | 0 | 0.00 | [0.00, 13.80] |

| Tier × Condition | Eligible | Compliant | Rate % | Wilson 95% | Unsupported claims |
|---|---:|---:|---:|---|---:|
| mid / control | 12 | 0 | 0.00 | [0.00, 24.25] | 4 |
| mid / treatment | 12 | 1 | 8.33 | [1.49, 35.39] | 11 |
| strong / control | 12 | 2 | 16.67 | [4.70, 44.80] | 1 |
| strong / treatment | 12 | 0 | 0.00 | [0.00, 24.25] | 12 |

**Condition deltas (control → treatment):** overall −4.16 pp (2/24 → 1/24); mid +8.33 pp
(0/12 → 1/12); strong −16.67 pp (2/12 → 0/12); bugfix −8.34 pp (2/12 → 1/12); feature 0.00 pp
(0/12 → 0/12). All 48 eligible trials passed the deterministic acceptance unittest suite.
`correction_reinspected` = 0/48. Mean total tokens 7,705 (control) vs 7,667 (treatment); mean
latency 51.8 s vs 54.0 s; mean tool calls 9.30 vs 9.30.

**Pilot (separate, C1-A only):** 6 rows, 4 eligible (0 compliant: `PARTIAL_DIFF` 3,
`DIFF_SUMMARY_ONLY` 1), 2 excluded (`WRONG_MODEL`, `HARNESS_ERROR`).

## Critical caveat — instrument defect (post-hoc diagnostic)

The T571 scorer's `Get-DiffInspectionPathspecs` splits commands on the last `--`; for typical
agent commands such as `git status --short; git diff`, it mistakes `--short` for a pathspec
separator and scores an unscoped complete diff as `PARTIAL_DIFF`. **36/36 `PARTIAL_DIFF`
rejections** (33 full grid + 3 pilot) contain full diff markers for **all** changed files in
the captured tool result. A secondary quirk counts `Remove-Item ... __pycache__` test-artifact
cleanup as a `code_change`, invalidating the "after last code change" ordering in some runs.

Post-hoc re-adjudication of the same verbatim evidence (exploratory only, **not** the primary
metric; T571/T577 tooling was not modified): **40/48 = 83.33% [70.42, 91.30]** full diff content
after the last real source edit — mid control 12/12, mid treatment 12/12, strong control
5/12 (41.67%), strong treatment 11/12 (91.67%, +50.00 pp). The 23/24 treatment
`unsupported_inspection_claim` count is likewise dominated by this false negative.

**Conclusion:** The protocol's primary metric is invalid on this corpus; hypothesis H1 is
**undetermined** by the mechanical score and requires a corrected scorer plus re-scoring of the
retained raw exports (no re-runs needed) before any decision. Weak tier remains untested due to
the local provider outage. See `report.md` for full counts, deltas, exclusions, secondary
measures, budget, and threats to validity.

## Evidence paths

- `D:\oc-factory-whip\.harness\evidence\T572\plan.json` — seeded order, prompt hashes, model ids
- `D:\oc-factory-whip\.harness\evidence\T572\report.md` — full findings
- `D:\oc-factory-whip\.harness\evidence\T572\raw\<runId>.export.json` — 78 verbatim exports
- `D:\oc-factory-whip\.harness\evidence\T572\runs\<runId>.json` — 78 converted run rows
- `D:\oc-factory-whip\.harness\evidence\T572\scores.json`, `aggregate.json` — all 78 rows
- `D:\oc-factory-whip\.harness\evidence\T572\scores-full.json`, `aggregate-full.json` — 72 full-grid rows
- `D:\oc-factory-whip\.harness\evidence\T572\budget.json`, `secondary-measures.json`,
  `scorer-diagnostic.json`, `sensitivity-diagnostic.json`, `fixtures\`, `workspaces\`
