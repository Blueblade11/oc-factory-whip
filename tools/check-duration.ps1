#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic analyzer for tools/check.ps1 per-suite duration telemetry
    (T1192 / companion to check.ps1 when check.ps1 is edit-denied).

.DESCRIPTION
    Reads a check-duration/v1 JSON duration log and surfaces every suite whose
    duration is strictly greater than the slow threshold (default 60s, matching
    the T1192 slow-suite rule), so a creeping suite is visible before it turns
    into a 100-minute CI timeout.

    Accepted log shapes (deterministic, no network, no inference):
      - canonical object emitted by check.ps1 -DurationLog:
          { "schema": "check-duration/v1", "slowThresholdSec": 60,
            "suites": [ { "suite": "tools/x-tests.ps1", "seconds": 92.25,
                          "status": "passed", "exitCode": 0 } ] }
      - a bare JSON array of suite objects (synthetic fixtures).
      Each suite object needs a name ("suite", or "name"/"path") and a numeric
      duration ("seconds", or "durationSeconds"/"duration"). Entries missing a
      name or carrying a non-numeric / negative duration fail closed (exit 2).
      A non-empty "schema" other than "check-duration/v1" fails closed (exit 2).

    Threshold precedence: explicit -ThresholdSec (> 0) overrides the log's
    "slowThresholdSec"; otherwise the log value is used; otherwise 60.

    Ordering is deterministic: slow suites by seconds descending, ties broken
    by ordinal suite name ascending. Duplicate suite names are all counted.

    Patch plan for the edit-denied tools/check.ps1 wiring (add -DurationLog and
    -SlowThresholdSec, stopwatch each suite, emit this log, print SLOW lines):
    docs/workflow/check-duration-telemetry.md.

    Exit codes:
      0 = no suite exceeds the slow threshold
      1 = at least one slow suite (> threshold) was found
      2 = usage / IO / parse / schema error

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??,
    no -AsHashtable, no ::new in executable code).
#>
[CmdletBinding()]
param(
    [string]$LogPath = '',
    [int]$ThresholdSec = 0,
    [int]$Top = 5,
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:DefaultThresholdSec = 60
$script:SupportedSchema = 'check-duration/v1'

function Format-DurationSeconds {
    param([double]$Seconds)
    return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F3}', $Seconds)
}

function Write-DurationFail {
    param([string]$Message)
    Write-Host "check-duration: FAIL - $Message"
    exit 2
}

function ConvertTo-DurationNumber {
    # Returns [double] or $null when the value is not a finite, non-negative number.
    param($Value)
    if ($null -eq $Value) { return $null }
    $num = 0.0
    if ($Value -is [double] -or $Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or $Value -is [single]) {
        $num = [double]$Value
    } else {
        $text = [string]$Value
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        $parsed = 0.0
        $ok = [double]::TryParse(
            $text.Trim(),
            [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [ref]$parsed)
        if (-not $ok) { return $null }
        $num = $parsed
    }
    if ([double]::IsNaN($num) -or [double]::IsInfinity($num)) { return $null }
    if ($num -lt 0) { return $null }
    return $num
}

function Get-PropValue {
    param($Object, [string[]]$Names)
    foreach ($n in $Names) {
        $p = $Object.PSObject.Properties[$n]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    }
    return $null
}

function Read-DurationLog {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-DurationFail "log not found: $Path"
    }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop }
    catch { Write-DurationFail "cannot read log '$Path': $($_.Exception.Message)" }
    if ([string]::IsNullOrWhiteSpace($raw)) { Write-DurationFail "log is empty: $Path" }
    $root = $null
    try { $root = $raw | ConvertFrom-Json -ErrorAction Stop }
    catch { Write-DurationFail "log is not valid JSON: $($_.Exception.Message)" }
    if ($null -eq $root) { Write-DurationFail 'log JSON decoded to null' }

    $logThreshold = $script:DefaultThresholdSec
    $entries = @()

    # Detect a bare JSON array by its first non-whitespace character: a one-
    # element array can be unrolled to a scalar by ConvertFrom-Json, so the
    # decoded type alone is not reliable across PS 5.1 / PS 7.
    $isTopLevelArray = $raw.TrimStart().StartsWith('[')
    if ($isTopLevelArray -or $root -is [System.Array]) {
        $entries = @($root)
    } else {
        $schemaVal = Get-PropValue -Object $root -Names @('schema')
        if ($null -ne $schemaVal) {
            $schemaText = [string]$schemaVal
            if ($schemaText -ne $script:SupportedSchema) {
                Write-DurationFail "unsupported schema '$schemaText' (expected '$($script:SupportedSchema)')"
            }
        }
        $thrVal = Get-PropValue -Object $root -Names @('slowThresholdSec')
        if ($null -ne $thrVal) {
            $thrNum = ConvertTo-DurationNumber -Value $thrVal
            if ($null -eq $thrNum -or [double]$thrNum -lt 1) {
                Write-DurationFail "invalid slowThresholdSec '$thrVal' (must be a number >= 1)"
            }
            $logThreshold = [int][Math]::Round([double]$thrNum)
        }
        $suitesProp = $root.PSObject.Properties['suites']
        if ($null -eq $suitesProp) { Write-DurationFail 'log object has no suites array' }
        $suitesVal = $suitesProp.Value
        if ($null -eq $suitesVal) { Write-DurationFail 'log object has a null suites array' }
        $entries = @($suitesVal)
    }

    $records = @()
    $index = 0
    foreach ($e in $entries) {
        $index++
        if ($null -eq $e) { Write-DurationFail "suite entry #$index is null" }
        $nameVal = Get-PropValue -Object $e -Names @('suite', 'name', 'path')
        if ($null -eq $nameVal -or [string]::IsNullOrWhiteSpace([string]$nameVal)) {
            Write-DurationFail "suite entry #$index has no suite name"
        }
        $secVal = Get-PropValue -Object $e -Names @('seconds', 'durationSeconds', 'duration')
        if ($null -eq $secVal) { Write-DurationFail "suite entry #$index ('$nameVal') has no seconds" }
        $sec = ConvertTo-DurationNumber -Value $secVal
        if ($null -eq $sec) {
            Write-DurationFail "suite entry #$index ('$nameVal') has invalid seconds '$secVal'"
        }
        $statusVal = Get-PropValue -Object $e -Names @('status')
        $status = if ($null -ne $statusVal) { [string]$statusVal } else { 'unknown' }
        $records += [pscustomobject][ordered]@{
            suite   = [string]$nameVal
            seconds = [double]$sec
            status  = $status
        }
    }
    return @{ Threshold = [int]$logThreshold; Records = @($records) }
}

