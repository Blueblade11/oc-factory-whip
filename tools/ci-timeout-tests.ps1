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
      - every job in the file is classified (fail closed on a new job),
      - queue-wait telemetry contract (T1183): tools/ci-wait-probe.ps1 exists,
        its default heavy timeout matches the policy heavy value, its queue
        warning threshold and risk margin sit inside that timeout, and it is
        read-only (no mutating gh verbs).

    Fixture negatives prove the contract check itself catches a regressed
    timeout, a missing timeout, an unclassified job, and that step-level
    timeout-minutes lines are never mistaken for job-level ones.

    Section D guards dispatch-cap scope (T1157): CI and the swarm idle-drain
    doc must never hardcode 20 as a hard dispatch cap or ceiling, so an
    owner-raised board MaxParallel (for example 40) stays compatible. D-249's
    cap of 2 is scoped to host-local model/worker slots only and must not be
    restated as a swarm dispatch ceiling.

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

function Get-HardCap20Hits {
    # Returns the trimmed lines that present 20 as a hard dispatch cap/ceiling.
    # Historical mentions ("while MaxParallel=20 slots sat empty") carry no
    # cap/ceiling word and are deliberately not flagged; an owner-raised value
    # such as MaxParallel=40 is clean.
    param([string]$Text)
    $hits = @()
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = [string]$raw
        if ($line -match '(?i)^\s*max-?parallel\s*:\s*20\s*$') { $hits += $line.Trim(); continue }
        if ($line -match '(?i)max-?parallel\s*[:=]\s*20\b[^\r\n]{0,80}\b(cap|ceiling|limit|hard|fixed|maximum)\b') { $hits += $line.Trim(); continue }
        if ($line -match '(?i)\b(cap|ceiling|limit)\b[^\r\n.]{0,40}\b20\b') { $hits += $line.Trim(); continue }
        if ($line -match '(?i)\b20\b[^\r\n.]{0,25}\b(cap|ceiling)\b') { $hits += $line.Trim(); continue }
    }
    return @($hits)
}

function Test-D249LocalScope {
    # The drain doc must call out D-249 as host-local slot scope, never a swarm
    # dispatch cap.
    param([string]$Text)
    return (($Text -match '(?i)D-249') -and ($Text -match '(?i)\blocal\b'))
}

$script:SwarmDrainDocPath = Join-Path $repoRoot 'docs\workflow\swarm-idle-drain.md'
$script:CiDocPath = Join-Path $repoRoot 'docs\workflow\ci-timeout-policy.md'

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

Write-Host 'D. dispatch-cap scope (MaxParallel=40 compatible; D-249 local-slot only)'
$ciHits = @(Get-HardCap20Hits -Text $content)
Assert 'D1 ci.yml hardcodes no cap-20 dispatch ceiling' ($ciHits.Count -eq 0) ($ciHits -join ' | ')

$ciDocHits = @()
$ciDocExists = Test-Path -LiteralPath $script:CiDocPath -PathType Leaf
if ($ciDocExists) {
    $ciDocHits = @(Get-HardCap20Hits -Text ([System.IO.File]::ReadAllText($script:CiDocPath)))
}
Assert 'D2 ci-timeout-policy.md hardcodes no cap-20 dispatch ceiling' ($ciDocExists -and ($ciDocHits.Count -eq 0)) $(if ($ciDocExists) { $ciDocHits -join ' | ' } else { "missing doc: $($script:CiDocPath)" })

if (Test-Path -LiteralPath $script:SwarmDrainDocPath -PathType Leaf) {
    $drainText = [System.IO.File]::ReadAllText($script:SwarmDrainDocPath)
    $drainHits = @(Get-HardCap20Hits -Text $drainText)
    Assert 'D3 swarm-idle-drain.md hardcodes no cap-20 dispatch ceiling' ($drainHits.Count -eq 0) ($drainHits -join ' | ')
    Assert 'D4 swarm-idle-drain.md scopes D-249 to host-local slots' (Test-D249LocalScope -Text $drainText)
}
else {
    Assert 'D3 swarm-idle-drain.md absent on this branch (guard activates after the drain protocol merges)' $true
    Assert 'D4 D-249 local-slot scope check deferred until the drain doc exists' $true
}

