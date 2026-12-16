# Oscar — Continuous Status

> **Current audit snapshot — 2026-12-16 (post-cleanup refresh).** Canonical `main` head at refresh: `3c322fe` (merge of PR #95; engine 2.2.1). Every state below was verified directly from GitHub on 2026-12-16 (PR/issue queries, check-runs, merge commits) — not from cached claims. Implementation, verification, merge, and deployment are distinguished per item; nothing here claims live deployment or runtime verification beyond what is stated.

## Merged this cycle (2026-12-16)

| PR | Subject | Merge commit | Issue closed |
|----|---------|--------------|--------------|
| #71 | Issue #66 — task-ID issue-title contract + issue-map validator (owner-merged **with owner approval**; G7 boundary satisfied by the owner) | `263812e` | #66 |
| #91 | F005 / #87 — stale `oc-harness-whip` repo-name sweep | `b5405be` | #87 |
| #92 | F006 / #88 — INSTALLATION.md targets + self-test count accuracy | `92e958d` | #88 |
| #96 | F009 / #93 — stale Swift-Qwen4 live-default claims | `2029022` | #93 |
| #95 | F008 / #90 — issue-map validates any canonical board ID (2.2.1) | `3c322fe` | #90 |

Issues #66, #87, #88, #90, #93 are closed with acceptance-criteria evidence on file. Issues #84, #85, #89, #94 remain **open** — their PRs (#99, #97, #86, #98) are not merged yet.

## Open PRs — exact verified state and blockers

- **#97 (T033 / #85 — process-integrity remediation):** `feat/issue85` → `main` @ `7291035`. **MERGEABLE/CLEAN**, CI selftest green. The CONFLICTING state is resolved: origin/main (2.2.1) merged into `feat/issue85` with all five conflict files resolved at pin level; unified **engine 2.2.2**. Fresh verification 2026-12-16: full suite **299/299** on PowerShell 5.1 + 7 (exit 0), `doctor -SelfTest` all checks passed (engine pin 2.2.2 == source; count pin 299 == suite-reported). **Blocker:** touches protected path `tools/doctor.ps1` → owner approval required. This is the foundation of the chain — merge it first.
- **#98 (F010 / #94 — doctor default-model profile):** `fix/issue94-doctor-default-profile` → `feat/issue85` @ `46b7cee`. **MERGEABLE/CLEAN**, CI green. Re-stacked onto integrated #97 (clean merge; F010 dynamic-profile fix intact in merged `doctor.ps1`). Fresh verification: suite 299/299 both editions, doctor all checks passed. **Blockers:** depends on #97 (merge after it, then retarget base to `main`); protected `tools/doctor.ps1` → owner approval required.
- **#99 (T032 / #84 — tool-execution receipts):** `fix/issue84-tool-receipts` → `feat/issue85` @ `7bcac51`. MERGEABLE; CI selftest was still running at refresh time (locally verified). Re-stacked onto integrated #97: 3 conflicts resolved; unified **engine 2.2.3** (2.2.2 integration + T032 receipts). Fresh verification: full suite **357/357** on PS 5.1 + pwsh 7 (exit 0), doctor all checks passed (pins 2.2.3 / 357). **Blocker:** behind protected #97 (base = `feat/issue85`; retarget to `main` after #97 merges). Not protected (engine/docs whitelist only).
- **#86 (F007 / #89 — model-restoration backport):** MERGEABLE/BEHIND. Protected (`agents/**`, `config/opencode.json.template`) → owner approval required. Recommended **first** among the model-default PRs: its 2026-12-16 `basalt/qwen4-local` restoration is the authoritative state that #70/#72 predate.
- **#72 (T019 — architecture docs reconciliation):** CONFLICTING/DIRTY — main moved (via #96) after its last conflict resolution (`ceddb07`); needs one more main-merge when its turn comes. Overlaps #86's model-default claims; #86-first sequencing recommended (review-ready comment posted).
- **#70 (T018 — README Qwen4-led architecture):** MERGEABLE/BEHIND. Holds open citing the #72 dependency and #86 sequencing (review-ready comment posted); merges cleanly with main today.
- **#100 (F011 — this file):** owner PR; refreshed and main-merged in this pass (BEHIND resolved).

## Implementation vs verification vs merge vs deployment

- **Implemented + locally verified (fresh reruns, 2026-12-16):** the #97 chain (#97 299/299 + doctor green; #98 299/299 + doctor green; #99 357/357 + doctor green) and the #86/#70/#72 documentation content (verified against the current architecture; stale-vs-authoritative claims flagged, not rewritten).
- **Merged:** the five PRs above; `main` = `3c322fe`, engine **2.2.1**, suite 180/180-era pins superseded by the chain's 299/357 once #97/#99 land.
- **Not merged:** every PR in the open list — each blocked by an owner gate (protected-path approval, dependency order, or sequencing), never by unresolved conflicts or red CI (except #99's CI still computing at refresh time).
- **Deployment:** the live engine remains **2.1.0** — untouched this cycle. Deployment is a separate owner-approved step (C003 `update` verb / `bootstrap.ps1`); no Basalt-Ada or llama-swap process restarts occurred; live config unchanged (`basalt/qwen4-local` everywhere per the 2026-12-16 restoration).

## PR title normalization

Canonical task/issue identifiers on open PR titles: #86 (F007), #97 (T033), #98 (F010), #99 (T032); #70 and #72 carry T018 and T019. The merged PRs #91/#92/#95/#96 carried F005/F006/F008/F009. PR #71 retained its descriptive title (multi-item I66 work, G7 owner-review boundary); no unsupported canonical task ID was invented.

## Outstanding boundaries

- Do not merge #97/#98 (protected `tools/doctor.ps1`) or #86 (protected `agents/**` + template) without owner approval.
- Merge order for the #97 chain: **#97 first**, then retarget #98/#99 base to `main` and merge those.
- #70/#72: reconcile after #86 lands (#86's restoration is authoritative for model-default claims).
- No local deployment, PowerShell deployment sync, OpenCode configuration change, Basalt-Ada/llama-swap restart, or JRPG filesystem migration was performed by this refresh.
- Keep T027/T028/T029/T030 experiments and other deferred work deferred.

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