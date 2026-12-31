# T1114 (#1097) post-merge recheck audit

Base: origin/main @ 62660d5c (`worktree-implementer-53k5v2`)
Verdict: **FAIL on origin/main -> FIXED in this branch** (landed from the
unmerged `worktree-implementer-fff1lv` T1114 branch, plus one test-regex fix).

## Findings on origin/main (before fix)

- `modules/factory-tools/tools/paid-spend-ledger-lib.ps1` absent; manifest had no entry.
- `paid-routing-guard.ps1` and `worker-model-select.ps1` each carried their own
  duplicated ledger lock/write/drop writer (`FileMode]::OpenOrCreate`).
- `paid-routing-guard.ps1` still had the dead `$sessionSpend = $null` branch and
  its unreachable `$sessionSpend.ok` assignment.
- Guard ledger read retried only IO/ACL exceptions in-line, not via shared helper.
- `worker-model-allocation-tests.ps1` selector invocations could fall back to the
  gitignored default paid ledger (no `-PaidSpendLedgerPath` isolation).

## Fix applied

- Restored shared `paid-spend-ledger-lib.ps1` (UTF-8 BOM) and dot-sourced it
  from `paid-routing-guard.ps1` and `worker-model-select.ps1` (fail-closed if missing).
- Guard/selector lock, read, atomic write and `last_drop` now delegate to
  `Invoke-PaidLedgerLocked` / `Read-PaidLedgerFile` / `Set-PaidLedgerDrop`.
- Removed dead `$sessionSpend` branch from guard.
- T13/T12 regression asserts in `paid-routing-guard-tests.ps1` /
  `paid-spend-ledger-tests.ps1` lock the dedupe and lock-wait catch breadth.
- Allocation tests isolate `-PaidSpendLedgerPath`; fixed splat static assert to
  accept `$argsT` hashtable literal carrying `PaidSpendLedgerPath = ...` (the
  T1110 helper) in addition to `$t1129BaseArgs.Clone()` derivatives.
- Manifest SHA256 refreshed for changed module files.

## Verification (commands, all from worktree)

| Check | Result |
|---|---|
| `paid-spend-ledger-tests.ps1` | exit 0, 50 passed / 0 failed |
| `paid-routing-guard-tests.ps1` | exit 0, 37 passed / 0 failed |
| `worker-model-allocation-tests.ps1` | exit 0, PASS=443 FAIL=0 |
| `tools/root-module-drift-guard.ps1` | exit 0, OK (0 errors) |
| `factory-modules.ps1 verify` | exit 0, PASS 9 modules |

Static audit after fix: `OpenOrCreate` appears only in
`paid-spend-ledger-lib.ps1:146`; no `$sessionSpend` bare variable in guard.
