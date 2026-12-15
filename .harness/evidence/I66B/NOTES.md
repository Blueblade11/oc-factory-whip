# I66B evidence — issue-map verb (issue #66, D-013)

Engine 2.1.0 -> **2.2.0** (feature addition; state schema stays v1).
Files: `orchestration/harness/harness.ps1`, `orchestration/harness/harness-tests.ps1`.

## Verb spec (as implemented)

`harness.ps1 -Project <p> issue-map -Issues <path.json> [-All]`

- Input: JSON array of `{number, title, body, state}` objects, or an object with an
  `.issues` array. Unreadable file / unparseable JSON / wrong shape / entry without an
  integer `number` / `state` not OPEN|CLOSED (case-insensitive) -> clear stderr error,
  **exit 2**.
- Default checks state OPEN only (case-insensitive); `-All` includes CLOSED in checks
  AND in the IM-4 uniqueness count.
- Checks per checked issue:
  - IM-1 title matches `^T\d+:` else FAIL `missing task-ID prefix`.
  - IM-2 extracted ID exists among `.tasks[].id` else FAIL `unknown task ID <id>`;
    if the ID's numeric part equals the issue number, appends
    ` (possible issue-number/task-ID confusion)`.
  - IM-3 body matches `\b<ID>\b` else FAIL `body does not reference the task ID`.
  - IM-4 >1 checked issue with the same ID -> every carrier FAILs
    `duplicate task-ID mapping`. Multiple reasons join with `; `.
- Output: `[PASS]/[FAIL] #<number> <id> - <reason>` (ASCII ` - ` separator; `-`
  placeholder id when no prefix), then `issue-map: X checked, Y failed`.
  Exit 0 no failures / 1 any failure / 2 malformed input.
- Read-only: no Sync-Statuses, no journal, no state writes (like `stats`). T-66e
  asserts tasks.json + journal.jsonl hashes unchanged across a run.

## Decisions

1. **Strict entry validation (exit 2)** for non-object entries, non-integer `number`,
   and `state` outside OPEN/CLOSED — fail-closed, consistent with engine philosophy.
   Missing `title`/`body` coerce to `''` (IM-1/IM-3 catch them naturally).
2. **PS 7.6 edition quirk:** its `ConvertFrom-Json` unwraps a single-element JSON
   array to the element (PSCustomObject); PS 5.1 keeps `Object[]`. Normalisation
   branches on the raw text's leading `[`/`{` and re-wraps with `@()` — verified
   identical behaviour on both editions (1- and 2-element arrays, wrapper, empty
   array, scalar, bare object, bad state).
3. **Local named `$issueList`, not `$issues`:** PowerShell vars are case-insensitive;
   a local `$issues` shadows the script param `$Issues` (hit during development;
   inline comment guards it).
4. **T-66g:** the board-add duplicate-id guard is already covered by existing
   **T-02b**; per the brief it is NOT duplicated — noted in the T-66 test header,
   T-02b staying green is the regression check.

## Tests

Suite total **161 -> 170** (+9: T-66a,b,c,d,e,f,f2,h,i). No fixed-count assertion
exists in the suite (dynamic summary).

## Runs (this worktree, 2026-12-15)

- Baseline (pre-change, PS 5.1): `Results: 161 passed, 0 failed`, exit 0.
- Post-change PS 5.1: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File
  orchestration\harness\harness-tests.ps1` -> **170 passed, 0 failed**, exit 0
  (`suite-ps51.log`).
- Post-change pwsh 7.6.9: `pwsh -NoProfile -File orchestration\harness\harness-tests.ps1`
  -> **170 passed, 0 failed**, exit 0 (`suite-pwsh7.log`).

## Deviations / out-of-scope notes

- None from the verb spec. T-66g handled via the brief's explicit alternative.
- `orchestration/harness/README.md` line ~284 pins the text "2.1.0" — outside this
  task's file scope; flagged to the orchestrator for the documenter.
- `.gitignore` excludes `.harness/` and `*.log`; evidence files were force-added
  (`git add -f`) because the brief explicitly requires committing them.