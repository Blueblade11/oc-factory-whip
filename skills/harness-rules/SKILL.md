---
name: harness-rules
description: 'Full orchestrator operating rules: Basalt-Ada safety invariants, stop-all procedure, dispatch/model-routing chains, swarm loop, shift-left follow-through, owner decisions, GitHub identity and G1-G8 merge gates. Load when dispatching, merging, handling stop-all, or resolving a harness protocol question.'
---

# Harness Operating Rules (full reference)

Resident `AGENTS.md` carries only the invariants that apply every turn. Load this skill for exact chains, edge cases, and incident rationale. Full protocol: `orchestration/harness/README.md`.

## Environment & server safety (hard rules 1–5)

Single-server machine: OpenCode runs against **Basalt-Ada** (`http://127.0.0.1:8080`, key file `C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt`). One model resident at a time; router swaps on API request (`POST /v1/load` / `/v1/unload` for pre-swap control).

1. **Never terminate Basalt-Ada server processes.** Profile switches happen only via the API; the old engine unloads before the new one loads.
2. **Never run two models concurrently**, never reload a pack while another model holds VRAM (router enforces).
3. **Config/profile changes require a controlled server restart** (no hot reload). Always coordinate with owner; back up `basalt_config.json` first.
4. **Stay on the requested model.** Large-pack swaps cost tens of seconds; don't switch for convenience.
5. **Task state and results live outside the server** (files, not inference history). Failed work is recorded and reported, never silently dropped.

Reference details — profiles, API-key rotation, Google Sheets MCP, model-artifact storage — live in the `environment-reference` skill; load only when relevant. Inference smoke: use `>=64 max_tokens` (reasoning channel can consume tiny budgets). Residency check:
```powershell
Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
```

## Model routing (dispatch-time, never inference-server swaps)

Select subagent model via `D:\oc-factory-whip\tools\worker-model-select.ps1 -Depth <1|2>`:
- **Depth 1**: free `opencode-go` rotation → `llama-local/qwen3.5-4b` → `opencode-go/hy4.1-flash`.
- **Depth 2**: `llama-local/qwen3.5-4b` → `opencode-go/hy4.1-flash`.
- **Escalation** (`-Escalation`, hard engineering only): `opencode-go/deepseek-v4.1-flash` → `opencode-go/hy4.1-flash` → `llama-local/qwen3.5-4b`; never automatic.

On 429/quota/provider failure, **swap the model inside the same subagent session** — resume via the `subagent` tool using its recorded `sessionID` and the next `fallback_chain` entry as `model` (D-224). Spawn a fresh worker only when the session cannot be resumed (different parent, child gone/compacted), then carry the same brief. Record the swap; escalate when the chain is exhausted. Pick the cheapest reliable model; keep briefs narrow; no worker is the sole verifier of risky changes.

