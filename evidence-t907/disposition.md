# T907 (#825) disposition

## Root cause
`Read-State` parses `tasks.json` with `ConvertFrom-Json -AsHashtable` on PS 7+
(`System.Management.Automation.OrderedHashtable`). `PSObject.Properties['issue']` is
`$null` for dictionary-backed keys, so `Resolve-TaskIssueNumber` returned 0 and
`Resolve-TaskIssueRepo` / `Test-IsTaskIssueBacked` ignored `issueRepo`. Legacy tasks
were only saved by the description regex fallback (`Issue: owner/repo#N`); records
without that tag (e.g. T907) were refused with
"task 'Tnnn' is issue-backed but has no linked GitHub issue number".

## Fix (modules/factory-core/engine/harness.ps1)
- Added `Get-TaskField -Task -Name`: reads `IDictionary` key (`.Contains(name)` /
  `$Task[$name]`) first, falls back to `PSObject.Properties[$name]`.
- Applied to `Resolve-TaskIssueNumber` (`issue`), `Resolve-TaskIssueRepo` (`issueRepo`),
  `Test-IsTaskIssueBacked` (`issueRepo`).
- `sync -SyncIssues` issueRepo write now sets the dictionary key on hashtable tasks
  instead of `Add-Member` NoteProperty (line ~1704).

## Tests (modules/factory-core/engine/harness-tests.ps1; orchestration shim re-exports)
- T907b premise: `tasks.json` task parsed `-AsHashtable` is OrderedHashtable with
  `issue=825` invisible to `PSObject.Properties`.
- T907a: project with tracker, task description stripped of `Issue:` tag ->
  claim/start/impl-done/verify(1..6)/complete all succeed, status Completed, GH mock
  received assignee + comment calls for issue #825.
- T907c: no project tracker; repo resolved only from task key `issueRepo` on
  OrderedHashtable -> claim propagates to #825.

## Evidence
- Baseline (origin/main engine): 829 passed, 0 failed, exit 0.
- Red run (fix reverted, new tests in place): 834 passed, 2 failed (T907a, T907c),
  exit 1. T907a failed with the exact reported refusal: "Claim refused (T538/#705):
  task 'T001' is issue-backed but has no linked GitHub issue number."
- Green run (fixed engine): 836 passed, 0 failed, exit 0.
- syntax-guard.ps1 on harness.ps1: OK exit 0; on harness-tests.ps1: OK exit 0.
