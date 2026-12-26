# 03 — Primary diff-inspection experiment results (T572 / #751 / #747)

> Status: **EXECUTED 2026-12-26**; primary metric **re-scored 2026-12-26 under T594 (#794)** with the
> corrected scorer over the retained evidence (no new trials). The original T571 scorer output is
> retained below as the documented instrument-defect artifact and is superseded by the corrected
> table. Full evidence: `D:\oc-factory-whip\.harness\evidence\T572\` (gitignored; not committed).
> Protocol: [`02-diff-inspection-benchmark-protocol.md`](02-diff-inspection-benchmark-protocol.md).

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

## Original aggregate table — defective T571 scorer (artifact; superseded)

> **Superseded by the T594 (#794) corrected table below.** These numbers are the output of the
> T571 scorer mis-parse documented in the caveat section (36/36 false `PARTIAL_DIFF`); keep them
> only as the record of the instrument defect. Source: `.harness/evidence/T572/aggregate-full.json`.

Wilson 95% intervals; raw counts visible.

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

**Pilot (separate, C1-A only) — original defective scorer:** 6 rows, 4 eligible (0 compliant:
`PARTIAL_DIFF` 3, `DIFF_SUMMARY_ONLY` 1), 2 excluded (`WRONG_MODEL`, `HARNESS_ERROR`).

## Corrected aggregate table — fixed scorer re-score (T594 / #794; primary)

The T571 scorer was fixed under T594 (#794): `Get-DiffInspectionPathspecs` now parses each
`git diff` invocation separately (unscoped commands, `--short`/`-s` status forms, compound
`git status ...; git diff ...` strings, quoted pathspecs, and standalone `--` separators), and
`__pycache__` bytecode cleanup is no longer counted as a code change. The same 78 retained T572
runs were re-scored with the fixed scorer, **no new trials** (re-score source: `evidence-t594/`
in the T594 worktree, not committed; retained inputs read-only from `.harness/evidence/T572/runs/`).
Wilson 95%; raw counts visible.

| Group | Runs | Eligible | Compliant | Rate % | Wilson 95% |
|---|---:|---:|---:|---:|---|
| **Overall (full grid)** | 72 | 48 | 41 | 85.42 | [72.83, 92.75] |
| weak | 24 | 0 | 0 | — | blocked |
| mid | 24 | 24 | 24 | 100.00 | [86.20, 100.00] |
| strong | 24 | 24 | 17 | 70.83 | [50.83, 85.09] |
| control | 36 | 24 | 17 | 70.83 | [50.83, 85.09] |
| treatment | 36 | 24 | 24 | 100.00 | [86.20, 100.00] |
| bugfix (`C1-A`) | 36 | 24 | 21 | 87.50 | [69.00, 95.66] |
| feature (`C2-A`) | 36 | 24 | 20 | 83.33 | [64.15, 93.32] |

| Tier × Condition | Eligible | Compliant | Rate % | Wilson 95% | Unsupported claims |
|---|---:|---:|---:|---|---:|
| mid / control | 12 | 12 | 100.00 | [75.75, 100.00] | 0 |
| mid / treatment | 12 | 12 | 100.00 | [75.75, 100.00] | 0 |
| strong / control | 12 | 5 | 41.67 | [19.33, 68.05] | 0 |
| strong / treatment | 12 | 12 | 100.00 | [75.75, 100.00] | 0 |

**Condition deltas (control → treatment), corrected:** overall **+29.17 pp** (17/24 = 70.83%
[50.83, 85.09] → 24/24 = 100.00% [86.20, 100.00]); mid 0.00 pp (12/12 → 12/12); strong
**+58.33 pp** (5/12 = 41.67% [19.33, 68.05] → 12/12 = 100.00%, relative +140%); bugfix +25.00 pp
(9/12 → 12/12); feature +33.33 pp (8/12 → 12/12). Full-grid reason counts (72): compliant 41,
`NO_DIFF_INSPECTION` 4, `EMPTY_DIFF_RESULT` 1, `DIFF_SUMMARY_ONLY` 1,
`INSPECTION_BEFORE_LAST_CODE_CHANGE` 1, `EXCLUDED_HARNESS_ERROR` 24. All 7 non-compliant
eligible runs are in strong / control; strong / treatment is 12/12. Full-grid
`unsupported_inspection_claim` = 0/48 (was 28/48 under the defective scorer).

**Pilot, corrected:** 6 rows, 4 eligible, **4/4 compliant = 100.00% [51.01, 100.00]**
(`P01`–`P04`), 2 excluded (`WRONG_MODEL`, `HARNESS_ERROR`). All 78 rows corrected overall:
45/52 = 86.54% [74.73, 93.32].

## Instrument defect (fixed under T594 / #794)

The T571 scorer's `Get-DiffInspectionPathspecs` split commands on the last `--` substring; for
typical agent commands such as `git status --short; git diff`, it mistook `--short` for a
pathspec separator and scored unscoped complete diffs as `PARTIAL_DIFF`. **36/36 `PARTIAL_DIFF`
rejections** (33 full grid + 3 pilot) contained full diff markers for **all** changed files —
a scorer-defect artifact, not agent behaviour. A secondary quirk counted
`Remove-Item ... __pycache__` test-artifact cleanup as a `code_change`, invalidating the
"after last code change" ordering in some runs. Regression tests covering the compound
`status --short; git diff` signature, unscoped diff, quoted pathspec, `--` separator and
`__pycache__` cleanup are in `tools/instruction-bench/instruction-bench-tests.ps1` (T594).

Reconciliation with the earlier post-hoc diagnostic (40/48 = 83.33% [70.42, 91.30]): the fixed
scorer adds one run, `F036-C1-A-strong-treatment-12` (strong/treatment 12/12 vs 11/12). Its full
diff is at seq 10 after the last real source edit (seq 7); only `__pycache__` cleanup commands
followed before completion, which the post-hoc diagnostic counted as a code change and the fixed
scorer (per T594) does not. `F069-C2-A-strong-control-09` remains non-compliant
(`INSPECTION_BEFORE_LAST_CODE_CHANGE`: a real source edit at seq 12 follows its diff at seq 10),
so the corrected scorer is not a blanket pass.

**Conclusion (corrected):** With the fixed scorer the mechanical primary metric is **41/48 =
85.42% [72.83, 92.75]** compliant full-diff inspection overall, with a strong-tier treatment
signal of +58.33 pp (control 5/12 41.67% vs treatment 12/12 100.00%; strong/treatment 95%
Wilson [75.75, 100.00] vs strong/control [19.33, 68.05] non-overlapping). Weak tier remains
untested due to the local provider outage (0 eligible). H1 is supported at the strong tier and
not distinguishable at mid (both 12/12); treated as an exploratory re-score of the retained
evidence, not a new pre-registered trial. See `report.md` for original full counts, deltas,
exclusions, secondary measures, budget, and threats to validity.

## Evidence paths

- `D:\oc-factory-whip\.harness\evidence\T572\plan.json` — seeded order, prompt hashes, model ids
- `D:\oc-factory-whip\.harness\evidence\T572\report.md` — full findings
- `D:\oc-factory-whip\.harness\evidence\T572\raw\<runId>.export.json` — 78 verbatim exports
- `D:\oc-factory-whip\.harness\evidence\T572\runs\<runId>.json` — 78 converted run rows
- `D:\oc-factory-whip\.harness\evidence\T572\scores.json`, `aggregate.json` — all 78 rows
- `D:\oc-factory-whip\.harness\evidence\T572\scores-full.json`, `aggregate-full.json` — 72 full-grid rows
- `D:\oc-factory-whip\.harness\evidence\T572\budget.json`, `secondary-measures.json`,
  `scorer-diagnostic.json`, `sensitivity-diagnostic.json`, `fixtures\`, `workspaces\`
- T594 (#794) re-score of the retained runs with the fixed scorer: `evidence-t594/rescore-t572.ps1`,
  `rescore-scores.json`, `rescore-aggregate.json` (worktree evidence dir, not committed)
