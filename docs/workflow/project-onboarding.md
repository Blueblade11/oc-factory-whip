# Existing-project onboarding & update procedure (repeatable)

**Issue:** #63 (rollout gap; umbrella #62) · **Date:** 2026-12-15 ·
**Audience:** orchestrator onboarding any project that already has a `.harness`
board and/or an existing live install.

Factory improvements land repo-first; an existing install/project only receives
them when an explicit procedure runs. This document is that procedure for
**existing** projects — it exists because none was defined when the issue-
intake policy (#4 layer) and the central-engine suite (C001–C005) landed, so
they silently remained exclusive to newly initialized projects (root cause,
below). The reference implementation is the JRPG onboarding (factory #62,
board P0A–P0D; evidence `.harness/evidence/P0/`, issues #1–#7 in
`Blueblade11/vibecode-jrpg-project`).

## Root cause of the rollout gap (why it happened)

1. `tools/bootstrap.ps1` deploys engine + agents only; it knows nothing about
   per-project contracts (board schema compatibility, issue backfill,
   registry/pin state, workflow application).
2. The JRPG board (33 tasks) predates the issue-intake layer — its actionable
   tasks had no linked GitHub issues, and nothing scheduled a backfill.
3. The engine `EngineVersion` string stayed `2.1.0` across five engine commits,
   so version-based checks reported "current" while the deployed copy drifted
   23 tests behind (hash comparison detects it only when run —
   `docs/reports/suite-drift-reconciliation-20261215.md`; version-bump
   discipline is a process note in #63).
4. `config/opencode.json.template` cannot represent machine-local live config
   (llama-swap repoint, worker entries, apiKey, MCP), so `bootstrap -Force`
   requires a backup/restore of `opencode.json`; the back-port decision is an
   owner/G7 matter (tracked in #63).

## Procedure

### 0. Prerequisites
- Machine prerequisites per `INSTALLATION.md` §1.1 (canonical list, same status
  as `DEPENDENCIES.md`): OpenCode, git, PowerShell 7, Docker Desktop + WSL2
  backend (required), plus optional `gh`, Node.js, Python/uvx/godot-ai as needed.
- Repo checkout at the target revision (`git pull`); `gh` authenticated; the
  project present in the central registry
  (`<engine>/../state/projects.json`; `init -Register` is idempotent).

### 1. Preflight (read-only — never mutate before this passes)
- `git status` / `git log -1` in the repo; note head.
- `tools/doctor.ps1 -EngineUpdate -CompareLive` — record the drift verdict.
- Record board baselines: SHA256 of `tasks.json` + `journal.jsonl`, evidence
  file count, `tasks.json .version` (schema).
- **Schema gate:** the engine refuses boards with a NEWER schema on read. If
  the board schema is newer than the engine's, STOP — sync the engine first;
  never run modifying commands against a newer-schema board.

### 2. Engine sync (existing install)
- `tools/bootstrap.ps1 -DryRun` → review the planned actions.
- Back up machine-local files the template cannot render (`opencode.json` at
  minimum) outside the live tree.
- `tools/bootstrap.ps1 -Force` (INSTALLATION.md §3); restore `opencode.json`
  byte-identical if re-rendered clobbered it; verify by hash.
- Re-run `tools/doctor.ps1 -SelfTest -CompareLive -EngineUpdate` — all green
  before proceeding.

### 3. Board compatibility & preservation
- Current engine reads the board: `harness.ps1 -Project <p> stats` + `list`
  (read-only). No re-init, no regeneration, no history rewrite — journal is
  append-only; rendered reports (`TASKS.md` etc.) may be refreshed by `report`
  but state files are authoritative.
- Confirm baselines: original task IDs/statuses intact except intended
  transitions; evidence count unchanged or grown (never shrunk).
- Engine pins: doctor's pin scan must be clean; an exact pin refusing a newer
  engine is a deliberate hold — owner decision, do not edit silently.

### 4. Apply the workflow contract (issue policy)
- One targeted duplicate search per new request
  (`gh issue list --search "<distinctive board-id/title terms>" --limit 20
  --json number,title,state,labels`); reuse the result instead of repeating
  searches. Create/link an issue for every actionable task, preserving its T
  id, with objective, acceptance criteria, dependencies, and accurate status.
  Historical completed tasks: no issues unless the owner asks.
- Lifecycle rules: new task → issue created/reused and linked to the T id;
  comment only at milestones (implementation started; blocked or verify-fail
  as one consolidated update; implementation completed and verified; concise
  close evidence); verified completion → issue closed with evidence; GitHub
  unavailable → local execution continues and the reconciliation is queued
  (never lost).
- Mandatory title format (issue #66): every issue title carries the task's
  board ID as a prefix (`Tnnn: Category — Description`), the same ID in the
  issue body, and the mapping validated before dispatch with `harness.ps1
  -Project <p> issue-map -Issues <gh-export.json>` built from only the issues
  whose titles carry the dispatched board IDs (the validator itself is
  unchanged); task IDs are never derived from issue numbers.

**Remediation for existing issues**: actionable issues whose titles lack the
task ID get their title/body edited (`gh issue edit`) to the prefixed format;
record/confirm the board ID first; never renumber existing tasks, never
duplicate issues, preserve history.

#### Issue-first enforcement (automated, #558 / T449)

**Root cause (fixed by automation):** the issue-intake layer (#4) and hard rule 7
relied on orchestrator discipline at task-creation time. `harness.ps1 init`
scaffolded a board without recording the project's issue tracker, and
`harness.ps1 add` accepted tasks with no issue link and no warning; `issue-map`
validation existed but was only ever run manually during onboarding (step 4
above). Policy without a gate drifts - untracked work is silently possible.

**Evidence (2026-12-23, D:\agentic-job-search):** 17 board tasks (T001-T017)
were created across two sessions with zero GitHub issues until the owner
noticed and directed a manual backfill; separately, 11 issues were mis-filed
into this repo's tracker because nothing steered task intake to the correct
repo. The same class of gap was independently confirmed for dependency
enforcement (`Get-NextTasks` selects on status alone; `deps` are not checked
at dispatch).

**Automation (T449, #558):**
- `harness.ps1 init -Project <p> -IssueRepo <owner/repo> [-IssueVisibility public|private|internal]`
  records the tracker in `.harness/PROJECT.md` (repo slug + visibility).
- `harness.ps1 add ... -AutoIssue [-GhExe gh]` auto-creates a GitHub issue with
  the mandatory `Tnnn: <title>` prefix and writes the issue number into the task
  description/record. `-Issue`/`-IssueNumber` links an existing issue manually.
  When a tracker is configured, `add` refuses (fail-closed) unless `-AutoIssue`
  or `-Issue`/`-IssueNumber` is supplied (`-NoIssueCheck` is an explicit
  override). When no tracker is configured, `add` warns loudly and allows legacy
  creation (backward compat) — configure the tracker to enable enforcement.
- `harness.ps1 sync -Project <p> -SyncIssues [-IssueRepo <owner/repo>] [-GhExe gh]`
  reconciles board <-> tracker: creates missing issues for unlinked tasks and
  reports closed/open-vs-task-status mismatches (the T001-T017 gap class).

Manual `gh issue create` remains valid, but the engine now provides the default
enforced path so new work does not depend on operator memory.


### 5. Lifecycle proof
- Exercise the full loop on a **bookkeeping** task (not product work):
  create → issue → claim/start → issue comment → (labelled workflow-test
  verify-fail and block/unblock cycles) → impl-done → verify → complete →
  close issue with evidence. Reference: JRPG T036 (issue #7).

### 6. Independent verification & report
- Route through the verifier (stages 1/2/6); complete board tasks only after
  all declared stages resolve.
- Report: deployed commit/version, previous vs new engine + self-test counts,
  files updated, board migration/compatibility results, issue numbers,
  lifecycle proof, remaining gaps.

## Updates for already-onboarded projects

Repeat steps 1–2 plus a live engine suite run after any engine change; boards
are untouched by engine sync (per-project state; journal events additive).
When a factory change alters a **per-project contract** (templates, policies,
agent defs), repeat steps 4–5 for every registered project — the registry is
the discovery list.

PDG backfill readiness (per-project `.harness/pdg.config.json` prerequisite,
factory baseline refresh and stale-registry cleanup): see
[`pdg-backfill.md`](pdg-backfill.md).

## One-off projects: deterministic issue/board preflight (#530 / T430)

Projects registered in the central registry
(`%USERPROFILE%\.config\opencode\orchestration\state\projects.json`) may carry
`"oneOff": true` (plus optional `"issueTarget"`; `null` for one-off projects,
`Blueblade11/oc-factory-whip` only for the factory). **Work started in a
one-off project must never create issues or board tasks in
`Blueblade11/oc-factory-whip`.** Enforcement is deterministic, not advisory:

1. **Mark:** `tools/project-scope-policy.ps1 -Action mark -Project <path> -OneOff`
   (explicit `-RegistryPath`; backup + canonical LF JSON; never implicit).
2. **Engine guard:** `harness.ps1` `add`/`claim`/`start`/`retitle` refuse with
   `ONE-OFF PROJECT REFUSAL` when `-Project` resolves to a `oneOff=true` entry.
   The canonical registry is consulted by default (env
   `OPENCODE_FACTORY_PROJECT_REGISTRY` overrides for tests); a corrupt registry
   fails closed for every mutation. One-off projects track work on their own
   project-local `.harness/` board via a project-local harness copy (T361
   task-scope isolation), never through the factory engine.
3. **Issue creation:** wrap `gh issue create` with
   `tools/issue-target-guard.ps1 -Title <t> -BodyFile <f>` (defaults the active
   project to the current directory; `-DryRun` decides without executing).
   Denies unless the active project is factory-scoped (registered `oneOff=false`
   or a path under the factory root / `*.worktrees`); a missing or corrupt
   registry denies fail-closed.
4. **Decide/audit:** `-Action decide -Project <path> -Intent
   create-issue|add-board-task|factory-edit` returns ALLOW/DENY (exit 0/2);
   `-Action audit` is a read-only flag report. Unregistered non-factory projects
   fail closed in `decide`/issue-target-guard.

## New workspaces stay local: caller-context board isolation (#553 / T448)

Owner directive (2026-12-23): **new projects and one-offs must NEVER add tasks to
the factory board**; a new workspace stays in its own directory, is **never pushed
up** to the factory remote, and new projects are **private by default**.
Enforcement is deterministic and default-deny:

1. **Engine board isolation (`Assert-BoardIsolation`):** `harness.ps1`
   `add`/`claim`/`start`/`retitle` refuse with `BOARD ISOLATION REFUSAL` when the
   caller's base project differs from the target board's base project. The caller
   base is the working directory (or `OPENCODE_FACTORY_CALLER` — hermetic tests /
   explicit dispatch only); worktree paths (`<base>.worktrees\<name>`) map to their
   base project. Each project's board is mutated only from within that project.
2. **Engine self-root (registry-independent):** the engine's own repo board — the
   factory board — may only be mutated by a caller inside the engine repo root or
   its `.worktrees`, **even when the central registry is missing**. A brand-new
   unregistered workspace can only touch its own local board.
3. **Decide semantics:** `project-scope-policy.ps1 -Action decide` with
   `create-issue|add-board-task|factory-edit` intents ALLOWs **only factory-scoped
   callers** (factory root or `<factory>.worktrees\*`); one-off-marked, registered
   non-factory and unregistered callers all DENY (exit 2).
4. **Push-leak audit:** `-Action audit` sets `factoryRemoteLeak=true` for any
   registered project whose git `origin` remote points at
   `Blueblade11/oc-factory-whip` while the project is not factory-scoped — such a
   workspace must not be pushed to the factory remote.
5. **Private by default:** a new project's GitHub repository is created with
   `visibility=private` (`gh repo create --private`). Making it public — or adding
   the project to shared factory surfaces (factory board, factory issues) —
   requires explicit owner approval.
6. Registering a new project (`harness init -Register`, hard rule 8) grants it a
   registry entry and its own local board; it does **not** grant factory-board
   access. Factory-board tasks are factory work only.

## Game-project onboarding addendum (#720 / T545)

When onboarding an **existing** project that is a game project (see scope
definition in `skills/game-project-deployment.md`), also:

1. **Detect game-project status.** The project is a game project when its repo
   contains a Godot `project.godot`, a Unity `ProjectSettings/ProjectVersion.txt`,
   an Unreal `*.uproject`, or an equivalent game-engine manifest, or when its
   `prompt.txt` / design brief describes a game.
2. **Deploy the skill bundle.** `tools/bootstrap.ps1` deploys the bundle
   automatically via `modules/factory-skills/manifest.json` v1.1.0, which now
   lists `game-design/`, `godot/`, and `game-project-deployment.md`; no manual
   copy is required. Verify with:
   ```powershell
   Get-ChildItem "$env:USERPROFILE\.config\opencode\skills\game-design\SKILL.md"
   Get-ChildItem "$env:USERPROFILE\.config\opencode\skills\godot\SKILL.md"
   ```
3. **Follow the usage contract.** Check the project's Godot version from
   `project.godot` `config/features` first; run both `game-design` and `godot`
   together on design-touching engine work; follow the project's Godot window
   policy; review the Snyk Medium advisory on `game-design` before treating its
   scaffolding as authoritative.
4. **Cross-link.** Record the onboarding under the project's issue tracker and
   link to `skills/game-project-deployment.md` for the deployment path, version
   check/usage contract, scope rules, and maintenance procedure.

(Bundle origin: #710 / T540; manifest follow-up #766 resolved by T581 / #767.)

## Cross-links

- INSTALLATION.md §3 (safe update of an existing install); BACKUP_AND_RECOVERY.md.
- `skills/game-project-deployment.md` — game-project skill bundle (game-design
  + godot 4.8) deployment and usage contract (#720 / T545, bundle origin #710 / T540).
- `orchestration/harness/README.md` — C002 registry/update-check, C003 atomic
  `update` verb (safe boundary refuses unpaused Assigned/InProgress work;
  bootstrap is the install-time path doctor recommends), C004 pins, C005 demo.
- `docs/reports/suite-drift-reconciliation-20261215.md` — drift root cause +
  the 23-test mapping.
- Factory issues: #62 (P0 umbrella), #63 (this gap), #60 (delegation
  benchmarking — separate scope), #61 (documentation reconciliation).
- `skills/game-project-deployment.md` — game-project skill bundle deployment,
  usage contract, scope, and maintenance (issue #720 / board T545; follows #710 / T540).