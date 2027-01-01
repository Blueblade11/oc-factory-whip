# T1169 — deterministic parallel suite execution in `tools/check.ps1`

Status: **patch prepared + validated in a temp copy; `tools/check.ps1` NOT modified**
(`opencode.json` edit-deny rule `{ action: edit, resource: tools/check.ps1, effect: deny }`
rejected the edit; fail-closed path taken, no shell write bypass).

## Root cause of the ~110 min wall-clock

`tools/check.ps1` runs every discovered `*-tests.ps1` suite strictly serially
(`foreach ($suite in $selectedSuites) { & $hostExe ... -File $suite }`), one
child PowerShell process at a time. Each suite pays ~1–4 s host startup plus
its own work, and 87 suites accumulate sequentially.

## Patch (see `check.ps1.patch`)

Minimal, additive change to `tools/check.ps1` (162-line unified diff, applies
clean to d6bbd2db; `git apply --check` exit 0):

- New optional parameter `-Parallel <int>` (default `0`).
  - `0` → bounded default `min(4, [Environment]::ProcessorCount)`.
  - `1` → legacy serial execution (same code path, pool size 1).
  - Values clamped to `1..16` (fail-safe bound).
- Execution loop replaced by a bounded process pool using
  `System.Diagnostics.Process` + `StandardOutput/Error.ReadToEndAsync()`
  (works on both PowerShell 7 and Windows PowerShell 5.1; no temp files, no
  `Start-Job`/runspace overhead, no deadlock from full pipes).
- **Deterministic ordering:** suites are *launched* in selection order, then
  results are *emitted* strictly in selection order (head-of-line reorder
  buffer). `check: running`, `OK`/`FAIL` blocks, summary counts and the
  `FAILED suites:` list are byte-identical to serial execution regardless of
  completion timing.
- Preserved: `-List`, `-ChangedFiles`, `-ChangedFilesPath`, `-Suites`,
  `-Quiet`, quarantine filtering, PS7-only `SKIP` handling (counted and emitted
  in selection order), preflight `defender-forbidden-op-guard`, exit codes
  (0 = all pass, 1 = any failure / no suites / bad root), `-Suites`/discovery
  ordering.
- Fail-closed: a suite host that cannot start is counted as `FAIL` with exit
  `-1` and its start error printed; any non-zero child exit still fails the
  run. Child processes are killed in `finally` only on abnormal abort.
- One behavioural nuance: stderr is appended after stdout per suite (the
  original `2>&1` interleaving was timing-dependent); stdout/stderr *within* a
  suite is unchanged for tail display.

## Validation (patched copy, temp tools dir with copies of check-tests + guard)

Patch applied to a temp copy → SHA-256 matches `check.ps1.patch` target
(`B40786A2...FD19B1E`), i.e. the bytes tested are exactly what the patch
produces.

`tools/check-tests.ps1` (13 assertions) on the patched copy:

| Host | Result | Log |
| --- | --- | --- |
| PowerShell 7 (`pwsh`) | **13 passed, 0 failed** (exit 0) | `check-tests-ps7.log` |
| Windows PowerShell 5.1 | **13 passed, 0 failed** (exit 0) | `check-tests-ps51.log` |

Note: first implementation used `Start-Process -PassThru`; on PS 5.1
`ExitCode` returned `-1` after exit, failing T099-b/e. Replaced with
`System.Diagnostics.Process` (exit code read after `WaitForExit`), which is
green on both editions.

## Hermetic benchmark (`benchmark.ps1`, PS7, 28 logical CPUs)

Synthetic fixture: `SuiteCount` suites under `tools/`, each
`Start-Sleep -Milliseconds 1000`; suite `s05` exits 5 to prove fail-closed
behaviour and identical failure output. Output hash = SHA-256 prefix of full
stdout+stderr text.

### 8-suite fixture (`bench-8suite-results.json`)

| Case | Wall ms | Exit | Output SHA |
| --- | ---: | ---: | --- |
| serial (`-Parallel 1`) | 14,078 | 1 | `1895CCCDC54D8B16` |
| parallel (`-Parallel 4`) run A | 6,032 | 1 | `1895CCCDC54D8B16` |
| parallel (`-Parallel 4`) run B | 4,753 | 1 | `1895CCCDC54D8B16` |

→ 2.3×–3.0× wall-clock reduction on a startup+sleep-dominated fixture, with
byte-identical output and identical fail-closed exit code.

### 12-suite fixture (`bench-12suite-results.json`, run under high host load)

| Case | Wall ms | Exit | Output SHA |
| --- | ---: | ---: | --- |
| serial (`-Parallel 1`) | 71,025 | 1 | `A45D00F99AB6E622` |
| parallel (`-Parallel 4`) run A | 42,781 | 1 | `A45D00F99AB6E622` |
| parallel (`-Parallel 4`) run B | 44,915 | 1 | `A45D00F99AB6E622` |
| default (no `-Parallel`) | 54,415 | 1 | `A45D00F99AB6E622` |

All four outputs identical (`bench-12suite-serial.out.txt` ==
`bench-12suite-parallel-p4.out.txt`), including the `s07` failure block and
`FAILED suites: tools\s07-tests.ps1` ordering. Speedup was lower because the
host was concurrently loaded during that run; absolute numbers are
load-dependent, determinism is not.

### Projection to 87 real suites (~110 min serial)

- `-Parallel 4` (default): ~110/4 ≈ **27–30 min** (plus contention).
- `-Parallel 12`: ~**9–10 min**.
- `-Parallel 16` (clamp cap): ~**7–8 min**.
- Real suites have heterogeneous durations, so expect near-linear scaling until
  CPU/IO saturation; set CI to `-Parallel 12` (or 16 on larger runners) to hit
  the <10 min goal. Local default stays conservative at 4.

## Artifacts in this folder

- `check.ps1.patch` — validated unified diff against `tools/check.ps1` @ d6bbd2db
- `PLAN.md` — application + re-verification plan for the owner/verifier
- `benchmark.ps1` — reproducible hermetic serial-vs-parallel benchmark
- `check-tests-ps7.log`, `check-tests-ps51.log` — 13/13 logs
- `bench-8suite-results.json`, `bench-12suite-results.json`,
  `bench-12suite-serial.out.txt`, `bench-12suite-parallel-p4.out.txt`
