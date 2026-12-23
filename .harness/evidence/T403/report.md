# T403 / #495 - report-only hung-worker scanner: implementation evidence

- **Task:** T403 (board), **Issue:** #495 (Blueblade11/oc-factory-whip)
- **Parent investigation:** T396 / #488 (rate-limit scanner vs dedicated hung-worker
  detector). Adopted: Option B, a separate report-only scanner (T403-T408).
- **Branch:** `worktree-implementer-031e1i`
- **Scope:** FQ-1 only - the CLI + budget/board/journal correlation. Process/session
  enrichment beyond a basic opt-in pid snapshot is T405; docs are T406; wiring is
  T407; scheduled automation is T408.

## Deliverables

| File | What |
| --- | --- |
| `modules/factory-tools/tools/hung-worker-scanner.ps1` | New report-only scanner (dot-sourceable; CLI guarded). |
| `modules/factory-tools/tools/hung-worker-scanner-tests.ps1` | New hermetic test suite (TEMP fixtures; 91 assertions). |
| `modules/factory-tools/manifest.json` | Two new entries with canonical LF-normalised SHA-256. |
| `.harness/evidence/T403/{report.md,sample-report.json,sample-summary.txt}` | This evidence (force-added; `.harness/` is gitignored). |

No G7 paths, no merge-authority changes, no new dependency, no board/budget/journal
write path. No `tools/` compatibility shim is added: since T311 new factory tools
live only in the module tree; the manifest installs this one as
`tools/hung-worker-scanner.ps1` on a live install.

## Behaviour

`Get-HungWorkerScan` reads `tasks.json`, `agent-budget.json` and `journal.jsonl`
read-only and returns a deterministic report (`as_of` fixed by `-Now`):

- **Board signals (per active Assigned/InProgress task):** claim age vs
  status-specific threshold (warning, critical at 2x), missing claim reference
  time, future claim time, paused-but-claimed hold (reported, excluded from hung
  heuristics, always held), missing worker pid (info while young, warning when
  stale), board `agentSlot` missing from / mismatched with the budget ledger,
  unlinked slot, and per-task journal activity age / no journal event.
- **Budget signals (per slot):** expired lease (warning for an active task, info
  for held/leftover slots), invalid lease timestamp, orphan task, slot held for a
  non-active task, duplicate top-level slots per task (child slots may legitimately
  share a task), child slot with a missing/non-top-level parent, invalid kind,
  missing owner.
- **Journal-wide:** no active tasks and stale journal = info; active tasks and
  stale journal = warning.
- **Confidence:** `deterministic` for everything derived from persisted state
  files; `heuristic` only for the opt-in live process snapshot
  (`-IncludeProcessSnapshot`: pid running / start-time identity verified, reused
  or dead) and for a suspect whose reasons include a heuristic finding.
- **Suspects:** a task with a critical finding, a strong single warning (stale
  claim, stale no-pid, expired lease, duplicate top-level slot, dead/reused/alive
  stale process, slot mismatch/missing) or two or more warnings.

Exit codes: `0` no findings above info, `1` warning/critical findings, `2` input
error. Missing/corrupt inputs never throw: the report records the error, still
scans what it could read, and exits 2 (fail-safe, never a silent green).

Hermetic/testability: explicit `-TasksPath`, `-JournalPath`, `-BudgetPath` fixture
overrides, `-Now` reference time, and process enrichment off by default
(`-IncludeProcessSnapshot` opts in). UTF-8 BOM inputs are read correctly;
`AGENT_BUDGET_STATE_PATH` is honoured for the default budget path.

## Safety boundary

The scanner performs no board, budget, journal or cooldown mutation; it never
stops a process or interrupts a session. The only write path is the explicitly
requested `-ReportPath` (UTF-8, no BOM). The report carries an explicit
`boundary` block asserting this. Test 22 hashes the three inputs before/after an
in-process scan and a CLI run and asserts byte-identity.

## Usage

```powershell
# text summary for the current project
pwsh tools/hung-worker-scanner.ps1 -ProjectPath D:\oc-factory-whip

# machine-readable report, also saved
pwsh tools/hung-worker-scanner.ps1 -HarnessDir .\.harness -Json `
    -BudgetPath .\orchestration\state\agent-budget.json `
    -ReportPath .\logs\hung-worker-report.json

# fixture / rehearsal with a fixed clock and no live PIDs
pwsh tools/hung-worker-scanner.ps1 -TasksPath .\fixture\tasks.json `
    -JournalPath .\fixture\journal.jsonl -BudgetPath .\fixture\budget.json `
    -Now 2026-01-01T12:00:00Z
```

`sample-report.json` / `sample-summary.txt` were produced from a throwaway demo
fixture (4 tasks: healthy, stale with expired lease, paused hold, old no-pid;
5 slots including one orphan; 5 journal events) with `-Now 2026-01-01T12:00:00Z`.
Result: `suspected-hung`, 8 findings, suspects `T200`, `T400`.

## Checks run

| Command | Result |
| --- | --- |
| `pwsh -NoProfile -File modules/factory-tools/tools/hung-worker-scanner-tests.ps1` | 91 passed, 0 failed |
| `powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/hung-worker-scanner-tests.ps1` | 91 passed, 0 failed |
| `pwsh -NoProfile -File modules/factory-tools/tools/factory-modules.ps1 verify` | PASS: 8 module(s) verified |
| `powershell ... -File modules/factory-tools/tools/factory-modules.ps1 verify` | PASS: 8 module(s) verified |
| `pwsh -NoProfile -File modules/factory-tools/tools/module-layout-tests.ps1` | 122 passed, 0 failed |
| `powershell ... -File modules/factory-tools/tools/module-layout-tests.ps1` | 122 passed, 0 failed |
| `pwsh -NoProfile -File modules/factory-tools/tools/boundary-check.ps1` | PASS: 20 file(s) scanned; no inference identity found |
| `powershell ... -File modules/factory-tools/tools/boundary-check.ps1` | PASS: 20 file(s) scanned; no inference identity found |
| default CLI run (no args, no harness inputs) | report printed, exit 2 (input-error) in both editions |

## Deviations / notes

- The issue names `tools/hung-worker-scanner.ps1`; the canonical source is the
  module tree (`modules/factory-tools/tools/`), which the manifest deploys to
  exactly that path. This follows the T319/T311 convention (no shim).
- The 91-assertion suite is delivered with the tool (the brief requires exercised
  evidence in both editions); T404 remains the dedicated hermetic-test hardening
  task and can extend it.
- Thresholds are policy defaults (`-AssignedStaleMinutes 60`,
  `-InProgressStaleMinutes 180`, `-JournalStaleMinutes 120`) and are recorded in
  the report; the T396 recommendation did not pin numeric values.
- This implementer does not verify its own work: no verifier stage is
  self-certified here. Independent stages 1, 2, 3, 6 are for the verifier.
- No push, PR or board write is made from this worktree by the implementer except
  the PR requested by the task brief.
