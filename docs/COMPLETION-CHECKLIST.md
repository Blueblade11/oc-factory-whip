# Completion checklist — finite finish line (owner directive 2026-12-14)

The harness is COMPLETE when every item below passes with evidence. When that
happens: stop development and declare the harness complete. Self-improvement
work is out of scope for the finish line (frozen; future optional).

| # | Criterion (objective acceptance) | Maps to | Status |
|---|---|---|---|
| C1 | A fresh machine can install and configure the harness using only the repository instructions (bootstrap/doctor clean-run on a clean profile). | issue #33 | closed - install-separation docs implemented + independently verified (PR #50, 2288f47; commands verified against implementation; closes #33 on merge) |
| C2 | Oscar can initialise a project (`.harness/` created, registry optional) and operate it through the documented verbs. | suite + E2E | covered by suite; re-confirm in E2E |
| C3 | Oscar can plan and dispatch tasks to agents (board `next`/`claim`, briefs, parallel budget). | suite + E2E | covered by suite; re-confirm in E2E |
| C4 | Agents implement safely in isolated worktrees (plugin isolation, file claims, merge-back). | worktree workflow | E2E |
| C5 | Results are independently verified (verifier role, stages 1-6, evidence on disk) and integrated in dependency order. | #42/#43 (tool parse fix), #38 (P001 reopen after #43), P004 PASS | in progress |
| C6 | Failures recover without corrupting project state (bounded recovery; no unblock bypass; journal-ordering integrity; snapshot rebuild). | #12 (D2), #5 (D3/Y001) | closed - D2+D3 (PR #49) + journal-derived rebuild Y001 (PR #51) implemented + independently verified (suite 161/161 both editions, T-25/T-26/T-27 regression; closes #12/#5 on merge) |
| C7 | Long-running work resumes after interruption/compaction (state on disk is the source of truth; `report` rehydrates). | engine resume path | covered by design; confirm in E2E |
| C8 | Complete workflow passes an end-to-end test on a real project (fresh clone → init → plan → dispatch → worktree implement → verify → integrate → resume after interruption → clean stop). | new E2E task at checklist run | pending |
| C9 | Documented functionality matches the actual implementation (docs sweep against engine verbs/flags; live mirror consistent). | #27, #28 (triage: only gaps masking core defects) | closed - triage record: no core-defect-masking gaps; engine verb list matches dispatch exactly; live mirror content-identical (agents/AGENTS.md/config); #27/#28 deferred as enhancements (evidence .harness/evidence/C9-triage-20261215.md); live-engine deploy sync deferred until PR #49 merges |

## Essential open issues (finish-line scope)

- #42 — merge-readiness.ps1 PS 5.1 parse fix (PR #43 open) → C5
- #38 — G4 retrospective verifier report for 261a20d (P001 FAIL recorded → reopen after #43 lands) → C5
- #33 — clean-machine install separation → C1 [docs verified, PR #50]
- #12 — D2 unblock-bypass removal + bounded recovery (fix verified in PR #49; closes on merge) → C6
- #5 — D3 journal write-order + snapshot rebuild (board Y001) (write-order fixed in PR #49; rebuild complete in PR #51) → C6
- #27 — docs-consistency enforcement + live-drift visibility → C9 [closed - deferred enhancement]
- #28 — test-coverage gaps: triage only defects-masking gaps → C9 [closed - deferred enhancement]

## Deferred (self-improvement / optional sophistication — frozen 2026-12-14)

- Issues: #6, #7 (EXP-001b benchmarks), #9 (Qwen3.5-4B worker; serving stack
  retired), #10 (FR-01 hooks), #11 (FR-02 trajectories), #13 (FR-05 impact
  analysis), #14 (FR-06 workflow formalisation), #16 (FR-08 risk policies),
  #19 (FR-11 reversible checkpoints).
- Board: Y002/Y003 (benchmark experiments), Z002-Z007 (multi-model serving
  experiments), V001 (vice-orchestrator; already DEFERRED).
- Y001 stays ACTIVE (C6 data-integrity, not an experiment).

## Stop condition

When C1-C9 pass with evidence: declare completion, archive the board, and stop.
No further audits or improvement cycles without a new owner directive.