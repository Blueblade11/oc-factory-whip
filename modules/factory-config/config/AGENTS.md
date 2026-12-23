# OpenCode - project AGENTS guide (portable shipped default)

This shipped default is **portable**: it contains no host-specific inference
identity (provider, model, endpoint, port, key path, or user path). Host
identity enters only through a host profile, the live user config, or an
explicitly installed adapter. Do not add host pins to this file; see
`docs/host-profiles/` (when present) and
`docs/workflow/worker-model-allocation.md`.

## Agent nicknames (personas)

When running as one of these agents, identify yourself by its nickname:

- `orchestrator` -> **Oscar**
- `plan` (planner) -> **Perry**
- `build` -> **Bob**

Persona only - agent IDs, modes, models, permissions, and configuration stay
unchanged. Other agents (general, explore, implementer, verifier, documenter)
have no nickname.

## Dispatch model policy (host-agnostic)

Subagent models are selected **at dispatch time** - never a fixed per-agent pin -
using the host's worker model selector (e.g. `tools/worker-model-select.ps1 -Depth <1|2>`):

- **Depth 1** (subagent dispatched by the orchestrator / top level): free
  managed-provider models in rotation -> local inference profile (host-configured)
  -> managed fallback model.
- **Depth 2** (child spawned by a level-1 worker): local inference profile
  (host-configured) -> managed fallback model.
- **Escalation** (hard engineering only): managed reasoning model -> managed
  fallback model -> local inference profile (host-configured).

On a 429/quota or provider failure, **swap the model inside the same subagent
session** - continue it via the `subagent` tool with its recorded `sessionID`
and the next entry of the fallback chain as `model` - instead of spawning a new
worker. Spawn a fresh worker only when the session cannot be resumed (different
parent, child gone/compacted); then send the same brief. Record the swap;
escalate when the chain is exhausted. During host maintenance, pass the
selector's exclude-local option to drop local-provider models from the chain and
skip the local health probe (read-only - it never loads, unloads, restarts or
stops any server). Managed reasoning models are gated by the host's peak-window
schedule when applicable. Full policy:
`docs/workflow/worker-model-allocation.md`.

Host-specific operational rules (server lifecycle, residency, profile swaps,
maintenance denial of the local provider) are defined by the host profile / live
user config, not by this shipped default.

## Host inference profiles

Available inference profiles, their aliases, packs, and roles are defined by the
host (host profile / live user config / installed adapter). This shipped default
does not enumerate them and must not be edited to add host-specific pins. Add
profile entries to the host config only for profiles that exist in the host's
config and are served.

## Hard rules

1. Do not switch the inference model mid-task for convenience; model swaps happen
   only through the documented fallback-chain procedure.
2. Task state and results live in files, not inference history. Failed work is
   recorded and reported, never silently dropped.
3. Host-specific operational rules (server lifecycle, residency, profile changes)
   come from the host profile / live user config; follow them.

## Agents

**Model policy:** every subagent model is chosen at dispatch time from the depth
chain (see "Dispatch model policy" above), except a read-only planner agent that
may be pinned to an external managed model per the host profile. Historical
baselines and profile swaps are host records, not shipped defaults.

- **Build** (implementation, testing, commands), **general** and **explore**
  models come from the dispatch-time chain for the dispatch depth (the
  orchestrator/worker passes `selected_model` explicitly as the subagent
  `model`). Config `agents.*.model` pins are defaults only for unselected
  dispatches - do not treat them as the policy and do not add further fixed
  per-agent model overrides; the planner is the only approved pinned exception.
- **Plan / planner**: may be pinned to an external managed model (paid; host-approved
  because it is rarely called). **Fallback:** if the managed provider is
  unreachable or unavailable, set `agents.plan.model` back to the local inference
  profile - a one-line config edit; the host config hot-reloads. The host's
  watcher script applies the fallback automatically; the manual one-line revert
  remains the last-resort override.
- **Orchestrator** (`agents/orchestrator.md`): mode all; does not delegate to
  Build/Plan directly. It selects the model for every subagent it dispatches
  from the depth-1 chain and swaps to the next entry on rate limit/failure.
- Sub-agents (explore, general, implementer, verifier, documenter,
  orchestrator-as-subagent): model chosen at dispatch from the depth chain and
  passed explicitly by the caller as the subagent `model`. With no explicit
  model they fall back to the configured agent default pin (a free model).
- The local inference profile remains the historical production baseline and may
  be blocked during maintenance; selectable legacy/rollback profiles are host
  records. Pack-specific rollback procedures live with the host documentation.