$capFixture = "Owner-approved ``MaxParallel=20`` is the dispatch slot ceiling used by the board.`n"
$capHits = @(Get-HardCap20Hits -Text $capFixture)
Assert 'D5 doc line presenting MaxParallel=20 as the dispatch ceiling is caught' ($capHits.Count -ge 1) ($capHits -join ' | ')

$wfFixture = "jobs:`n  selftest:`n    strategy:`n      max-parallel: 20`n"
$wfHits = @(Get-HardCap20Hits -Text $wfFixture)
Assert 'D6 workflow max-parallel: 20 hard cap is caught' ($wfHits.Count -ge 1) ($wfHits -join ' | ')

$historyFixture = "An orchestrator paused dispatch while ``MaxParallel=20`` dispatch slots sat empty.`n"
$histHits = @(Get-HardCap20Hits -Text $historyFixture)
Assert 'D7 historical MaxParallel=20 mention without cap wording is not flagged' ($histHits.Count -eq 0) ($histHits -join ' | ')

$raisedFixture = "Owner-approved ``MaxParallel=40`` is the dispatch slot ceiling used by the board. D-249's cap of 2 is scoped to local model/worker slots.`n"
Assert 'D8 raised MaxParallel=40 wording is compatible and clean' ((@(Get-HardCap20Hits -Text $raisedFixture).Count -eq 0) -and (Test-D249LocalScope -Text $raisedFixture))
Write-Host 'E. queue-wait telemetry contract (tools/ci-wait-probe.ps1)'
$probePath = Join-Path $repoRoot 'tools\ci-wait-probe.ps1'
$probeExists = Test-Path -LiteralPath $probePath -PathType Leaf
Assert 'E1 ci-wait-probe.ps1 exists' $probeExists $probePath
$probeText = ''
if ($probeExists) { $probeText = [System.IO.File]::ReadAllText($probePath) }

function Get-ProbeIntDefault {
    param([string]$Text, [string]$ParamName)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $m = [regex]::Match($Text, ('\[int\]\$' + [regex]::Escape($ParamName) + '\s*=\s*(\d+)'))
    if (-not $m.Success) { return $null }
    return [int]$m.Groups[1].Value
}

$probeHeavy = Get-ProbeIntDefault -Text $probeText -ParamName 'HeavyTimeoutMin'
$probeWarn = Get-ProbeIntDefault -Text $probeText -ParamName 'WarnQueueSec'
$probeMargin = Get-ProbeIntDefault -Text $probeText -ParamName 'RiskMarginMin'
Assert 'E2 probe default HeavyTimeoutMin matches policy heavy timeout' (
    ($null -ne $probeHeavy) -and ($probeHeavy -eq $script:HeavyMinTimeout)) "probe=$probeHeavy policy=$($script:HeavyMinTimeout)"
Assert 'E3 probe WarnQueueSec >= 60 and below heavy timeout' (
    ($null -ne $probeWarn) -and ($probeWarn -ge 60) -and ($probeWarn -lt ($script:HeavyMinTimeout * 60))) "probe=$probeWarn"
Assert 'E4 probe RiskMarginMin positive and below heavy timeout' (
    ($null -ne $probeMargin) -and ($probeMargin -gt 0) -and ($probeMargin -lt $script:HeavyMinTimeout)) "probe=$probeMargin"
$probeMutating = @()
foreach ($needle in @('run cancel', 'run rerun', 'run delete', "'--method'", '"--method"', '-X POST', '-X PATCH', '-X DELETE')) {
    if ($probeText.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $probeMutating += $needle }
}
Assert 'E5 probe is read-only (no mutating gh verbs/flags)' (
    $probeExists -and ($probeMutating.Count -eq 0)) ("hits=" + ($probeMutating -join ','))
Assert 'E6 probe documents the policy reference' (
    $probeExists -and ($probeText -match 'docs/workflow/ci-timeout-policy\.md'))

Write-Host ''
Write-Host ("ci-timeout-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
