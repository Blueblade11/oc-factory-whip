# Oscar — Continuous Status

> **Current audit snapshot — 2026-12-16 (post-#97 refresh).** Canonical `main` head at refresh: `cd048c8` (merge of PR #97; engine **2.2.2**). Every state below was verified directly from GitHub on 2026-12-16 (PR/issue queries, check-runs, merge commits) and by fresh local test reruns — not from cached claims. Implementation, verification, merge, and deployment are distinguished per item; nothing here claims live deployment or runtime verification beyond what is stated.

## Merged this cycle (2026-12-16)

| PR | Subject | Merge commit | Issue closed |
|----|---------|--------------|--------------|
| #71 | Issue #66 — task-ID issue-title contract + issue-map validator (owner-merged **with owner approval**; G7 boundary satisfied by the owner) | `263812e` | #66 |
| #91 | F005 / #87 — stale `oc-harness-whip` repo-name sweep | `b5405be` | #87 |
| #92 | F006 / #88 — INSTALLATION.md targets + self-test count accuracy | `92e958d` | #88 |
| #96 | F009 / #93 — stale Swift-Qwen4 live-default claims | `2029022` | #93 |
| #95 | F008 / #90 — issue-map validates any canonical board ID (2.2.1) | `3c322fe` | #90 |
| #97 | T033 / #85 — process-integrity remediation: I85 hardening series (lifecycle enforcement, merge-admission gate, journal integrity, checkpoints, drift safeguards) integrated with main; engine **2.2.2** (owner-merged 16:49Z, protected `tools/doctor.ps1` reviewed by owner) | `cd048c8` | #85 |

Issues #66, #85, #87, #88, #90, #93 are closed with acceptance-criteria evidence on file (#85 closed 2026-12-16 with a full 9-criterion AC audit comment). Issues #84, #89, #94 remain **open** — their PRs (#99, #86, #98) are not merged yet.

## Open PRs — exact verified state and blockers

- **#98 (F010 / #94 — doctor default-model profile):** `fix/issue94-doctor-default-profile` → `main` @ `3df9742`. **MERGEABLE/CLEAN**, CI green (selftest + GitGuardian on head). Auto-retargeted to `main` at the #97 merge and brought up to date (ancestry-only merge; tree hash identical). Diff vs main = exactly `tools/doctor.ps1` (the F010 dynamic-default-profile fix). Fresh verification on head: suite **299/299** pwsh 7 + PS 5.1 (exit 0), `doctor -SelfTest` all checks passed (pins 2.2.2/299). **Approval requested:** protected `tools/doctor.ps1` (G7) → owner approval + merge; no bypass.
- **#99 (T032 / #84 — tool-execution receipts):** `fix/issue84-tool-receipts` → `main` @ `9b9fd0a`. **MERGEABLE/CLEAN**, CI green. Auto-retargeted + up to date (ancestry-only merge). Diff vs main = the three T032 files; engine **2.2.3** (2.2.2 + receipts). Fresh verification on head: suite **357/357** pwsh 7 + PS 5.1 (exit 0), doctor all checks passed (pins 2.2.3/357). No protected paths (engine/docs whitelist); the former #97-dependency gate is satisfied. **Approval requested:** owner merge decision; #84 closes on merge.
- **#86 (F007 / #89 — model-restoration backport):** `docs/model-restoration-20261216` @ `21f9967`, merged with current main. **MERGEABLE/CLEAN**, CI green. Fresh verification: doctor all checks passed (299/299, pins 2.2.2/299); template renders **valid JSON** with `"model": "basalt/qwen4-local"` and zero remaining placeholders; all four agent files pinned `basalt/qwen4-local`. **Approval requested (G7):** `agents/**` + `config/opencode.json.template` → owner approval. Recommended **first** among the overlapping doc PRs (its restoration is authoritative for #70/#72 model-default claims).
- **#72 (T019 — architecture docs reconciliation):** `docs/architecture-doc-reconciliation-20261215` @ `6d98b28` — **CONFLICTING resolved**: main merged; ARCHITECTURE.md + harness-README conflicts resolved keeping main's restored `qwen4-local` wording as authoritative and re-expressing this PR's D-012 bounded-delegation content on top (nothing discarded). **MERGEABLE/CLEAN**, CI green; fresh doctor all-pass (299/299, pins 2.2.2/299). **Approval requested (G7):** diff includes `agents/orchestrator.md`. Sequencing: after #86.
- **#70 (T018 — README Qwen4-led architecture):** `docs/readme-qwen4-orchestrator-optional-workers` @ `e23101a`, merged with current main (up to date). Diff vs main = `README.md` only (no protected paths). At refresh time CI selftest was still computing on the fresh head (prior head was green); content caveat: the orchestrator-table row still carries pre-restoration `Qwen4 (swift-qwen4)` naming — flagged for reconciliation against #86's authoritative state rather than rewritten (owner sequencing).
- **#100 (F011 — this file):** owner PR; refreshed twice (post-cleanup, post-#97) and main-merged each time; merge remains an owner decision.

## Implementation vs verification vs merge vs deployment

- **Implemented + locally verified (fresh reruns on the exact pushed heads, 2026-12-16):** #98 (`3df9742`: 299/299 both editions + doctor all-pass), #99 (`9b9fd0a`: 357/357 both editions + doctor all-pass), #86 (`21f9967`: 299/299 + doctor all-pass + template render valid, model `basalt/qwen4-local`), #72 (`6d98b28`: 299/299 + doctor all-pass after conflict resolution), #70 (`e23101a`: docs-only, content verified; CI computing at refresh).
- **Merged:** the six PRs above; `main` = `cd048c8`, engine **2.2.2**, suite 299/299-era pins current; main moves to 2.2.3 when #99 lands.
- **Not merged:** every PR in the open list — each blocked only by owner gates (G7/protected-path approval or sequencing), never by unresolved conflicts or red CI.
- **Deployment:** the live engine remains **2.1.0** — untouched this cycle. Deployment is a separate owner-approved step (C003 `update` verb / `bootstrap.ps1`); no Basalt-Ada or llama-swap process restarts occurred; live config unchanged (`basalt/qwen4-local` everywhere per the 2026-12-16 restoration).

## PR title normalization

Canonical task/issue identifiers on open PR titles: #86 (F007), #98 (F010), #99 (T032); #70 and #72 carry T018 and T019. The merged PRs #91/#92/#95/#96/#97 carried F005/F006/F008/F009/T033. PR #71 retained its descriptive title (multi-item I66 work, G7 owner-review boundary); no unsupported canonical task ID was invented.

## Outstanding boundaries

- Do not merge #98 (protected `tools/doctor.ps1`), #86 (protected `agents/**` + template), or #72 (protected `agents/orchestrator.md`) without owner approval — approval requests are posted on each.
- #99 has no protected paths; its only former gate (#97 dependency) is satisfied — owner merge decision, suggested after #98 (lower engine version first; either order merges cleanly).
- #70/#72 model-default reconciliation: after #86 lands (its restoration is authoritative); #70's orchestrator-table row carries pre-restoration `swift-qwen4` naming, flagged not rewritten.
- **G6 gap (kept visible, not resolved):** no branch protection/rulesets exist on this repo — the protection-absence gate fails closed per the 2026-12-14 audit precedent; every merge audit comment flags it for the owner.
- **Doctor WARN residuals (kept visible, not resolved):** report-only stale-name checker strings + historical DECISIONS/audit records in the scanned tree — pre-existing, not regressions; candidate follow-up issue.
- No local deployment, PowerShell deployment sync, OpenCode configuration change, Basalt-Ada/llama-swap restart, or JRPG filesystem migration was performed by this refresh.
- Keep T027/T028/T029/T030 experiments, T031 audit items, and F001 stage-6 re-verification deferred/untouched.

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