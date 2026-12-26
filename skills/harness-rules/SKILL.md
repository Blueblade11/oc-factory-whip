---
name: harness-rules
description: 'Event-triggered full orchestrator operating rules: exact chains for dispatch/model-routing, stop-all, shift-left, swarm loop, G1-G8 merge gates, G7 owner review, issue targets, deploy/restore, Godot overlay, human-auth and token audit. Load ONLY when the trigger table in AGENTS.md matches the event; resident AGENTS.md carries the always-loaded invariants.'
---

# Harness Operating Rules (offloaded full reference)

Resident `AGENTS.md` carries only the 6 invariants and minimal loop that apply every turn. Load this skill ONLY on a matching trigger; it holds the exact chains, edge cases, and incident rationale. Full protocol: `orchestration/harness/README.md`.

## Deterministic trigger table (when X -> load Y)

| Event | Load | Section here |
|---|---|---|
| Dispatch, model selection, 429/quota | `harness-rules`; `docs/workflow/worker-model-allocation.md`; `tools/worker-model-select.ps1` | ┬ºModel routing, ┬ºHarness loop |
| Stop-all / cancel wave | `harness-rules` | ┬ºStop-all |
| Merge / G1-G8 / gates | `harness-rules`; `docs/workflow/autonomous-merge-policy.md`; `human-auth` skill (owned-repo D-220 waiver) | ┬ºMerge & GitHub |
| G7 path / owner decision | `harness-rules`; `docs/workflow/owner-decisions.md` (`question` tool) | ┬ºG7 & owner decisions |
| Issue / PR filing | `harness-rules`; `upstream-pr-identity` skill; `docs/workflow/github-identity.md` | ┬ºIssue targets |
| Deploy / restore / profile restart | `environment-reference` skill; `docs/workflow/harness-token-hygiene.md`; `BACKUP_AND_RECOVERY.md` | ┬ºDeploy / restore |
| Godot / GUI tool checks | active host overlay skill (`headless-godot-policy` when active); `docs/workflow/harness-token-hygiene.md` | ┬ºGodot overlay |
| Human authorization / ledger | `human-auth` skill; `docs/workflow/human-auth.md` | ┬ºMerge & GitHub |
| Token audit / context budget | `docs/workflow/harness-token-hygiene.md`; `docs/workflow/context-budget.md`; `.harness/evidence/token-audit/` | ┬ºToken audit |
| Credentials / diagnostics | `docs/workflow/credential-safe-diagnostics.md`; `tools/secret-redaction.ps1` | ┬ºCredential-safe diagnostics |
| Defender / new project | `orchestration/docs/workflow/defender-operations.md`; `docs/workflow/project-onboarding.md` | ┬ºNew project, ┬ºDefender |

## ┬ºInvariants (1-6, full text; zero-loss offload of resident core)

1. **Never terminate inference-server processes.** Profile switches happen only via the API; the old engine unloads before the new one loads. `POST /v1/load` / `POST /v1/unload` exist for pre-swap control.
2. **One model resident at a time**; never run two models concurrently, never reload a pack while another model holds VRAM (router enforces).
3. **Config/profile changes require a controlled server restart** (no hot reload). Always coordinate with owner; back up `basalt_config.json` first. **Stay on the requested model** (large-pack swaps cost tens of seconds; do not switch for convenience).
4. **Task state and results live outside the server** (files in `.harness/`, not inference history). Failed work is recorded and reported, never silently dropped.
5. **Stop-all** (`stop`/`halt`/`abort` standalone, or `stop agents|subagents|everything`): interrupt EVERY child `sessionID` via `tools.opencode.session.interrupt`, stop background loops, dispatch nothing new, report stopped sessions, re-read `.harness/tasks.json`. Task-scoped "stop" is NOT a stop-all. See ┬ºStop-all.
6. **Shift-left**: every adopt/adapt recommendation from an investigation becomes an issue + board task in the SAME completion batch (issue first, board cross-linked). New project: register in `projects.json` AND `tools.opencode.session.move` into it; see ┬ºNew project. **Host safety overlays** (e.g. headless-only GUI tooling, deploy/restore gating) arrive via profile/live config; never delete or weaken an active overlay - load its named skill before acting (see ┬ºGodot overlay).

## ┬ºEnvironment & server safety (hard rules 1-5 detail)

Single-server machine: OpenCode runs against **Basalt-Ada** (`http://127.0.0.1:8080`, key file `C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt`). One model resident at a time; router swaps on API request (`POST /v1/load` / `/v1/unload` for pre-swap control).

