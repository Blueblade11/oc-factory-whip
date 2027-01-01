---
name: harness-rules
description: 'Event-triggered full orchestrator operating rules: compatibility index over per-event chunks for dispatch/model-routing, stop-all, shift-left, swarm loop, G1-G8 merge gates, G7 owner review, issue targets, deploy/restore, Godot overlay, human-auth and token audit. Load ONLY when the trigger table in AGENTS.md matches the event; resident AGENTS.md carries the always-loaded invariants.'
---

# Harness Operating Rules (event index; load only the matching chunk)

Resident `AGENTS.md` carries the 6 invariants and minimal loop. This file is the compatibility pointer and deterministic routing table. Full chains live in the per-event chunks under `skills/harness-rules/events/` and in the linked docs. Read ONLY the chunk(s) for the event that fired (progressive disclosure); do not load every chunk. Full protocol: `orchestration/harness/README.md`.

## Deterministic trigger table (when X -> load Y)

| Event | Load chunk(s) here | External docs / skills |
|---|---|---|
| Dispatch, model selection, 429/quota | `events/dispatch-model-routing.md`; `events/harness-loop.md` | `docs/workflow/worker-model-allocation.md`; `tools/worker-model-select.ps1`; `tools/dispatch-gate.ps1` |
| Harness loop / dispatch loop | `events/harness-loop.md` | `orchestration/harness/README.md` |
| Stop-all / cancel wave | `events/stop-all.md` | resident `AGENTS.md` invariant 3 |
| Merge / G1-G8 / gates | `events/merge-github.md` | `docs/workflow/autonomous-merge-policy.md`; `human-auth` skill (owned-repo D-220 waiver) |
| G7 path / owner decision | `events/g7-owner-decisions.md` | `docs/workflow/owner-decisions.md` (`question` tool) |
| Issue / PR filing | `events/issue-targets.md` | `upstream-pr-identity` skill; `docs/workflow/github-identity.md`; fork-first: `docs/workflow/fork-first.md`, `tools/fork-first-guard.ps1` |
| Deploy / restore / profile restart | `events/deploy-restore.md` | `environment-reference` skill; `docs/workflow/harness-token-hygiene.md`; `BACKUP_AND_RECOVERY.md` |
| Godot / GUI tool checks | (no chunk: resident `AGENTS.md` invariant 6) | active host overlay skill (`headless-godot-policy` when active); `docs/workflow/harness-token-hygiene.md` |
| Human authorization / ledger | `events/merge-github.md` | `human-auth` skill; `docs/workflow/human-auth.md` |
| Token audit / context budget / .md-write hygiene | `events/token-audit.md` | `docs/workflow/harness-token-hygiene.md`; `docs/workflow/context-budget.md`; `docs/workflow/cost-practices.md`; `.harness/evidence/token-audit/` |
| Credentials / diagnostics | `events/credential-safe-diagnostics.md` | `docs/workflow/credential-safe-diagnostics.md`; `tools/secret-redaction.ps1` |
| Defender / new project | `events/new-project-defender.md` | live host `orchestration\docs\workflow\defender-operations.md`; `docs/workflow/windows-defender-guidance.md`; `docs/workflow/project-onboarding.md` |
| Shift-left investigation follow-through | `events/shift-left.md` | resident `AGENTS.md` invariant 4 |
| Lease contention / OWNER-CONFLICT / board-lease wait | `events/lease-contention.md` | `docs/workflow/harness-owner-lease.md`; `tools/dispatch-gate.ps1`; `tools/dispatch-gate-watch.ps1`; resident `AGENTS.md` invariant 8 |

## Godot overlay (host safety invariant 6)

Full rule = resident `AGENTS.md` invariant 6 (headless-only Godot LIFTED by owner 2026-12-24; visible Godot windows permitted; the historical rule reinstates automatically if the owner games again or reissues the directive; never delete or weaken an active overlay). Load the active host overlay skill (`headless-godot-policy` when active; full rule + enforcement helper) before Godot/GUI work. Details: `docs/workflow/harness-token-hygiene.md`.
