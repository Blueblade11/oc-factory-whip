# Check suite duration telemetry

Deterministic per-suite duration telemetry for `tools/check.ps1` and its
companion analyzer `tools/check-duration.ps1` (T1192). Slow suites (> 60s by
default) are surfaced so a creeping suite is visible before it causes a
100-minute CI timeout.

## Why

`tools/check.ps1` runs every `*-tests.ps1` suite but reports only pass/fail and
aggregate counts. A single suite that grows from seconds to tens of minutes is
invisible until a CI job times out. Telemetry records one duration record per
suite and the analyzer flags anything strictly over the threshold.

## Analyzer (shipped)

`tools/check-duration.ps1` reads a `check-duration/v1` JSON log and exits:

- `0` - no suite exceeds the slow threshold
- `1` - at least one suite exceeds the slow threshold
- `2` - usage / IO / parse / schema error (fail closed)

```powershell
pwsh -NoProfile -File tools/check-duration.ps1 -LogPath check-durations.json
pwsh -NoProfile -File tools/check-duration.ps1 -LogPath check-durations.json -ThresholdSec 60 -Top 5 -Json
```

Defaults: threshold is the log's `slowThresholdSec` (else 60); `-ThresholdSec`
(> 0) overrides it. Ordering is deterministic: slow suites by seconds
descending, ties broken by ordinal suite name ascending.

## Log schema (`check-duration/v1`)

```json
{
  "schema": "check-duration/v1",
  "slowThresholdSec": 60,
  "totalSec": 123.456,
  "suiteCount": 2,
  "slow": ["tools/slow-tests.ps1"],
  "suites": [
    { "suite": "tools/fast-tests.ps1", "status": "passed", "seconds": 5.5, "exitCode": 0 },
    { "suite": "tools/slow-tests.ps1", "status": "passed", "seconds": 92.25, "exitCode": 0 }
  ]
}
```

Rules:

- `suites` sorted by suite path (ordinal), paths repo-relative with `/`.
- `seconds` rounded to 3 decimals (invariant culture); slow means
  `seconds > slowThresholdSec` (strictly greater, so 60.000 is not slow at 60).
- `status` is `passed`, `failed`, or `skipped`; skipped suites carry
  `seconds: 0`.
- Analyzer also accepts a bare JSON array of suite objects and the aliases
  `name`/`path` for suite and `durationSeconds`/`duration` for seconds.

## Patch plan for `tools/check.ps1` (edit-denied in T1192)

`tools/check.ps1` was edit-denied in the T1192 worktree, so the analyzer and
tests ship first and the wiring below is applied by a follow-up task with write
access. No bypass was attempted.

1. Add parameters after `[switch]$Quiet`:

   ```powershell
   [string]$DurationLog = '',
   [int]$SlowThresholdSec = 60
   ```

2. Add validation after `$ErrorActionPreference = 'Stop'` in `tools/check.ps1`:

   ```powershell
   if ($SlowThresholdSec -lt 1) {
       Write-Host "check: FAIL - SlowThresholdSec must be >= 1 (got $SlowThresholdSec)"
       exit 1
   }
   ```

3. Add helpers before the suite loop:

   ```powershell
   function Format-DurationSeconds {
       param([double]$Seconds)
       return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F3}', $Seconds)
   }
   function Sort-DurationRecords {
       param([object[]]$Records, [switch]$ByDurationDescending)
       $arr = @($Records)
       for ($i = 1; $i -lt $arr.Count; $i++) {
           $cur = $arr[$i]; $j = $i - 1
           while ($j -ge 0) {
               $prev = $arr[$j]
               $before = $false
               if ($ByDurationDescending) {
                   $cmp = ([double]$cur.seconds).CompareTo([double]$prev.seconds)
                   if ($cmp -gt 0) { $before = $true }
                   elseif ($cmp -eq 0 -and [string]::CompareOrdinal([string]$cur.suite, [string]$prev.suite) -lt 0) { $before = $true }
               } else {
                   if ([string]::CompareOrdinal([string]$cur.suite, [string]$prev.suite) -lt 0) { $before = $true }
               }
               if (-not $before) { break }
               $arr[$j + 1] = $arr[$j]; $j--
           }
           $arr[$j + 1] = $cur
       }
       return @($arr)
   }
   ```

   Default sort is suite-ordinal ascending (for the log `suites` array);
   `-ByDurationDescending` is seconds descending with ordinal tie-break (for
   slow/slowest output and the log `slow` array).

