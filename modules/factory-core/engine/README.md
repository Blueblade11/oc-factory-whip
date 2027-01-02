# OpenCode Project Execution Harness

Reusable autonomous-execution harness: one orchestrator (the session's primary
agent, typically `orchestrator`) coordinates specialised subagents
(`implementer`, `verifier`, `documenter`, plus built-in `explore`/`general`)
over a deterministic task-board engine. **Subagent models are selected at
dispatch time** from the device's configured dispatch chain (see the global
`AGENTS.md` and `docs/workflow/worker-model-allocation.md`); rate-limited or
failed models swap to the next chain entry. The read-only `plan` agent is the
documented exception, pinned by the device policy.

Installed at: `%USERPROFILE%\.config\opencode\orchestration\harness\`
Agent definitions: `%USERPROFILE%\.config\opencode\agents\{orchestrator,implementer,verifier,documenter}.md`
Historic (retired) multi-model stack: `..\README.md`, `..\retired\`, `..\state\` ΓÇö untouched.

## Components

| Piece | Path | Role |
|---|---|---|
| Engine | `harness.ps1` | Task graph, statuses, dependency resolution, file-claim conflict control, verification gating, retry escalation, journal, report rendering |
| Engine self-tests | `harness-tests.ps1` | Deterministic tests of every engine rule (run after any engine change) |
| Templates | `templates\` | `PROJECT.md`, `DECISIONS.md`, `TEST_RESULTS.md`, `CHANGELOG.md` seeds + `task-brief.md` dispatch template |
| Agents | `..\..\agents\*.md` | orchestrator (primary), implementer / verifier / documenter (subagents); models resolved from the active profile at dispatch time |

## Edit safety (engine files)

Engine edits (`harness.ps1`, `harness-tests.ps1`, templates, README) must be made with exact-string edits or a parse-checked write. **Do not** use PowerShell `-replace` piped into `[IO.File]::WriteAllText` with a malformed regex ΓÇö this can silently truncate the target file to 0 bytes (observed on `harness.ps1`, issue #309), and a backup created in the same pipeline can also be 0 bytes.

Mandatory before any engine edit:
1. Take a backup copy outside the write pipeline (separate command, verified non-zero).
2. Apply the change with an exact-string edit / validated transform.
3. Read back and validate before moving on: file length > 0, expected content present, and a parse/`-?` check succeeds where applicable.
4. Run `harness-tests.ps1` (PowerShell 7) before commit.

## Per-project state

`harness.ps1 init -Project <path>` creates `<project>\.harness\`:

```
.harness\
  PROJECT.md        objectives / architecture / constraints   (agent-authored, preserved)
  DECISIONS.md      append-only decision log                  (agent-authored, preserved)
  TEST_RESULTS.md   test-run log                              (agent-authored, preserved)
  CHANGELOG.md      meaningful changes                        (agent-authored, preserved)
  tasks.json        task graph ΓÇö THE source of truth           (engine-managed)
  journal.jsonl     append-only audit trail of every mutation  (engine-managed)
  evidence\<TASK>\  verification evidence (verifier writes)    (verifier)
  evidence\checkpoints\<id>\  per-task checkpoint manifest     (engine, at impl-done ΓÇö I85E)
  TASKS.md          rendered task board                        (engine `report`)
  PROJECT_STATE.md  rendered state (PROJECT.md + engine data)  (engine `report`)
  DELIVERABLES.md   rendered deliverables                      (engine `report`)
  state.db          OPTIONAL SQLite dual-write mirror          (engine, T325/#389)
```

State lives on disk, so work **survives session restarts and context
compaction**: after any interruption, run `list` / `next` / `report` and
continue from persisted status ΓÇö never from memory.

### Optional SQLite mirror (Phase 2 dual-write, T325 / issue #389)

`tasks.json` + `journal.jsonl` remain the **authoritative** state for every
reader. A board may additionally carry a SQLite mirror, created explicitly with
`harness.ps1 migrate -Project <path>` (requires Python 3; `-Check` is a dry run):

- Once `.harness\state.db` exists, **every mutation dual-writes it** in the same
  command, after the legacy write, while the single-writer lock is still held.
  The mirror is synced and re-validated against the legacy files (per-task
  projection parity, journal byte parity, dependency/claim/count checks).
- **Hash guard**: the mirror stores the SHA-256 of both legacy files at its last
  sync. A write first proves the files still match those hashes; any divergence
  (legacy edited behind the mirror, mirror damaged) **fails closed** - the
  command exits non-zero, nothing is written, and the legacy files stay intact.
- Recovery is explicit, never automatic: `migrate -VerifyMirror` inspects,
  `migrate -Force` rebuilds the mirror from the authoritative legacy files.
  Deleted/killed mid-write? The legacy write is kept (authoritative) and the
  mirror transaction rolls back; rebuild with `migrate -Force`.
- The mirror never changes engine reads (no cutover), and `authoritative_store`
  stays `legacy-json`. On hosts without Python the engine runs the plain JSON
  backend unchanged (D2) - no SQLite is required.

## Task model

Every task carries: unique id, description, expected outcome, acceptance
criteria, assigned agent, dependencies, priority, status, files in scope,
verification stages, deliverable references, attempt counter.

Statuses and transitions (enforced by the engine):

```
Pending ΓöÇΓöÇdeps satisfiedΓöÇΓöÇΓû╢ Ready ΓöÇΓöÇclaim (conflict-checked)ΓöÇΓöÇΓû╢ Assigned
   ΓöÇΓöÇstartΓöÇΓöÇΓû╢ InProgress ΓöÇΓöÇimpl-doneΓöÇΓöÇΓû╢ AwaitingVerification
   ΓöÇΓöÇall declared stages resolvedΓöÇΓöÇΓû╢ Verified ΓöÇΓöÇcompleteΓöÇΓöÇΓû╢ Completed
side states: Blocked (block/unblock), Failed (fail / verify-fail)
Failed ΓöÇΓöÇreopen (attempts < maxAttempts)ΓöÇΓöÇΓû╢ Ready; at limit ΓåÆ Blocked + escalation
InProgress / AwaitingVerification ΓöÇΓöÇreassign -Agent <identity>ΓöÇΓöÇΓû╢ same status
   (assignedAgent updated only; verification records and attempts preserved)
```

`reassign` (T456 / issue #574) is the deterministic recovery when a task was
claimed under the wrong `-Agent` identity: `claim` requires Ready (no re-claim),
`verify` refuses `-By` equal to `assignedAgent` (T074 same-agent refusal) and
`reopen` requires Failed, so the task would otherwise deadlock. `reassign`
updates `assignedAgent` ONLY, journal-first, and never clears verification
records or increments attempts; no out-of-band `tasks.json` edit is required.
Same-agent verification remains refused after reassignment.

`complete` is **refused unless the task is Verified** ΓÇö no completion without
evidence. `skip` verdicts require a written justification; acceptance
criteria are never downgraded to manufacture success.

**Board compaction (`compact`, T458 / issue #586).**
`harness.ps1 compact -Project <path> [-Keep N]` (default 20) archives older
Completed task records (full record verbatim, merged by id) into
`.harness/tasks-archive.json` and replaces them on the board with schema-valid
stubs (`id`, `status: Completed`, `title`, attempts/priority/maxAttempts,
empty `deps`/`files`/`verify`/`verification`/`deliverables`, `archived: true`).
Victims rank by **completion time** (oldest-completed archived first; the kept
records are the N most-recently-completed - T1231 / issue #1360), not board/id
order. Stubs stay `Completed`, so dependency promotion for Pending/Ready tasks and the
`-Deps` checks keep resolving; non-Completed records are never touched. The
archive is written atomically before the stubbed board, journal-first
(`compact` event), re-running is idempotent (already-archived stubs are
skipped), and journal-derived recovery treats `compact` as journal-only: a
rebuild restores the FULL records from `journal.jsonl`, so compaction is a
size optimisation, never data loss. Mutating verb (`ordinary write`),
owner-lease enforced.

## Verification stages

1. Implementation verification (files/modifications present, nothing incomplete)
2. Static validation (syntax/type/lint/config)
3. Automated tests (unit/integration/regression)
4. Build verification (real build, captured output)
5. Runtime verification (launch, exercise, logs ΓÇö where supported)
6. Independent review (separate agent inspects diff + evidence)

Each task declares applicable stages at `add` time (`-Verify 1,2,3,4,5,6`
default; e.g. docs-only tasks: `-Verify 1,6`). Both quoted (`-Verify '1,2,3,6'`)
and unquoted (`-Verify 1,2,3,6` / `-Verify @(1,2,3,6)`) forms are accepted; values
are normalized to sorted unique stages 1..6 and invalid stages are rejected with a
clear error. The same list-form tolerance applies to `-Deps` and `-Files`. The
verifier records each stage with
`harness.ps1 verify -Id .. -Stage N -Result pass|fail|skip [-Note ..] [-Evidence ..]`.

### Lightweight doc-fix path (`doc-fix`, T242 / issue #334)

For a prose-only change (e.g. a 5-number fix in evidence/docs) the orchestrator
may edit the allowlisted file directly and record the edit with
`doc-fix` instead of dispatching an implementer worktree. The task then goes
straight to `AwaitingVerification` for an **independent** verifier; all real
verification gating (stages, verifier identity, completion gate) stays intact.

Command:
```
harness.ps1 doc-fix -Project <p> -Id <task> -Files <paths> -Reason <text>
```

Allowlist (fail-closed, project-relative, normalised to `/`):
- `.harness/**/*.md` (includes `.harness/evidence/**/*.md`, `.harness/DECISIONS.md`, etc.)
- `docs/**/*.md`

Denylist (always refused, even if they look like markdown): any code or script
(`.ps1`, `.js`, ...), `harness.ps1` / `harness-tests.ps1`, manifests
(`manifest.json`), `agents/**`, `.github/**`, `config/**`, `modules/**`,
`tools/**`, `orchestration/**`, board state files (`tasks.json`,
`journal.jsonl`), and any path with traversal or an unknown extension.

Conditions for use:
- The change is prose-only and touches only allowlisted paths.
- No code, configuration, manifest, agent definition or board state is changed.
- The task is Ready/Assigned/InProgress/AwaitingVerification (not Pending/dep-blocked, and not Completed/Verified/Failed/Blocked). A live claimed worker is never stolen (worker-liveness check).
- The edited files do not overlap an in-flight task's declared scope
  (file-claim conflict control is preserved).

When a full implementer dispatch is still mandatory:
- Any non-prose change, or any file outside the allowlist.
- Changes to code, scripts, manifests, agents, `.github`, `config`, or board state.
- Anything requiring build/test/runtime verification beyond stages 1 and 6.
- When file-claim conflicts cannot be resolved.

The command writes a `doc-fix` journal event (with a claim/verifier-independence
note: `directEdit=true`, `claim='none (orchestrator direct prose edit)'`,
`verifierIndependence='independent verifier required; ...'`), records a deterministic
direct-edit identity (`orchestrator-doc-fix`) only when `assignedAgent` is missing
(no implementer claim fabricated), preserves an existing `assignedAgent` otherwise,
releases any in-flight claim locks, and transitions the task to `AwaitingVerification`.
It resets verification records (including carried verdicts, T237 deliverable semantics)
so the edited deliverable requires full declared-stage re-verification.
It never self-verifies: verification stages must still be recorded by an
independent verifier via `verify`/`verify-batch` (same-agent verification is refused),
and `complete` remains gated on all declared stages resolving with independent verifier identities.

### Batched verdicts (`verify-batch`, T238 / issue #330)

`verify -Result` records ONE stage per call, so an interruption (AccessViolation,
server restart) between calls can leave a half-recorded batch. `verify-batch`
records a whole manifest of stage verdicts for one task in ONE journalled call:
one `verify-batch` journal event (carrying the full manifest) followed by one
state write (P008 journal-first), so a crash can only lose the entire batch,
never half of it.

```
harness.ps1 verify-batch -Project <path> -Manifest <file|inline JSON> [-Id ..]
```

Manifest: `{"id":"T001","by":"<verifier>","stages":[{"stage":1,"result":"pass",
"note":"..","evidence":"..","kind":"transient|permanent"}]}`. `by` may be given
per verdict or once at the top level; `kind` annotates a fail verdict. `-Id` is
optional and must match the manifest id.

- **One task per manifest** (documented scope choice): the journal event is
  task-keyed, and the crash-safety need is a batch of stages for one task;
  multi-task manifests would add cross-task journal semantics for no benefit.
- **Idempotent on retry**: the batch is keyed by a SHA-256 content hash
  (length-prefixed fields, verdict order canonicalised). A replayed identical
  manifest writes nothing and reports "already applied" - no duplicate journal
  event, no state drift. The key lives in the journal, so retries survive
  restarts.
- **Fail closed**: malformed manifests (unknown/missing fields, wrong types,
  invalid stage/result, duplicate stages, unjustified skip) and unknown
  task/stage refuse with NO journal or state write. Gates match `verify`:
  declared stages only, skip needs a note, verifier identity required and
  independent of the implementer, task must be InProgress/AwaitingVerification.
- **Same completion semantics as `verify`**: per-stage replace-on-rerun; all
  declared stages resolved -> Verified. A batch containing a fail verdict
  records every verdict, increments attempts ONCE (one batch = one verification
  round) and sets the task Failed.
- Journal replay (`Repair-StateFromJournal`) reconstructs batched verdicts
  losslessly from the single event with a strict detail parse (fail-closed on
  unparseable detail or a manifest id that does not match the event task).


### Corrective-task conventions (T236, issue #328)

- **Corrective link (no hard dep edge):** `add -CorrectiveOf <ID>` records a
  corrective relationship on the task (`correctiveOf`) WITHOUT adding a `Deps`
  edge. A corrective must never gate on the task it corrects ΓÇö reopening the
  corrected task would otherwise wedge the corrective (the T232/T230 failure
  mode). The target must exist; `-CorrectiveOf` cannot reference the task
  itself and cannot be combined with the same ID in `-Deps`.
- **Auto task-ID allocation:** when `-Id` is omitted, `add` auto-allocates the
  next unused `TNNN` id (collision-proof, including gaps/manual IDs). Prefer
  omitting `-Id` for normal dispatch; explicit IDs are still accepted but must
  be unique.
- **Task kind presets verify stages:** `-TaskKind doc-only` (aliases `docs`,
  `doc`) presets declared verify stages to `1,6` at add time, so intentional
  skips are declared once (by omitting inapplicable stages) rather than
  per-stage. `-TaskKind code` maps to the full default `1,2,3,4,5,6`. An
  explicit `-Verify` value always wins over a kind preset. The kind is stored on
  the task (`taskKind`) and recorded in the journal for replay/rebuild.

## Structured context (optional)

Opt-in convention (GSD-derived): when a project/task needs structured
discussion/requirement capture before dispatch, use
`templates/context.md` to produce `.harness/CONTEXT.md` (or
`evidence\<TASK>\CONTEXT.md`). It defines six blocks (`<domain>`,
`<decisions>` with numbered `D-NN` identifiers + reversibility + rationale,
`<canonical_refs>` (mandatory, full relative paths), `<code_context>`,
`<specifics>`, `<deferred>`), plus optional `REQ-NNN` requirement IDs and an
optional `spec_lock` note. Task acceptance criteria and GitHub issue bodies may
carry `REQ-NNN` ids (referenced in tasks.json notes); no engine schema change.
Reuse `.harness/DECISIONS.md` by pointer rather than duplicating decisions;
DECISIONS.md remains the append-only authority. Full operator doc:
`docs/workflow/structured-context.md`.

## Required reading (optional, GSD-derived)

Every task brief (`templates/task-brief.md`) carries a mandatory read-first
block (`{{REQUIRED_READING}}`) listing the files the subagent MUST read first:
project context (CONTEXT.md), relevant source files, and their tests. Keep the
list lean (a handful of files; never whole-repo dumps); a missing listed file
is reported, not guessed. Docs/templates only - no engine schema or validation
change. Full operator doc: `docs/workflow/required-reading.md`.

## Brownfield onboarding (optional, GSD-derived)

Opt-in, read-only procedure for onboarding an existing repo before planning:
reuse the `explore` agent (orchestrator fans out parallel read-only passes;
single sequential pass also works) to produce a compact codebase map at
`.harness/CODEBASE.md` (or `docs/research/CODEBASE-<project>.md`) covering
stack, architecture, structure, conventions, testing, integrations, concerns,
with a provenance header (`last_mapped_commit`, `mapped_at`). Template:
`templates/codebase-map.md`. The map can feed `CONTEXT.md` `<code_context>` /
`<canonical_refs>` and briefs' `<required_reading>`. No engine change, no new
agents, no onboarding command, no drift detection. Full operator doc:
`docs/workflow/brownfield-discovery.md`.

## The loop (orchestrator)

1. Inspect state: `harness.ps1 list` / `report`; read `.harness\PROJECT_STATE.md`.
2. Generate/update tasks for outstanding objectives (`add`; update `PROJECT.md`/`DECISIONS.md`).
3. `next` ΓåÆ dispatchable tasks (dependency-ready, conflict-free, within
   `maxParallel` budget ΓÇö default 5; lower it if the runtime is loaded).
4. Dispatch one subagent per task with a self-contained brief
   (`templates\task-brief.md`). Subagent depth is 2 (`experimental.subagent_depth`):
   a top-level worker may sponsor up to 2 children; children cannot spawn.
5. Collect results ΓåÆ `impl-done` ΓåÆ dispatch **verifier** (independent of the
   implementer) ΓåÆ record stage verdicts + evidence.
6. Failures: capture, root-cause, corrective task or `reopen`; at the attempt
   limit the engine escalates to Blocked ΓÇö re-strategise or raise an
   owner-decision question prompt (see "Owner decision prompts").
7. Integrate verified work in dependency order; re-run affected stages after
   merging; never destructive git ops without explicit user authorisation.
8. `report` ΓåÆ refreshed TASKS/PROJECT_STATE/DELIVERABLES; documenter updates
   DECISIONS/TEST_RESULTS/CHANGELOG.
9. Continue with the next highest-priority work until objectives are met,
   nothing actionable remains, or a genuine blocker requires the user (raise a
   native question prompt - see "Owner decision prompts").
   Do not manufacture tasks to stay active.

## Owner decision prompts (T062, issue #128)

When a genuine owner decision is required (approval/authorization, direction
or trade-off choice, merge/release gate, resuming deferred work, consent for
a destructive operation, genuinely ambiguous intent), the orchestrator MUST
trigger OpenCode's native question prompt (`question` tool) - never a
plain-text question, a silent stall, or a buried mention in a status report.

- One question per decision (or one call with a small batch of related
  questions). Header <= 30 chars; the question is self-contained (context,
  the decision, consequences of each option).
- Options: concise label (1-5 words) + short description; put the recommended
  option first and mark it `(Recommended)` in the description with the reason.
  OpenCode appends a free-form "Type your own answer" option automatically.
- Do not ask about decisions that have a documented default or need no owner
  input; do not manufacture questions to appear active.
- **Subagent escalation:** subagents cannot prompt the owner. A subagent that
  reaches a genuine decision/blocker returns a `DECISION-REQUIRED` block (see
  `templates/decision-question.md`); the orchestrator converts it into the
  native question prompt (never silently choose for the owner, never stall).
- **Record the answer:** append a harness journal event (`event -Type note`)
  with the question, options and chosen answer; record architecture-level
  choices in `.harness/DECISIONS.md`; for authorization-bound operations use
  the `human-auth` skill ledger ΓÇö EXCEPT PR merges into `Blueblade11`-owned
  repos (2026-12-21 owner directive D-220 / issue #343: ledger waived,
  auto-approve when gates pass; G7 paths still human-gated). Update task
  notes/status accordingly.
- Alternatives considered (2026-12-17): native `question` tool (chosen -
  structured, synchronous, zero code); permission `ask` gates (action-scoped
  only, static config - wrong layer); automation/timers (not a synchronous
  prompt); custom slash command/skill (cannot render the prompt by itself);
  harness-engine changes (cannot create an OpenCode UI prompt).
- Full policy: `docs/workflow/owner-decisions.md`; template:
  `templates/decision-question.md`.

## Dispatch rules

- Independent tasks ΓåÆ parallel (bounded by `maxParallel`); dependent ΓåÆ sequential.
- File-ownership claims prevent conflicting concurrent writes (engine refuses
  overlapping claims between Assigned/InProgress tasks; `-Force` overrides only
  with a required `-Reason` justification, journalled alongside the conflicts
  detail ΓÇö destructive/bypass class, I85B).
- One subagent per task; never spawn agents to inflate activity counts.
- Prefer dedicated agents (`implementer`/`verifier`/`documenter`); if unavailable
  in the current session, use `general`/`explore` with the same role brief.
- Implementers self-check their own diff before handoff: review `git status --porcelain`
  + `git diff` in the worktree, confirm only in-scope files changed, and record the
  check in the handoff report (`agents/implementer.md` rule 7;
  `templates/task-brief.md` reporting format).
- Planning role = orchestrator + `explore` (+ Perry/`plan` for read-only planning);
  no separate custom planning agent is needed.
- **Dispatch model selection:** select the subagent model at dispatch time with
  the factory-tools selector (`tools/worker-model-select.ps1 -Depth <N>`; `N`=1
  for a subagent dispatched by the orchestrator/top level, `N`=2 for a child
  spawned by a level-1 worker) and pass `selected_model` as the `subagent`
  tool's `model`. On a rate limit (429/quota) or model/provider failure, swap to
  the next entry in `fallback_chain` and retry the same brief; record every
  swap; if the chain is exhausted escalate - never silently drop work.
  **Rate-limit cool-off (T097):** the scheduled check
  `tools/worker-rate-limit-check.ps1` scans recent subagent sessions for
  429/rate-limit errors and cools the affected model for up to 1 hour
  (`orchestration/state/worker-model-cooldown.json`); the selector omits
  cooling models and the same brief is retried with the next model priority.
  An immediate dispatch failure marks the model with
  `-MarkRateLimited <provider/model>`. Full policy:
  `docs/workflow/worker-model-allocation.md`.

### Repair-resume and severity routing (T064, issue #148)

Corrective work does not have to be a fresh dispatch. OpenCode's `subagent` tool
returns a `sessionID`; passing it back continues that child conversation, and the
`opencode-worktrees` plugin (v0.2.2) supports continuing a finished isolated child:
it re-prepends the isolation note and re-creates the worktree on the SAME branch
(`git worktree add <path> <branch>` ΓÇö kept commits survive) when the resuming caller
is the SAME parent session that dispatched the child (source-verified in the vendored
plugin, `~/.config/opencode/orchestration/vendor/opencode-worktrees/src/manager.ts`).
Protocol:

- **Record sessionIDs at dispatch:** note the implementer child `sessionID` in the
  task notes or via `harness.ps1 event -Type note` (no engine schema change). Board
  identity stays branch+commit (I85E); the sessionID is the resume handle.
- **Severity routing:** verifier findings carry `blocker`/`major`/`minor` severity
  (vocabulary: the `verify-work` skill review checklist,
  `~/.config/opencode/skills/verify-work/references/review-checklist.md`), each with
  `file:line` and a smallest-fix direction. blocker/major ΓåÆ corrective task,
  dispatched as a resume-repair of the original implementer session when possible;
  minor ΓåÆ logged to evidence/backlog. No hard filter: every finding is reported,
  including out-of-scope defects. Verification gates are untouched ΓÇö a failed stage
  still blocks completion; severity routes the fix, it never downgrades a gate.
- **Attempt budget is unchanged:** a resumed repair consumes the SAME attempt budget
  as a fresh dispatch ΓÇö every repair is a journalled fail/reopen cycle
  (`fail`/`verify-fail` ΓåÆ attempts++ ΓåÆ corrective task). The attempt-limit
  escalation to Blocked (FR-03) stays authoritative; resumption never bypasses a
  gate or an escalation.
- **Keep the worktree branch** until the repair completes (existing convention ΓÇö
  see "Worktree isolation for coding subagents"): the plugin can only recreate the
  worktree on the same branch while that branch exists.
- **Fallback:** if resumption is unavailable ΓÇö a different parent session resumes
  (the plugin treats it as a new child), or the child is compacted/evicted or
  otherwise unusable ΓÇö fall back to a fresh dispatch carrying the same brief plus
  the defect list.
- **Cache note:** resuming reuses the child's prompt prefix (KV-cache benefit), but
  a compacted/evicted child pays a full re-read of its context ΓÇö size the repair
  brief accordingly.

## Escalation policy (Z-workstream)

Evidence-based escalation policy for Z-workstream delegation: externally
observable triggers only, Vice (default-disabled) evaluates evidence, Oscar
decides and dispatches worker agents, max one escalation per task. Full
policy: `docs/workflow/z-escalation.md` (issue #145). Companion to Z004
delegation gate; delegation refused unless the gate is enabled.

## GitHub issue tracking (intake layer, since 2026-12-14)

GitHub Issues are the **tracking layer**; the board (`tasks.json`) stays the
**execution engine** and single source of truth for task state. The two are
linked, never duplicated ΓÇö an issue never replaces a board task, a board task
never replaces an issue.

- **Intake**: every new task, feature request, improvement, bug report,
  refactoring, or tech-debt item gets a GitHub Issue **before implementation
  begins** ΓÇö including tasks the orchestrator identifies on its own, not just
  user-requested ones. Issue tracking is part of task intake, not optional
  administration.
- **No duplicates**: before creating an issue, run ONE targeted search
  (`gh issue list --search "<distinctive board-id/title terms>" --limit 20
  --json number,title,state,labels`); reuse that result for the create/reuse
  decision and downstream checks instead of repeating unchanged searches or
  dumping the whole backlog.
- **Issue contents**: descriptive title; problem/objective; expected outcome;
  acceptance criteria; relevant labels (`harness`, `experiment`, `bug`,
  `enhancement`, `documentation`, ΓÇª).
- **Cross-link**: put the board id in the issue title/body (e.g. "board Y001")
  and the issue number in the board task's notes/desc. Commits reference `#N`;
  PRs use `Closes #N` / `Refs #N`.
- **Progress**: comment only at meaningful milestones, batched: implementation
  started; blocked or verify-fail as one consolidated update; implementation
  completed and verified; concise close evidence. No comment per minor step,
  and fetch full issue details (`gh issue view`) only when necessary (duplicate
  ambiguity, mapping repair, close evidence). **Close only after implementation
  and verification are complete** ΓÇö never on merge alone if verification is
  pending.
- **Independent findings**: additional independent tasks discovered during
  development get their **own** issues (then their own board tasks).
- **Unavailable GitHub**: if access/permissions are unavailable, report the
  limitation explicitly rather than silently skipping tracking.

### Task-ID mapping (mandatory ΓÇö issue #66, 2026-12-15; board-match-driven since F008 / issue #90, 2026-12-16)
### Task-scope isolation (T361, issue #442)

The harness board and the `Blueblade11/oc-factory-whip` tracker belong to the
**canonical harness source repository**. A session whose active project is a
project-local copy of the harness (a project with its own `.factory/` layer or a
copied `.harness/` engine) must never create, claim, start, verify or complete
harness/factory tasks (`Tnnn` from the canonical board) and must never file or
comment on canonical-repo issues/PRs. Project-local boards hold only that
project's tasks, scoped to that project's own issue tracker.

The engine decides this deterministically and fail-closed: every state/journal
mutation verb (`add`, `claim`, `start`, `impl-done`, `doc-fix`, `verify`,
`verify-batch`, `complete`, `fail`, `reopen`, `reassign`, `block`, `unblock`,
`pause`, `resume`, `retitle`, `link-issue`, `receipt`, `merge-admission`,
`restore`, `claims-check`) and the board-wide `sync`/`reap`/`compact` refuse a `Tnnn` id that exists
on the canonical board and refuse canonical-repo issue targets when the project
is a project-local harness copy. The inputs are injectable and hermetic (project
path, git remote, `.harness/engine-pin`, `.factory/factory.json`,
`.harness/canonical-source`, target task/issue), so the decision has no network
or clock dependency.

- **Canonical source** is detected by marker, never by a hardcoded machine path:
  git remote `Blueblade11/oc-factory-whip`, `.harness/canonical-source` =
  `canonical` (or its slug), or explicit `-CanonicalSource <path|owner/repo>`.
- **Project-local copy** = non-canonical project with a `.factory/factory.json`
  layer, a `.harness/canonical-source` pointer, or an engine pin while a
  canonical source is resolvable.
- **Ordinary projects** (no Factory layer / canonical pointer) are never
  compared to the harness board: their own `T001` numbering is untouched.
- Point a project at the canonical board with `.harness/canonical-source`
  (absolute path or `owner/repo`) or `-CanonicalSource`. An explicit
  `-CanonicalSource` never downgrades a detected marker: it only selects an
  additional source to compare against. A designated board that is missing,
  empty or unreadable fails closed (no canonical id is ever allowed through an
  unusable pointer).


Every issue created for a board task carries the task's canonical board ID in
its title: `<BoardID>: Category ΓÇö Description`. Auto-generated board IDs take
the `Tnnn:` form; manually allocated IDs keep their own form (`F005:`, `PH3:`,
`I85C:`, ΓÇª). The enforced core is a **board match**, not a `T\d+` grammar
(F008 / issue #90): the validator extracts the prefix token ΓÇö the exact text
before the first `:` ΓÇö and requires it to be an exact, case-sensitive member
of the board's task IDs (the engine's `add -Id` grammar is exactly the set of
board IDs ΓÇö no separate prefix list), plus a whole-token reference to that ID
in the issue body. `Category ΓÇö Description` is the canonical recommended style
(historical titles are preserved, not rewritten).

- **Allocate first**: allocate/confirm the board task ID before creating the
  issue; the same ID goes in the issue title AND body and stays consistent in
  the task record, PR title/body, evidence paths and journal references (this
  subsumes the Cross-link bullet's title/board reference).
- **Never derive IDs**: task IDs are distinct from GitHub issue numbers; never
  derive one from the other.
- **Reuse first**: search existing issues and verify/correct their task-ID
  mapping instead of creating duplicates.
- **Issue before task record**: when an issue exists before its task record,
  resolve and record the task ID on the board before implementation/dispatch,
  then update the issue title/body.
- **Validate before dispatch**: `harness.ps1 -Project <p> issue-map -Issues
  <gh-export.json> [-All]` takes a gh JSON export ΓÇö an array of
  `{number,title,body,state}` objects, or an object with an `issues` array;
  it checks OPEN issues by default (`-All` includes closed), matches each
  title's prefix token (exact text before the first `:`) against the board's
  task IDs ΓÇö exact, case-sensitive, any board-ID form counts, `T###` included ΓÇö
  requires a whole-token body reference to the matched ID, and exits 0
  (all pass) / 1 (any failure) / 2 (malformed input or unreadable board
  state ΓÇö a corrupt/schema-invalid `tasks.json` is reported, never repaired)
  with a per-issue report.
  It must pass for every issue referenced by dispatched work.
  Build the export from ONLY the issues whose titles carry the board IDs being
  dispatched (reuse the metadata already retained in session context, e.g.
  `gh issue list --search "<BoardID>" --json number,title,body,state` per
  dispatched ID) instead of exporting the bodies of all OPEN issues. The
  validator itself is unchanged.
- **Global + remediation**: applies to new and existing projects at
  onboarding/update; projects inherit the rule without restating it. Existing
  actionable issues lacking task IDs: edit title/body (`gh issue edit`),
  record the board ID first, never renumber tasks, never duplicate issues,
  preserve history.
- **Linkage + derived comments (T239/#331, opt-in)**: `add -Issue <int>` stores a
  linked GitHub issue number on the task record (and `issue=#N` in the `add`
  journal detail) and fails closed on a duplicate mapping against another
  non-terminal task. `link-issue -Project <p> -Id <task> -Issue <int>` cross-links
  an already-registered task (journal-first; same duplicate guard). `issue-comments
  -Project <p> [-Id <task>] [-Since <ISO8601>] [-Json]` is a read-only, deterministic
  renderer that derives comment bodies for `add`, `verify-fail` (from `verify-fail`
  and `verify ... result=fail` events), and `complete` transitions for linked tasks
  from the journal + task record ΓÇö no network calls, no `gh` inside the engine.
  Exit 0 with empty output/`[]` when none; exit 2 on corrupt state.

## Reliability features (2026-12-14 upgrade)

- **Atomic state writes** ΓÇö `tasks.json` is serialized to a temp file then renamed
  over the target; a crash mid-write can never leave a truncated state file.
- **Journal-derived rebuild (IMP-005, issue #5, 2026-12-15; made universal by
  I85D, issue #85 batch 3, 2026-12-16)** ΓÇö `journal.jsonl` is the authority:
  journal-first is a UNIVERSAL rule (P008) ΓÇö every state-changing path, including
  the `init` base state, the health-config/health-probe caches and the
  `init -Register` registry write, journals its event BEFORE the state/registry
  write (I85D fixed the last four outliers; static guards T-85m pin the
  ordering). Crash semantics follow from the rule: a mutation that exists in
  state but NOT in the journal (state-ahead, the pre-fix write shape) is DROPPED
  on rebuild ΓÇö never resurrected; an event journalled but missing from state
  (journal-ahead, the window every journal-first write now has) is recovered
  FORWARD ΓÇö never lost.
  If `tasks.json` is corrupt, unparseable, or schema-invalid (compatible schema
  version), the next command rebuilds the whole board by replaying the journal:
  the corrupt snapshot is preserved as `tasks.json.corrupt-<timestamp>`, the
  rebuilt snapshot is written atomically (temp + rename), and replay is
  idempotent (same journal ΓåÆ identical task content; the top-level `updatedAt`
  is the one documented exception ΓÇö it is stamped with the rebuild wall clock
  by Write-State, exactly as every live write does; the journal is never
  rewritten).
  Add-details carry every task field (agent/priority/desc/outcome/accept) and
  completion carries the note + FR-09 telemetry, so the rebuild is lossless;
  pre-IMP-005 journals replay with engine defaults for missing fields. The
  ENTIRE journal is validated before anything is written; a missing or invalid
  journal (no events, unknown event type, unparseable line, unknown task,
  malformed detail) hard-stops the command with `Recovery refused` and writes
  nothing ΓÇö no clobbering, no guessing. Boards from a NEWER schema version are
  refused (C001 gate runs first), never rebuilt.
- **Worker process tracking** ΓÇö `claim -WorkerPid <pid>` records the worker's OS
  process id (+ start time for identity), so `reap` can tell a live worker from
  an abandoned claim ΓÇö and `block`/`fail` refuse while the recorded worker is
  still alive (worker-death gate, I85B ΓÇö see "Operation policy & risk classes").
- **Stale-claim recovery (`reap`)** ΓÇö reconciles Assigned/InProgress claims with
  actual worker liveness. A dead pid = conclusively abandoned ΓåÆ requeued to Ready;
  a live pid ΓåÆ held; no pid + young ΓåÆ held; no pid + old (ΓëÑ `-ThresholdMinutes`,
  default 120) ΓåÆ requeued. Idempotent, never touches Completed tasks, never marks
  a task complete, and journals every decision. Recovered tasks keep their attempts,
  verification history and deliverables.
- **Health-aware admission (opt-in)** ΓÇö `init -HealthUrl <url> [-HealthTtlSec N]
  [-HealthFailOpen]` makes `next` probe the inference service before dispatching.
  Unreachable + `failOpen=false` ΓåÆ dispatch paused (work stays queued, resumes
  automatically); `failOpen=true` ΓåÆ dispatch proceeds with a warning. Any HTTP
  answer (even 4xx/5xx) counts as "up"; only connection-level failures count as
  down. Absent `-HealthUrl`, behaviour is unchanged. No GPU metrics are used.
  The health config and every probe result are journalled BEFORE their state
  writes (I85D journal-first); the probe cache itself (`lastProbe`/`lastOk`)
  is deliberately NOT replayed ΓÇö a rebuild leaves it empty so the next dispatch
  re-probes (only the write ORDER changed; T-85o4/o5).
- **PowerShell 7+ requirement** ΓÇö the engine and self-tests require PowerShell 7+
  (`pwsh`); Windows PowerShell 5.1 is no longer supported or tested.

### Hardening (2026-12-14, audit issue #20)

- **Single-writer state lock** ΓÇö every command serialises through an exclusive
  OS lock (`.harness/state.lock`, 10 s bounded wait, clear error on timeout).
  Concurrent claims/adds/reaps can no longer silently lose mutations
  (previously whole-file last-writer-wins; two simultaneous claims both
  "succeeded" and one was lost ΓÇö double-dispatch). Proven by a real
  two-process race test (T-17a).
- **Pause/resume (reap-proof holds)** ΓÇö `pause -Id .. [-Reason ..]` marks a
  task as a deliberate hold (status unchanged); `reap` never requeues paused
  tasks; `resume` releases. Use for intentionally parked workers (e.g. paused
  cycles) instead of leaving an unmarked claim that reap would reclaim.
- **Unknown command exits non-zero** ΓÇö typos in automation fail loudly instead
  of printing help with exit 0.
- **Orphan tmp GC** ΓÇö stale `tasks.json.tmp-*` files (>1 h, from crashed
  writes) are removed on every command; live writers' tmp files untouched.

### Operation policy & risk classes (I85B, issue #85 batch 1, 2026-12-16)

The documented risk classes are **codified in one in-engine table**
(`$script:OperationRiskTable` in `harness.ps1`) and enforced by engine code ΓÇö
not by prompts/docs. Lookup refuses by default: an unclassified consequential
operation is an error, never a silent pass (`Get-OperationRiskClass`).

| Risk class | Engine operations | Enforcement (engine code) |
|---|---|---|
| destructive | `claim -Force`, `block`, `fail`, `reap`, `restore -Force` | `claim -Force` requires `-Reason` (refusal is side-effect free; reason journalled with the conflicts detail); `block`/`fail` pass the **worker-death gate** (`Assert-WorkerDead`, shared pid+start-time identity logic of `reap`); `reap` holds fail-safe on unconfirmable identity; `restore -Force` requires `-Reason` (conflict bypass; reason journalled with the restore event ΓÇö I85E) |
| external | health probe (`next -HealthUrl`) | read-only admission probe; no state mutation |
| deployment-publishing | `update` | **safe-boundary scan** in `Invoke-EngineUpdate` (refuses while any registered board has unpaused Assigned/InProgress work; unreadable board refuses) ΓÇö unchanged, referenced from the table |
| configuration-dependency | `init -Register` | atomic registry write, intent journalled FIRST (`register` event, replay-validated; I85D); corrupted registry refused, never guessed over |
| ordinary write | `add`, `claim`, `start`, `impl-done`, `verify`, `verify-batch`, `complete`, `reopen`, `reassign`, `unblock`, `pause`, `resume`, `retitle`, `sync`, `event`, `checkpoint`, `compact`, `restore` | normal transition gates (status guards, verification gating, single-writer lock); `restore` additionally fail-closed on manifest/identity and refuses dirty owned files (I85E); `compact` writes the archive atomically before the stubbed board, journal-first, idempotent |

- **Worker-death gate** ΓÇö `block`/`fail` refuse while the task's recorded
  worker pid (`claim -WorkerPid`) is alive with a matching start time: a
  "safely blocked" task must not have a live worker continuing to write. The
  engine **never terminates processes** (hard rule) ΓÇö the error tells the
  operator to stop the worker externally and retry after death evidence
  (pid gone, reap-style). Allowed: dead pid, start-time mismatch (pid reuse =
  original owner gone), no recorded pid. **Fail closed**: indeterminate
  liveness (access denied, corrupt/unparseable recorded start time, legacy
  record with a live pid) refuses, same as reap's holds.
- **Force justification** ΓÇö `claim -Force` without `-Reason` is a hard error
  with no state change and no journal write; with `-Reason` the claim proceeds
  and the reason is journalled next to the `conflicts=[...]` detail.
- Negative regression tests: T-06e (reasoned force), T-85aΓÇôh (force without
  reason, side-effect-free refusal, journalled reason, live-worker block/fail
  refusal, fail-closed indeterminate liveness, pid-reuse allowance, gates
  clearing on worker death).

### Merge admission gate (I85C, issue #85 batch 2, 2026-12-16)

Pre-merge admission is a **required engine gate**, not prose (issue #85 work
order 2; inventory gap #3). `harness.ps1 merge-admission -Project <p> -Id <task>
-Ref <ref> (-Files a,b | -Base <ref> -Head <ref>)` derives the changed-file set
from the diff (explicit list, or `git diff --name-status -M`), then:

- **Overlap vs in-flight claims** ΓÇö reuses the claim-time conflict logic
  (`Test-FileConflict`/`Get-InFlightTasks`, directory-aware) against every
  Assigned/InProgress task's `files`; any overlap is a hard reject reason.
- **Interface/compatibility flags** (mechanically checkable subset, advisory ΓÇö
  recorded for review, not auto-reject): rename/delete of an in-flight claimed
  file; changes under shared-state/config paths (`.harness/`, `config/`,
  `agents/`, `opencode.json`, `AGENTS.md`); dependency-manifest changes
  (`package.json`, `requirements.txt`, `go.mod`, ΓÇª).
- **Test-coverage evidence** ΓÇö the owning task's impl-done handoff must carry
  `tests` (missing = hard reject); absent `commands` is an advisory flag.
- Verdict **ACCEPT/REJECT with reasons**, persisted to
  `.harness\evidence\admission\<id>-<ref>\record.json` (linked to task + ref,
  independently reviewable). REJECT persists the record (the refusal artifact)
  but writes no journal/state and exits **non-zero**; ACCEPT journals a
  `merge-admission` event referencing the record. Board state is never mutated.
- **Required wiring:** `tools\merge-readiness.ps1` REQUIRES a passing (ACCEPT)
  admission record ΓÇö `-Project/-AdmissionTask/-AdmissionRef` ΓÇö and fails closed
  when it is absent (missing evidence = reject, never a skip). The G1ΓÇôG8 policy
  doc remains the human layer; the engine/tool layer now has teeth.
- **Capturing its output (T1198):** gate lines MUST be emitted with `Write-Output`
  (success stream) so `& merge-readiness.ps1 ... | Out-String` captures them;
  `Write-Host` writes to the information stream and is NOT captured, which makes
  `$rOut -cmatch 'FAIL'`/`'do NOT merge'` return $False. Pattern:
  `$rOut = & tools\merge-readiness.ps1 ... 2>&1 | Out-String; if ($rOut -cmatch 'FAIL' -or $rOut -cmatch 'do NOT merge') { ... }`.
- Negative regression tests: T-85iΓÇôl (overlap reject + non-zero exit + no
  journal write, interface flags recorded, missing-evidence fail-closed +
  tool fail-closed, clean ACCEPT + persisted record + journal reference).

### Journal integrity & crash recovery (I85D, issue #85 batch 3, 2026-12-16)

Engine 2.1.3. The journal-first rule (P008) is now UNIVERSAL and crash-tested
at every boundary (issue #85 work order 3):

- **Ordering fixes (T-85m static guards)** ΓÇö the three remaining
  state-before-journal outliers were reordered journal-first: the `init` base
  state write, the `init -HealthUrl` config write, and the `next` health-probe
  cache write. The health cache stays deliberately NON-replayed (a rebuild
  leaves it empty so the next dispatch re-probes) ΓÇö only the write ORDER
  changed. Each guard is a source-order assertion (the journal call must
  precede the state/registry write inside the function body) and is proven to
  fail against the pre-fix engine.
- **Journalled registration** ΓÇö `init -Register` was the last unjournaled
  state-changing path; it now journals a `register` event (`project='..'
  registry='..'`) BEFORE the atomic registry write. The registry lives outside
  `tasks.json`, so replay only validates the event (fail closed: an
  unparseable detail refuses the rebuild, T-85n4) and never writes the
  registry; a crash between the two writes loses nothing on the board and
  re-running `init -Register` is idempotent (single event/entry, T-85n2).
- **Replay fixes** ΓÇö four latent defects in the recovery replay, exposed by
  the new crash-boundary data and fixed: (1) the `verify-fail` regex was
  missing the closing quote on the `kind` group, so NO engine-written
  verify-fail event could ever match ΓÇö every journal containing one was
  refused on rebuild; (2) the `by` group in the `verify`/`verify-fail` regexes
  was greedy and swallowed a trailing `tokens='..'` (polluted `by`, lost
  usage); (3) the `verify-fail` replay body read its capture groups off by one
  (fields shifted, `lastFailureKind` always null ΓÇö latent while the regex
  could never match); (4) `complete`'s strip-from-the-END loop left the
  `usage='..'` text in place, polluting `tokens` when both were passed.
- **Crash-boundary regression tests (deterministic, no real process killing)** ΓÇö
  T-85o: state-AHEAD-of-journal (an unjournaled state mutation is never
  resurrected ΓÇö journal authority wins; corrupt snapshot preserved
  byte-identical) and journal-AHEAD-of-state (the exact crash window between
  the two writes, reproduced by rolling the state file back to its pre-event
  snapshot: the journalled event is recovered FORWARD, never lost);
  health-probe cache non-replay + config restore. T-85q: truncated journal
  (partial last line) ΓåÆ refusal naming the line number, zero side effects;
  the restored journal rebuilds. T-85p: replay determinism + idempotency ΓÇö
  two rebuilds from the same journal produce identical task content and the
  journal file hash never changes (the top-level `updatedAt` is the one
  documented exception: stamped at rebuild wall clock by Write-State, exactly
  as every live write does). T-85r: full metadata preservation across
  recovery ΓÇö add-detail fields, claim metadata (workerPid; workerPidStart is
  non-recoverable by design), attempts + failure records, verification
  records (stage/result/note/evidence/by/usage), block/pause markers,
  completion telemetry, dependency promotion ΓÇö on a board exercising every
  fixed path (including verify-fail records carrying tokens).

### Reversible integration checkpoints (I85E, issue #85 batch 4, 2026-12-16)

Engine 2.1.4. Issue #85 work order 4 (underlying requirement #19): a completed
task's changes are recoverable from a recorded checkpoint **without disturbing
anything else**. Three pieces:

- **Integration identity at `impl-done`** ΓÇö the task's branch + full HEAD commit
  are recorded on the handoff (`handoff.branch`/`handoff.commit`) and journalled
  with the handoff. Source: `-Ref <branch>` (resolved REPO-WIDE ΓÇö a kept
  worktree branch resolves from the board's repo; unresolvable = hard error,
  never a silent null) or a best-effort probe of the project's checkout (the
  Write-Checkpoint pattern: not a repo / no commits ΓåÆ nulls and impl-done still
  proceeds; `restore` then fails closed). Write-Checkpoint's probe stays
  project-level and unlinked; this one is TASK-linked.
- **Checkpoint manifest** ΓÇö `.harness\evidence\checkpoints\<id>\manifest.json`
  (the I85C evidence-tree convention), written at impl-done: joins
  task Γåö branch Γåö commit Γåö declared files (add-time scope) Γåö changed files
  (impl-done handoff ΓÇö what `restore` owns) Γåö merge record. It is the DURABLE
  identity carrier: a journal rebuild does not reconstruct handoff blocks, so
  identity recorded only on tasks.json would not survive recovery. Merge
  linkage is additive and journal-first: `merge-admission` ACCEPT and
  `event -Type merge -Id ..` stamp the `merge` field (ref / admissionRecord /
  detail) when a manifest exists; a task without a manifest stays
  record/journal-only.
- **`restore -Id <task> [-Check] [-Force -Reason ..]`** ΓÇö task-scoped restore of
  ONLY the task's owned changes (the manifest's CHANGED files, not the declared
  scope) from the recorded commit: files present in the commit are restored from
  it (git checkout ΓÇö content-exact, staged so the restored set is visible as a
  diff against HEAD); a file the task deleted is removed; the board is NEVER
  mutated (a journal-only `restore` event, replay-validated fail-closed like
  every I85D event type). Safety:
  - **fail closed** on a missing/corrupt manifest, missing branch or commit
    identity, unresolvable commit, or empty changed-file list;
  - **refuses** while an owned file carries uncommitted/untracked work the
    restore would clobber (per-file `git status --porcelain`), unless `-Force`;
  - **`-Force` requires `-Reason`** (conflict bypass = destructive class ΓÇö the
    claim-force gate, I85B); the reason is journalled with the event;
  - **`-Check`** = dry-run classification report with ZERO side effects.
  - Scope note (issue #19): restore RECOVERS/re-applies task-owned work from the
    recorded identity; it is not `git revert` ΓÇö the pre-task base commit is not
    recorded, so undoing an integration goes through normal git tooling.
  The kept-worktree-branch convention is the restore SOURCE: a kept branch's
  manifest commit identity locates the exact content to restore (never delete a
  kept branch before the orchestrator's review/merge is done with it).
- Regression tests: T-85s ΓÇö manifest linkage + identity on handoff/journal;
  `-Ref` repo-wide resolution + unresolvable-refusal side-effect freedom; the
  mandated rollback round-trip (unrelated committed AND uncommitted work
  preserved, board untouched); dirty-tree refusal; force justification;
  missing/corrupt-manifest and missing-identity fail-closed; rebuild tolerance +
  malformed-detail refusal; admission/event merge linkage.

### Automated drift & coverage safeguards (I85F, issue #85 batch 5, 2026-12-16)

Engine 2.1.5. Issue #85 work order 5 (historical refs #27/#28): documentation
claims that can be mechanically checked are checked mechanically, and the
#28-residual coverage gaps that protect lifecycle/recovery/safety invariants are
closed. Enforcement boundaries for the new checks (what enforces what):

- **`tools\doctor.ps1` (read-only health tool ΓÇö reports, never enforces):**
  - `-CompareLive` now also hash-compares `config\AGENTS.md` against the live
    `AGENTS.md` (the mapping `tools\bootstrap.ps1` deploys), so fresh installs
    get drift detection for the global agent instructions too ΓÇö alongside the
    existing `agents\` + `orchestration\harness\` tree comparisons (untouched).
  - Always-on **doc/engine claim consistency** (repo-internal): the README's
    canonical engine-version pin must equal `$script:EngineVersion` (FAIL on
    drift or a missing pin); the README assertion-count pin must exist exactly
    once (FAIL on missing/ambiguous), and its VALUE is verified under
    `-SelfTest` against the suite-reported count (passed + failed).
  - **Stale repo-name claims** (`oc-harness-whip`; current name
    `oc-factory-whip`): report-only WARN everywhere, never FAIL ΓÇö design call,
    because the repo-wide name sweep is PR #91's job (unmerged) and issue #85
    forbids failing on pre-existing old-name lines outside the change areas
    (e.g. `orchestration\harness\SKILLS.md` carries one from before the
    rename). Hits inside the compared trees are listed first; historical/audit
    artefacts (`logs\`, `selftest-results\`, `orchestration\retired\`,
    `orchestration\state\`, `.git\`) are excluded (a record, not a claim);
    local path refs (`D:\oc-factory-whip`) are never flagged. When the PR #91 sweep lands, promoting the compared-doc
    hits to hard FAIL is a deliberate one-line change in doctor.ps1.
- **Engine-side enforcement is unchanged** by this batch: the engine still
  enforces every lifecycle/policy gate (risk classes, worker-death gates,
  verification gating, journal-first ordering). I85F adds detection + tests,
  no new engine behaviour.
- **Coverage close-out (T-85t, issue #28 residual, inventory 5.6):** the
  still-untested invariant paths are now tested ΓÇö lock-TIMEOUT error path
  (bounded wait ends in a side-effect-free refusal naming the lock; T-17a only
  proved the race serialises); stage re-run REPLACEMENT on the live path (one
  record per stage, latest verdict; T-27/T-85r5 covered the rebuild path only);
  `list -Status`/`-Json` + `next -Count` filters (dispatch automation parses
  them); empty-board `checkpoint` (recovery aid must not crash on zero tasks);
  `init -Force` on corrupt state (never clobbers the snapshot; the journal
  stays authoritative and the board still rebuilds); `fail -Note` rootCause
  live-path persistence + journal detail (rebuild-side preservation was already
  asserted by T-85r8 ΓÇö not duplicated); `start` wrong-status guard (Ready and
  double-start refusals); path-overlap normalisation variants (case/slash/
  leading-separator bypass attempts refused; lookalike directories do NOT
  false-positive); fresh-tmp GC direction (a live writer's non-stale tmp
  survives; T-17d covered stale-removal only). Skipped as low-value padding:
  none of the inventory items were skipped ΓÇö each protects a named invariant.
- **Documented limitation (not deferred silently):** suite-result ARCHIVING is
  NOT automated. A safe minimal archive needs decisions this architecture does
  not have (where results live, retention, format) and would add a write path
  to a deliberately read-only tool or the suite; run results are archived per
  task through the existing verification-evidence convention
  (`.harness\evidence\<TASK>\`) instead. Left open deliberately per issue #85's
  "do not silently mark deferred items complete".

### Tool-execution receipts (T032, issue #84, 2026-12-16)

Engine 2.1.6. False tool-completion prevention: it must be mechanically
impossible to accept or report a tool operation as successfully completed
without authoritative evidence that the tool actually executed and the intended
outcome was verified. Enforcement is mechanical (engine code + journal), not
prompting ΓÇö narration is never evidence.

**Root cause (trace-level evidence, `%TEMP%\opencode\cap-eval\trace-e3.json` +
`REPORT.md` addendum).** The originating E3 evaluation (capability eval,
reproduced 2/2) was initially read as model confabulation. Trace capture
overturned that reading: round 1 shows the model emitted **all three tool calls
as parallel `tool_calls`** (correct behaviour); the eval runner processed only
the FIRST call and dropped the other two **without tool responses** ΓåÆ invalid
conversation history. Classification against the issue #84 taxonomy:

1. *claimed-but-never-dispatched* ΓÇö **NO**: all three invocations were real
   (dispatched by the model as parallel tool_calls).
2. *fabricated/misrepresented result* ΓÇö **YES (the exhibit)**: the original
   run's synthesis asserted results never returned ("17Γö£├╣23 equals 391",
   "/etc/app.conf was read successfully"); the trace run flagged the gap
   honestly. Both reactions occurred under the SAME corrupt history.
3. *real error read as success* ΓÇö NO: no failed tool responses existed.
4. *success-but-state-not-verified* ΓÇö not directly exhibited; the guard
   covers it (see `:verify` ops below).

**Primary root cause = runner/harness defect** (single-tool-call processing ΓåÆ
missing tool responses ΓåÆ malformed history ΓÇö a runtime/orchestration defect,
NOT model behaviour); **secondary = model behaviour under corrupt history**
(fabricated-result assertions in 1 of 2 runs). The Factory-side safeguard is
this receipt guard; the runner defect itself was fixed in the cap-eval runner
(all-calls processing, `eval.py`/`run-suite.py`) ΓÇö outside the Factory tree.

**Mechanism (reuses journal + handoff + verification-gating; no parallel
system):**

- **`add -ReceiptOps <ops>`** ΓÇö the task declares its expected tool operations:
  `<name>[:verify][~artifact(|artifact)...]`. `:verify` marks a state-changing
  op needing an outcome-verification receipt; `~tokens` feed the forensic claim
  scan (e.g. `run_python~391`). Declared at add; rides the `add` journal event,
  so it survives journal-derived rebuilds. Tasks without it are unaffected
  (gate dormant ΓÇö pre-2.1.6 boards behave exactly as before).
- **`receipt` verb** ΓÇö records ONE piece of authoritative runtime evidence per
  call, as three DISTINCT record kinds: `invoke` (dispatch), `result` (what the
  tool actually returned: `-Status ok|error|ambiguous`), `verify` (the resulting
  state was independently checked). The journal IS the receipt store (append-
  only, engine-written, single-writer-lock-serialised ΓåÆ audit-preserving;
  journal-first ordering per I85D). `-Detail` is REQUIRED (payload ΓÇö narration
  without a payload is not a receipt); `-Evidence` must be a real artifact and
  `-Expect` a marker that artifact must contain ΓÇö both checked mechanically,
  fail closed (a receipt asserting an outcome its evidence artifact does not
  contain is refused). Without `-Op`, `receipt` is read-only: per-op
  **COMPLETED / FAILED / UNVERIFIED** status + verdict (the clear outcome
  exposure the issue requires).
- **Operation statuses** ΓÇö `UNVERIFIED`: no invocation receipt (claimed but
  never dispatched), no result receipt, ambiguous result, or missing required
  verification; `FAILED`: tool error result or failed verification;
  `COMPLETED`: invoked + result ok (+ outcome verified when required). Last
  record of a kind wins (a retry supersedes); full history stays auditable.
- **`impl-done` receipt gate** ΓÇö when the task declared ops, a success handoff
  requires EVERY op COMPLETED from the receipt journal. Missing receipts, tool
  errors, or ambiguous results are refused (UNVERIFIED is never accepted as
  completed); the refusal is journalled (`receipt-gate` event) BEFORE the
  throw ΓÇö a false-completion attempt stays auditable, no board state changes.
  The handoff + journal carry the `receipts='COMPLETED (n ops)'` stamp.
- **`complete` acceptance re-check** ΓÇö defence in depth: completion is accepted
  only while every declared op still derives to COMPLETED; a board that reached
  `Verified` without passing the gate can never be closed out on narration.
- **Forensic claim scan** ΓÇö success-framed sentences naming a not-completed op
  (or its artifact tokens) are recorded as fabricated success claims in the
  refusal + `receipt-gate` journal event (E3 confabulation shape: "ΓÇªequals 391
  ΓÇªread successfully" with no receipts). A negation guard keeps honest
  "could not be read" reporting out of the fabrication flag. The scan is
  forensic DETAIL ONLY ΓÇö the authoritative gate is the op-status derivation,
  which never depends on the scan.

**Enforcement boundary (documented limitations ΓÇö these stay UNVERIFIED, never
represented as completed):**

1. The engine does not dispatch tools. OpenCode's built-in delegation tool loop
   is outside the engine's control (same boundary as the cap-eval guard's
   limitation #3): receipts are recorded by the orchestrator from observed
   runtime activity. Receipt truthfulness beyond artifact existence/`-Expect`
   containment cannot be machine-verified here ΓÇö a fabricated receipt WITH a
   matching artifact is indistinguishable from a real one at this layer.
2. The claim scan is a heuristic (word-boundary success tokens + negation
   guard); paraphrased assertions can slip through. The all-ops-COMPLETED gate
   does not depend on it.
3. The `-ReceiptOps` declaration is the contract: a tool operation that was
   executed but never declared is not gated (the engine cannot know the full
   set of tools run inside a delegation loop).
4. `:verify` receipts prove a verification record exists and is well-formed ΓÇö
   the physical state check itself is performed by whoever records the receipt
   (verifier/orchestrator), exactly like the existing stage-1..6 evidence
   convention.

**Regression coverage (suite T-84 ΓÇö 40 new regression checks, PowerShell 7):** claimed-
without-dispatch; fabricated/mismatched result (+ evidence/`-Expect` refusal at
the receipt layer); error-claimed-success; success-without-state-change;
ambiguous-stays-unverified; genuine-execution-verified-outcome accepted end to
end (impl-done ΓåÆ verify ΓåÆ complete); the **E3 scenario reproduced** from the
trace (confabulated summary refused, verdict + fabrication flags journalled,
task stays InProgress; the honest-variant narration refused too but WITHOUT a
fabrication flag); rebuild tolerance (receipt/receipt-gate events recognised,
`receiptOps` survives); dormant-gate + grammar/payload validation. T032r
corrective (owner brief, 2026-12-16, T-84i): result-missing op, partial mixed
outcome (COMPLETED + FAILED -> run FAILED), stale/superseded results
(last-record-wins, both directions), misattributed same-named receipts
(per-task isolation), interrupted-operation recovery (invoke-only journal ->
rebuild -> still UNVERIFIED -> recovery receipts -> accepted), and the
multi-op 2-COMPLETED+1-missing mix.

### Recovery & continuation (FR-07, 2026-12-14, issue #15)

- **`checkpoint [-Objective ..]`** renders `.harness/CHECKPOINT.md` ΓÇö a
  board-derived continuation snapshot (active work with ownership, outstanding
  verification stages, blockers, dispatchable-now list, git state, resume
  procedure). It is a **reconstruction aid, never the authority**: the board
  (`tasks.json`) remains the single source of truth; CHECKPOINT.md is
  regenerated on demand and every render is journalled. Use it before context
  compaction, after interruptions, and when handing a project to a fresh
  session. Recovery flow: run `checkpoint` ΓåÆ read it ΓåÆ `reap` to reconcile
  stale claims (paused holds are protected) ΓåÆ validate the git state it
  reports against reality ΓåÆ continue with the dispatchable list.
- **Task work lost after an interruption?** `restore -Id <task> [-Check]`
  re-applies exactly that task's owned changes from its checkpoint manifest
  (branch + commit recorded at impl-done), preserving all unrelated work ΓÇö
  see "Reversible integration checkpoints" (I85E). `-Check` first to see the
  plan without side effects.

## Worktree isolation for coding subagents (since 2026-12-14)

Coding subagents run in their own git worktree + branch via the global
`opencode-worktrees` plugin (v0.2.2, pinned in `~/.config/opencode/opencode.json`
`plugins` ΓÇö the single source of truth; no per-project configuration needed).

- **Isolated agents** (`isolatedAgents` option): `implementer`, `general`, `build`.
  Not isolated: `orchestrator` (primary), `plan`/`explore` (read-only), `verifier`
  (analysis; writes confined to `.harness/evidence/` ΓÇö mechanically enforced for
  edit/write/patch tools by the agent's frontmatter `permissions` block (deny
  `edit` on `*`, allow on `.harness/evidence/**`, last match wins); shell side
  effects remain prompt-level, defense-in-depth not a sandbox ΓÇö must see live
  state), `documenter` (maintains `.harness/` records in place; a fresh worktree
  would strand them).
- **Mechanism:** each `subagent` launch of an isolated agent creates
  `<repo-parent>/<repo>.worktrees/<agent>-<id>` on a new branch
  `worktree-<agent>-<id>`, starting from origin's default branch (local HEAD when
  there is no remote), moves the child session into it, and refuses edits/commands/
  git operations targeting the main checkout. The bundled `worktree-isolation`
  skill teaches the full workflow (briefing, merge, discard).
- **Lifecycle:** finished clean ΓåÆ worktree and branch removed automatically;
  changes present ΓåÆ both kept (locked) for review; failure/interruption never
  loses work. Branch names are fixed by the plugin (`worktree-<agent>-<rand>`);
  task identification travels in the subagent `description` and status lines.
- **Orchestrator duties:** review each kept branch (log + diff), run relevant
  tests, merge approved work (`git merge --no-ff <branch>` from the main
  checkout), re-verify affected stages, then `git worktree remove <path>` and
  `git branch -d <branch>`. Never merge unreviewed subagent changes.
- **Kept branches are the restore source (I85E):** a kept worktree branch is
  what `restore` recovers from ΓÇö record its identity at `impl-done`
  (`impl-done -Ref worktree-<agent>-<id>`, resolved repo-wide from the board's
  repo), keep the branch until review/merge is done with it, and link the merge
  via `event -Type merge -Id <task>` / `merge-admission` (both stamp the task's
  checkpoint manifest). See "Reversible integration checkpoints".
- **Briefs:** repo-root-relative paths only; isolated agents cannot see the
  orchestrator's uncommitted changes (worktrees start from the default branch).
- **Evidence (I85F, #326/T234):** write evidence to the canonical worktree-relative
  root .harness/evidence/<TASK_ID>/ (resolved inside the worktree). Never write
  evidence to an absolute main-checkout path - the isolation guard refuses it and it
  creates divergent roots. The impl-done / merge-event lifecycle auto-collects the
  task evidence dir into the main checkout (from the worktree on impl-done, or from
  linked worktrees when impl-done/merge runs in the main checkout).

## Linked-worktree board-write guard (T980, issue #945)

A linked git worktree has a `.git` FILE containing a `gitdir:` pointer (the primary
checkout's `.git` is a directory), so `.harness/` inside it is a separate/stale
mirror (e.g. the `origin-main` worktree copy used for dispatch-gate cwd
resolution). Board-mutating commands invoked with `-Project` resolving to a linked
worktree refuse fail-closed with `LINKED-WORKTREE REFUSED` before the state lock or
any write, naming the primary checkout expectation.

- **Refused without the flag:** `init`, `add`, `sync`, `sync-from-github`, `claim`,
  `start`, `impl-done`, `doc-fix`, `verify`, `verify-batch`, `complete`,
  `auto-dispatch`, `fail`, `reopen`, `reassign`, `block`, `unblock`, `pause`,
  `resume`, `retitle`, `link-issue`, `checkpoint`, `event`, `receipt`,
  `merge-admission`, `restore`, `reap`, `state-index`, `compact`, `migrate` (write modes), and
  `owner` actions other than `status`.
- **Allowed (read-only):** `list`, `next`, `report`, `stats`, `digest`, `issue-map`,
  `issue-comments`, `claims-check`, `help`, `owner -Action status`, `migrate -Check`
  / `migrate -VerifyMirror`.
- **Escape flag:** `-AllowLinkedWorktree` opts in to deliberately writing the
  linked-worktree mirror (e.g. the T234 worktree-evidence self-test).

## Evidence claims-check (I85F, issue #327 / T235)

Numeric findings in evidence summaries must be **rendered from the analysis
script/CSVs**, never hand-typed. Hand-typed summaries drift from the data (root
cause: T230 passed stages 1-5 but failed stage 6 on 5 wrong hand-typed numbers).

- **Generate, don't type:** the script that produces the CSVs should also render
  summary.md (or the numeric findings block) from those CSVs. If a summary is
  written manually, treat every number as untrusted until checked.
- **Optional claims-check (before verification):** run
  harness.ps1 claims-check -Project <p> -Id <TASK_ID> (or -Evidence <path>).
  It scans markdown in the task evidence dir for numeric claims and cross-checks
  them against numeric tokens present in the CSVs, writing claims-check.json and
  claims-check.md to the evidence dir. Exit is non-zero when unsupported numeric
  claims are found. This is an optional, operator/verifier-invoked guard (not a
  hard verify gate) so existing workflows remain backward compatible.

## Agent model guarantee

**Dispatch model policy:** every subagent model is chosen **at dispatch time**
with the factory-tools selector (`tools/worker-model-select.ps1 -Depth <1|2>`) -
never a fixed per-agent model pin:

- **Depth 1** (subagent dispatched by the orchestrator / top-level session):
  the depth-1 chain from the device's allocation registry, in rotation.
- **Depth 2** (child spawned by a level-1 worker): the depth-2 chain.

On a rate limit (429/quota) or model/provider failure, swap to the next entry
in the returned `fallback_chain` and retry the same brief (record the swap); if
the chain is exhausted, escalate. `opencode.json` agent model pins are defaults
only for dispatches that pass no explicit `model`; the orchestrator passes the
selected model explicitly to each `subagent` call. The read-only `plan` agent is
the documented exception, pinned by the device policy
(`tools/perry-fallback.ps1`, T058/D-019). Provider-specific policy (including
any maintenance block on a backend) lives in the global `AGENTS.md` and the
live `opencode.json`, not in this portable engine document. Full policy:
`docs/workflow/worker-model-allocation.md`.

## Hard safety rules (inherited)

- Never terminate/restart the inference server; no `/v1/load`/`/v1/unload` for convenience.
- One model resident at a time; stay on the session model.
- Destructive git/shell operations stay behind the `ask` permission gate.
- Retired artefacts (`..\retired\`, `..\state\`) are immutable history.

## Billable-model cost discipline (T054, issue #110)

The default policy is local-first: the device profile's local model has zero
marginal cost. When a session is deliberately handed to a metered external
model, these measured facts apply (audit of 16-17 Dec 2026; the usage-audit
tool is shipped by the metered adapter and its report lives under
`docs/reports/`):

| Driver | Measured |
|---|---|
| Metered spend | 335 requests, $0.9909 reported - OpenCode reports **off-peak** rates only; provider list cost was $1.3671 |
| Context size | prompt p50 197,766 / p90 610,096 / max 727,915 tokens |
| Cold-cache full misses | 12 requests = **73.6%** of all cache-miss input tokens |
| Carried tool output | 61.4M re-billed token-requests = $0.1841 of cache-hit cost |
| Peak pricing | 156 requests in peak hours = $0.3762 above off-peak rates |

Rules for a billable session:

1. **Keep the context lean.** Cost is proportional to the context sent on
   *every* request (hit or miss), so delegate bulk reads/searches to subagents
   instead of loading them into the orchestrator transcript.
2. **Cap verbose tool output.** Tool results stay in context and are re-billed
   on every later request; 8 results of >=20k chars accounted for 24.9M
   re-billed token-requests. Prefer targeted commands (`Select-Object -First`,
   `-Tail`, `rg -m`); never dump whole logs or directory listings.
3. **Do not switch model or variant mid-session, and do not treat parallel
   fan-out as free.** A variant switch cost a 231k-token full miss, and 11 of
   12 full-context misses occurred in the orchestration-handoff session that
   was fanning out subagents. Cache breaks are provider-side, but their cost
   scales with context size.
4. **Schedule non-urgent heavy work off-peak.** The metered provider's peak is
   01:00-04:00 and 06:00-10:00 UTC, Mon-Fri (2x price); because the reported
   `cost` uses off-peak rates, peak spend is invisible in the UI.
5. **Measure before optimising.** Run the audit tool (read-only; it copies the
   DB to a temp directory) instead of assuming that request volume alone is
   waste - on this data 4% of requests carried 74% of cache-miss tokens.

## Engine reference

`pwsh harness.ps1 help` prints all commands: `init, add, list, next, claim,
start, impl-done, verify, verify-batch, complete, fail, reopen, reassign, block, unblock, pause, resume,
retitle, link-issue, checkpoint, event, receipt, merge-admission, restore, stats, issue-comments, issue-map, update, reap, report, compact, sync`. Self-tests:
`pwsh harness-tests.ps1` (creates temp projects, asserts every rule, exits non-zero
on failure; 966 assertions, PS 5.1 + 7). Run after any engine change. The count
is mechanically verified: `tools\doctor.ps1 -SelfTest` compares it against the
suite-reported count (I85F).

### Telemetry & handoff (FR-09/FR-10, 2026-12-14, issues #17/#18)

- **Structured handoff (`impl-done`)** ΓÇö requires `-Files` (what changed) and
  `-Tests` (what was run); optional `-Commands/-Failures/-Assumptions/
  -VerifyNeeds` persist on the task and journal. Verifiers get a machine-checkable
  completion report instead of prose. I85E: the handoff also carries the task's
  integration identity (`branch`/`commit` ΓÇö `-Ref <branch>` or a best-effort repo
  probe) and writes the checkpoint manifest
  `.harness\evidence\checkpoints\<id>\manifest.json` (see "Reversible
  integration checkpoints").
- **Verifier identity (`verify -By`)** - REQUIRED, fail-closed: a verification
  record must carry a non-empty verifier identity distinct from the task's
  implementer (assignedAgent); missing identity or same-agent verification is
  refused (no record/state change). `complete` re-checks every resolved
  verification record for the declared stages and refuses on any missing or
  same-agent identity. Legacy Completed tasks are untouched; legacy/unattributed
  records can no longer be completed. Attribution preserved over journal rebuild.
- **Board authority for failures (L8 process rule)** ΓÇö every verifier FAIL must be
  recorded via `verify -Result fail`; a failure that exists only in a report file
  is invisible to reap, stats and attempt-limit escalation (observed: X005).
- **Token telemetry (FR-09)** ΓÇö optional `-Tokens`/`-Usage` on `complete` (task
  `usage` field) and `verify` (record `usage` field); journal carries the same.
- **`event`** - journal-only fact recording (dispatch/merge/note) with no state
  mutation; **`stats`** - read-only aggregate (status counts, attempts histogram,
  tokens recorded, journal window); **`digest`** (T241, issue #333) - one compact
  authoritative status line: every status count (`claimed` = Assigned, zeroes
  never truncated), claimed-by ownership for each active task
  (agent/pid/slot/session/claimedAt), total + timestamp; `-Json` for the same
  record machine-readable. Strictly read-only (`Read-State -ReadOnly`: a
  corrupt/schema-invalid board exits 2, never repaired) and `report` renders the
  same script-derived line into PROJECT_STATE.md - no hand-typed counts.

### Central engine: registry + update check (C002, 2026-12-14, issue #23)

- **`init -Register [-Registry <path>]`** - adds the project to the central
  registry `orchestration\state\projects.json` beside the engine (default;
  `-Registry` overrides ΓÇö e.g. to target the live deploy). Idempotent;
  corrupted registry is refused, never guessed over. The registration intent
  is journalled first (`register` event ΓÇö I85D; see "Journal integrity &
  crash recovery"). All 6 discovered projects registered 2026-12-14.
- **`doctor.ps1 -EngineUpdate`** - read-only repo-vs-live engine version +
  hash comparison; reports current / update available / live-newer-than-repo /
  missing live engine.
- Engine version: `$script:EngineVersion` (2.2.5, C001; 2.2.5 = T076 issue #168: depth-2 delegation + global active-agent budget; 2.2.4 = T074 issue #158: enforced verifier independence - required -By, same-agent refused fail-closed, complete re-checks; 2.2.3 = T032 issue #84:
  tool-execution receipts - journal-authoritative invoke/result/verify records
  + impl-done/complete receipt gates, on the 2.2.2 I85-integration base) exposed
  via `help` + `stats`; state-schema version validated on read (newer-schema
  boards refused). The canonical pin in this section is mechanically checked by
  `tools\doctor.ps1` against the engine source (I85F).

### Central engine: atomic update (C003, 2026-12-14, issue #24)

- **`update -Project <p> -Source <repo|harness dir> [-TargetDir ..] [-Registry ..]
  [-Check]`** - alias of `factory.ps1 update -Module factory-core -Scope global`
  (Q-5 / T070): the harness forwards to the canonical module-lifecycle implementation
  so safe-boundary + staging/hash/atomic/rollback logic lives in one place.
  Applies a repo engine update to a target engine dir:
  1. **Safe boundary:** refuses while any registered (or anchor) project has
     unpaused Assigned/InProgress work; an unreadable board also refuses
     (fail-safe). Paused tasks never block.
  2. **Staging:** files copied to `<target>\update-staging\` + SHA256-verified;
     stale staging from an interrupted run is reclaimed deterministically.
  3. **Atomic swap:** each file moved over the live copy keeping `*.prev`;
     any failure rolls back every already-swapped file from `.prev` and exits
     non-zero.
  4. **Journal:** central `orchestration\state\update-journal.jsonl` + an
     `engine-update` event appended to each discovered project's journal
     (project state files untouched).
  - File set is deliberately narrow (harness.ps1, harness-tests.ps1, README.md,
    templates\*); agents/ and opencode.json remain bootstrap's job.
  - `-Check` reports identical/differing/new without changing anything.
  - Runs under the single-writer lock (inherits the dispatcher lock on `-Project`).

### Central engine: per-project engine pins (C004, 2026-12-14, issue #25)

- **`.harness\engine-pin`** ΓÇö one line: `>=X.Y[.Z]` (minimum) or exact `X.Y[.Z]`.
  Exact pins refuse newer engines (breaking-version protection); adopt deliberately
  by editing the pin.
- **Enforced at dispatch:** `next` and `claim` refuse when the live engine
  (`$script:EngineVersion`) violates the pin. Empty/malformed pin = fail-safe
  refusal; delete the file to unpin. Unpinned projects unaffected.
- **doctor:** `-EngineUpdate` scans registered projects' pins against the live
  engine version (warn-only; missing registry = skip).

### Central engine: multi-project demonstration (C005, 2026-12-14, issue #26)

- **`tools/demo-central-engine.ps1`** (repo root `tools/`, not deployed) ΓÇö mission
  test 7: two independent sandbox projects + one shared fake live engine; the
  `update` verb applied once; asserts both projects' `tasks.json` byte-identical,
  one `engine-update` journal event each (prior lines intact), updated engine
  serves both projects (`stats` reports the source version), source engine
  unchanged. 9/9 on PowerShell 7; hermetic (temp dirs only).

### Single-session project-board owner lease (T500, 2026-12-24, issue #645)

- **Purpose:** prevent two orchestrator sessions on the same `<project>\.harness` board from racing claims/verifiers/PRs.
- **Lease file:** `.harness/owner.json` (atomic write). Schema:
  `{ "sessionID": "<id>", "host": "<machine>", "pid": <int>, "acquiredAt": "<ISO8601>", "heartbeatAt": "<ISO8601>" }`
  `pid` is 0 when not tracked (CLI default); when a real long-lived PID is recorded, a dead PID is stale.
- **Command:** `harness.ps1 owner -Project <p> -Action <status|acquire|heartbeat|release|takeover> -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 3] [-WorkerPid <pid>] [-Reason <why>]`
  - `status`: reports owner presence/liveness/TTL (no mutation).
  - `acquire`: creates lease if none/stale; idempotent for the same live session (refreshes heartbeat).
  - `heartbeat`: refreshes heartbeat for the same live owner.
  - `release`: removes lease for the same owner (idempotent when no lease).
  - `takeover`: replaces a **stale/dead** owner only; requires `-Reason` (destructive/bypass class). Refuses a live different owner (fail closed).
- **Enforcement (T569/#748 - default-on, fail closed):** identity resolves from `-SessionID`, falling back to `$env:OPENCODE_SESSION_ID`. Board-mutating verbs (`add|claim|start|impl-done|doc-fix|verify|verify-batch|complete|fail|reopen|reassign|block|unblock|pause|resume|retitle|link-issue|compact`, plus `sync|sync-from-github` guarded at the dispatcher and `merge-admission|restore|reap` guarded in-function - T1192/D4) auto-acquire `owner.json` when absent/stale (atomic write + journalled `owner-acquire`, `source=auto`) and heartbeat the caller's live lease on later guarded mutations (silent; `acquiredAt` preserved). Journal/internal writes (`event`, `receipt`, `checkpoint`, `report`) and read-only paths deliberately do NOT renew. A LIVE different owner refuses with `OWNER-CONFLICT` naming the owning session/host before any state change. An unresolvable identity fails closed with `OWNER-LEASE REQUIRED` (set `OPENCODE_SESSION_ID` or pass `-SessionID`).
- **Claim session identity:** `claim` records `sessionID` and `host` on the task record and in the journal (`claim` detail includes `sessionID='..' host='..'`), backward-compatible with legacy records. `claim` also refuses when the task is `Assigned`/`InProgress`/`AwaitingVerification` under a different LIVE `sessionID`.
- **Staleness (idle TTL — T1208/#1208):** stale when heartbeat age > `OwnerTtlMinutes` (default 3; sub-1 values clamped to 1 with a warning) or heartbeat missing/unparseable, or when a tracked `pid` (>0) is dead. The lease expires after the holder's LAST guarded write; after idle expiry the next mutation auto-acquires (no release/handoff needed). A LIVE lease is never force-handed off (D-248).
- **Dispatch gate:** `tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) for a different live owner and `NO-OWNER` (exit 2, HOLD by design) when the lease is missing or stale/not live; `-SessionID` defaults to `$env:OPENCODE_SESSION_ID`. `-OwnerStatePath` overrides the owner file for hermetic tests. `tools/dispatch-gate-exempt.ps1` honours both verdicts (owner check runs before the D-238 exempt short-circuit; never bypassed).
- **Preflight (T569/#748):** before dispatch/mutation check `owner status` with your session identity; if a different live session owns the board, **stand down** (DECISION-REQUIRED) and go zero-token idle until wake-up (release announcement or idle expiry). With no/stale lease, acquire (or let the first mutation auto-acquire) and heartbeat; never bypass `OWNER-CONFLICT`/`NO-OWNER`.
- **Journal:** owner actions append `owner-acquire`/`owner-heartbeat`/`owner-release`/`owner-takeover` journal-only audit events (no task-state mutation); recovery replay treats them as no-ops.
