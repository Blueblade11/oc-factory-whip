#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic contract tests for CI job timeouts in .github/workflows/ci.yml
    (G7 follow-up to #943; docs/workflow/ci-timeout-policy.md).

.DESCRIPTION
    Parses .github/workflows/ci.yml deterministically (line scan, no YAML module
    dependency) and asserts the timeout contract:
      - heavy test jobs selftest_ps7, dispatch_ps7, targeted_tool_tests
        have timeout-minutes >= 45 (swarm/runner-queue headroom),
      - changes, preflight, factory_modules_verify, selftest stay at 10,
      - every job in the file is classified (fail closed on a new job).

    Fixture negatives prove the contract check itself catches a regressed
    timeout, a missing timeout, an unclassified job, and that step-level
    timeout-minutes lines are never mistaken for job-level ones.

    Run with either edition:
      pwsh -NoProfile -File tools/ci-timeout-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = usage/IO error.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$ciPath = Join-Path $repoRoot '.github\workflows\ci.yml'

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$script:HeavyJobs = @('selftest_ps7', 'dispatch_ps7', 'targeted_tool_tests')
$script:LightJobs = @('changes', 'preflight', 'factory_modules_verify', 'selftest')
$script:HeavyMinTimeout = 45
$script:LightTimeout = 10

function Get-CiJobTimeouts {
    # Returns an ordered map job-id -> [int] timeout-minutes (or $null when the
    # job declares none). Only 4-space-indented keys directly under a top-level
    # job are job timeouts; 8-space step timeouts are ignored.
    param([string]$Content)
    $jobs = [ordered]@{}
    $inJobs = $false
    $current = $null
    foreach ($raw in ($Content -split "`r?`n")) {
        $line = [string]$raw
        if ($line -match '^\s*#') { continue }
        if (-not $inJobs) {
            if ($line -match '^jobs:\s*$') { $inJobs = $true }
            continue
        }
        if ($line -match '^\S') { break }
        if ($line -match '^  ([A-Za-z0-9_-]+):\s*$') {
            $current = $Matches[1]
            if (-not $jobs.Contains($current)) { $jobs[$current] = $null }
            continue
        }
        if ($null -ne $current -and $line -match '^    timeout-minutes:\s*(\d+)\s*$') {
            $jobs[$current] = [int]$Matches[1]
        }
    }
    return $jobs
}

function Test-CiTimeoutContract {
    param([System.Collections.IDictionary]$Timeouts)
    $violations = @()
    foreach ($j in $script:HeavyJobs) {
        if (-not $Timeouts.Contains($j)) { $violations += "missing job $j"; continue }
        $v = $Timeouts[$j]
        if ($null -eq $v) { $violations += "job $j has no timeout-minutes"; continue }
        if ([int]$v -lt $script:HeavyMinTimeout) { $violations += "job $j timeout-minutes $v < $($script:HeavyMinTimeout)" }
    }
    foreach ($j in $script:LightJobs) {
        if (-not $Timeouts.Contains($j)) { $violations += "missing job $j"; continue }
        $v = $Timeouts[$j]
        if ($null -eq $v) { $violations += "job $j has no timeout-minutes"; continue }
        if ([int]$v -ne $script:LightTimeout) { $violations += "job $j timeout-minutes $v != $($script:LightTimeout)" }
    }
    foreach ($j in @($Timeouts.Keys)) {
        if (($script:HeavyJobs -notcontains $j) -and ($script:LightJobs -notcontains $j)) {
            $violations += "unclassified job $j (classify it in docs/workflow/ci-timeout-policy.md and tools/ci-timeout-tests.ps1)"
        }
    }
    return @($violations)
}

if (-not (Test-Path -LiteralPath $ciPath -PathType Leaf)) {
    Write-Host "ci-timeout-tests: FAIL - workflow not found: $ciPath"
    exit 2
}

$content = [System.IO.File]::ReadAllText($ciPath)

Write-Host 'A. real .github/workflows/ci.yml contract'
$timeouts = Get-CiJobTimeouts -Content $content
Assert 'A1 all seven jobs parsed' ($timeouts.Count -eq 7) ("parsed=" + (@($timeouts.Keys) -join ','))
$violations = @(Test-CiTimeoutContract -Timeouts $timeouts)
Assert 'A2 timeout contract holds' ($violations.Count -eq 0) ($violations -join '; ')
foreach ($j in $script:HeavyJobs) {
    $v = $timeouts[$j]
    Assert "A3 $j >= $($script:HeavyMinTimeout)" (($null -ne $v) -and ([int]$v -ge $script:HeavyMinTimeout)) "value=$v"
}
foreach ($j in $script:LightJobs) {
    $v = $timeouts[$j]
    Assert "A4 $j == $($script:LightTimeout)" (($null -ne $v) -and ([int]$v -eq $script:LightTimeout)) "value=$v"
}

Write-Host 'B. regression fixtures fail closed'
$regressed = $content -replace "(?s)(  selftest_ps7:\s*\r?\n(?:    [^\r\n]*\r?\n)*?    timeout-minutes: )45", '${1}10'
$regressedTimeouts = Get-CiJobTimeouts -Content $regressed
$rv = @(Test-CiTimeoutContract -Timeouts $regressedTimeouts)
Assert 'B1 heavy job regressed to 10 is caught' ($rv.Count -ge 1 -and (($rv -join '; ') -match 'selftest_ps7')) ($rv -join '; ')

$regressed2 = $content -replace "(?s)(  dispatch_ps7:\s*\r?\n(?:    [^\r\n]*\r?\n)*?    timeout-minutes: )45", '${1}44'
$rv2 = @(Test-CiTimeoutContract -Timeouts (Get-CiJobTimeouts -Content $regressed2))
Assert 'B2 dispatch_ps7 at 44 is caught' ($rv2.Count -ge 1 -and (($rv2 -join '; ') -match 'dispatch_ps7')) ($rv2 -join '; ')

$regressed3 = $content -replace "(?s)(  targeted_tool_tests:\s*\r?\n(?:    [^\r\n]*\r?\n)*?    timeout-minutes: )45", '${1}30'
$rv3 = @(Test-CiTimeoutContract -Timeouts (Get-CiJobTimeouts -Content $regressed3))
Assert 'B3 targeted_tool_tests at 30 is caught' ($rv3.Count -ge 1 -and (($rv3 -join '; ') -match 'targeted_tool_tests')) ($rv3 -join '; ')

$regressed4 = $content -replace "(?s)(  selftest:\s*\r?\n(?:    [^\r\n]*\r?\n)*?    timeout-minutes: )10", '${1}20'
$rv4 = @(Test-CiTimeoutContract -Timeouts (Get-CiJobTimeouts -Content $regressed4))
Assert 'B4 light job raised above 10 is caught' ($rv4.Count -ge 1 -and (($rv4 -join '; ') -match 'selftest')) ($rv4 -join '; ')

$fixture = @(
    'jobs:',
    '  changes:',
    '    timeout-minutes: 10',
    '  selftest_ps7:',
    '    name: Self-tests (PowerShell 7)',
    '    timeout-minutes: 45',
    '    steps:',
    '      - name: Step with its own timeout',
    '        timeout-minutes: 3',
    '  dispatch_ps7:',
    '    name: Dispatch suites (PowerShell 7)',
    '    timeout-minutes: 45',
    '  targeted_tool_tests:',
    '    timeout-minutes: 45',
    '  preflight:',
    '    timeout-minutes: 10',
    '  factory_modules_verify:',
    '    timeout-minutes: 10',
    '  selftest:',
    '    timeout-minutes: 10',
    '',
    'permissions:',
    '  contents: read'
) -join "`n"
$fx = Get-CiJobTimeouts -Content $fixture
Assert 'C1 step-level timeout ignored, job timeout kept' ($fx['selftest_ps7'] -eq 45) "value=$($fx['selftest_ps7'])"
Assert 'C2 parser stops at end of jobs block' (-not $fx.Contains('permissions')) ("keys=" + (@($fx.Keys) -join ','))
Assert 'C3 fixture passes the contract' (@(Test-CiTimeoutContract -Timeouts $fx).Count -eq 0) ((@(Test-CiTimeoutContract -Timeouts $fx)) -join '; ')

$missing = $fixture -replace '(?m)^  selftest_ps7:\r?\n    name: Self-tests \(PowerShell 7\)\r?\n    timeout-minutes: 45\r?\n', "  selftest_ps7:`n    name: Self-tests (PowerShell 7)`n"
$mv = @(Test-CiTimeoutContract -Timeouts (Get-CiJobTimeouts -Content $missing))
Assert 'C4 missing job timeout is caught' ($mv.Count -ge 1 -and (($mv -join '; ') -match 'selftest_ps7 has no timeout-minutes')) ($mv -join '; ')

$unclassified = $fixture -replace '(?m)^  selftest:\r?\n', "  new_heavy_job:`n    timeout-minutes: 45`n  selftest:`n"
$uv = @(Test-CiTimeoutContract -Timeouts (Get-CiJobTimeouts -Content $unclassified))
Assert 'C5 unclassified job is caught' ($uv.Count -ge 1 -and (($uv -join '; ') -match 'unclassified job new_heavy_job')) ($uv -join '; ')

Write-Host ''
Write-Host ("ci-timeout-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