4. Initialize before the `foreach ($suite in $selectedSuites)` loop:

   ```powershell
   $durationRecords = @()
   $durationTotal = [System.Diagnostics.Stopwatch]::StartNew()
   ```

5. In the PS7-only skip branch, before `continue`, append:

   ```powershell
   $durationRecords += [pscustomobject][ordered]@{ suite = ($rel -replace '\\', '/'); status = 'skipped'; seconds = 0.0; exitCode = $null }
   ```

6. Wrap the suite invocation and append a record for both pass and fail:

   ```powershell
   $watcher = [System.Diagnostics.Stopwatch]::StartNew()
   $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $suite 2>&1
   $code = $LASTEXITCODE
   $watcher.Stop()
   $sec = [Math]::Round($watcher.Elapsed.TotalSeconds, 3)
   $suiteStatus = if ($code -eq 0) { 'passed' } else { 'failed' }
   $durationRecords += [pscustomobject][ordered]@{ suite = ($rel -replace '\\', '/'); status = $suiteStatus; seconds = $sec; exitCode = $code }
   if ($sec -gt $SlowThresholdSec) {
       Write-Host ("check: SLOW {0} {1}s (>{2}s)" -f $rel, (Format-DurationSeconds -Seconds $sec), $SlowThresholdSec)
   }
   ```

7. After the existing summary line, add slow surfacing and log write:

   ```powershell
   $durationTotal.Stop()
   $sortedRecords = @(Sort-DurationRecords -Records $durationRecords)
   $slowRecords = @($durationRecords | Where-Object { [double]$_.seconds -gt $SlowThresholdSec })
   $slowOrdered = @(Sort-DurationRecords -Records $slowRecords -ByDurationDescending)
   if ($slowOrdered.Count -gt 0) {
       $slowText = @($slowOrdered | ForEach-Object { "$($_.suite) $(Format-DurationSeconds -Seconds ([double]$_.seconds))s" })
       Write-Host ("check: SLOW {0} suite(s) > {1}s: {2}" -f $slowOrdered.Count, $SlowThresholdSec, ($slowText -join ', '))
   }
   if ($DurationLog) {
       $logFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DurationLog)
       $parent = Split-Path -Parent $logFull
       if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
       $slowNames = @($slowOrdered | ForEach-Object { $_.suite })
       $doc = [ordered]@{ schema = 'check-duration/v1'; slowThresholdSec = $SlowThresholdSec; totalSec = [Math]::Round($durationTotal.Elapsed.TotalSeconds, 3); suiteCount = $sortedRecords.Count; slow = @($slowNames); suites = @($sortedRecords) }
       [System.IO.File]::WriteAllText($logFull, ($doc | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
   }
   ```

   The written object must match the `check-duration/v1` schema above so that
   `tools/check-duration.ps1` reads it unchanged.

8. Wire CI: pass `-DurationLog <workspace>/check-durations.json` in the
   `tools/check.ps1` CI invocations and run
   `tools/check-duration.ps1 -LogPath <workspace>/check-durations.json` after
   them (soft-fail or report-only until baseline durations are recorded).

## Tests

`tools/check-duration-tests.ps1` covers the analyzer with synthetic duration
logs only (no wall-clock timing): slow/edge/fast classification, strict `>`,
threshold precedence and override, deterministic ordering across input orders,
JSON shape, aliases, empty logs, `-Top`, and fail-closed parsing errors.