function Sort-DurationRecords {
    # Deterministic insertion sort: seconds descending, ordinal suite ascending.
    param([object[]]$Records)
    $arr = @($Records)
    for ($i = 1; $i -lt $arr.Count; $i++) {
        $cur = $arr[$i]
        $j = $i - 1
        while ($j -ge 0) {
            $prev = $arr[$j]
            $shift = $false
            $cmp = ([double]$cur.seconds).CompareTo([double]$prev.seconds)
            if ($cmp -gt 0) { $shift = $true }
            elseif ($cmp -eq 0 -and [string]::CompareOrdinal([string]$cur.suite, [string]$prev.suite) -lt 0) { $shift = $true }
            if (-not $shift) { break }
            $arr[$j + 1] = $arr[$j]
            $j--
        }
        $arr[$j + 1] = $cur
    }
    return @($arr)
}

if ([string]::IsNullOrWhiteSpace($LogPath)) {
    Write-Host 'check-duration: FAIL - -LogPath is required'
    Write-Host 'usage: check-duration.ps1 -LogPath <check-duration/v1.json> [-ThresholdSec <n>] [-Top <n>] [-Json]'
    exit 2
}
if ($ThresholdSec -lt 0) {
    Write-DurationFail "ThresholdSec must be >= 0 (0 = use log/default); got $ThresholdSec"
}
if ($Top -lt 1) {
    Write-DurationFail "Top must be >= 1; got $Top"
}

$parsed = Read-DurationLog -Path $LogPath
$threshold = if ($ThresholdSec -gt 0) { $ThresholdSec } else { [int]$parsed.Threshold }
$records = @($parsed.Records)
$sorted = @(Sort-DurationRecords -Records $records)
$slow = @($sorted | Where-Object { [double]$_.seconds -gt $threshold })
$slowest = @($sorted | Select-Object -First $Top)

if ($Json) {
    $slowOut = @()
    foreach ($s in $slow) {
        $slowOut += [ordered]@{
            suite   = [string]$s.suite
            seconds = [double]$s.seconds
            status  = [string]$s.status
        }
    }
    $slowestOut = @()
    foreach ($s in $slowest) {
        $slowestOut += [ordered]@{
            suite   = [string]$s.suite
            seconds = [double]$s.seconds
            status  = [string]$s.status
        }
    }
    $doc = [ordered]@{
        schema       = $script:SupportedSchema
        thresholdSec = [int]$threshold
        suiteCount   = [int]$sorted.Count
        slowCount    = [int]$slow.Count
        slow         = @($slowOut)
        slowest      = @($slowestOut)
    }
    Write-Output ($doc | ConvertTo-Json -Depth 6)
    if ($slow.Count -gt 0) { exit 1 }
    exit 0
}

Write-Host "check-duration: log $LogPath (threshold ${threshold}s, $($sorted.Count) suite(s))"
foreach ($s in $slow) {
    Write-Host "  SLOW $(Format-DurationSeconds -Seconds ([double]$s.seconds))s  $($s.suite) ($($s.status))"
}
if ($slow.Count -gt 0) {
    Write-Host "check-duration: $($slow.Count) slow suite(s) > ${threshold}s"
    exit 1
}
if ($slowest.Count -gt 0) {
    $topParts = @()
    foreach ($s in $slowest) {
        $topParts += "$($s.suite) $(Format-DurationSeconds -Seconds ([double]$s.seconds))s"
    }
    Write-Host "check-duration: OK - 0 slow suites > ${threshold}s; slowest: $($topParts -join ', ')"
} else {
    Write-Host "check-duration: OK - 0 slow suites > ${threshold}s (no suites in log)"
}
exit 0
