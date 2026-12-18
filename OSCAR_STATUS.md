# Oscar — Continuous Status

> **Current audit snapshot — 2026-12-16 (final post-#70 refresh; integration queue complete).** Canonical `main` head at refresh: `8057f93` (merge of PR #70); engine **2.2.3**, suite pins 357/357 current. Every state below was verified directly from GitHub on 2026-12-16 (PR/issue queries, check-runs, merge commits) and by fresh local test reruns on the exact merged heads — not from cached claims. Implementation, verification, merge, and deployment are distinguished per item; nothing here claims live deployment or runtime verification beyond what is stated. This PR (#100) is the only queue PR left open; its merge will advance `main` by one merge commit beyond the SHAs cited here.

## Z-workstream (2026-12-17/18)

> Freshness layer (2026-12-18). Everything below this section is the 2026-12-16 audit
> snapshot plus historical snapshots, preserved unchanged.

**Owner decision 2026-12-17 (D-020, project `.harness/DECISIONS.md`):** the Qwen3.5-4B
delegation workstream's serving path is **Option B — GPU serving with swap lifecycle**:
Basalt `POST /v1/unload` → llama.cpp `llama-server.exe` serving Qwen3.5-4B from the
cached GGUF at `127.0.0.1:8081` → worker runs → `POST /v1/load` restores `qwen4-local`.
Basalt-Ada processes are never terminated/restarted; Oscar is offline during the worker
window. This reverses the 2026-12-14 hold (Option D, D-010) **for this workstream only**;
V001 (Vice Orchestrator integration) remains deferred. Issue #9 — closed 2026-12-14 as
deferred — was reactivated by that decision and its work completed (the issue remains
closed with the record).

- **Z001–Z002 (history):** Z001 (inspection) completed with independent verification;
  Z002 was recorded Blocked on the D-010 hold — the 2026-12-17 decision reversed the hold
  and unblocked the workstream.
- **Z003 — GPU worker swap-lifecycle serving + smoke** (issue #137, PR #140, merge
  `60c9e25`, 2026-12-17): verification stages 1, 2, 3, 5, 6 verified; live smoke at chat
  ~120–122 tok/s, tool-call pass, `qwen4-local` restored. Evidence:
  `tools/qwen35-worker/worker-swap.ps1`, `docs/workflow/qwen35-worker-serving.md`.
- **Z004 — delegation agents + default-disabled gate** (issue #142, PR #144, merge
  `3abdf7e`, 2026-12-17; G7 owner-approved human-auth merge): `agents/vice.md` +
  `agents/qwen35-worker.md`, `qwen35-worker` provider/agent entries in
  `config/opencode.json.template`, `tools/z-delegation-gate.ps1` (+25 tests),
  `docs/workflow/z-delegation.md`. Live deployment deferred; gate default disabled
  (`orchestration/state/z-delegation.json` absent).
- **Z005 — evidence-based escalation policy** (issue #145, PR #147, merge `712a373`):
  `docs/workflow/z-escalation.md` (+ README subsection).
- **Z006 — benchmark** (issue #146, PR #160, merge `454470d`): Qwen4 baseline 10/10 vs
  worker 8/10; charged completion time 5851 ms vs 47513 ms (switch overhead 21816 ms);
  completion tokens 464 vs 3110 → **worker underperforms; NOT production enablement**.
  Evidence: `tools/qwen35-worker/benchmark.ps1`, `docs/research/Z006-worker-benchmark.md`,
  R-008 in `docs/research/RESEARCH_JOURNAL.md`; comparison table posted on issue #9.
- **Z007 — final independent verification of Z003–Z006 + docs sync + PR referencing #9**
  (this cycle): `docs/DECISIONS.md` (D-010 outcome addendum) + this section.

**Production delegation remains disabled** — enabling requires an explicit owner go-ahead.

## Merged this cycle (2026-12-16)

| PR | Subject | Merge commit | Issue closed |
|----|---------|--------------|--------------|
| #71 | Issue #66 — task-ID issue-title contract + issue-map validator (owner-merged **with owner approval**; G7 boundary satisfied by the owner) | `263812e` | #66 |
| #91 | F005 / #87 — stale `oc-harness-whip` repo-name sweep | `b5405be` | #87 |
| #92 | F006 / #88 — INSTALLATION.md targets + self-test count accuracy | `92e958d` | #88 |
| #96 | F009 / #93 — stale Swift-Qwen4 live-default claims | `2029022` | #93 |
| #95 | F008 / #90 — issue-map validates any canonical board ID (2.2.1) | `3c322fe` | #90 |
| #97 | T033 / #85 — process-integrity remediation: I85 hardening series (lifecycle enforcement, merge-admission gate, journal integrity, checkpoints, drift safeguards) integrated with main; engine **2.2.2** (owner-merged 16:49Z, protected `tools/doctor.ps1` reviewed by owner) | `cd048c8` | #85 |
| #86 | F007 / #89 — 2026-12-16 model-restoration backport (`basalt/qwen4-local` in template, agent pins, AGENTS.md, README, INSTALLATION §2.5) (owner-merged 17:43Z; G7 `agents/**` + template reviewed by owner) | `c987ff8` | #89 (closed with AC audit, T045) |
| #98 | F010 / #94 — doctor default-model profile (dynamic resolution; protected `tools/doctor.ps1`; owner refreshed the branch, then merged under the one-time integration authorization 17:58Z) | `d56b485` | #94 (auto-closed) |
| #99 | T032 / #84 — tool-execution receipts (invoke/result/verify distinct records, receipt gates, forensic claim scan); engine **2.2.3** (merged under the one-time integration authorization 18:09Z after a required up-to-date refresh `749664c` + fresh 357/357 ×2 verification) | `1762595` | #84 (closed with regression-coverage audit, T045) |
| #72 | T019 — architecture docs reconciliation (D-012 bounded-delegation content; conflicts resolved twice: post-#86 `50ecf0c`, post-#99 `d1790d5`; merged under the one-time integration authorization 18:22Z; G7 `agents/orchestrator.md` covered by that authorization) | `1a41af2` | — |
| #70 | T018 / #68 — README Qwen4-led architecture with optional workers (README conflict resolved post-#86 `fb67427`; refreshed to final main `3590d01`; merged under the one-time integration authorization 18:33Z; the flagged pre-restoration `swift-qwen4` naming is superseded — zero swift refs remain) | `8057f93` | #68 (auto-closed) |

Issues #66, #68, #84, #85, #87, #88, #89, #90, #93, #94 are closed with acceptance-criteria evidence on file (#84/#85/#89 carry full AC audit comments; #68/#94 auto-closed by their PR merges). Remaining open issues are the deliberately deferred set (#79/T027, #80/T028, #81/T029, #82/T030, #83/T031), the bounded-delegation benchmark (#60), and the new human-auth skill request (#101/T046) — none in this queue, none touched.

## Queue status — complete except this PR

- **#98, #99, #86, #72, #70: MERGED** (merge commits + verification evidence in the table above and the audit comments on each PR). The dependency-aware order actually executed: #86 (owner) → #98 (owner-refreshed, verified, merged) → #99 (required up-to-date refresh, verified, merged) → #72 (refreshed, verified, merged) → #70 (refreshed, verified, merged) → #100 (this file, last, so its snapshot reflects the final merged state).
- **Up-to-date enforcement observed (G6-adjacent finding, kept visible):** despite no branch protection/rulesets existing (G6 gap below), the merge API refused behind-head PRs ("head branch is not up to date with the base branch") — each remaining PR therefore received exactly one necessary refresh immediately before its merge, minimizing head churn; no verified head was invalidated unnecessarily.
- **#100 (F011 — this file):** refreshed to the final post-#70 state and main-merged (`25ec900` lineage); merge is the last step of the queue.

## Implementation vs verification vs merge vs deployment

- **Implemented + verified + merged (fresh reruns on the exact merged heads, 2026-12-16):** #98 (`1efa930`: 299/299 both editions + doctor all-pass), #99 (`749664c`: 357/357 both editions + doctor all-pass), #86 (`21f9967`: doctor all-pass + template render valid, model `basalt/qwen4-local`), #72 (`d1790d5`: doctor all-pass, pins 2.2.3/357, content integrity checks), #70 (`3590d01`: doctor all-pass + content verification, zero swift refs). All CI green on their exact heads at merge time.
- **Merged:** every queue PR except this one; `main` = `8057f93`, engine **2.2.3**, suite 357/357 pins current on main.
- **Not merged:** #100 only (this file) — refreshed, main-merged, pending its own merge as the queue's last step.
- **Deployment:** the live engine remains **2.1.0** — untouched this pass. Deployment is a separate owner-approved step (C003 `update` verb / `bootstrap.ps1`); no Basalt-Ada or llama-swap process restarts occurred; live config unchanged (`basalt/qwen4-local` everywhere per the 2026-12-16 restoration).

## PR title normalization

Canonical task/issue identifiers were preserved on every merged PR title: #86 (F007), #98 (F010), #99 (T032), #70 (T018), #72 (T019). The merged PRs #91/#92/#95/#96/#97 carried F005/F006/F008/F009/T033. PR #71 retained its descriptive title (multi-item I66 work, G7 owner-review boundary); no unsupported canonical task ID was invented. This refresh renames nothing.

## Outstanding boundaries

- The owner's merge authorization for this integration pass was **one-time and explicitly bounded**; it was used only for the queue merges (#98, #99, #72, #70) and their necessary GitHub operations (issue audits/closures, conflict-resolution pushes). It grants no standing merge authority; this PR's merge and anything beyond the queue remains an owner decision.
- **G6 gap (kept visible, not resolved):** no branch protection/rulesets exist on this repo — the protection-absence gate fails closed per the 2026-12-14 audit precedent. New observation (2026-12-16): the merge API nonetheless refuses behind-head PRs ("head branch is not up to date with the base branch"), so up-to-date enforcement is active in practice without configurable protection; recommend the owner add real branch protection + required checks.
- **Doctor WARN residuals (kept visible, not resolved):** report-only stale-name checker strings + historical DECISIONS/audit records in the scanned tree — pre-existing, not regressions; candidate follow-up issue.
- No local deployment, PowerShell deployment sync, OpenCode configuration change, Basalt-Ada/llama-swap restart, or JRPG filesystem migration was performed by this refresh.
- Keep T027/T028/T029/T030 experiments (#79/#80/#81/#82), the T031 audit (#83), F001 stage-6 re-verification, #60 (bounded-delegation benchmark), and #101/T046 (human-auth skill) deferred/untouched — none were modified by this pass.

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
- **Delegation policy:** the optional bounded workers were **removed 2026-12-16** (owner directive, issue #105): their agent definitions are gone from the live OpenCode config and this repository. The orchestrator discipline (yield/dispatch/drain/resume), the completion barrier, and exclusive residency remain permanent fixtures (`docs/workflow/bounded-delegation.md`). Re-enabling would require re-registering the workers + an owner decision backed by PH6/#60 evidence.
- **JRPG onboarding (P0, factory issue #62):** `vibecode-jrpg-project` (D:\new-game-project, 33-task board, schema v1) confirmed compatible with the current engine; project state preserved (no re-init, journal append-only); GitHub issues #1–#7 backfilled/created for the six actionable tasks (T017/T023/T025/T032/T033/T034) + lifecycle bookkeeping (T036); issue↔task lifecycle demonstrated end-to-end (T023 verified→closed with evidence; T036 exercised create/claim/start/verify-fail/block/reopen/unblock).
- **Open follow-ups:** #60 (medium/large-scale delegation benchmark); #63 (rollout gap: onboarding procedure — `docs/workflow/project-onboarding.md` proposed in a pending PR; `opencode.json.template` back-port divergence — owner/G7 decision); board-record reconciliation for F002/F003 (their described scopes shipped in `c4ca445` and via #27/#28 closures; the board records were deliberately left untouched pending reconciliation); engine version-string discipline (stayed 2.1.0 across five engine commits — hash comparison is the effective drift detector; noted in #63).
- **Known validation risks (carried forward):** the compaction output-limit fix is deployed/configured but has not been exercised in a real long-session compaction at the target context size; real model-unavailability testing remains prohibited by the Basalt-Ada safety constraint. Do not claim these as fully verified.
- **Paused/blocked workstreams:** Y002/Y003 (EXP-001b capability-edge calibration + 3-mode benchmark) remain Blocked on the board; D-009 rejections (Vice #1, lightweight sub-4B workers #8) are preserved as history; D-010's hold is superseded only for the llama-swap serving path (D-012) — the DO-NOT-ADOPT records (#1, #8) are unchanged.
- **Deferred:** FR-04 repository intelligence and FR-12 custom ACI tools; revisit only on measured need.