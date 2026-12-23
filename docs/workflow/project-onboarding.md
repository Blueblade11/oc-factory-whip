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
- Search existing issues first (no duplicates); create/link an issue for every
  actionable task, preserving its T id, with objective, acceptance criteria,
  dependencies, and accurate status. Historical completed tasks: no issues
  unless the owner asks.
- Lifecycle rules: new task → issue created/reused and linked to the T id;
  claim/start → issue updated; blocked → issue reflects the blocker;
  verify-fail → issue stays open; verified completion → issue closed with
  evidence; GitHub unavailable → local execution continues and the
  reconciliation is queued (never lost).
- Mandatory title format (issue #66): every issue title carries the task's
  board ID as a prefix (`Tnnn: Category — Description`), the same ID in the
  issue body, and the mapping validated with `harness.ps1 -Project <p>
  issue-map -Issues <gh-export.json>` before dispatch; task IDs are never
  derived from issue numbers.

**Remediation for existing issues**: actionable issues whose titles lack the
task ID get their title/body edited (`gh issue edit`) to the prefixed format;
record/confirm the board ID first; never renumber existing tasks, never
duplicate issues, preserve history.

#### Known gap: issue-first is documented but not enforced at intake (#558 / T449)

**Root cause to fix:** the issue-intake layer (#4) and hard rule 7 rely
entirely on orchestrator discipline at task-creation time. `harness.ps1 init`
scaffolds a board without recording or creating the project's issue tracker,
and `harness.ps1 add` accepts tasks with no issue link and no warning;
`issue-map` validation exists but is only ever run manually during onboarding
(step 4 above). Policy without a gate drifts — untracked work is silently
possible.

**Evidence (2026-12-23, D:\agentic-job-search):** 17 board tasks (T001–T017)
were created across two sessions with zero GitHub issues until the owner
noticed and directed a manual backfill; separately, 11 issues were mis-filed
into this repo's tracker because nothing steered task intake to the correct
repo. The same class of gap was independently confirmed for dependency
enforcement (`Get-NextTasks` selects on status alone; `deps` are not checked
at dispatch).

**Fix (tracked in #558 / board T449):** `init` records the tracker in
`PROJECT.md`; `add` files/links a `Tnnn:`-prefixed issue (or refuses loudly
when no tracker is configured); a `sync --issues` verb reconciles board ↔
tracker and detects this gap; docs updated accordingly. Until that lands,
every `add` must be followed immediately by a manual `gh issue create` and
cross-link in the task description — the backfill above is what non-automation
looks like in practice.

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

## Cross-links

- INSTALLATION.md §3 (safe update of an existing install); BACKUP_AND_RECOVERY.md.
- `orchestration/harness/README.md` — C002 registry/update-check, C003 atomic
  `update` verb (safe boundary refuses unpaused Assigned/InProgress work;
  bootstrap is the install-time path doctor recommends), C004 pins, C005 demo.
- `docs/reports/suite-drift-reconciliation-20261215.md` — drift root cause +
  the 23-test mapping.
- Factory issues: #62 (P0 umbrella), #63 (this gap), #60 (delegation
  benchmarking — separate scope), #61 (documentation reconciliation).