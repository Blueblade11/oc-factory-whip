# Oscar — Continuous Status

> **Current audit snapshot — 2026-12-16.** Canonical `main` head at audit: `23b0753a60acd02600b9f2bf704284063a27f7ae`. This snapshot records GitHub PR state only; it does not claim local deployment or runtime verification.

## Current remediation state

- **T032 / Issue #84 — false tool-completion safeguards:** PR #99 is open, targeting PR #97's branch. Its description reports receipt enforcement and identifies a parallel tool-call handling defect in the evaluation runner as the reproduced E3 root cause. Treat this as an implementation claim pending independent runtime verification.
- **T033 / Issue #85 — process-integrity remediation:** PR #97 is open against `main`. It reports all five work-orders implemented and 280 assertions passing on PowerShell 5.1 and 7. Independent review and deployed-state verification remain required.
- **Issue #66 — task-ID issue-title contract:** PR #71 is open against `main`. Its latest description reports the issue-map read-only fix and 172/172 tests passing on both PowerShell editions. The `agents/orchestrator.md` G7 owner review remains required. PR #95 depends on this branch and must not be integrated ahead of it.
- **F010 / Issue #94 — doctor default-model profile:** PR #98 is open and stacked on PR #97. Independent verification remains required.
- **F007 / Issue #89 — production model default:** PR #86 is open against `main`. The intended production default is `basalt/qwen4-local`; Swift-Qwen4 remains available for experiments. Protected configuration review and owner approval remain required before merge or deployment.
- **F005 / Issue #87:** PR #91 is open; repository rename cleanup.
- **F006 / Issue #88:** PR #92 is open; installation documentation accuracy.
- **F008 / Issue #90:** PR #95 is open; issue-map validation, dependent on PR #71.
- **F009 / Issue #93:** PR #96 is open; stale Swift-Qwen4 live-default documentation.
- **T018 / PR #70** and **T019 / PR #72** remain open documentation changes.

## PR title normalization

The following open PR titles now carry their canonical task/issue identifiers: #86, #91, #92, #95, #96, #97, #98, and #99. PRs #70 and #72 already carried T018 and T019. PR #71 retains its descriptive title because it implements multiple I66 sub-work items and has a G7 owner-review boundary; no unsupported canonical task ID was invented.

## Outstanding boundaries

- No PRs were merged during this audit.
- No local deployment, PowerShell execution, OpenCode configuration inspection, Basalt restart, or JRPG filesystem migration was performed by this GitHub audit.
- Do not merge PR #86 or alter protected configuration without owner approval.
- Do not merge PR #71 until the required G7 review is satisfied.
- Do not integrate PR #95 before its PR #71 dependency.
- Keep T027/T028 experiments and other deferred work deferred.

---

## Historical snapshot — 2026-12-15

The sections below preserve the prior status report as historical context. They are not a statement of current repository head, engine version, deployment state, or current issue/PR status.


