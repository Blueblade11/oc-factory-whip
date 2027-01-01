# Harness token hygiene (T522 / #680)

Always-loaded context is a per-turn tax: every dispatch, verification gate, and status update re-carries it. Keep resident `AGENTS.md` to the 6 hard invariants, a minimal loop, and event pointers; load full chains ONLY on the matching event.

## Deterministic trigger table (full paths)

| When X | Load Y |
|---|---|
| Dispatch / model selection / 429 / quota | `skills/harness-rules/events/dispatch-model-routing.md`; `skills/harness-rules/events/harness-loop.md`; `docs/workflow/worker-model-allocation.md`; `tools/worker-model-select.ps1`; `tools/dispatch-gate.ps1` |
| Stop-all / cancel wave | `skills/harness-rules/events/stop-all.md` (full trigger/non-trigger list, `session.interrupt` loop, T238 rationale) |
| Merge / G1-G8 / gates | `skills/harness-rules/events/merge-github.md`; `docs/workflow/autonomous-merge-policy.md`; `human-auth` skill (D-220 owned-repo waiver) |
| G7 path / owner review / decision | `skills/harness-rules/events/g7-owner-decisions.md`; `docs/workflow/owner-decisions.md` (`question` tool) |
| Issue / PR filing | `skills/harness-rules/events/issue-targets.md`; `upstream-pr-identity` skill; `docs/workflow/github-identity.md` |
| Deploy / restore / profile restart | `skills/harness-rules/events/deploy-restore.md`; `environment-reference` skill; `BACKUP_AND_RECOVERY.md`; `docs/workflow/harness-token-hygiene.md` |
| Godot / GUI tool checks | active host overlay skill (`headless-godot-policy` when active); resident `AGENTS.md` invariant 6 (`skills/harness-rules/SKILL.md` Godot overlay pointer) |
| Human authorization / ledger | `human-auth` skill; `docs/workflow/human-auth.md` |
| Token audit / context budget | `skills/harness-rules/events/token-audit.md`; `docs/workflow/context-budget.md`; `docs/workflow/cost-practices.md`; `.harness/evidence/token-audit/`; baseline `.harness/evidence/T522/TOKEN-OFFLOAD-REPORT.md` |
| Credentials / diagnostics | `skills/harness-rules/events/credential-safe-diagnostics.md`; `docs/workflow/credential-safe-diagnostics.md`; `tools/secret-redaction.ps1` |
| Defender / new project | `skills/harness-rules/events/new-project-defender.md`; live host `orchestration/docs/workflow/defender-operations.md` (portable: `docs/workflow/windows-defender-guidance.md`); `docs/workflow/project-onboarding.md` |
| Shift-left investigation follow-through | `skills/harness-rules/events/shift-left.md` |

All 6 hard invariants remain enforceable in the resident core; exact chains, edge cases, incident rationale, and verbatim host overlays live in the resident `AGENTS.md`, the per-event chunks in `skills/harness-rules/events/` (indexed by `skills/harness-rules/SKILL.md`), and the linked docs. Zero invariant loss.

## Complementary levers (per-turn spend)

- **Briefs:** one self-contained paragraph (task ID, files, acceptance criteria, verification commands); no pasted `AGENTS.md`, no full status tables, no inline logs.
- **Reports:** emit evidence file paths + counts, not raw log dumps; avoid repeating 13-session status tables every turn.
- **`harness.ps1 report`:** prefer compact summary plus `.harness/{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md` references.
- **DECISIONS.md:** read the tail (`Get-Content -Tail`), never inline the full 184k-char history into a turn.
- **Measurement:** char count / 4 approximates tokens; cite the method and exact paths in each audit entry so the daily cron (#682/T523, `.harness/evidence/token-audit/`) has a comparable series. The daily audit runs zero-token shell-only via `tools/rules-token-audit.ps1` (cron `daily-rules-token-audit` in `config/cron-registry.json`), compares against the previous dated report, flags >10% growth / threshold breaches and lists offload candidates per the trigger table above; it never edits live config.

## Proposed ultra-lean live deploy target (NOT deployed)

G7 gate: live user config is a deployed mirror and was NOT touched by this change. Owner approval is required before replacing `C:\Users\<user>\.config\opencode\AGENTS.md`. Proposed core (verbatim full rules stay in `harness-rules` skill):

```markdown
# OpenCode - Basalt-Ada (local, one resident model)
Persona: `orchestrator` -> **Oscar** (ID unchanged). `http://127.0.0.1:8080`; key `%LOCALAPPDATA%\Basalt-Ada\api-key.txt`.

**Hard invariants (never break):**
1. Never terminate Basalt-Ada processes; swap profiles only via `/v1/load`/`/v1/unload`; one resident model, never two concurrently. Owner-coordinated restart + config backup before edits; stay on requested model.
2. Task state lives in `.harness/` files, not inference history; failed work recorded, never dropped.
3. **Stop-all** (bare `stop`/`halt`/`abort`, `stop agents|subagents|everything`): interrupt EVERY child `sessionID`, stop background loops, dispatch nothing new, re-read `.harness/tasks.json`; task-scoped "stop" is NOT stop-all.
4. Shift-left: every adopt/adapt recommendation from an investigation -> issue + board task in the SAME completion batch.
5. New project: register in `projects.json` + `session.move`; never stop/disable Defender services; load `defender-operations.md` first.
6. Never delete or weaken an active host safety overlay (Godot headless-only LIFTED 2026-12-24; load `headless-godot-policy` before Godot work).

**Loop:** read `.harness/tasks.json` after interruption/compaction; issue FIRST (cross-link <-> board); dispatch via model selector + dispatch gate; independent `verifier` records stages before `complete`/merge (no self-verify/bypass); integrate in order, re-verify, `harness.ps1 report`.

**Event chains:** load `harness-rules` skill (deterministic trigger table in `docs/workflow/harness-token-hygiene.md`) on dispatch/429, stop-all, merge/G1-G8, G7/owner review, issue/PR, deploy/restore, Godot/GUI, token audit, or credential diagnostics.
```

Verify before deploy: `pwsh -NoProfile -File tools\module-layout-tests.ps1`, `pwsh -NoProfile -File tools\factory-modules.ps1 verify`, `pwsh -NoProfile -File tools\syntax-guard.ps1 -Root . -Recurse`.

## .md write hygiene & advisory actionability (T1020/#992)

- **Every `.md` write:** assess token delta. Keep always-loaded files lean; move history/rationale to on-demand docs. Run `context-budget-lint.ps1` / `rules-token-audit.ps1` after editing.
- **Advisories => actionable:** any flag/warning becomes an issue+board task, a fix, or an explicit recorded `no-action + reason` (never silent). `rules-token-audit.ps1` records one durable open advisory per flag in the T1140 advisory ledger (`.harness/state/advisory-ledger.json`, deduped by tool + payload hash; exit 1 on flags preserved). Close via `advisory-ledger.ps1 -Verb resolve -Id <id> -ActionRef <issue-or-task>` or `-NoActionReason "<reason>"`; `advisory-action-guard.ps1` fails overdue open entries.
- **Zero-token first:** prefer deterministic scripts/hooks/CI/lint/cron over prompt/LLM enforcement. CI preflight runs `context-budget-lint.ps1 -ChangedOnly -BaseRef <base>` on changed `*.md` (FAIL always-loaded breach, WARN on-demand). `.githooks/pre-push` is warn-only (install: `git config core.hooksPath .githooks`).
