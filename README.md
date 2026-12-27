# oc-factory-whip

A locally implemented **Qwen4-led OpenCode v2 execution harness**: one orchestrator agent (Oscar)
coordinates specialised subagents over a deterministic PowerShell 7+ task-board engine
(`EngineVersion` 2.2.5), with git worktree isolation for coding subagents. Subagent
models are **selected at dispatch time** (never fixed per-agent pins) via
`modules/factory-tools/tools/worker-model-select.ps1 -Depth <1|2>`; the read-only
`plan` (Perry) agent is the sole approved pinned exception, managed by a host adapter
and `modules/factory-tools/tools/perry-fallback.ps1`.

- Full protocol: [`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md)
- Architecture: [`ARCHITECTURE.md`](ARCHITECTURE.md)
- Model routing: [`docs/workflow/worker-model-allocation.md`](docs/workflow/worker-model-allocation.md)
- Audit (historical, 2026-12-14): [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md)
- Finish line: [`docs/COMPLETION-CHECKLIST.md`](docs/COMPLETION-CHECKLIST.md)

## Mission (owner directive 2026-12-14)

Deliver a reliable, reusable OpenCode execution harness that allows
Oscar to plan, delegate, implement, verify and integrate software projects
with minimal human supervision.

Previous Objective (Retired): Continuous self-improvement is **not** an active objective: improvement
research, audits, experiments and proposals are frozen (historical records
preserved under `docs/improvement/`, marked DEFERRED). It is future optional
work, not an acceptance criterion.

## Repository layout

| Path | Role |
|---|---|
| `modules/factory-agents/agents/` | Custom agent definitions: `orchestrator.md`, `implementer.md`, `verifier.md`, `documenter.md` (YAML frontmatter + role prompt; no hardcoded `model:` pins — T067 boundary rule; `verifier.md` denies `edit` except `.harness/evidence/**`) |
| `modules/factory-core/engine/` | Canonical engine: `harness.ps1` (task board, 36 verbs), `harness-tests.ps1` (self-tests), `templates/` (PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG seeds + `task-brief.md`, `context.md`, `codebase-map.md`, `decision-question.md`), `README.md` (protocol), `SKILLS.md`, `state_index.py` |
| `modules/` | Other factory modules: `factory-adapters/`, `factory-commands/`, `factory-config/` (`template/opencode.json.template`), `factory-skills/`, `factory-themes/`, `factory-tools/`, `tools/` (module split T068) |
| `tools/` | CLI entry points and compatibility shims: deployment (`bootstrap.ps1`, `doctor.ps1`, `backup.ps1`, `restore.ps1`, `factory.ps1`, `factory-modules.ps1`), dispatch gate family (`dispatch-gate.ps1`, `dispatch-gate-fast.ps1`, `dispatch-gate-exempt.ps1`, `dispatch-throttle.ps1`, `dispatch-queue.ps1`, `agent-budget.ps1`, `dispatch-exempt.json`), model routing (`worker-model-select.ps1`, `worker-rate-limit-check.ps1`, `perry-fallback.ps1`, `orchestrator-fallback.ps1`, `agent-fallback-swap.ps1`), integration guards (`merge-readiness.ps1`, `board-reconcile.ps1`, `pin-validate.ps1`, `worktree-guard.ps1`, `issue-target-guard.ps1`, `boundary-check.ps1`), and subdirectories `dashboard/` (shim -> `modules/factory-monitor/dashboard/`), `deepseek-gate/`, `model-schedule/`, `qwen35-worker/` |
| `config/` | `opencode.json.template` (portable, host-agnostic template: `default_agent: orchestrator`, `experimental.subagent_depth: 2`, worktree plugin `isolatedAgents`), `AGENTS.md` (shipped default instructions), `local/`, `profiles/`, `profile.schema.json` |
| `docs/` | `DECISIONS.md` (decision log), `ISSUE_POLICY.md`, `SANDBOX_INVENTORY.md`, `model-time-routing.md`, `deepseek-price-gate.md`, and `workflow/`, `reports/`, `features/`, `registries/`, `research/`, `improvement/`, `investigation/`, `experiments/` |
| `skills/`, `tests/`, `.github/workflows/`, `.harness/` | Bundled skills (`harness-rules`, `human-auth`, `local-remote-toggle`), config/docs/scope/profile tests, CI workflows, and this project's task board |
| `orchestration/harness/` | Audit + archive: `HARNESS_AUDIT_REPORT.md`, `selftest-results/`, PDG baselines, and legacy engine/test shims (canonical source is `modules/factory-core/engine/`) |
| `orchestration/retired/` | Immutable history of the retired 2026-12-12 Ollama-based delegation stack — scripts, templates, registry and specialist definitions. Do not use or re-point. |
| `orchestration/state/` | *(excluded from git)* validation-campaign records and verification evidence |
| `.gitignore` | Excludes operational state, secrets, backups, runtime/model artefacts (see D-006 in `docs/DECISIONS.md`) |

The repo is the canonical **source**; the live installation
(`%USERPROFILE%\.config\opencode\`) is the deployed copy (D-006). Host-specific
inference identity (provider, model, endpoint, key path, operational rules) is
supplied by the live config, host profile or installed adapter, not by the
shipped defaults — see [`INSTALLATION.md`](INSTALLATION.md) and
[`BACKUP_AND_RECOVERY.md`](BACKUP_AND_RECOVERY.md).

## Agent roster

Isolation status per D-004 (`docs/DECISIONS.md`) and
`config/opencode.json.template:60` (`isolatedAgents: ["implementer","general","build"]`):
file-modifying coding agents run in their own worktree/branch; everything else
runs in the live tree. Custom agents carry no hardcoded `model:` frontmatter
(T067 boundary rule); subagent models come from the dispatch-time chain below.

| Agent | Mode | Model selection | Responsibility | Writes files? | Worktree-isolated |
|---|---|---|---|---|---|
| `orchestrator` (Oscar) | all (primary) | host primary / session model | Plan, decompose, dispatch, gate verification, integrate, report | via integration merges only | No (primary) |
| `implementer` | subagent | dispatch-time depth chain | Features, fixes, refactors, debugging | Yes (code) | **Yes** |
| `general` | subagent | dispatch-time depth chain | General coding fallback (carries harness role briefs) | Yes (code) | **Yes** |
| `build` | primary-capable | dispatch-time depth chain | Built-in coding agent | Yes (code) | **Yes** (when dispatched as subagent) |
| `verifier` | subagent | dispatch-time depth chain | Independent verification stages 1–6 with evidence; never fixes code | `.harness/evidence/**` only (`edit` deny/allow in frontmatter) | No (must verify live state) |
| `documenter` | subagent | dispatch-time depth chain | PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG records | `.harness/*.md` in place | No (records reflect live state) |
| `plan` (Perry) | primary | host-approved external pin (sole pinned exception) | Read-only planning | No | No |
| `explore` | subagent | dispatch-time depth chain | Read-only codebase search | No | No |

**Dispatch-time model policy** (`modules/factory-tools/tools/worker-model-select.ps1`,
`docs/workflow/worker-model-allocation.md`): `experimental.subagent_depth` is 2
in the shipped template. Depth 1 (subagent dispatched by the orchestrator) =
eligible free `opencode-go` models in durable rotation → `basalt/qwen4-local` →
`opencode-go/hy4-flash`; depth 2 (child of a level-1 worker) =
`basalt/qwen4-local` → `opencode-go/hy4-flash`; `-Escalation` (hard engineering
only, never automatic) = `opencode-go/deepseek-v4.1-flash` →
`opencode-go/hy4-flash` → `basalt/qwen4-local`. DeepSeek is omitted from all
chains during peak UTC windows (`tools/deepseek-gate/gate-config.json`, #304).
On HTTP 429/quota/timeout/provider failure, swap inside the same subagent session
to the next `fallback_chain` entry (D-224); `-ExcludeLocalModels` is a read-only
maintenance switch (#302). Config agent pins, when present in a live config, are
defaults only for dispatches that pass no explicit `model`.

**Planner exception (D-018/D-019):** the read-only `plan` (Perry) agent is the
only approved pinned external model. OpenCode v2 has no per-agent fallback field,
so `modules/factory-tools/tools/perry-fallback.ps1` (T058, #115) reads the host
adapter (`~/.config/opencode/adapters/plan-fallback.json`), probes the configured
models endpoint (free GET, no inference) and rewrites only `agents.plan.model`
between the adapter's primary and fallback models. The shipped tool is
provider-agnostic (no provider, model, endpoint or key path defaults); adapter
contract: `docs/workflow/model-fallback-adapter.md`.

**Retired optional workers:** the bounded-delegation `worker-4b`/`worker-9b`
(and later `vice`/`qwen35-worker`) agent definitions were retired on owner
directive (2026-12-16, #105; T416/T412, #523/#519). The llama-swap router
entries and historical records are preserved; `docs/workflow/bounded-delegation.md`
is a retired protocol reference, not an active dispatch route.

## Quick start

PowerShell 7+ (`pwsh`) is required; Windows PowerShell 5.1 is not supported.

| Goal | Where |
|---|---|
| Install on a new machine | [`INSTALLATION.md`](INSTALLATION.md) |
| Move the harness to a new Windows PC | [`MIGRATION.md`](MIGRATION.md) |
| Run the engine self-tests | `pwsh modules/factory-core/engine/harness-tests.ps1` (deterministic; exits non-zero on failure; run after any engine change; `tools/doctor.ps1 -SelfTest` verifies the protocol README's assertion-count pin) |
| Harness command reference | `pwsh modules/factory-core/engine/harness.ps1 help` — 36 verbs: `init, add, list, next, claim, start, impl-done, doc-fix, verify, verify-batch, complete, auto-dispatch, fail, reopen, reassign, block, unblock, pause, resume, retitle, link-issue, checkpoint, event, receipt, merge-admission, restore, stats, state-index, migrate, issue-comments, digest, issue-map, update, reap, report, sync` |
| Initialise a project's task board | `pwsh modules/factory-core/engine/harness.ps1 init -Project <path> [-MaxParallel N]` → creates `<project>\.harness\` (`-MaxParallel` defaults to 20) |
| Select a worker model for a dispatch | `pwsh modules/factory-tools/tools/worker-model-select.ps1 -Depth <1|2>` (JSON; pass `selected_model` explicitly to `subagent`) |

## The loop (orchestrator)

Condensed from `modules/factory-core/engine/README.md` ("The loop"):

1. Inspect state: `harness.ps1 list` / `report` / `digest`; read `.harness/tasks.json`
   (source of truth after any interruption or compaction) and `.harness/PROJECT_STATE.md`.
   If `.harness/docs-drift-pending.json` exists, follow
   [`docs/workflow/docs-drift-check.md`](docs/workflow/docs-drift-check.md) to
   issue-link a compact documenter auto-refresh task.
2. Issue first: create/cross-link the GitHub issue (`<BoardID>: ...` title prefix,
   validated by `harness.ps1 issue-map`), then `add` the board task and update
   `PROJECT.md`/`DECISIONS.md`.
3. `next` → dispatchable tasks (dependency-ready, conflict-free, within `maxParallel`
   budget — default 20, engine `init -MaxParallel`).
4. Before EVERY dispatch run `pwsh tools/dispatch-gate.ps1` (host-load gate, cap 20
   enforced by `tools/agent-budget.ps1`); deterministic tasks may use
   `tools/dispatch-gate-exempt.ps1 -DispatchExempt` (D-238). Select the worker model
   with `worker-model-select.ps1 -Depth <1|2>`, then dispatch one subagent per task
   with a self-contained brief (`templates/task-brief.md`); subagent depth is 2.
5. Async dispatch: record child `sessionID` + task ID via `event -Type note`, then
   return immediately; on `<background-result kind="subagent">` collect results →
   `impl-done` → dispatch the **verifier** (independent of the implementer; `verify -By`
   required) → record stage verdicts + evidence (D-228).
6. Failures: capture, root-cause, corrective task or `reopen`; at the attempt limit
   the engine escalates to Blocked — re-strategise or raise a native `question` prompt
   for a genuine owner decision (D-226/D-228).
7. Integrate verified work in dependency order (`merge-admission` / `merge-readiness`,
   G1–G8 via PR merge API); re-run affected stages after merging; never destructive
   git ops without explicit user authorisation.
8. `report` → refreshed TASKS/PROJECT_STATE/DELIVERABLES; documenter updates
   DECISIONS/TEST_RESULTS/CHANGELOG.
9. Continue with the next highest-priority work until objectives are met, nothing
   actionable remains, or a genuine blocker requires the user. Do not manufacture
   tasks to stay active.

Dispatch rules: independent tasks run in parallel (bounded by `maxParallel` and
`agent-budget.ps1`); dependent tasks sequential; file-ownership claims prevent
conflicting concurrent writes; one subagent per task; 429/quota failures swap the
model inside the same child session (D-224), never silently drop work.

## Central engine (registry · updates · pins)

One engine instance serves every registered project (design:
`docs/features/central-engine-design.md`, C001–C005):

- **Registry** — `init -Register` adds the project to the central
  `orchestration/state/projects.json` (idempotent; corrupted registries refused).
- **Version + schema guard** — the engine exposes `EngineVersion` via `help`/
  `stats`; boards with a newer state schema are refused on read.
- **Atomic update** — `update -Project <p> -Source <repo> [-TargetDir ..] [-Registry ..]
  [-Check]`: safe-boundary scan (refuses while any registered project has unpaused
  active work), staging + SHA256 verify, atomic swap with `*.prev` backups and
  automatic rollback, central + per-project journaling. Narrow file set (engine
  files + templates only; never agents/ or project state).
- **Pins** — `.harness/engine-pin` (`>=X.Y[.Z]` minimum or exact `X.Y[.Z]`) is
  enforced by `next`/`claim`; `doctor -EngineUpdate` reports version drift and
  pin violations (warn-only).
- **Journal-derived rebuild (IMP-005)** — `journal.jsonl` is the authority: every
  mutation is journalled before the state write. A corrupt/unparseable/
  schema-invalid `tasks.json` (compatible schema version) is rebuilt on the next
  command by replaying the journal; the corrupt snapshot is preserved as
  `tasks.json.corrupt-<timestamp>`, the rebuild is atomic and idempotent. The
  entire journal is validated before anything is written; a missing or invalid
  journal hard-stops with `Recovery refused` and writes nothing. Newer-schema
  boards are refused (never rebuilt).
- **Demonstration** — `tools/demo-central-engine.ps1` (mission test 7): two
  independent projects on one engine, update applied once, both inherit;
  state + journals hash-verified; 9/9 on PowerShell 7.

## Relation to the retired stack

The original 2026-12-12 Ollama-based delegation stack was retired. The current
architecture is distinct: `basalt/qwen4-local` is the local production model and
appears in dispatch-time worker chains, while subagents are not fixed-pinned to
it (see "Dispatch-time model policy"). Bounded llama-swap worker delegation was
retired on 2026-12-16 (#105); router entries and historical records remain for
reference only, with exclusive model residency still a hard rule.
Historic Ollama artefacts (`orchestration/retired/`, `orchestration/state/`) are
immutable; see `orchestration/README.md` and `MIGRATION.md`.

## Verified vs accepted status

**Engine version and self-tests:** `pwsh modules/factory-core/engine/harness.ps1 help`
reports `engine v2.2.5, state schema v1` (source:
`modules/factory-core/engine/harness.ps1:128`). The protocol README pins
**754 assertions** (`modules/factory-core/engine/README.md:1084`, checked by
`tools/doctor.ps1 -SelfTest`); an earlier root-README record claimed
**396/396 passing on PowerShell 7 (2026-12-20)**. Local rerun on **2026-12-24**
(`pwsh orchestration/harness/harness-tests.ps1`, PS 7) did **not** achieve a clean
pass: exit 1 with **673 PASS / 36 FAIL** (709 assertions executed before a
terminating error); all 36 failures are T-325/T-328 `state_index.py` mirror and
migration checks because Python is not on PATH in this environment (log:
`C:\Users\BLULAP23\AppData\Local\Temp\opencode\selftest-T002.log`). Re-run
`pwsh modules/factory-core/engine/harness-tests.ps1` (or `tools/doctor.ps1 -SelfTest`)
after ensuring Python is available; no clean full-suite pass is claimed here.

**Verified historically (2026-12-14 record):**

- **Worktree isolation** — end-to-end 8 checks: concurrent isolated agents, distinct
  branches/worktrees, main-checkout preservation, empty-worktree cleanup, failure
  work-retention, review-merge-integration:
  [`docs/reports/20261214-worktree-isolation-verification.md`](docs/reports/20261214-worktree-isolation-verification.md).
- **Config hot-reload** of plugins and auto-registration of the bundled
  `worktree-isolation` skill (verification record, check 8).
- **Central-engine demonstration** — `tools/demo-central-engine.ps1`: 9/9 on
  PowerShell 7 (`modules/factory-core/engine/README.md:1179`).

**Historical audit snapshot (`orchestration/harness/HARNESS_AUDIT_REPORT.md` §6,
2026-12-14 — not re-verified in this audit):** accepted/configured items marked
*assumed* were isolated-session continuation, `.worktreeinclude` copy,
enforcement-refusal paths, restart sweep of stale locks, and worktree strategy
registration; known limitation: fixed `worktree-<agent>-<rand6>` branch names
(D-003, accepted as-is; task identity travels in dispatch metadata). Its
"observed problems" list is likewise historical: the compaction P0 (issue #2)
was later closed (`HARNESS_AUDIT_REPORT.md:5`) and GitHub issue intake is now
wired into the harness (`harness.ps1 issue-map`; `docs/COMPLETION-CHECKLIST.md` C9).

## Project documents

| Document | Content |
|---|---|
| [`docs/DECISIONS.md`](docs/DECISIONS.md) | Append-only decision log (D-001..D-013, D-208, D-210: backlog target, model alignment, branch naming, isolation, sandboxes, repo boundaries, bounded delegation, rename, compaction cost routing, cost practices) |
| [`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md) | Canonical harness protocol: task lifecycle, verification stages, dispatch model policy, worktree isolation, reliability features, engine reference |
| [`docs/workflow/worker-model-allocation.md`](docs/workflow/worker-model-allocation.md) | Dispatch-time depth chains, free-model rotation, DeepSeek peak-price gate, in-session 429 swap, cool-off |
| [`docs/workflow/model-fallback-adapter.md`](docs/workflow/model-fallback-adapter.md) | Host-adapter contract for the planner (`plan`/Perry) model fallback watchdog |
| [`docs/workflow/bounded-delegation.md`](docs/workflow/bounded-delegation.md) | **Retired** (2026-12-16, #105): bounded worker protocol kept as historical reference |
| [`docs/ISSUE_POLICY.md`](docs/ISSUE_POLICY.md) | Issue classification and backlog policy (GitHub Issues = source of truth) |
| [`SECURITY.md`](SECURITY.md) | Security posture and reporting |
| [`docs/SANDBOX_INVENTORY.md`](docs/SANDBOX_INVENTORY.md) | Inventory of stale `D:\` sandboxes (D-005: inventory only, no deletions) |
| [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md) | Historical 2026-12-14 audit: feature inventory, agent architecture, workflows, assessments, roadmap |
| [`docs/features/central-engine-design.md`](docs/features/central-engine-design.md) | Central-engine design (C001–C005): registry, atomic update, pins, mission tests |
| [`docs/workflow/github-identity.md`](docs/workflow/github-identity.md) | GitHub identity separation (Blueblade11 owner / OscarOcHarness developer), access automation, merge authority |
| [`docs/workflow/autonomous-merge-policy.md`](docs/workflow/autonomous-merge-policy.md) | Policy-controlled autonomous merges: gates G1-G8, hard rules, branch-protection spec, readiness tooling |
| [`docs/workflow/container-isolation.md`](docs/workflow/container-isolation.md) | Container isolation threat model, phased hybrid path, and secret-injection standard (T466, T471) |
| [`docs/workflow/owner-decisions.md`](docs/workflow/owner-decisions.md), [`docs/workflow/credential-safe-diagnostics.md`](docs/workflow/credential-safe-diagnostics.md) | Native owner-decision prompts; credential-safe diagnostics |

## Hard safety rules (inherited)

Source: [`config/AGENTS.md`](config/AGENTS.md) hard invariants and
[`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md).

1. **Never terminate inference-server processes.** Switch profiles only through the
   host inference API (`/v1/load`, `/v1/unload`). One model resident at a time;
   config/profile edits need owner-coordinated restart (back up the host config
   first). Stay on the requested model.
2. **Task state lives in files** (`.harness/`), not inference history. Failed work
   is recorded, never dropped.
3. **Stop-all** (`stop`/`halt`/`abort`, or `stop agents|subagents|everything`):
   interrupt every child `sessionID` via `tools.opencode.session.interrupt`, stop
   background loops, dispatch nothing new, report stopped sessions and re-read
   `.harness/tasks.json`. Task-scoped "stop" is not a stop-all.
4. **Shift-left:** every adopt/adapt recommendation from an investigation becomes
   an issue + board task in the same completion batch. Ambiguous work gets an
   investigation by default (D-226); independent `verifier` records stages via
   `harness.ps1 verify` before `complete`/merge (D-228) — no self-verify, no bypass.
5. **New project:** register in `projects.json` AND
   `tools.opencode.session.move` into it. Windows Defender: never stop/disable
   services; load `docs/workflow/windows-defender-guidance.md` first.
6. **Merges:** G1–G8 + `merge-admission`/`merge-readiness` PASS via the PR merge API
   only; G7 paths and owner decisions require explicit human review (`question` tool);
   any unverifiable gate fails closed. Issues/PRs only in `OscarOcHarness` /
   `Blueblade11`-owned repos; never log tokens or credentials.
7. Destructive git/shell operations stay behind the `ask` permission gate; retired
   artefacts (`orchestration/retired/`, `orchestration/state/`) are immutable history.

## Factory Monitor Dashboard
Run pwsh modules/factory-monitor/dashboard/launch.ps1. Default board: D:\oc-factory-whip\.harness\tasks.json; code root: D:\oc-factory-whip.worktrees\origin-main. Endpoint /api/architecture re-parses live sources on every request.