> Current repository and workstream state. GitHub `main` is the canonical committed source;
> working-tree reports are explicitly distinguished from committed state.
> History: `logs/oscar_activity.log`, audits in `orchestration/harness/HARNESS_AUDIT_REPORT.md` (+ `docs/reports/`).
> Last reconciled: 2026-12-15 (issue #61; deploy-sync evidence `.harness/evidence/P0/`, suite-drift record `docs/reports/suite-drift-reconciliation-20261215.md`).

- **Repository head:** `c9236a3` (main; PR #58 merge + D-012 rebase `71bf683`; 2026-12-15). Prior milestones on main: D-012 decision record `e84ed95`/`e343bc0` (PR #59), Qwen3.5-9B worker registration `7ccc8c2`/`d4238f9` (PR #57), live-repoint integration `f2dbf7e` (PR #56).
- **Engine:** v2.1.0; state schema v1. Suite **161/161** green on PowerShell 5.1 and PowerShell 7 — for the repository engine AND the deployed engine (hash-identical since the 2026-12-15 deploy sync). The former 161-vs-138 drift is resolved and fully mapped in `docs/reports/suite-drift-reconciliation-20261215.md`.
- **Deploy sync (2026-12-15):** live `~/.config/opencode` engine/agents/README/AGENTS.md synced from the repo via `tools/bootstrap.ps1 -Force` (INSTALLATION.md §3); `doctor.ps1 -SelfTest -CompareLive -EngineUpdate` all green (0 drift: agents 6/6, harness 13/13; "engine current, repo == live, hash-identical"; engine-pin scan clean). The live `opencode.json` is machine-local (llama-swap repoint `:8090`, worker model entries, apiKey file, godot-ai MCP, `isolatedAgents` incl. workers) — restored byte-identical after bootstrap re-render; the template divergence is tracked in issue #63.
- **Central-engine initiative:** C001–C005 complete and verified (#22–#26 closed): engine versioning + schema validation, project registry + update check, atomic `update` verb (safe boundary, staging, swap, rollback), per-project engine pins, multi-project demonstration. C6 failure-recovery (D2 unblock-bypass removal, D3 journal write-order) shipped in `c4ca445` (#12, #5 closed); Y001 IMP-005 journal-derived rebuild committed (`1587989`, #5 closed).
- **llama-swap bounded-delegation programme (issue #53 epic; PH0–PH7 complete, independently verified):** P1–P7 proof ALL PASS (run 7) + independent READY; live repoint (PR #56 merged); Qwen3.5-9B worker registration (PR #57 merged; issue #55 closed with all criteria met); bounded delegation e2e on 4B + 9B with zero co-residency (PR #58 merged by owner; worker defs rebased on D-012 in `71bf683`); measured productivity comparison (PH6): 75 s baseline vs 273 s (4B) / 269 s (9B) — correctness parity (12/12 all modes, verifier 3/3, zero rework), no wall-clock win at the tested scale; D-012 merged (PR #59). Larger-scale benchmarking is tracked separately in issue #60.
- **Delegation policy:** bounded workers (`worker-4b`, `worker-9b`) are registered capabilities, **disabled by default**; enabling requires an owner decision backed by PH6/#60 evidence. Orchestrator discipline (yield/dispatch/drain/resume), the completion barrier, and exclusive residency are permanent fixtures (`docs/workflow/bounded-delegation.md`).
- **JRPG onboarding (P0, factory issue #62):** `vibecode-jrpg-project` (D:\new-game-project, 33-task board, schema v1) confirmed compatible with the current engine; project state preserved (no re-init, journal append-only); GitHub issues #1–#7 backfilled/created for the six actionable tasks (T017/T023/T025/T032/T033/T034) + lifecycle bookkeeping (T036); issue↔task lifecycle demonstrated end-to-end (T023 verified→closed with evidence; T036 exercised create/claim/start/verify-fail/block/reopen/unblock).
- **Open follow-ups:** #60 (medium/large-scale delegation benchmark); #63 (rollout gap: onboarding procedure — `docs/workflow/project-onboarding.md` proposed in a pending PR; `opencode.json.template` back-port divergence — owner/G7 decision); board-record reconciliation for F002/F003 (their described scopes shipped in `c4ca445` and via #27/#28 closures; the board records were deliberately left untouched pending reconciliation); engine version-string discipline (stayed 2.1.0 across five engine commits — hash comparison is the effective drift detector; noted in #63).
- **Known validation risks (carried forward):** the compaction output-limit fix is deployed/configured but has not been exercised in a real long-session compaction at the target context size; real model-unavailability testing remains prohibited by the Basalt-Ada safety constraint. Do not claim these as fully verified.
- **Paused/blocked workstreams:** Y002/Y003 (EXP-001b capability-edge calibration + 3-mode benchmark) remain Blocked on the board; D-009 rejections (Vice #1, lightweight sub-4B workers #8) are preserved as history; D-010's hold is superseded only for the llama-swap serving path (D-012) — the DO-NOT-ADOPT records (#1, #8) are unchanged.
- **Deferred:** FR-04 repository intelligence and FR-12 custom ACI tools; revisit only on measured need.