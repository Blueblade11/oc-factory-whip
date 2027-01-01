# Hung-worker scanner (`tools/hung-worker-scanner.ps1`)

Task T406, issue [#498](https://github.com/Blueblade11/oc-factory-whip/issues/498);
contract for T403 / [#495](https://github.com/Blueblade11/oc-factory-whip/issues/495)
and T396 / [#488](https://github.com/Blueblade11/oc-factory-whip/issues/488).
Canonical implementation:
`modules/factory-tools/tools/hung-worker-scanner.ps1` (installed by the
`factory-tools` manifest as `tools/hung-worker-scanner.ps1`, no shim), with
hermetic tests in `hung-worker-scanner-tests.ps1` and evidence in
`.harness/evidence/T403/{report.md,sample-report.json,sample-summary.txt}`.
Compatible with Windows PowerShell 5.1 and PowerShell 7.

## Contract and safety boundary

The scanner is **report-only**. It reads `.harness/tasks.json` (board claims),
`orchestration/state/agent-budget.json` (slot leases) and `.harness/journal.jsonl`
(lifecycle events), correlates them, and emits a deterministic JSON report or a
text summary. It never terminates a process, never interrupts an OpenCode
session, never calls `harness.ps1 reap` or `agent-budget.ps1`, and never mutates
the board, budget ledger, journal or cooldown state. The only write path is an
explicitly requested `-ReportPath` (UTF-8 without BOM). Every report declares
`mode="report-only"` and asserts the boundary in `boundary`: `report_only=true`,
`board_mutation=false`, `budget_mutation=false`, `journal_mutation=false`,
`session_interrupt=false`, `process_termination=false`.

Missing or corrupt inputs never throw: `inputs.<name>` records `present`,
`readable` and `error`, `summary.input_errors` lists them, `verdict` becomes
`input-error`, and the scan still reports what it could read (fail-safe, never a
silent green). Journal lines that fail to parse or lack a valid `at` are counted
in `inputs.journal.bad_lines` and skipped.

## Signals

Thresholds are policy defaults, recorded in `settings`:
`-AssignedStaleMinutes 60`, `-InProgressStaleMinutes 180`,
`-JournalStaleMinutes 120`. Claim age uses `claimedAt`, falling back to
`updatedAt` (`age_reference`); `Assigned` and `InProgress` are the active
statuses. A task is a deliberate hold when `paused=true` or `status="Paused"`:
`task-paused` is always `info` and excludes the task from hung age heuristics.

| Group | Finding codes | Meaning |
|---|---|---|
| Board | `board-duplicate-task-id` (critical), `board-task-missing-id`, `board-unknown-status` | Task-id or status integrity defects. |
| Claim age | `task-stale-claim` (warning; critical past 2x threshold), `task-missing-claim-time`, `task-claim-time-future` | Active claim older than its status threshold, missing reference time, or future timestamp (clock skew / tampered state). |
| Worker PID | `task-no-worker-pid` (info while young, warning when stale) | Active task has no positive `workerPid`. |
| Board Γåö budget | `task-slot-unlinked`, `task-slot-missing`, `task-slot-mismatch` (critical) | Board `agentSlot` absent, missing from the ledger, or owned by another task. |
| Per-task journal | `task-no-journal`, `task-journal-stale` | No journal event for the task, or last event older than the journal threshold. |
| Budget slots | `budget-slot-lease-expired` (warning for active non-held task, else info), `budget-slot-lease-invalid`, `budget-slot-orphan-task`, `budget-slot-no-task`, `budget-slot-task-not-active`, `budget-duplicate-top-level-slot`, `budget-slot-parent-missing`, `budget-slot-parent-not-top-level`, `budget-slot-kind-invalid`, `budget-slot-owner-missing` | Lease expiry/invalidity, orphan or duplicate slots, child/parent defects. Child slots may legitimately share a task; duplicate *top-level* slots are flagged. |
| Journal-wide | `journal-empty`, `journal-stale-with-active-tasks` (warning), `journal-idle` (info) | Overall journal age relative to active task count. |
| Process snapshot (opt-in) | `task-worker-pid-dead`, `task-worker-pid-reused` (critical), `task-worker-pid-identity-unknown`, `task-worker-alive-stale` | Live PID liveness and start-time identity (`workerPidStart`); a single `Get-Process` snapshot per run is reused for all lookups (T489). |

## Confidence levels

- `deterministic`: derived solely from the three persisted state files (ages,
  lease expiry, slot links, journal gaps, count integrity).
- `heuristic`: produced only by `-IncludeProcessSnapshot` (dead / reused / unknown
  / alive-but-stale PID identity). A suspect is labelled `heuristic` if any of
  its non-info findings is heuristic; otherwise `deterministic`.

A claim's age is arithmetic on persisted state, but **does not prove hung-ness**:
a long-running legitimate task looks identical to a stuck one without PID
evidence. Even a live, start-time-verified PID past threshold is only
"likely hung or long-running", not proof of deadlock. A dead or reused PID
proves the recorded worker process is gone, not that the current task is
abandoned. Confidence labels describe the observation, not a kill verdict.

## Suspects, verdicts and exit codes

An active `Assigned`/`InProgress` task becomes a suspect when it has any
critical finding, any single *strong* warning (`task-stale-claim`,
`task-no-worker-pid`, `budget-slot-lease-expired`,
`budget-duplicate-top-level-slot`, `task-worker-pid-dead`,
`task-worker-pid-reused`, `task-worker-alive-stale`, `task-slot-mismatch`,
`task-slot-missing`), or at least two warnings. `summary.suspects` lists task
ids; `suspects[]` carries `{task, severity, confidence, reasons[]}` and
`tasks[].suspect` mirrors the flag.

| `summary.verdict` | Exit code | Condition |
|---|---|---|
| `ok` | `0` | No findings above `info`. |
| `suspected-hung` or `attention` | `1` | At least one suspect, or any warning/critical finding without input errors. |
| `input-error` | `2` | One or more required inputs missing/unreadable/malformed. |

## JSON schema (`-Json`, `schema: 1`)

Top-level keys: `schema`, `tool` (`"hung-worker-scanner"`), `mode`, `as_of`
(ISO-8601 UTC; fixed by `-Now`), `settings`, `inputs`, `summary`, `suspects`,
`findings`, `tasks`, `budget_slots`, `boundary`.

- `inputs`: `tasks`, `budget`, `journal` ΓÇö each with `path`, `present`,
  `readable`, `error`; plus `records` for tasks/budget and `events`, `bad_lines`,
  `last_event_at`, `last_event_cmd`, `last_event_task` for journal.
- `summary`: `verdict`, `active_tasks`, `paused_active_tasks`, `budget_slots`,
  `expired_budget_slots`, `orphan_budget_slots`, `findings`, `by_severity`
  (`info`/`warning`/`critical`), `by_confidence` (`deterministic`/`heuristic`),
  `suspects` (task ids), `input_errors`.
- `findings[]`: `code`, `severity`, `confidence`, `subject`, `task`, `slot`,
  `message`, `evidence` (code-specific key/value map).
- `tasks[]`: `id`, `status`, `paused`, `agent`, `slot`, `worker_pid`,
  `claimed_at`, `age_reference`, `age_minutes`, `journal_last_at`,
  `journal_age_minutes`, `suspect`.
- `budget_slots[]`: `slot_id`, `kind`, `task`, `owner`, `parent_slot`,
  `acquired_at`, `lease_expires_at`, `lease_remaining_minutes`,
  `lease_expired`, `task_on_board`, `task_status`.

Text summary sections: `## Inputs`, `## Summary`, `## Suspects`, `## Findings`,
`## Boundary`. All ordering is ordinal so identical inputs produce identical
output on any host culture.

## Usage

```powershell
# Text summary for the current project (report-only)
pwsh tools/hung-worker-scanner.ps1 -ProjectPath D:\oc-factory-whip

# Machine-readable report saved for evidence
pwsh tools/hung-worker-scanner.ps1 -HarnessDir .\.harness -Json `
    -BudgetPath .\orchestration\state\agent-budget.json `
    -ReportPath .\logs\hung-worker-report.json

# Deterministic rehearsal on fixtures (no live PIDs)
pwsh tools/hung-worker-scanner.ps1 -TasksPath .\fixture\tasks.json `
    -JournalPath .\fixture\journal.jsonl -BudgetPath .\fixture\budget.json `
    -Now 2026-01-01T12:00:00Z

# Opt-in read-only process identity check
pwsh tools/hung-worker-scanner.ps1 -IncludeProcessSnapshot -Json
```

Parameters: `-ProjectPath` (default `.`), `-HarnessDir`, `-TasksPath`,
`-JournalPath`, `-BudgetPath` (default `$env:AGENT_BUDGET_STATE_PATH`, else
`<repo>/orchestration/state/agent-budget.json`), `-Now`, the three stale-minute
thresholds, `-IncludeProcessSnapshot` (off by default), `-Json`, `-ReportPath`.
Explicit path overrides are intended for fixtures/tests. UTF-8 BOM inputs are
read correctly.

## Operator and orchestrator playbook

**Safe actions (allowed by this contract):**
1. Run the scanner on demand (or from report-only automation) and archive the
   JSON/text report under `.harness/evidence/` for review.
2. Corroborate suspects with read-only checks: `harness.ps1 status`,
   `Get-CimInstance Win32_Process`, `git worktree list`, journal tail, and
   (for tracked sessions) the `stale-session-watchdog` / `tools.opencode.session.interrupt`
   path only when that separate policy applies.
3. For an active lease that has expired and a task that is clearly abandoned by
   standard harness criteria, the orchestrator may decide to run the *existing*
   `harness.ps1 reap` or budget reap ΓÇö a separate, audited operation. The
   scanner never invokes it.
4. For a deliberate hold (`paused=true`), leave it alone; `task-paused` and
   held-slot expired leases are informational.
5. Feed `summary.verdict` / `suspects` into dispatch preflight as an advisory
   signal (T407 / FQ-396-5): record evidence and decide whether to hold or
   dispatch rather than dispatching blindly; do not couple to rate-limit cooldown
   state.

**Forbidden actions (no-kill boundary):**
- No process kill (`Stop-Process`, `taskkill`), no `Stop-Job`, no session
  interrupt or `harness.ps1 reap` / `agent-budget.ps1` invocation *from the
  scanner*.
- No heuristic auto-requeue, no automatic board status rewrite, no budget or
  cooldown mutation, no secret/credential or message-payload reads.
- Do not treat exit `1` or `suspected-hung` as authorization to terminate or
  interrupt a worker: a live process past a stale threshold may be legitimately
  building, testing or waiting on a model. A human/orchestrator decision with
  corroborating evidence is required.
- Do not wire `-IncludeProcessSnapshot` into an auto-action loop; its findings
  are `heuristic` by definition.

See also [agent-orchestration-policy.md](agent-orchestration-policy.md),
[stale-session-watchdog.md](stale-session-watchdog.md) (a separate tool that
*does* interrupt stalled tracked sessions), and
[worker-model-allocation.md](worker-model-allocation.md) (rate-limit cooldown,
a separate concern), issue [#498](https://github.com/Blueblade11/oc-factory-whip/issues/498)
(this contract, T406), and `docs/workflow/hung-worker-scan-automation.md`
(T408 / [#500](https://github.com/Blueblade11/oc-factory-whip/issues/500),
PR [#1258](https://github.com/Blueblade11/oc-factory-whip/pull/1258)) for the
scheduled report-only runner and scheduler — this document defines the scanner
contract and no-kill boundary; the automation doc covers cadence, evidence
layout and scheduling.
