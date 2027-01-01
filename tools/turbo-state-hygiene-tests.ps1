#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic turbo runtime-state hygiene tests (T506 / #655).

.DESCRIPTION
    Proves the dispatch gate fails closed to turbo OFF (normal throttle/queue
    evaluation) when tools/dispatch-turbo.json is absent, and that the repo
    .gitignore covers every runtime-state file written by the gate family.
    All gate invocations inject a nonexistent -TurboPolicyPath and temp
    state/queue/baseline paths, so no repo file is read or written by the gate.

    Run with either edition:
      pwsh -NoProfile -File tools/turbo-state-hygiene-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/turbo-state-hygiene-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$gate = Join-Path $root 'dispatch-gate.ps1'
$turbo = Join-Path $root 'dispatch-turbo.ps1'
$gitignore = Join-Path (Split-Path -Parent $root) '.gitignore'
foreach ($f in @($gate, $turbo, $gitignore)) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Write-Error "missing $f"; exit 2 }
}

$hostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Tool {
    param([string]$Script, [string[]]$ToolArgs)
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $Script @ToolArgs 2>&1 | Out-String
    }
    finally { $ErrorActionPreference = $oldEap }
    return @{ exit = $LASTEXITCODE; out = $out }
}

$work = Join-Path $env:TEMP ('turbo-state-hygiene-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# T1160 (#665): hermetic home. The agent-pin override guard (D-254) resolves a
# DEFAULT config at <home>/.config/opencode/opencode.json when the caller passes
# no -AgentPinConfigPath; on a host with a local-model pin that hard-BLOCKS every
# gate CLI call. Point USERPROFILE at an empty temp home so the default config is
# absent -> "no agents => no pins => PASS" regardless of host pins (env restored
# in the finally block).
$prevUserProfile = $env:USERPROFILE
$fakeHome = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $fakeHome | Out-Null
$env:USERPROFILE = $fakeHome
$absentTurbo = Join-Path $work 'no-such-dir\dispatch-turbo.json'
$statePath = Join-Path $work 'gate-state.json'
$queuePath = Join-Path $work 'dispatch-queue.json'
$baselinePath = Join-Path $work 'dispatch-baseline.json'
$now = '2026-12-22T10:00:00Z'
# T554 (#729): hermetic model-drift-guard bypass for every gate invocation.
# Without it the gate runs the guard against $HOME/.config/opencode/opencode.json;
# on hosts without that config (bare CI runners) the guard FAILs and the gate
# writes "[WARN] MODEL-DRIFT-WARN: ..." to stderr, which Invoke-Tool's 2>&1
# capture merges into the output and ConvertFrom-Json then rejects (same
# contamination class as the T541/#695 N9 failure, fixed in a10fa77).
$guardNoop = Join-Path $env:TEMP 'no-such-guard.ps1'
# T569 (#748): default-on owner lease - pin a hermetic live owner fixture so
# the gate assertions below exercise their branches (env restored in finally).
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'turbo-state-hygiene-tests'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'turbo-state-hygiene-tests'

try {
    Write-Host 'A. repo hygiene'
    Assert 'A1 repo dispatch-turbo.json absent' (-not (Test-Path -LiteralPath (Join-Path $root 'dispatch-turbo.json')))
    $ignoreLines = @(Get-Content -LiteralPath $gitignore | ForEach-Object { $_.Trim() })
    foreach ($runtime in @(
        'tools/dispatch-turbo.json',
        'tools/dispatch-baseline.json',
        'tools/dispatch-gate-state.json',
        'tools/dispatch-queue.json',
        'tools/dispatch-telemetry-cache.json'
    )) {
        Assert "A2 .gitignore ignores $runtime" ($ignoreLines -contains $runtime)
    }
    Assert 'A3 source policy dispatch-exempt.json not ignored' (-not ($ignoreLines -contains 'tools/dispatch-exempt.json'))

    Write-Host 'B. absent turbo policy -> fail-closed (turbo OFF, no silent bypass)'
    $saturated = @('-Json', '-ModelDriftGuardPath', $guardNoop, '-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99',
        '-LogicalCpus', '28', '-StatePath', $statePath, '-BaselinePath', $baselinePath,
        '-Now', $now, '-NoRecord', '-TurboPolicyPath', $absentTurbo)
    $r = Invoke-Tool $gate $saturated
    $j = $null
    try { $j = $r.out | ConvertFrom-Json } catch { }
    Assert 'B1 saturated host HOLDs with turbo policy absent' ($r.exit -eq 2 -and $null -ne $j -and $j.verdict -eq 'HOLD' -and $j.cpuPercent -eq 99) "exit=$($r.exit) out=$($r.out)"
    Assert 'B2 no turbo short-circuit banner/flag in JSON' ($null -ne $j -and -not ($j.PSObject.Properties.Name -contains 'turbo'))
    Assert 'B3 throttle reason evaluated, not bypassed' ($null -ne $j -and [string]$j.reason -match 'CPU load 99%') "reason=$($j.reason)"

    $plainArgs = @('-ModelDriftGuardPath', $guardNoop, '-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99',
        '-LogicalCpus', '28', '-StatePath', $statePath, '-BaselinePath', $baselinePath,
        '-Now', $now, '-NoRecord', '-TurboPolicyPath', $absentTurbo)
    $r = Invoke-Tool $gate $plainArgs
    Assert 'B4 no [TURBO] banner with policy absent' ($r.exit -eq 2 -and $r.out -match '^\[HOLD\]' -and $r.out -notmatch '\[TURBO\]') "out=$($r.out)"

    Write-Host 'C. absent turbo policy -> normal throttle/queue evaluation'
    $lowArgs = @('-Json', '-ModelDriftGuardPath', $guardNoop, '-CpuPercent', '10', '-WaveThreads', '10', '-WaveProcs', '1',
        '-LogicalCpus', '16', '-StatePath', $statePath, '-BaselinePath', $baselinePath,
        '-Now', $now, '-NoRecord', '-TurboPolicyPath', $absentTurbo)
    $r = Invoke-Tool $gate $lowArgs
    $j = $null
    try { $j = $r.out | ConvertFrom-Json } catch { }
    Assert 'C1 low load GO through normal throttle path' ($r.exit -eq 0 -and $null -ne $j -and $j.verdict -eq 'GO' -and $j.cpuPercent -eq 10 -and [string]$j.reason -match 'stagger') "exit=$($r.exit) out=$($r.out)"
    Assert 'C2 throttle state path reported, no turbo flag' ($null -ne $j -and $j.statePath -eq $statePath -and -not ($j.PSObject.Properties.Name -contains 'turbo'))

    $qArgs = @('-Json', '-ModelDriftGuardPath', $guardNoop, '-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99',
        '-LogicalCpus', '28', '-StatePath', $statePath, '-QueuePath', $queuePath,
        '-BaselinePath', $baselinePath, '-Now', $now, '-Enqueue', '-Ticket', 'HYG1',
        '-TurboPolicyPath', $absentTurbo)
    $r = Invoke-Tool $gate $qArgs
    $j = $null
    try { $j = $r.out | ConvertFrom-Json } catch { }
    Assert 'C3 queue still evaluated with turbo policy absent' ($r.exit -eq 3 -and $null -ne $j -and $j.verdict -eq 'QUEUED' -and $j.queueDepth -eq 1 -and (Test-Path -LiteralPath $queuePath -PathType Leaf)) "exit=$($r.exit) out=$($r.out)"

    # dispatch-turbo.ps1 is #Requires -Version 7.0 (PS7-only policy, T397/#489).
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $r = Invoke-Tool $turbo @('-Status', '-PolicyPath', $absentTurbo)
        Assert 'C4 dispatch-turbo status defaults DISABLED when absent' ($r.exit -eq 0 -and $r.out -match 'DISABLED') "out=$($r.out)"
    }
    else {
        Assert 'C4 dispatch-turbo status skipped on PS5.1 (PS7-only tool)' $true
    }
    Assert 'C5 gate run did not create repo turbo state' (-not (Test-Path -LiteralPath (Join-Path $root 'dispatch-turbo.json')))
}
finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($fail -eq 0) { Write-Host "Results: $pass passed, 0 failed"; exit 0 }
Write-Host "Results: $pass passed, $fail failed ($($failures -join ', '))" -ForegroundColor Red
exit 1