Only the planner selects a different model; because it is external, ordinary
agent usage still causes no host router model swaps (and the planner does not
consume host VRAM). An existing session may still keep its stored model
(reselect the model if a session was started on another profile).

- The retired `specialist-light` / `specialist-coder` agents are in
  `orchestration/retired/agents/` - do not use or re-point them.
- Other host profiles become selectable via the host config (`providers`); add
  entries only for profiles that exist in the host config and are served (check
  the host's model endpoint).

> Bounded delegation: capability dormant/disabled by default; canonical doc
> docs/workflow/bounded-delegation.md.

## Execution harness

A reusable project execution harness now lives at `orchestration/harness/`
(README there = full protocol):

- **Engine**: `harness.ps1` - per-project task board in `<project>/.harness/`
  (tasks.json + journal.jsonl + evidence/): dependency graph, file-claim
  conflict control, 9-status task lifecycle, verification gating (`complete`
  refused unless every declared verification stage 1-6 is resolved with
  evidence), attempt-limited retry escalation, rendered
  TASKS/PROJECT_STATE/DELIVERABLES. Self-tests: `harness-tests.ps1` (run after
  any engine change; live count machine-checked by `tools/doctor.ps1 -SelfTest`
  against the README pin).
- **Agents** (`agents/`): `orchestrator` (coordinator, primary), plus
  subagents `implementer` (build/fix/debug), `verifier` (independent stages
  1-6, never fixes code), `documenter` (evidence-only docs). Subagent models
  are chosen at dispatch time from the depth chain. Planning role =
  orchestrator + `explore` (+ planner).
- **Worktree isolation**: the global `opencode-worktrees` plugin gives coding
  subagents their own branch + worktree per dispatch; read-only/analysis agents
  are not isolated. The orchestrator reviews, tests, merges and cleans up kept
  branches; never merges unreviewed work. Full details:
  `orchestration/harness/README.md`.
- **Loop**: orchestrator dispatches one self-contained brief per ready task,
  routes completed work through an independent verifier, records verdicts,
  integrates in dependency order, and resumes from persisted state after any
  interruption. Model selection via the host's worker model selector; swap to the
  next chain model on rate limit/failure. Per-project docs:
  `.harness/{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md`.
- **Issue titles (global rule)**: every GitHub issue for a board task carries
  the task ID as its title prefix (`Tnnn: Category - Description`), allocated
  on the board first and validated with `harness.ps1 issue-map` before dispatch.
- **Owner decisions**: native question tool; full policy
  docs/workflow/owner-decisions.md.

## GitHub identity and repo workflow

- Human owner: **Blueblade11** - repo ownership, settings, product direction,
  final approval of human-review paths. AI developer/orchestrator:
  **OscarOcHarness** (git identity `Oscar <oscar.oc.harness@protonmail.com>`).
- New repos are always created under `Blueblade11`. Oscar's collaborator access
  to new repos is granted/verified by `tools/grant-new-repo-access.ps1`.
- Development Git operations run as `OscarOcHarness`. Oscar pushes branches and
  opens PRs; merge authority is policy-controlled: Oscar merges autonomously only
  when every gate of `docs/workflow/autonomous-merge-policy.md` (G1-G8) passes,
  via the PR merge API only. Human-approval-required paths (`.github/**`,
  bootstrap/backup/restore/doctor, `config/opencode.json.template`, `agents/**`)
  need explicit human review/merge. Per owner directive, the per-merge human-auth
  ledger is waived for merges into `Blueblade11`-owned repos (auto-approve when
  all gates pass; human-review paths still require explicit human review/merge).
  Any unverifiable gate fails closed.
- Both accounts are authenticated locally (gh keyring); Oscar is the active
  account. Never log tokens/credentials.

## Credential-safe diagnostics

- Never emit credential values (API keys, passwords, tokens, cookies, private
  keys, connection strings) in responses, terminal output, logs, issues, commits,
  or evidence.
- No unrestricted dumps of credential-bearing files/configs, raw env dumps, or
  raw process command lines with inline secrets.
- Use `tools/secret-redaction.ps1` (`Redact-SecretText`, `Redact-SecretObject`,
  `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`) and policy
  `docs/workflow/credential-safe-diagnostics.md`.
- Verify credentials via authenticated request success/failure; never print them.
  Redaction failure = verification failure.

## Quick checks

Host-specific residency/profile status commands and inference smoke tests are
provided by the host profile / live user config. This shipped default does not
hardcode endpoints, ports, or key paths.