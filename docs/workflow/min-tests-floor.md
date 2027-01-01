# min_tests test-count floor guard (T1009 / #980; T1035 / #1005; T1053 / #1024)

Deterministic, zero-token CI preflight guard that prevents "fixing" failures by
deleting or quarantining test suites, or by lowering the declared floor.
Implemented in `tools/min-tests-guard.ps1` with declared floors in
`tools/min-tests.json`.

## What is checked

The guard compares an executed (or active discovered) test count against a
declared integer floor, and compares that floor against a base ref, failing
closed (`exit 1`) when:

- the count is below the floor and no valid recorded justification exists;
- the declared floor is lower than the base-ref floor without a floor-decrease
  justification entry (with verified issue link);
- the quarantine list in `tools/check.ps1` is missing, reformatted, bare, or
  cannot be parsed as the single canonical string-literal declaration;
- the count is missing, negative, non-integer, or cannot be parsed;
- the floor config is missing, or the declared floor is missing/invalid;
- `-BaseRef` does not resolve, or the base config is invalid;
- `-Scope` is requested but has no declared floor in `config.scopes`.

In `.github/workflows/ci.yml` (`preflight` job, `min_tests test-count floor guard`),
the count is auto-discovered from `tools/check.ps1 -List` minus active
quarantine entries in `tools/check.ps1` (`$script:QuarantinedSuites`); this is
the set of suites CI will execute. The default repo floor is `94` (the active
suite count on `origin/main` when this guard landed, including
`tools/min-tests-guard-tests.ps1`), so deleting or quarantining any suite drops
the count below the floor and requires recorded justification; adding suites is
always allowed. The same `preflight` job runs
`tools/min-tests-guard-tests.ps1` (hermetic, fail-closed).

## Interfaces

```
pwsh -NoProfile -File tools/min-tests-guard.ps1 [-Root <dir>] [-Config <json>]
     [-Scope <name>] [-Count <int> | -CountFile <path>]
     [-JustificationFile <json>] [-BaseRef <ref>] [-IssueStatesFixture <json>]
     [-Repo <owner/repo>] [-Offline] [-AllowUnverifiedIssueRef
      -AllowUnverifiedIssueRefReason <text>] [-Json]
```

- `-Count`: explicit executed test count (used by downstream suite runners).
- `-CountFile`: file containing a bare integer, `check: N suite(s) selected`,
  `PASS=N FAIL=...`, or `N passed, M failed` (last matching line wins).
- Default (no count argument): `tools/check.ps1 -List` discovery with quarantine
  subtraction.
- `-Scope`: selects `config.scopes.<name>` instead of `config.floor`.
- `-BaseRef`: base ref used for the floor-decrease comparison; defaults to
  `origin/main` and reads `<base>:tools/min-tests.json` (or the path of
  `-Config` relative to `-Root`). If the config does not exist in the base ref
  (bootstrap of the guard itself), no base floor is assumed. An external
  `-Config` outside `-Root` skips the base comparison (test/override seam).
- `-IssueStatesFixture`: offline JSON map of issue number to state
  (`{"980":"OPEN","1005":"CLOSED"}`, or `{"issues":[...]}`), used instead of gh.
- `-Offline`: disables gh; without a fixture, issue refs cannot be verified.
- `-AllowUnverifiedIssueRef` + `-AllowUnverifiedIssueRefReason`: explicit escape
  hatch for unverifiable issue refs; requires a non-empty documented reason,
  which is recorded in the JSON result (`unverified_issue_ref`).

## Quarantine and justification contract

Quarantine lives in `tools/check.ps1` (`$script:QuarantinedSuites`, #703 / T537);
quarantining a suite reduces the active count the same way deleting it does.
The declaration must be the single canonical
`$script:QuarantinedSuites = @(...)` list of string literals. Missing,
`+=`-only, bare `$QuarantinedSuites`, or non-literal declarations fail closed,
because an unparseable quarantine list could otherwise let quarantined suites
silently count toward the floor.

A below-floor drop, or a floor decrease versus the base ref, is accepted only
when `justification_file` (`tools/min-tests-justification.json` by default,
absent in normal operation) exists and contains entries of this shape:

```json
{
  "schema": 1,
  "entries": [
    {
      "suite": "tools/foo-tests.ps1",
      "issue": "#980",
      "reason": "consolidated into tools/bar-tests.ps1"
    },
    {
      "suite": "tools/min-tests.json",
      "issue": "#1005",
      "reason": "floor lowered after documented suite consolidation"
    }
  ]
}
```

- Each entry requires a non-empty `suite`, a non-empty `reason`, and exactly one
  issue reference (`#NNN` or `issues/NNN`) that resolves against the repo via
  `gh issue view` when online, or against `-IssueStatesFixture` offline.
- Suite names must be unique per justification file (case-insensitive,
  trimmed); repeating the same suite with different reasons is rejected.
- Each suite entry must name a suite that actually dropped: a suite quarantined
  in `tools/check.ps1` now, or a `*-tests.ps1` file present at the base ref and
  absent from the working tree now.
- A below-floor drop of `D` requires exactly `D` suite entries (fewer or more
  than the actual drop fails closed).
- `-BaseRef` may not be empty or whitespace: a blank value falls back to
  `origin/main`, so the base-floor comparison is never skipped.
- A floor decrease requires a sentinel entry with `suite` equal to
  `tools/min-tests.json` (repo floor) or `floor:<scope>` (scoped floor); the
  sentinel does not count toward suite-drop entries.
- Without complete justification, or with an unverifiable issue ref (unless
  explicitly allowed with a documented reason), the guard fails closed.

## Tests

`tools/min-tests-guard-tests.ps1` is hermetic (TEMP fixtures only, including a
tiny git repo and an issue-states fixture) and covers below floor → fail,
at/above floor → pass, valid/invalid justifications, missing/invalid counts and
floors, per-scope floors, `check.ps1 -List` auto-discovery with quarantine
subtraction, quarantine fail-closed, base-ref floor-decrease refusal and
override, duplicate/repeated suite justifications, drop-cap and
dropped-suite binding, blank `-BaseRef`, missing `justification_file`
property, and unverifiable issue refs with the offline / explicit-allowance
seams. It also runs in the `preflight` job of `.github/workflows/ci.yml`
(fail-closed).

## Source task

T1009 (#980), with the T1035 (#1005) and T1053 (#1024) corrective layers:
quarantine parsing fail-closed, base-ref floor-decrease refusal, per-suite
justification uniqueness and drop cap, dropped-suite binding, blank `-BaseRef`
fallback, and missing `justification_file` tolerance.
