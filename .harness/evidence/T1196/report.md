# T1196 — Independent verification: policy-registry ratchet-only enforcement

Worktree: `F:\Opencode Projects\oc-factory-whip.worktrees\implementer-r2xhvm`
Base: `origin/main @ d6bbd2db`
Scope: verification only (no repo source edits; evidence and probe scripts live in this folder).

## 1. What was exercised

1. **Mutation probes** (`run-probes.ps1`, log `probe-run.log`, matrix `probe-matrix.csv` / `probe-matrix.json`, summary `summary.json`).
   - Fixture copies of `tools/policy-registry.json` were written to a temp dir inside this worktree; the repo registry was never modified.
   - The pristine registry was passed as `-Baseline` (the ratchet "previous registry").
   - Validator invoked as: `pwsh -NoProfile -File tools/policy-registry-validator.ps1 -Root <worktree> -Registry <mutant.json> -Baseline <pristine.json> -FailOnFindings -Json`.
   - Parsed `tools/policy-registry.json` into its 9 entries: `AGENTS.hard_invariants`, `D-220`, `D-230`, `D-231`, `D-232`, `D-236`, `D-238`, `D-246`, `D-255`.
   - Mutations applied per entry: remove entry; downgrade `enforcement.mode` (only where not already `record`: blocks/warn -> record); clear `check.fail_closed` (only where true); drop first consumer; drop first `decision_ref`; append `(weakened)` to `statement` without bumping `owner_approved_at`; set `status=expired` without owner approval.
   - Sanity: pristine registry vs pristine baseline -> exit 0, 0 findings.
   - **Result: 59/59 probes exit 1 (PASS), 0 FAIL.**
2. **Consumer existence** (`check-consumers.ps1`, log `consumer-check.log`, table `consumer-existence.csv`).
   - Every `enforcement.consumers`, `enforcement.check.script`, `drift_guard.test` and `drift_guard.wired_in` path in the registry checked on disk.
   - **Result: 49/49 declared paths exist.**
   - `.github/workflows/ci.yml` exists, contains the policy-validator step (`tools/policy-registry-validator.ps1 ... -FailOnFindings`, ci.yml lines 178-183), the AGENTS invariant lint step (185-190), docs-drift-check (214), and `tools/check.ps1` (374) which auto-discovers all `*-tests.ps1` suites (so the `wired_in: tools/check.ps1` drift guards are run in CI).
3. **Existing suite**: `pwsh -NoProfile -File tools/policy-registry-validator-tests.ps1` -> `RESULT: 18 passed, 0 failed` (log `validator-tests.log`).
4. **Real registry in CI mode**: `pwsh -NoProfile -File tools/policy-registry-validator.ps1 -Root . -FailOnFindings` -> exit 0, PASS (9 policies) (log `real-registry-ci-mode.log`).

## 2. Mutation pass/fail matrix

Per-policy counts (each row's probes all exit 1; classes as applicable):

| policy_id | removed | mode downgrade | fail_closed cleared | consumer dropped | decision_ref dropped | statement weakened | status expired | verdict |
|---|---|---|---|---|---|---|---|---|
| AGENTS.hard_invariants | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-220 | PASS | n/a (mode=record) | n/a (fail_closed=false) | PASS | PASS | PASS | PASS | 5/5 |
| D-230 | PASS | n/a (mode=record) | n/a (fail_closed=false) | PASS | PASS | PASS | PASS | 5/5 |
| D-231 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-232 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-236 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-238 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-246 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |
| D-255 | PASS | PASS | PASS | PASS | PASS | PASS | PASS | 7/7 |

Totals: **59 probes, 59 PASS (exit 1), 0 FAIL**. Finding ids emitted: `R6` for ratchet violations (plus `R3` where dropping a decision_ref left an invalid/empty ref array). Exact per-probe rows: `probe-matrix.csv`.

## 3. CRITICAL FINDING — ratchet is inert in CI as wired on current main

- The validator's R6 ratchet only runs when a baseline exists: explicit `-Baseline <path>` or the auto-discovered committed file `tools/.policy-registry-baseline.json` beside the registry (`policy-registry-validator.ps1` lines 240-245).
- **No `tools/.policy-registry-baseline.json` is committed on `origin/main @ d6bbd2db`** (`git ls-files | Select-String policy-registry` lists only `tools/policy-registry.json`, `tools/policy-registry-validator.ps1`, `tools/policy-registry-validator-tests.ps1`).
- The CI step (`.github/workflows/ci.yml` lines 178-183) invokes the validator with `-Root` + `-FailOnFindings` and **no `-Baseline`**.
- Reproduced: fixture copy with the entire `D-220` policy removed, run in the exact CI form (no `-Baseline`), exits **0** with 0 findings; the pristine registry against itself exits 0 too.
- Therefore, on current main, deleting or weakening a policy entry would **not** fail `-FailOnFindings` in CI until a baseline is committed (or CI passes one). The ratchet-only contract is proven *conditionally* on a supplied baseline; it is not enforced by the current CI wiring.
- Suggested follow-up (not performed here; verification-only task): commit `tools/.policy-registry-baseline.json` (a copy of the approved registry, refreshed only with owner approval) or add a `-Baseline` argument to the CI step, and add a test asserting the committed baseline exists and is byte-equal to the approved registry. Also note `drift_guard.test` suites are not named in `ci.yml`, but `tools/check.ps1` (invoked at ci.yml line 374, full-discovery for unknown .ps1 changes) auto-discovers all `*-tests.ps1`, so they do run when the suite discovery path is exercised.

## 4. Consumer existence detail

- 49/49 declared paths exist (`consumer-existence.csv`): 23 consumers, 9 check.scripts, 9 drift_guard.test, 8 drift_guard.wired_in (plus `.github/workflows/ci.yml` as a consumer/CI file for two policies).
- CI-referenced by name in `ci.yml`: `tools/agents-invariant-lint.ps1`, `tools/policy-registry-validator.ps1`, `tools/docs-drift-check.ps1`, `tools/syntax-guard.ps1`, `orchestration/harness/harness-tests.ps1`, `tools/dispatch-gate-tests.ps1`, `tools/dispatch-queue-tests.ps1`. All other consumers are runtime/policy scripts wired via `tools/check.ps1` or invoked by their owning workflows directly (still present on disk).

## 5. Deviations / limits

- The evidence scripts and logs live in `.harness/evidence/T1196/`; the `_tmp` fixture directory was removed after the run.
- No source or registry files were changed. The CI baseline gap in section 3 is reported as a finding, not fixed, per the verification-only brief.