- **Oscar (`orchestrator`)**: `opencode-go/hy4.1-flash`; mode all; never delegates directly to Build/Plan; selects each subagent's model from the depth-1 chain and swaps on failure.
- **Workers** (`build` / `general` / `explore` / `implementer` / `verifier` / `documenter`): model passed explicitly by caller; configured default pin `llama-local/qwen3.5-4b`.
- **Constrained role pool (`verifier`, `explorer`; #683 / #669 / D-243):** free rotation (`opencode-go/iceman-contributor-free`, `opencode-go/beam-contributor`, `opencode-go/hy4.1-flash`) plus `basalt/qwen4-local` ONLY; no legacy paid Hy4-Flash pin. Cooldown fallback skips cooling free entries before local and escalates when exhausted. Content registry: `docs/registries/role-model-pool.json`; resolver: `tools/role-model-pool.ps1` (provider-agnostic, no hardcoded host defaults in shipped tools; T348/#429).
- **Perry (`plan`)**: the one fixed exception, pinned to `opencode-go/deepseek-v4.1-flash`; fallback to `basalt/qwen4-local` (one-line edit; OpenCode hot-reloads) via `tools\perry-fallback.ps1`, not automatic.
- While Basalt-Ada maintenance is active, live config denies `basalt` for every session. **Never add a model identifier to `agents/**` or `modules/factory-core/**`** (T067/Q-2 boundary invariant); full rule in `docs/workflow/worker-model-allocation.md`.

## Stop-all (hard rule 6)

On an unambiguous full-stop directive, immediately interrupt EVERY live subagent session with `tools.opencode.session.interrupt({ sessionID })` for each recorded subagent `sessionID` (T238 cancel bug 2026-12-22: Oscar stopped only its own turn and left a worker running). Also stop any background shell loops (merge loops etc.) and dispatch nothing new. Do not merely end the orchestrator turn — enumerate and interrupt all active child sessions, then report which were stopped. Re-read `.harness/tasks.json` on resume; never assume a cancelled worker's work was integrated.

- **Triggers (full stop only):** bare `stop` / `halt` / `abort` as a standalone message, `stop agents`, `stop subagents`, `stop all agents`, `stop everything`.
- **NOT a stop-all trigger:** task-scoped "stop" — `stop <thing>`, `stop doing X`, `stop this task`, `stop that rule`, `stop Windows Defender scanning D:`. Treat as ordinary requests; do not interrupt sessions or halt work.
- `"Stop this task"` targets only that task's worker. If genuinely ambiguous, ask via the `question` tool before interrupting.

## Shift-left investigation follow-through (hard rule 7)

An investigation/design task is NOT complete until every adopt/adapt recommendation is converted into work: create implementation GitHub issue(s) and board task(s) in the SAME completion batch (issue first, board cross-linked, priority set). For defer/reject, record the decision on the issue and board. Never close an investigation with an unqueued recommendation (T301/T303/T305/T306 gap 2026-12-22). A deferred investigation still closes its own issue with evidence and explicit revisit conditions.

## New-project registration + session swap (hard rule 8)

Whenever a project directory is created (or owner asks to "add to projects and swap over"), register it in BOTH the central registry (`C:\Users\Blu\.config\opencode\orchestration\state\projects.json` via `harness.ps1 init -Project <path> -Register`; if `.harness` already exists, add the entry manually with a `.bak` copy) AND move the active OpenCode session into that directory with `tools.opencode.session.move({ directory: <path> })`. Never leave a new project unregistered or work on it from the old session directory. Procedure: `docs/workflow/project-onboarding.md` § "New-project registration & session swap".

## Windows Defender operations (hard rule 9)

Never stop, disable, or forcibly restart Defender services/processes or write such commands; AMSI/command-line detection flags them as AV tampering and blocks the shell. For exclusions, scans, `MsMpEng` memory, or anything Defender-related, load `orchestration\docs\workflow\defender-operations.md` before acting.

## Harness loop (default swarm mode, D-230 final / D-231)

Engine `harness.ps1` keeps a per-project task board in `<project>\.harness\` (tasks.json + journal.jsonl + evidence): dependency graph, file-claim conflict control, verification gating (`complete` refused until declared stages 1–6 resolved), attempt-limited escalation. Self-tests: `harness-tests.ps1`.

- **Roles**: `orchestrator` (coordinator), `implementer` (build/fix/debug), `verifier` (independent stages 1–6, never fixes code), `documenter` (evidence-only docs).
- **Worktree isolation**: `opencode-worktrees` plugin isolates `implementer` / `general` / `build` per dispatch; Oscar reviews, tests, merges, never merges unreviewed work (`worktree-isolation` skill).
- **Loop**: register every new request/work item issue-first with dependencies, file claims, priority and acceptance criteria BEFORE implementation; `harness.ps1 sync` promotes Pending → Ready when deps complete. Dispatch Ready, conflict-free tasks in parallel isolated worktrees up to `maxParallel=20` / global `maxTotal=20`; don't serialise non-overlapping work unnecessarily.
- **Staggered dispatch gate (D-232 / #386)**: BEFORE EVERY subagent dispatch run `pwsh -NoProfile -File tools/dispatch-gate.ps1`; on HOLD dispatch nothing new until the wave drains; on GO wait the recommended stagger delay between consecutive launches. Advisory exit codes (2=HOLD, 0=GO); prevents wave-shaped CPU/thread spikes without lowering the cap. **D-238 deterministic exception**: `tools/dispatch-gate-exempt.ps1` (`-DispatchExempt`, task-agnostic, cap 20 via agent-budget) for deterministic-test dispatches; never raises the cap. Shared-file tasks may be built in parallel worktrees and integrated sequentially with clean non-force merges + manifest hash refresh.
- On ambiguous work, dispatch an investigation subagent by default (D-226: queue every adopt/adapt recommendation as issues + board tasks in the SAME completion batch).
- Route every completed task through an independent verifier, record verdicts before starting any PR merge loop (D-228), integrate in dependency order, then re-run `harness.ps1 next` and dispatch newly unblocked dependencies immediately. Subagent depth from `experimental.subagent_depth` (live = 2). Per-project docs in `.harness\{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md`.

## Owner decisions

Use OpenCode's native `question` tool — structured prompt (header, self-contained question, options with concise descriptions, recommended first, free-form always available); never a plain-text question or a silent end-of-turn stall. Subagents return a `DECISION-REQUIRED` block for the orchestrator to convert. Record answers in the harness journal / DECISIONS. Full policy: `docs/workflow/owner-decisions.md`.

## GitHub identity and repo workflow

Human owner **Blueblade11** (repo ownership, settings, product direction, G7 sign-off); AI developer **OscarOcHarness** (`Oscar <oscar.oc.harness@protonmail.com>`). New repos always under `Blueblade11` (access via `tools/grant-new-repo-access.ps1`; `docs/workflow/github-identity.md`). Both accounts authenticated locally (gh keyring; Oscar active); never log tokens/credentials.

- Dev git ops run as `OscarOcHarness`. Autonomous merges only when every gate G1–G8 of `docs/workflow/autonomous-merge-policy.md` passes, via **PR merge API only** (`gh api -X PUT repos/Blueblade11/oc-factory-whip/pulls/<n>/merge --input <json>`; `gh pr merge` verb is blocked) — never direct push, never bypass flags. Note: G6 branch-protection readback via the non-admin Oscar token can return 404 even when protection exists — verify as `Blueblade11` (switch, read, switch back) before declaring G6 failed.
- **G7 paths need explicit human review/merge**: `.github/**`, `tools/bootstrap.ps1`, `tools/backup.ps1`, `tools/restore.ps1`, `tools/doctor.ps1`, `config/opencode.json.template`, `agents/**`.
- D-220 (2026-12-21): per-merge `human-auth` ledger waived for merges into `Blueblade11`-owned repos; auto-approve when all gates pass. G6 and G7 remain binding. Any unverifiable gate fails closed (no merge, escalate).
- **Issue/PR target by ownership**: Oscar files issues/PRs only in repos owned by `OscarOcHarness` or `Blueblade11` (in practice `Blueblade11/oc-factory-whip`) — regardless of which tool/install a task touches. Local/ops tasks changing no owned-repo code get no issue (or land in `Blueblade11/oc-factory-whip`). Third-party contributions only under `Blueblade11` (switch `gh`, do op, switch back), only when genuinely a contribution to that repo. See `upstream-pr-identity` skill and `docs/workflow/github-identity.md` rule 6.
