# oc-factory-whip

A locally implemented **Qwen4-led OpenCode v2 execution harness**: one orchestrator agent (Oscar)
coordinates specialised subagents over a deterministic PowerShell task-board engine,
with git worktree isolation for coding subagents. Every standard agent runs
`basalt/qwen4-local` on a single local inference server (Basalt-Ada) - no model
swaps, with a lightweight-model swap architecture pending testing experiments for consideration.
Sole exception: the read-only `plan` (Perry) agent uses external
`opencode-go/kimi-k3.1-pro` with documented fallback `basalt/qwen4-local`
(owner directive 2026-12-17).

Future expansion to gentrify the harness will be considered in the future, after full feature implentation is completed and verified.

- Full protocol: [`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md)
- Architecture: [`ARCHITECTURE.md`](ARCHITECTURE.md)
- Audit: [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md)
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
| `modules/factory-agents/agents/` | Agent definitions: `orchestrator.md`, `implementer.md`, `verifier.md`, `documenter.md` (YAML frontmatter + role prompt; all pinned `basalt/qwen4-local`) |
| `config/` | `opencode.json.template` — the global OpenCode config with machine-specific values replaced by `{{PLACEHOLDERS}}`; `AGENTS.md` — global agent instructions (documents example live paths) |
| `docs/` | Project docs: `DECISIONS.md` (decision log), `ISSUE_POLICY.md`, `SANDBOX_INVENTORY.md`, `reports/` (verification records) |
| `modules/factory-core/engine/` | The engine: `harness.ps1` (task board), `harness-tests.ps1` (self-tests), `templates/` (PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG seeds + `task-brief.md`, `context.md`, `codebase-map.md`, `decision-question.md`), `README.md` (protocol), `SKILLS.md` |
| `orchestration/harness/` | Audit + archive: `HARNESS_AUDIT_REPORT.md` (2026-12-14 audit), `selftest-results/`, and legacy engine copies (canonical source is `modules/factory-core/engine/`) |
| `orchestration/retired/` | Immutable history of the retired 2026-12-12 Ollama-based delegation stack — scripts, templates, registry and specialist definitions. Do not use or re-point. |
| `orchestration/state/` | *(excluded from git)* validation-campaign records and verification evidence |
| `.gitignore` | Excludes operational state, secrets, backups, runtime/model artefacts (see D-006 in `docs/DECISIONS.md`) |

The repo is the canonical **source**; the live installation
(`%USERPROFILE%\.config\opencode\`) is the deployed copy (D-006). The `tools/`
directory (`bootstrap.ps1`, `doctor.ps1`, `backup.ps1`, `restore.ps1`) ships per
D-006 — see `INSTALLATION.md` and `BACKUP_AND_RECOVERY.md`.

## Agent roster

Isolation status per D-004 (`docs/DECISIONS.md`): isolated = file-modifying coding
agents (`implementer`, `general`, `build`); the optional workers are isolated when
listed in the live plugin config (`isolatedAgents`); everything else runs in the
live tree.

| Agent | Mode | Default model | Responsibility | Writes files? | Worktree-isolated |
|---|---|---|---|---|---|
| `orchestrator` (Oscar) | all (primary) | qwen4-local | Plan, decompose, dispatch, gate verification, integrate, report | via integration merges only | No (primary) |
| `implementer` | subagent | qwen4-local | Features, fixes, refactors, debugging | Yes (code) | **Yes** |
| `general` | subagent | qwen4-local | General coding fallback (carries harness role briefs) | Yes (code) | **Yes** |
| `build` | primary-capable | qwen4-local | Built-in coding agent | Yes (code) | **Yes** (when dispatched as subagent) |
| `verifier` | subagent | qwen4-local | Independent verification stages 1–6 with evidence; never fixes code | `.harness/evidence/` only | No (must verify live state) |
| `documenter` | subagent | qwen4-local | PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG records | `.harness/*.md` in place | No (records reflect live state) |
| `plan` (Perry) | primary | `opencode-go/kimi-k3.1-pro` (fallback: qwen4-local) | Read-only planning | No | No |
| `explore` | subagent | qwen4-local | Read-only codebase search | No | No |

Built-ins `build`/`general`/`explore` pin `model: basalt/qwen4-local` explicitly,
matching the global default `basalt/qwen4-local`; `plan` (Perry) is the sole
exception, pinned to `opencode-go/kimi-k3.1-pro` (external, paid) with documented
fallback `basalt/qwen4-local` (manual one-line revert until automatic fallback
lands). Custom agents also pin `basalt/qwen4-local` explicitly. No other standard
agent resolves to a different model.

Exception (owner-approved, D-018): the read-only `plan` (Perry) agent may pin an
external managed model (Perry is rarely called). OpenCode v2 has no per-agent
fallback field, so `tools/perry-fallback.ps1` reads the host adapter
(`~/.config/opencode/adapters/plan-fallback.json`), probes the
configured models endpoint (free GET, no inference) and automatically rewrites
only `agents.plan.model` between the adapter's primary and fallback models
(T058, issue #115, design D-019; adapter contract in
`docs/workflow/model-fallback-adapter.md`). The shipped tool names no provider,
model, endpoint or key path. No other agent and the top-level default are
affected.

Optional worker profiles are
separately registered capabilities for bounded delegation through llama-swap;
they are not the default route and are not selected automatically. Delegation
remains disabled unless explicitly enabled by the owner. The router maintains
exclusive model residency; workers do not run concurrently with the Qwen4 pack.

## Quick start

| Goal | Where |
|---|---|
| Install on a new machine | [`INSTALLATION.md`](INSTALLATION.md) |
| Move the harness to a new Windows PC | [`MIGRATION.md`](MIGRATION.md) |
| Run the engine self-tests | `pwsh modules/factory-core/engine/harness-tests.ps1` (deterministic; exits non-zero on failure; run after any engine change) |
| Harness command reference | `pwsh modules/factory-core/engine/harness.ps1 help` — `init, add, list, next, claim, start, impl-done, verify, complete, fail, reopen, block, unblock, pause, resume, checkpoint, event, stats, update, reap, report, sync` |
| Initialise a project's task board | `harness.ps1 init -Project <path>` → creates `<project>\.harness\` |

## The loop (orchestrator)

Condensed from `modules/factory-core/engine/README.md` ("The loop"):

1. Inspect state: `harness.ps1 list` / `report`; read `.harness/PROJECT_STATE.md`.
2. Generate/update tasks for outstanding objectives (`add`; update `PROJECT.md`/`DECISIONS.md`).
3. `next` → dispatchable tasks (dependency-ready, conflict-free, within `maxParallel` budget — default 5).
4. Dispatch one subagent per task with a self-contained brief (`templates/task-brief.md`);
   subagent depth is 2, so briefs must carry everything.
5. Collect results → `impl-done` → dispatch the **verifier** (independent of the
   implementer) → record stage verdicts + evidence.
6. Failures: capture, root-cause, corrective task or `reopen`; at the attempt limit
   the engine escalates to Blocked — re-strategise or ask the user.
7. Integrate verified work in dependency order; re-run affected stages after merging;
   never destructive git ops without explicit user authorisation.
8. `report` → refreshed TASKS/PROJECT_STATE/DELIVERABLES; documenter updates
   DECISIONS/TEST_RESULTS/CHANGELOG.
9. Continue with the next highest-priority work until objectives are met, nothing
   actionable remains, or a genuine blocker requires the user. Do not manufacture
   tasks to stay active.

Dispatch rules: independent tasks run in parallel (bounded by `maxParallel`);
dependent tasks sequential; file-ownership claims prevent conflicting concurrent
writes; one subagent per task.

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
architecture is distinct: Qwen4 remains Oscar's primary/default model, while
Qwen3.5 worker profiles are optional, explicitly controlled capabilities routed
through llama-swap with exclusive model residency. Multi-model dispatch is
disabled by default; its availability does not imply automatic delegation.
Historic Ollama artefacts (`orchestration/retired/`, `orchestration/state/`) are
immutable; see `orchestration/README.md` and `MIGRATION.md`.

## Verified vs accepted status

**Verified:**

- **Harness engine** - 396/396 self-tests passing (engine 2.2.5; re-run 2026-12-20 on
  PowerShell 7); re-run any time: `pwsh modules/factory-core/engine/harness-tests.ps1`.
- **Worktree isolation** — verified end-to-end 2026-12-14 (8 checks: concurrent
  isolated agents, distinct branches/worktrees, main-checkout preservation,
  empty-worktree cleanup, failure work-retention, review-merge-integration):
  [`docs/reports/20261214-worktree-isolation-verification.md`](docs/reports/20261214-worktree-isolation-verification.md).
- **Config hot-reload** of plugins and auto-registration of the bundled
  `worktree-isolation` skill (verification record, check 8).

**Accepted / configured, not verified** (audit §6, marked *assumed*): isolated-session
continuation, `.worktreeinclude` copy, enforcement-refusal paths, restart sweep of
stale locks, worktree strategy registration. Known limitation: branch names are
fixed `worktree-<agent>-<rand6>` (D-003 — accepted as-is; task identity travels
in dispatch metadata).

**Observed problems** (audit §6): compaction failures in server logs (P0 risk for
long sessions); Windows worktree-directory leftovers (handle-hold; plugin sweeps
at next start); gh CLI authenticated but not wired into the harness (backlog gap —
this repo is now the designated target, D-001).

## Project documents

| Document | Content |
|---|---|
| [`docs/DECISIONS.md`](docs/DECISIONS.md) | Append-only decision log D-001..D-013 (backlog target, model alignment, branch naming, isolation classification, sandboxes, repository boundaries, bounded delegation via llama-swap, repo rename) |
| [`docs/workflow/bounded-delegation.md`](docs/workflow/bounded-delegation.md) | Bounded worker delegation: yield/dispatch/drain/resume discipline, completion barrier, default-off policy (D-012) |
| [`docs/ISSUE_POLICY.md`](docs/ISSUE_POLICY.md) | Issue classification and backlog policy (GitHub Issues = source of truth) |
| [`SECURITY.md`](SECURITY.md) | Security posture and reporting |
| [`docs/SANDBOX_INVENTORY.md`](docs/SANDBOX_INVENTORY.md) | Inventory of stale `D:\` sandboxes (D-005: inventory only, no deletions) |
| [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md) | Full 2026-12-14 audit: feature inventory, agent architecture, workflows, assessments, roadmap |
| [`docs/features/central-engine-design.md`](docs/features/central-engine-design.md) | Central-engine design (C001–C005): registry, atomic update, pins, mission tests |
| [`docs/workflow/github-identity.md`](docs/workflow/github-identity.md) | GitHub identity separation (Blueblade11 owner / OscarOcHarness developer), access automation, merge authority |
| [`docs/workflow/autonomous-merge-policy.md`](docs/workflow/autonomous-merge-policy.md) | Policy-controlled autonomous merges: gates G1-G8, hard rules, branch-protection spec, readiness tooling |
| [`docs/workflow/container-isolation.md`](docs/workflow/container-isolation.md) | Container isolation threat model, phased hybrid path, and secret-injection standard (T466, T471) |

## Hard safety rules (inherited)

- Never terminate/restart the Basalt-Ada server; model changes only through the authorised routing path.
- Exclusive model residency: do not attempt concurrent model residency or bypass llama-swap's controlled handoff.
- Qwen4 remains the primary/default orchestrator model; optional Qwen3.5 delegation is owner-controlled and disabled by default.
- Destructive git/shell operations stay behind the `ask` permission gate.
- Retired artefacts (`orchestration/retired/`, `orchestration/state/`) are immutable history.
- Failed work is recorded and reported, never silently dropped.
