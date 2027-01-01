# T1148 - Post-merge audit: policy registry + validator (T1140/#1152) on main

**Audit date:** 2026-12-31. **Branch base:** `origin/main` @ `88ae7585`
(verified identical to then-current `origin/main` `abe22ef` for all audited
files; the only later commit is an unrelated T1110 evidence note).

## Commands run and results

| Command | Result |
| --- | --- |
| `pwsh -NoProfile -File tools/policy-registry-validator.ps1 -Root . -FailOnFindings` | **PASS (9 policies)**, exit 0, 0 findings |
| `pwsh -NoProfile -File tools/policy-registry-validator-tests.ps1` | **18 passed, 0 failed**, exit 0 |
| `pwsh -NoProfile -File tools/advisory-action-guard-tests.ps1` | **20 passed, 0 failed**, exit 0 |
| `pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root . -FailOnFindings` | **PASS (14 checks)**, exit 0 |

Additional drift-guard suites referenced by the registry (all exit 0):

| Suite | Result |
| --- | --- |
| `tools/merge-proof-tests.ps1` | 139 passed, 0 failed |
| `tools/agent-budget-tests.ps1` | 74 passed, 0 failed |
| `tools/dispatch-gate-tests.ps1` | 188 passed, 0 failed |
| `tools/dispatch-queue-tests.ps1` | 65 passed, 0 failed |
| `tools/dispatch-exempt-tests.ps1` | 7 passed, 0 failed |
| `tools/agents-invariant-lint-tests.ps1` | 22 passed, 0 failed |

## Findings

1. **T1084 D-220 upgrade is NOT on main.** Commits `b105e56` and `a2c6d0b`
   (both titled `T1084 ... mechanical G7 path gate/changed-path routing`) are
   not ancestors of `origin/main`. `modules/factory-tools/tools/merge-readiness.ps1`
   on main still has no G7 changed-path gate (no `g7-paths.json`, no
   `-G7ApprovalRef`). The registry's D-220 entry (`mode: record`,
   `fail_closed: false`, note "queued T1097 candidate, not landed") matches
   current main; it must NOT be pre-upgraded here. When the T1084 branch lands
   it already carries the matching registry upgrade (`mode: block`,
   `fail_closed: true`, test `tools/merge-readiness-tests.ps1`), which is a
   legal ratchet (upgrade) under validator rule R6.
2. **Stale evidence line references in `tools/policy-registry.json`**
   (pointed at the legend/header lines of
   `docs/investigation/decision-policy-enforcement-map.md` as created in the
   same T1140 commit). Fixed in this change:
   - D-220 `24 -> 31`, D-230 `25 -> 32`, D-231 `26 -> 33`, D-232 `29 -> 34`,
     D-236 `31 -> 38`, D-238 `43 -> 127` (consumers row, matching its note),
     D-255 `1-20 -> 9-26` (method) and `100-130 -> 60-78` (schema v1).
   - D-246 `48` and AGENTS.hard_invariants ranges were already correct.
3. **`wired_in` entries verified current** (targets exist and are wired):
   - `.github/workflows/ci.yml` runs `policy-registry-validator.ps1 -FailOnFindings`
     and `agents-invariant-lint.ps1 -Root ... -FailOnFindings` in preflight,
     plus `harness-tests.ps1` in `selftest_ps7` (D-246).
   - `tools/check.ps1` auto-discovers every `*-tests.ps1` suite with an empty
     quarantine list, so all six `wired_in: tools/check.ps1` drift guards
     (D-220/D-230/D-231/D-232/D-236/D-238) are selected; CI reaches them via
     `targeted_tool_tests` (`check.ps1 -ChangedFiles`).
4. **`notes` entries verified current on main:**
   - D-236 "Exemption labels still read 'dispatch-exempt: D-236 remote inference'"
     confirmed in `tools/dispatch-gate.ps1` and `tools/dispatch-throttle.ps1`.
   - D-220 note matches main (T1084 not landed, see finding 1).
   - D-230 live-state note (`maxTotal=50`) concerns `.harness/agent-budget.json`,
     which is gitignored and absent from this worktree; not verifiable here and
     correctly scoped as operator state, not code.
5. **Advisory (no change made):** no `.policy-registry-baseline.json` exists next
   to the registry on main, so R6's live ratchet comparison is a no-op in the
   default CI run; ratchet-only behaviour is exercised only by fixture tests
   V8-V12 within the 18-test validator suite (V15 covers the real registry).

## Change made

Corrected the stale `evidence[].lines` pointers in `tools/policy-registry.json`
(finding 2) only. No statement, status, mode, consumer, or owner-approval field
was touched; no new policies were added.
