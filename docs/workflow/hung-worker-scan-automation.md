# Scheduled report-only hung-worker scan (T408 / #500)

Reporting automation for the T396/FQ-6 safe action (Option C): a periodic,
**report-only**, **0-model-token** hung-worker scan that records JSON evidence
for the orchestrator to review. Nothing in this automation terminates
processes, interrupts sessions or mutates the board, the budget ledger or the
journal.

## Components

| Piece | Path | Role |
|---|---|---|
| Scanner | `modules/factory-tools/tools/hung-worker-scanner.ps1` (installed as `tools/hung-worker-scanner.ps1`) | Deterministic report-only scan of board + budget ledger + journal (T403 / #495) |
| Runner | `modules/factory-tools/tools/hung-worker-scan-report.ps1` (installed as `tools/hung-worker-scan-report.ps1`) | Runs the scanner (deterministic mode only), writes the JSON evidence log, exits for the scheduler |
| Scheduler helper | `modules/factory-tools/tools/hung-worker-scan-scheduler.ps1` | `-Status` / `-Install` / `-Remove` / `-PrintCronPayload` for the registration below |
| Cron entry | `config/cron-registry.json` (`hung-worker-scan-report`) | Authoritative scheduler entry (`*/15 * * * *`, UTC, shell action) |
| Tests | `hung-worker-scan-report-tests.ps1`, `hung-worker-scan-scheduler-tests.ps1` | Hermetic suites (TEMP fixtures, `-DryRun` only for the scheduler) |

## Registration

**Preferred (this machine): OpenCode shell cron.** Policy is that harness
periodic work runs as OpenCode shell crons (0 tokens); see
[`cron-registry.md`](cron-registry.md). The registry entry is
`pending-orchestrator-registration` (`id: null`). Post-merge, the orchestrator:

1. runs `pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -PrintCronPayload`
   in the Code Mode session and executes the emitted `tools.automation.create`
   call (`name: hung-worker-scan-report`, `cron: */15 * * * *`, `tz: UTC`,
   `action: { type: "shell", command: "pwsh -NoProfile -File \"<root>\\tools\\hung-worker-scan-report.ps1\"" }`,
   `timeout: 5 minutes`);
2. records the returned automation id in `config/cron-registry.json` and sets
   `status` to `active`.

The cron fires only while the OpenCode background service is running.

**Legacy fallback (machines without the OpenCode cron service): Windows
Scheduled Task.** Registration is manual/deployment only; repository changes
and tests never register or remove a live task.

```powershell
pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Status
pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Install -DryRun   # render plan, touch nothing
pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Install          # task Hung-Worker-Scan-Report, every 15 min
pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Remove           # exact name, Confirm:$false, idempotent
```

`-Install` runs the runner through `tools/task-hidden-launcher.vbs` when
present (windowless), else `pwsh.exe -WindowStyle Hidden`, and refuses to
overwrite an existing task without `-Force`. `-Remove` rejects wildcard task
names and unregisters only the exact task name.

## Evidence log

Default directory: `<root>\.harness\evidence\hung-worker-scan\` (override with
`-OutDir`). Only these two files are ever written by the runner:

- `latest.json` - full scanner JSON report of the most recent run (overwritten).
- `history.jsonl` - append-only JSON Lines evidence log, one compact record per
  run: `run_at`, `cadence_minutes`, `scanner` (`verdict`, `exit_code`,
  `process_snapshot`), `active_tasks`, `findings_count`, `by_severity`,
  `suspects`, `input_errors`, compact `findings`, `report_file`, `boundary`,
  `exit_code`.

Evidence lives under `.harness/` and is backed up by `tools/backup.ps1`, not
committed to git. `history.jsonl` is append-only and is not rotated
automatically (~96 small records/day at 15 minutes).

## Exit codes (runner)

- `0` - scan completed and evidence written (verdict `ok`, `attention` or
  `suspected-hung`); the scheduler therefore does not treat findings as failure.
- `1` - scan completed and evidence written, but the scanner reported
  `input-error` (a required input was missing or unreadable).
- `2` - fatal: scanner missing, unparsable scanner output, evidence write
  failed, or bad arguments.

## Boundary

- Report-only: no board/budget/journal mutation, no session interrupt, no
  process termination, no cooldown or rate-limit state access.
- Deterministic only: the runner never passes the scanner's opt-in
  `-IncludeProcessSnapshot` heuristic and never calls a model, the network or
  `gh`.
- No destructive actions in the install/remove helper.

## Verify

```powershell
pwsh -NoProfile -File modules/factory-tools/tools/hung-worker-scan-report-tests.ps1
pwsh -NoProfile -File modules/factory-tools/tools/hung-worker-scan-scheduler-tests.ps1
```
