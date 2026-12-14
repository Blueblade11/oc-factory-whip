# Self-Improvement Capability Audit - evidence-backed assessment

> **DEFERRED (owner directive 2026-12-14):** frozen historical audit record;
> self-improvement is not an active objective. Preserved, not acted upon.

**Date:** 2026-12-14 · **Auditor:** explore subagent (read-only) + Oscar synthesis
**Snapshot:** repo at `6ab5aad` + working tree (H003 uncommitted). Engine 1044 lines / 19 verbs; suite 104 assertions (T-18d added post-audit); board 50 tasks; journal 337 events.

## Classification key
**IMPLEMENTED** = mechanism exists and runs · **PARTIAL** = exists, incomplete/unproven · **DOCUMENTED-ONLY** = docs claim, no mechanism · **MISSING** = no mechanism.

## Per-area verdicts

| # | Area | Verdict | Evidence (file:line) |
|---|---|---|---|
| 1 | Autonomous weakness identification | PARTIAL | 20261214 audit was agent-executed but human-triggered (`logs/oscar_activity.log:11,44`); only automated detectors are narrow: `doctor.ps1:210-244` compaction signatures, engine health probe `harness.ps1:376-433` |
| 2 | Failure/execution-history analysis | MISSING (data exists) | journal written at `harness.ps1:121-130`; **no consumer anywhere** (grep: only test assertions read it); no stats/telemetry/lessons verb; D3 write-order (`:554-555,:612-613`, unjournaled sync) blocks recovery use |
| 3 | Agent performance evaluation | PARTIAL | counters exist (`attempts`/`maxAttempts`/`lastFailureKind` `:331-332,:550-552`) but data thin: 1/50 tasks ever had attempts>0; X005 FAIL bypassed board (L8) → "recorded pass rate is an artifact" (`20261214-audit-and-feature-roadmap.md:30-31`); PROJECT_STATE.md render stale |
| 4 | Prompt/instruction optimisation | DOCUMENTED-ONLY | `agents/*.md` edits hand-made (git `db80555`); no feedback mechanism; governance exists only as new design doc §2 (untracked); no verifier identity in verify records (`:538-545`) → attribution impossible (L1) |
| 5 | Harness architecture optimisation | PARTIAL | evolution pattern real and exercised (audit→issues→board→verifier→merge: `c1d6670`,`01b156c`,`6ab5aad`) but all detection inputs human-triggered |
| 6 | Automated benchmarking | PARTIAL | suite is a genuine regression net but manual; **no CI** (no `.github/` anywhere); `selftest-results/` = one stale 51-era file; "103/103 recorded" claim had no artifact (fixed by archiving final run); model benchmarking real but one-off (`tools/reasoning-language/benchmark/`, EXP-001 144 calls, measured REJECT) |
| 7 | Regression detection | engine IMPLEMENTED; agent/prompt/doc MISSING | every audit finding became a test (T-15..T-18); tests caught real bugs (activity log `:6,:17`); zero prompt-regression net (`tools/evals/` doesn't exist); D2 unblock-escalation combination untested (`:649-658` × `:623-629`) |
| 8 | Independent verification of self-modifications | PARTIAL | verifier verdicts exist for engine work (H001/H002/H003/IMP/X005 evidence dirs); BUT `agents/*.md` edits have no verification record; engine accepts verify from InProgress (`:530`); evidence strings never validated against disk (`:542`, L2: 26/30 completions w/o evidence refs) |
| 9 | Safe adoption & rollback | IMPLEMENTED w/ gaps | bootstrap idempotent + `*.pre-bootstrap.bak` (`:130-154`), backup SHA256 manifest + secret exclusion, restore pre-zip; gaps: `doctor -CompareLive` compares only agents/+harness/ (`doctor.ps1:296-297`) → **AGENTS.md drift structurally invisible** (found live: 98 vs repo 104); no engine-version gate (C001–C005 pending) |
| 10 | Learning from previous outcomes | MISSING | DECISIONS.md never read back (engine only seeds template `:259-263`); CHECKPOINT omits decisions; task-brief has no lessons slot; reopen surfaces only failure kind (`:633-634`); = research T1, unimplemented |
| 11 | Research-driven improvements | IMPLEMENTED (strongest) | `docs/research/RESEARCH_JOURNAL.md` R-001..R-006 w/ accept-reject decisions; EXP-001 hypothesis→pilot→benchmark→measured-REJECT pipeline w/ verifier rev-2 correction; explicit non-adoptions + fact/hypothesis labelling |
| 12 | Automatic backlog generation | PARTIAL | issues #1–#26 agent-created under user policy (D-008); prioritisation agent-assigned per user directive; no automation; gh CLI authenticated but unwired into engine |

## Meta-observation (verified)

Strengths are **procedural** (agent-run audits, independent verifier rounds, measured rejections, append-only decisions); weaknesses are **mechanical**: nothing in the codebase consumes its own history, measures its agents, or checks its docs. The fix schedule already exists (H005 telemetry, T1–T3 research adaptations, C001–C005 central engine) — this audit confirms those are the right targets and adds:

## Additional findings → backlog issues filed

1. **Doc-consistency drift class** (6+ live contradictions found: OSCAR_STATUS.md 89-assertion claim + "no known defects" vs live D2; ARCHITECTURE.md "40 ask rules" vs 39; ARCHITECTURE.md:166 compaction 20%/12000 vs template 30%/15000; README.md:57 verb list missing pause/resume/checkpoint; experiments index "(none yet)" vs 3 EXP docs; orchestration/README.md:42 stale report path). `doctor -CompareLive` omits `config/AGENTS.md`. → **issue #27** filed (docs-consistency + drift visibility + suite archiving). Trivial items fixed same-day (this working tree).
2. **Test-coverage gaps** (audit-listed): lock-timeout error path, verify-from-InProgress, unblock-after-escalation (D2), stage re-run replacement, list/next filters, health journal entries, empty-board checkpoint, init -Force corruption recovery, fail -Note persistence, start/block/pause status guards, path-overlap normalisation, fresh-tmp GC direction. → **issue #28** filed (coverage batch); select subsets into H004/H005 gates where natural.
3. **Suite-result archiving**: archive timestamped suite output to `selftest-results/` on every engine change (dir + backup hook already exist). → folded into the docs-consistency issue.

## Duplicate-logic / cleanup candidates (recorded, not actioned)

- `Test-SecretFile` duplicated verbatim (`backup.ps1:38-47` ≡ `restore.ps1:35-44`); relative-path-by-substring in 4 scripts; atomic-write inlined twice in engine (`Write-State :107-118` vs checkpoint `:766-768`); secret-pattern list in 3 places. All low-risk dedup candidates — schedule only after C001–C005 (engine version gate) so dedup rides a versioned engine change.
- `orchestration/retired/` deploys live via bootstrap recursion — intentional history, keep.