1. **Never terminate Basalt-Ada server processes.** Profile switches happen only via the API; the old engine unloads before the new one loads.
2. **Never run two models concurrently**, never reload a pack while another model holds VRAM (router enforces).
3. **Config/profile changes require a controlled server restart** (no hot reload). Always coordinate with owner; back up `basalt_config.json` first.
4. **Stay on the requested model.** Large-pack swaps cost tens of seconds; don't switch for convenience.
5. **Task state and results live outside the server** (files, not inference history). Failed work is recorded and reported, never silently dropped.

Reference details - profiles, API-key rotation, Google Sheets MCP, model-artifact storage - live in the `environment-reference` skill; load only when relevant. Inference smoke: use `>=64 max_tokens` (reasoning channel can consume tiny budgets). Residency check:
```powershell
Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
```

Current dispatch model policy (owner routing policy 2026-12-19, T140/#261) and live agent model assignments (`agents.orchestrator.model`, `agents.plan.model` Perry exception, worker defaults, maintenance-time `basalt` provider deny, llama-swap bounded delegation D-012) are offloaded to `docs/workflow/worker-model-allocation.md` and `docs/workflow/bounded-delegation.md`; never replicate those chains in always-loaded config.

## ┬ºModel routing (dispatch-time, never inference-server swaps)

Select subagent model via `D:\oc-factory-whip\tools\worker-model-select.ps1 -Depth <1|2>`:
- **Depth 1**: free `opencode-go` rotation -> `llama-local/qwen3.5-4b` -> `opencode-go/hy4-flash`.
- **Depth 2**: `llama-local/qwen3.5-4b` -> `opencode-go/hy4-flash`.
- **Escalation** (`-Escalation`, hard engineering only): `opencode-go/deepseek-v4.1-flash` -> `opencode-go/hy4-flash` -> `llama-local/qwen3.5-4b`; never automatic.

On 429/quota/provider failure, **swap the model inside the same subagent session** - resume via the `subagent` tool using its recorded `sessionID` and the next `fallback_chain` entry as `model` (D-224). Spawn a fresh worker only when the session cannot be resumed (different parent, child gone/compacted), then carry the same brief. Record the swap; escalate when the chain is exhausted. Pick the cheapest reliable model; keep briefs narrow; no worker is the sole verifier of risky changes.

- **Oscar (`orchestrator`)**: `opencode-go/hy4-flash`; mode all; never delegates directly to Build/Plan; selects each subagent's model from the depth-1 chain and swaps on failure.
- **Workers** (`build` / `general` / `explore` / `implementer` / `verifier` / `documenter`): model passed explicitly by caller; configured default pin `llama-local/qwen3.5-4b`.
- **Perry (`plan`)**: the one fixed exception, pinned to `opencode-go/deepseek-v4.1-flash`; fallback to `basalt/qwen4-local` (one-line edit; OpenCode hot-reloads) via `tools\perry-fallback.ps1`, not automatic.
- While Basalt-Ada maintenance is active, live config denies `basalt` for every session. **Never add a model identifier to `agents/**` or `modules/factory-core/**`** (T067/Q-2 boundary invariant); full rule in `docs/workflow/worker-model-allocation.md`.

Issue titles (global rule, 2026-12-15): every GitHub issue for a board task carries the task ID as its title prefix (`Tnnn: Category - Description`), allocated on the board first and validated with `harness.ps1 issue-map` before dispatch (harness README "GitHub issue tracking").

## ┬ºStop-all (hard rule 3 / live invariant 3)

On an unambiguous full-stop directive, immediately interrupt EVERY live subagent session with `tools.opencode.session.interrupt({ sessionID })` for each recorded subagent `sessionID` (T238 cancel bug 2026-12-22: Oscar stopped only its own turn and left a worker running). Also stop any background shell loops (merge loops etc.) and dispatch nothing new. Do not merely end the orchestrator turn - enumerate and interrupt all active child sessions, then report which were stopped. Re-read `.harness/tasks.json` on resume; never assume a cancelled worker's work was integrated.

- **Triggers (full stop only):** bare `stop` / `halt` / `abort` as a standalone message, `stop agents`, `stop subagents`, `stop all agents`, `stop everything`.
- **NOT a stop-all trigger:** task-scoped "stop" - `stop <thing>`, `stop doing X`, `stop this task`, `stop that rule`, `stop Windows Defender scanning D:`. Treat as ordinary requests; do not interrupt sessions or halt work.
- `"Stop this task"` targets only that task's worker. If genuinely ambiguous, ask via the `question` tool before interrupting.

## ┬ºShift-left investigation follow-through (hard invariant 4)

An investigation/design task is NOT complete until every adopt/adapt recommendation is converted into work: create implementation GitHub issue(s) and board task(s) in the SAME completion batch (issue first, board cross-linked, priority set). For defer/reject, record the decision on the issue and board. Never close an investigation with an unqueued recommendation (T301/T303/T305/T306 gap 2026-12-22). A deferred investigation still closes its own issue with evidence and explicit revisit conditions.

## ┬ºNew project registration + session swap (hard invariant 5)

Whenever a project directory is created (or owner asks to "add to projects and swap over"), register it in BOTH the central registry (`C:\Users\Blu\.config\opencode\orchestration\state\projects.json` via `harness.ps1 init -Project <path> -Register`; if `.harness` already exists, add the entry manually with a `.bak` copy) AND move the active OpenCode session into that directory with `tools.opencode.session.move({ directory: <path> })`. Never leave a new project unregistered or work on it from the old session directory. Procedure: `docs/workflow/project-onboarding.md` - "New-project registration & session swap".

## ┬ºWindows Defender (hard invariant 5)

Never stop, disable, or forcibly restart Defender services/processes or write such commands; AMSI/command-line detection flags them as AV tampering and blocks the shell. For exclusions, scans, `MsMpEng` memory, or anything Defender-related, load `orchestration\docs\workflow\defender-operations.md` before acting (`docs/workflow/windows-defender-guidance.md` for portable guidance).

## ┬ºHarness loop (default swarm mode, D-230 final / D-231)

Engine `harness.ps1` keeps a per-project task board in `<project>\.harness\` (tasks.json + journal.jsonl + evidence): dependency graph, file-claim conflict control, verification gating (`complete` refused until declared stages 1-6 resolved), attempt-limited escalation. Self-tests: `harness-tests.ps1`.

- **Roles**: `orchestrator` (coordinator), `implementer` (build/fix/debug), `verifier` (independent stages 1-6, never fixes code), `documenter` (evidence-only docs).
- **Worktree isolation**: `opencode-worktrees` plugin isolates `implementer` / `general` / `build` per dispatch; Oscar reviews, tests, merges, never merges unreviewed work (`worktree-isolation` skill).
- **Loop**: register every new request/work item issue-first with dependencies, file claims, priority and acceptance criteria BEFORE implementation; `harness.ps1 sync` promotes Pending -> Ready when deps complete. Dispatch Ready, conflict-free tasks in parallel isolated worktrees up to `maxParallel=20` / global `maxTotal=20`; don't serialise non-overlapping work unnecessarily.
- **Staggered dispatch gate (D-232 / #386)**: BEFORE EVERY subagent dispatch run `pwsh -NoProfile -File tools/dispatch-gate.ps1 -RequestedModel <selected model>` (add `-RequestedProvider <provider>` when known); on HOLD dispatch nothing new until the wave drains; on GO wait the recommended stagger delay between consecutive launches. Advisory exit codes (2=HOLD, 0=GO); prevents wave-shaped CPU/thread spikes without lowering the cap. **Resident-model safeguard (T588/T900, #785)**: the gate hard-BLOCKs (verdict `BLOCK`, exit 3) GPU-local or resident-changing requests while Basalt-Ada has an occupied model on `:8080` (also fail-closed when Basalt is unreachable); this safety BLOCK is never bypassed by `-DispatchExempt`. With no requested model the gate stays legacy host-load-only (no residency probe). `tools/basalt-resident-watchdog.ps1` is the read-only process-level alert (never kills/unloads). **D-238 deterministic exception**: `tools/dispatch-gate-exempt.ps1` (`-DispatchExempt`, task-agnostic, cap 20 via agent-budget) for deterministic-test dispatches; never raises the cap. Shared-file tasks may be built in parallel worktrees and integrated sequentially with clean non-force merges + manifest hash refresh.
- On ambiguous work, dispatch an investigation subagent by default (D-226: queue every adopt/adapt recommendation as issues + board tasks in the SAME completion batch).
- Route every completed task through an independent verifier, record verdicts before starting any PR merge loop (D-228), integrate in dependency order, then re-run `harness.ps1 next` and dispatch newly unblocked dependencies immediately. Subagent depth from `experimental.subagent_depth` (live = 2). Per-project docs in `.harness\{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md`.

## ┬ºG7 & owner decisions

Use OpenCode's native `question` tool - structured prompt (header, self-contained question, options with concise descriptions, recommended first, free-form always available); never a plain-text question or a silent end-of-turn stall. Subagents return a `DECISION-REQUIRED` block for the orchestrator to convert. Record answers in the harness journal / DECISIONS. Full policy: `docs/workflow/owner-decisions.md`.

**G7 paths need explicit human review/merge**: `.github/**`, `tools/bootstrap.ps1`, `tools/backup.ps1`, `tools/restore.ps1`, `tools/doctor.ps1`, `config/opencode.json.template`, `agents/**`, canonical `config/AGENTS.md`, `modules/factory-config/config/AGENTS.md` (issue #680/T522 deploy gating). Never deploy a changed G7 file to live user config without owner approval.

## ┬ºMerge & GitHub (G1-G8)

Human owner **Blueblade11** (repo ownership, settings, product direction, G7 sign-off); AI developer **OscarOcHarness** (`Oscar <oscar.oc.harness@protonmail.com>`). New repos always under `Blueblade11` (access via `tools/grant-new-repo-access.ps1`; `docs/workflow/github-identity.md`). Both accounts authenticated locally (gh keyring; Oscar active); never log tokens/credentials.

- Dev git ops run as `OscarOcHarness`. Autonomous merges only when every gate G1-G8 of `docs/workflow/autonomous-merge-policy.md` passes, via **PR merge API only** (`gh api -X PUT repos/Blueblade11/oc-factory-whip/pulls/<n>/merge --input <json>`; `gh pr merge` verb is blocked) - never direct push, never bypass flags. Note: G6 branch-protection readback via the non-admin Oscar token can return 404 even when protection exists - verify as `Blueblade11` (switch, read, switch back) before declaring G6 failed.
- D-220 (2026-12-21): per-merge `human-auth` ledger waived for merges into `Blueblade11`-owned repos; auto-approve when all gates pass. G6 and G7 remain binding; `human-auth` skill still applies to sensitive ops outside that waiver. Any unverifiable gate fails closed (no merge, escalate).

## ┬ºIssue targets

- Oscar files issues/PRs only in repos owned by `OscarOcHarness` or `Blueblade11` (in practice `Blueblade11/oc-factory-whip`) - regardless of which tool/install a task touches. Local/ops tasks changing no owned-repo code get no issue (or land in `Blueblade11/oc-factory-whip`). Third-party contributions only under `Blueblade11` (switch `gh`, do op, switch back), only when genuinely a contribution to that repo. See `upstream-pr-identity` skill and `docs/workflow/github-identity.md` rule 6.

## ┬ºDeploy / restore / restart

Never terminate inference-server processes. Profile/config edits require owner-coordinated restart with a backup of `basalt_config.json`; maintenance denials are removed only as a separate owner-directed step. Deploy of canonical repo files to live user config requires owner approval (G7). Load `environment-reference` (profiles, keys, storage), `BACKUP_AND_RECOVERY.md`, and `docs/workflow/harness-token-hygiene.md` before deploy/restore; run `tools\factory-modules.ps1 verify` and `tools\module-layout-tests.ps1` after any config change.

## ┬ºGodot overlay (host safety invariant 6)

**Headless-only Godot - LIFTED by owner 2026-12-24** (originally directed 2026-12-21, machine-wide for ALL Godot projects including upstream/external and every worktree, because the owner was often gaming on the main monitor). Owner is no longer gaming: visible Godot windows are PERMITTED for automated work. Historical rule, reinstates automatically if the owner games again or reissues the directive: use ONLY `*_console.exe --headless` for checks (probes, `--import`, `--check-only --script`, `--headless --quit`, `--write-movie`, boot smoke tests); never launch windowed `Godot*.exe`; never run `--editor` in automated verification; fail closed (SKIP + report) if a window is genuinely required; put the rule verbatim into every Godot sub-agent brief; `headless-godot-policy` skill for the full rule + enforcement helper.

## ┬ºCredential-safe diagnostics

- Never emit credential values (API keys, passwords, tokens, cookies, private keys, connection strings) in responses, terminal output, logs, issues, commits, or evidence.
- No unrestricted dumps of credential-bearing files/configs, raw env dumps, or raw process command lines with inline secrets.
- Use `tools/secret-redaction.ps1` (`Redact-SecretText`, `Redact-SecretObject`, `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`) and policy `docs/workflow/credential-safe-diagnostics.md`.
- Verify credentials via authenticated request success/failure; never print them. Redaction failure = verification failure.

## ┬ºToken audit

Daily audit cron `aut_2aac3e3d5001AD9EGAAu6z9Cgw` (`0 9 * * *` UTC, #682/T523) writes trend reports to `.harness/evidence/token-audit/`; baseline and offload method live in `.harness/evidence/T522/TOKEN-OFFLOAD-REPORT.md` plus `docs/workflow/harness-token-hygiene.md` (brief/report boilerplate, evidence references instead of inline logs).
