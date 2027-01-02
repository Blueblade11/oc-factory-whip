#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/dispatch-gate.ps1 + tools/dispatch-throttle.ps1 (D-232 / #386).

.DESCRIPTION
    Drives every branch with an injected clock, injected load samples and a temp
    state path: no CIM reads for the decision tests, no wall-clock dependence and
    no writes outside the temp state file. A few CLI integration cases spawn the
    gate in the current PowerShell edition (and, when installed, the other
    edition) with the same sample overrides.

    Run with either edition:
      pwsh -NoProfile -File tools/dispatch-gate-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/dispatch-gate-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$throttle = Join-Path $PSScriptRoot 'dispatch-throttle.ps1'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
if (-not (Test-Path -LiteralPath $throttle)) { Write-Error "missing $throttle"; exit 2 }
if (-not (Test-Path -LiteralPath $gate)) { Write-Error "missing $gate"; exit 2 }
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$remoteModel = [string]$hostAdapter.models.managedMid
$localModel = [string]$hostAdapter.models.localGpuAlt
$localModelSmall = [string]$hostAdapter.models.localGpu
$freeModel = [string]$hostAdapter.models.remoteFree
$residentModel = [string]$hostAdapter.models.resident
$residentProvider = [string]$hostAdapter.providers.resident
$localGpuProvider = [string]$hostAdapter.providers.localGpu
. $throttle

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('dispatch-gate-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
# Hermetic turbo-OFF fixture: CLI invocations must never inherit the repo-committed
# or host-runtime tools/dispatch-turbo.json (T499 / #642).
$turboOff = Join-Path $work 'dispatch-turbo-off.json'
[System.IO.File]::WriteAllText($turboOff, "{`n  `"turbo_enabled`": false,`n  `"reason`": `"hermetic gate test fixture`",`n  `"set_at`": null`n}`n", (New-Object System.Text.UTF8Encoding($false)))
# T569 (#748): default-on owner lease - the gate fails closed with verdict
# NO-OWNER (exit 2) when no live lease exists. Pin a hermetic live owner fixture
# matching the caller identity so the host-load/throttle assertions below still
# exercise their branches (env restored in the finally block).
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'dispatch-gate-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'dispatch-gate-tests-suite'
$now = '2026-12-22T10:00:00Z'
$nowT = ConvertTo-DispatchTime $now
$seq = 0
function New-StatePath { param([string]$Label) $script:seq++; return (Join-Path $work ("state-{0}-{1}.json" -f $script:seq, $Label)) }
function Get-ClockSec { param([int]$Seconds) return (Format-DispatchTimestamp $nowT.AddSeconds($Seconds)) }
function Seed-State {
    param([string]$Path, $Samples = @(), $Leases = @(), $Reservations = @())
    Write-DispatchThrottleState -Path $Path -State @{ LastDispatchAt = $null; Leases = @($Leases); Reservations = @($Reservations); Samples = @($Samples) }
}
function Get-State { param([string]$Path) Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }

try {
    # ========================================================================
    Write-Host 'A. heavy-child classification'
    $p = Get-DispatchChildCostProfile -ChildKind @()
    Assert 'A1 default child is standard / 16 threads' ($p.CostClass -eq 'standard' -and $p.Threads -eq 16) "class=$($p.CostClass) threads=$($p.Threads)"
    $p = Get-DispatchChildCostProfile -ChildKind @('godot')
    Assert 'A2 godot headless is heavy / 38 threads / x3' ($p.CostClass -eq 'heavy' -and $p.Threads -eq 38 -and $p.StaggerMultiplier -eq 3) "class=$($p.CostClass) threads=$($p.Threads) mult=$($p.StaggerMultiplier)"
    $p = Get-DispatchChildCostProfile -ChildKind @('harness')
    Assert 'A3 pwsh harness tree is heavy / 24 threads / x2' ($p.CostClass -eq 'heavy' -and $p.Threads -eq 24 -and $p.StaggerMultiplier -eq 2)
    $p = Get-DispatchChildCostProfile -ChildKind @('serve')
    Assert 'A4 opencode serve is heavy / x2.5' ($p.CostClass -eq 'heavy' -and $p.StaggerMultiplier -eq 2.5)
    $p = Get-DispatchChildCostProfile -ChildKind @('38')
    Assert 'A5 numeric thread estimate classifies heavy' ($p.CostClass -eq 'heavy' -and $p.Threads -eq 38)
    $p = Get-DispatchChildCostProfile -ChildKind @('godot', 'harness')
    Assert 'A6 mixed kinds sum threads, keep worst class' ($p.Threads -eq 62 -and $p.CostClass -eq 'heavy' -and $p.StaggerMultiplier -eq 3) "threads=$($p.Threads)"
    $p = Get-DispatchChildCostProfile -ChildKind @('no-such-kind')
    Assert 'A7 unknown kind falls back to standard with a note' ($p.CostClass -eq 'standard' -and @($p.Notes).Count -eq 1 -and (@($p.Notes) -join ' ') -match 'unknown child kind')
    $p = Get-DispatchChildCostProfile -ChildKind @('light')
    Assert 'A8 light child is light / x0.5' ($p.CostClass -eq 'light' -and $p.StaggerMultiplier -eq 0.5)

    # ========================================================================
    Write-Host 'B. GO/HOLD thresholds (injected samples, no state)'
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -NoRecord -Now $now
    Assert 'B1 low load -> GO' ($d.Verdict -eq 'GO') $d.Reason
    Assert 'B2 low load standard -> minimum stagger 4s' ($d.RecommendedDelaySec -eq 4) "delay=$($d.RecommendedDelaySec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 80 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -NoRecord -Now $now
    Assert 'B3 CPU at/over threshold -> HOLD' ($d.Verdict -eq 'HOLD' -and $d.RecommendedDelaySec -eq 30 -and $d.Reason -match 'CPU load 80%')
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 6 -WaveThreads 10 -LogicalCpus 16 -NoRecord -Now $now
    Assert 'B4 wave process trees at threshold -> HOLD' ($d.Verdict -eq 'HOLD' -and $d.RecommendedDelaySec -eq 20 -and $d.Reason -match '6 new heavy process trees')
    $d = Invoke-DispatchThrottleDecision -CpuPercent 60 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -NoRecord -Now $now
    Assert 'B5 moderate CPU -> GO with full stagger 8s' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 8) "delay=$($d.RecommendedDelaySec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 40 -LogicalCpus 16 -NoRecord -Now $now
    Assert 'B6 wave threads >= 2x cores -> GO with full stagger' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 8)
    $d = Invoke-DispatchThrottleDecision -CpuPercent 60 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind godot -NoRecord -Now $now
    Assert 'B7 heavy child scales the stagger (8 x3 = 24s)' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 24) "delay=$($d.RecommendedDelaySec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind light -NoRecord -Now $now
    Assert 'B8 light child halves the stagger (4 x0.5 -> 2s)' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 2) "delay=$($d.RecommendedDelaySec)"

    # ========================================================================
    Write-Host 'C. wave cooldown / stagger enforcement'
    $sp = New-StatePath 'cooldown'
    $d1 = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind godot -StatePath $sp -Now $now
    Assert 'C1 first heavy dispatch -> GO' ($d1.Verdict -eq 'GO')
    $d2 = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'C2 80s of heavy cooldown remaining -> HOLD' ($d2.Verdict -eq 'HOLD' -and $d2.CooldownRemainingSec -eq 80 -and $d2.RecommendedDelaySec -eq 80 -and $d2.Reason -match 'cooldown 80s') "cooldown=$($d2.CooldownRemainingSec) verdict=$($d2.Verdict)"
    $st = Get-State $sp
    Assert 'C3 HOLD does not record a new lease' (@($st.leases).Count -eq 1) "leases=$(@($st.leases).Count)"
    $d3 = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 70)
    Assert 'C4 20s cooldown remaining -> GO with 20s delay' ($d3.Verdict -eq 'GO' -and $d3.RecommendedDelaySec -eq 20 -and $d3.Reason -match 'cooldown 20s') "verdict=$($d3.Verdict) delay=$($d3.RecommendedDelaySec)"
    $d4 = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 200)
    Assert 'C5 expired cooldown -> GO with base delay' ($d4.Verdict -eq 'GO' -and $d4.CooldownRemainingSec -eq 0 -and $d4.RecommendedDelaySec -eq 4)
    $sp = New-StatePath 'cooldown-standard'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 5)
    Assert 'C6 standard child: 15s remaining -> GO delay 15 (min stagger under GO)' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 15) "delay=$($d.RecommendedDelaySec)"
    $sp = New-StatePath 'cooldown-light'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind light -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind light -StatePath $sp -Now (Get-ClockSec 2)
    Assert 'C7 light child: 8s remaining -> GO delay 8' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 8) "delay=$($d.RecommendedDelaySec)"
    $sp = New-StatePath 'cooldown-holdcfg'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 5) -HoldDelaySec 10
    Assert 'C8 -HoldDelaySec lowers the HOLD boundary' ($d.Verdict -eq 'HOLD' -and $d.RecommendedDelaySec -eq 15) "verdict=$($d.Verdict)"
    $sp = New-StatePath 'cooldown-prune'
    Seed-State -Path $sp -Leases @([ordered]@{ at = (Get-ClockSec -120); expiresAt = (Get-ClockSec -30); childKind = 'godot'; costClass = 'heavy'; threads = 38 })
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now $now
    $st = Get-State $sp
    Assert 'C9 expired lease pruned on write' (@($st.leases).Count -eq 1 -and (ConvertTo-DispatchTime @($st.leases)[0].expiresAt) -gt $nowT) "leases=$(@($st.leases).Count)"

    # ========================================================================
    Write-Host 'D. burst ramp-up detection'
    $sp = New-StatePath 'ramp-flat'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D1 flat wave -> no ramp' (-not $d.RampUp -and $d.Verdict -eq 'GO')
    $sp = New-StatePath 'ramp-threads'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 40 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D2 +30 wave threads -> HOLD ramp-up' ($d.RampUp -and $d.Verdict -eq 'HOLD' -and $d.RampDeltaThreads -eq 30 -and $d.Reason -match 'burst ramp-up') $d.Reason
    $st = Get-State $sp
    Assert 'D3 ramp HOLD records the sample but no lease' (@($st.samples).Count -eq 2 -and @($st.leases).Count -eq 1) "samples=$(@($st.samples).Count) leases=$(@($st.leases).Count)"
    $sp = New-StatePath 'ramp-cpu'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    $d = Invoke-DispatchThrottleDecision -CpuPercent 40 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D4 +20% CPU -> HOLD ramp-up' ($d.RampUp -and $d.Verdict -eq 'HOLD' -and $d.RampDeltaCpu -eq 20)
    $sp = New-StatePath 'ramp-stale'
    Seed-State -Path $sp -Samples @([ordered]@{ at = (Get-ClockSec -120); cpuPercent = 20; waveThreads = 10; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 60 -LogicalCpus 16 -StatePath $sp -Now $now
    Assert 'D5 sample outside the window -> no ramp' (-not $d.RampUp)
    $sp = New-StatePath 'ramp-drain'
    Seed-State -Path $sp -Samples @([ordered]@{ at = $now; cpuPercent = 20; waveThreads = 60; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D6 draining wave (negative delta) -> no ramp' (-not $d.RampUp)
    $sp = New-StatePath 'ramp-precedence'
    Seed-State -Path $sp `
        -Samples @([ordered]@{ at = $now; cpuPercent = 20; waveThreads = 10; waveProcs = 1 }) `
        -Leases @([ordered]@{ at = $now; expiresAt = (Get-ClockSec 60); childKind = 'godot'; costClass = 'heavy'; threads = 38 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 40 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 5)
    Assert 'D7 ramp-up takes precedence over cooldown HOLD' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'burst ramp-up' -and $d.CooldownRemainingSec -eq 55) "reason=$($d.Reason)"
    $sp = New-StatePath 'ramp-edge'
    Seed-State -Path $sp -Samples @([ordered]@{ at = $now; cpuPercent = 20; waveThreads = 10; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 30 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D8 delta exactly at threshold -> ramp' ($d.RampUp)
    $sp = New-StatePath 'ramp-below'
    Seed-State -Path $sp -Samples @([ordered]@{ at = $now; cpuPercent = 20; waveThreads = 10; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 20 -WaveProcs 1 -WaveThreads 29 -LogicalCpus 16 -StatePath $sp -Now (Get-ClockSec 10)
    Assert 'D9 delta just below threshold -> no ramp' (-not $d.RampUp)

    # ========================================================================
    Write-Host 'E. baseline capture / refresh'
    $bp = Join-Path $work 'baseline.json'
    $r = Get-DispatchBaselineRefresh -Path $bp -WaveProcs 0 -Now $now
    Assert 'E1 missing baseline -> needed and safe' ($r.Needed -and $r.Safe -and $r.ShouldRefresh -and $r.Reason -eq 'missing')
    Write-DispatchBaseline -Path $bp -Pids @(11, 22, 33) -Now $now | Out-Null
    $r = Get-DispatchBaselineRefresh -Path $bp -WaveProcs 0 -Now $now
    Assert 'E2 fresh baseline -> no refresh' ((-not $r.Needed) -and (-not $r.ShouldRefresh) -and $r.AgeMinutes -eq 0)
    $r = Get-DispatchBaselineRefresh -Path $bp -WaveProcs 0 -MaxAgeMin 1 -Now (Get-ClockSec 120)
    Assert 'E3 stale baseline -> needed' ($r.Needed -and $r.Reason -match 'stale')
    $r = Get-DispatchBaselineRefresh -Path $bp -WaveProcs 3 -MaxAgeMin 1 -Now (Get-ClockSec 120)
    Assert 'E4 wave active -> refresh deferred' ((-not $r.Safe) -and (-not $r.ShouldRefresh) -and $r.Reason -match 'wave active')
    $b = Read-DispatchBaseline -Path $bp
    Assert 'E5 baseline PID roundtrip' ((@($b.Pids) -join ',') -eq '11,22,33')
    Assert 'E6 baseline capturedAt roundtrip' ($b.CapturedAt -eq $nowT)
    [System.IO.File]::WriteAllText($bp, 'not-json')
    $r = Get-DispatchBaselineRefresh -Path $bp -WaveProcs 0 -Now $now
    Assert 'E7 corrupt baseline -> needed' ($r.Needed -and $r.Reason -match 'corrupt')
    $bp2 = Join-Path $work 'baseline-cli.json'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CaptureBaseline -BaselinePath $bp2 -Now $now 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'E8 CLI -CaptureBaseline exits 0 and reports' ($code -eq 0 -and $out -match 'Captured \d+ baseline PIDs') "exit=$code out=$out"
    $b = Read-DispatchBaseline -Path $bp2
    Assert 'E9 CLI baseline file contains PIDs' (@($b.Pids).Count -gt 0)
    $ctl = New-StatePath 'baseline-cli'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 0 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'E10 CLI fresh baseline -> not refreshed' ((-not $j.baselineRefreshed) -and $j.baselineRefreshReason -eq 'fresh') "reason=$($j.baselineRefreshReason)"
    Write-DispatchBaseline -Path $bp2 -Pids @(1, 2) -Now $nowT.AddHours(-48) | Out-Null
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 2 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'E11 CLI stale baseline + wave -> deferred' ((-not $j.baselineRefreshed) -and $j.baselineRefreshReason -match 'wave active') "reason=$($j.baselineRefreshReason)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -CpuPercent 10 -WaveThreads 10 -WaveProcs 0 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'E12 CLI stale baseline + idle -> refreshed' ($j.baselineRefreshed -and $j.baselineRefreshReason -eq 'refreshed') "reason=$($j.baselineRefreshReason)"

    # ========================================================================
    Write-Host 'F. state file behaviour'
    $sp = New-StatePath 'corrupt'
    [System.IO.File]::WriteAllText($sp, 'not-json')
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    Assert 'F1 corrupt state tolerated, decision still made' ($d.StateCorrupt -and $d.Verdict -eq 'GO')
    $j = Get-State $sp
    Assert 'F2 corrupt state rewritten as valid schema v1' ($j.schemaVersion -eq 1 -and @($j.leases).Count -eq 1)
    $sp = New-StatePath 'prune-sample'
    Seed-State -Path $sp -Samples @([ordered]@{ at = (Get-ClockSec -300); cpuPercent = 10; waveThreads = 5; waveProcs = 1 })
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    $j = Get-State $sp
    Assert 'F3 old sample pruned outside the window' (@($j.samples).Count -eq 1) "samples=$(@($j.samples).Count)"
    $sp = New-StatePath 'lease-fields'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind godot -StatePath $sp -Now $now
    $j = Get-State $sp
    $lease = @($j.leases)[0]
    $leaseSec = ((ConvertTo-DispatchTime $lease.expiresAt) - (ConvertTo-DispatchTime $lease.at)).TotalSeconds
    Assert 'F4 lease records kind/class/threads/90s' ($lease.childKind -eq 'godot' -and $lease.costClass -eq 'heavy' -and $lease.threads -eq 38 -and $leaseSec -eq 90) "kind=$($lease.childKind) sec=$leaseSec"
    Assert 'F5 lastDispatchAt recorded' ((ConvertTo-DispatchTime $j.lastDispatchAt) -eq $nowT)
    $zeroDir = Join-Path $work 'zero-writes'
    New-Item -ItemType Directory -Force -Path $zeroDir | Out-Null
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath (Join-Path $zeroDir 'state.json') -Now $now
    $files = @(Get-ChildItem -LiteralPath $zeroDir -Recurse -Force)
    Assert 'F6 decision writes exactly one state file' ($files.Count -eq 1 -and $files[0].Name -eq 'state.json') "files=$($files.Count)"
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath (Join-Path $zeroDir 'norecord.json') -Now $now -NoRecord
    Assert 'F7 -NoRecord writes nothing' ((-not (Test-Path -LiteralPath (Join-Path $zeroDir 'norecord.json'))) -and @(Get-ChildItem -LiteralPath $zeroDir -Recurse -Force).Count -eq 1)
    $nested = Join-Path $work 'nested\deep\state.json'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $nested -Now $now
    Assert 'F8 missing parent directory created' (Test-Path -LiteralPath $nested)
    $sp = New-StatePath 'sample-cap'
    $many = @()
    for ($i = 0; $i -lt 30; $i++) { $many += [ordered]@{ at = (Get-ClockSec (-1 * $i)); cpuPercent = 10; waveThreads = 5; waveProcs = 1 } }
    Seed-State -Path $sp -Samples $many
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now
    $j = Get-State $sp
    Assert 'F9 samples capped at 24' (@($j.samples).Count -eq 24) "samples=$(@($j.samples).Count)"

    # ========================================================================
    Write-Host 'G. CLI integration (injected samples, temp state)'
    $sp = New-StatePath 'cli-go'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G1 low load -> exit 0 GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code"
    Assert 'G2 JSON delay 4s, standard child' ($j.recommendedDelaySec -eq 4 -and $j.costClass -eq 'standard' -and (@($j.childKinds) -join ',') -eq 'standard')
    Assert 'G3 GO records the state file' (Test-Path -LiteralPath $sp)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G4 CPU saturation -> exit 2 HOLD' ($code -eq 2 -and $j.verdict -eq 'HOLD') "exit=$code"
    $sp = New-StatePath 'cli-heavy'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind godot -StatePath $sp -Now $now
    $code = $LASTEXITCODE
    Assert 'G5 godot dispatch -> exit 0' ($code -eq 0) "exit=$code"
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 5)
    $code = $LASTEXITCODE
    Assert 'G6 next dispatch inside heavy cooldown -> exit 2' ($code -eq 2) "exit=$code"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 80) -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G7 cooldown drained -> exit 0 with 10s delay' ($code -eq 0 -and $j.recommendedDelaySec -eq 10) "exit=$code delay=$($j.recommendedDelaySec)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath (Join-Path $env:TEMP 'g8-state.json') -Now $now -NoRecord 2>&1 | Out-String
    Assert 'G8 human line format' ($out -match '\[GO\] cpu=10% cores=16 waveTrees=1 waveThreads=10 .*child=standard delay=4s cooldown=0s - ') "out=$out"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath (Join-Path $env:TEMP 'g9-state.json') -EstimateChildCost godot -Now $now -NoRecord -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'G9 -EstimateChildCost alias classifies godot' ($j.costClass -eq 'heavy' -and $j.childThreads -eq 38) "class=$($j.costClass) threads=$($j.childThreads)"
    $sp = New-StatePath 'cli-norecord'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -NoRecord
    Assert 'G10 CLI -NoRecord writes no state' (-not (Test-Path -LiteralPath $sp))

    # ========================================================================
    Write-Host 'H. parse / edition checks'
    foreach ($f in @($gate, $throttle, $PSCommandPath)) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
        Assert "H parses: $(Split-Path -Leaf $f)" (@($errors).Count -eq 0) ((@($errors) | ForEach-Object { $_.Message }) -join '; ')
    }
    $otherHost = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    else {
        $c = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    if ($otherHost) {
        $out = & $otherHost -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath (Join-Path $env:TEMP 'h4-state.json') -Now $now -NoRecord -Json 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($PSVersionTable.PSEdition -eq 'Core') {
            # PS7-only policy (T400/#492): gate requires PS7, so Windows PowerShell 5.1 must reject it.
            Assert 'H4 PS5.1 host rejects PS7-only gate (#Requires)' ($code -ne 0 -and $out -match 'requires|7\.0|version') "exit=$code out=$out"
        } else {
            $j = $out | ConvertFrom-Json
            Assert 'H4 other PowerShell edition agrees (GO/delay 4)' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.recommendedDelaySec -eq 4) "exit=$code"
        }
    }
    else { Write-Host '  SKIP  H4 other PowerShell edition (not installed)' }

    # ========================================================================
    Write-Host 'I. determinism (canonical ordering / byte-identical replay)'

    function Invoke-GateRaw {
        param([string]$Exe, [string[]]$ArgList)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = (($ArgList | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"','\"') + '"' } else { $_ }
        }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.CreateNoWindow = $true
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $stdout = $p.StandardOutput.ReadToEnd()
        $stderr = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }
    function Get-FileBytesHex {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return '' }
        return ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($Path)))
    }

    # I1 tie-break: same ThreadCount, different PIDs -> PID asc
    $tieWave = @(
        [ordered]@{ ProcessId = 400; Name = 'pwsh'; ThreadCount = 20; MB = 100 },
        [ordered]@{ ProcessId = 200; Name = 'node'; ThreadCount = 20; MB = 90 },
        [ordered]@{ ProcessId = 300; Name = 'godot'; ThreadCount = 38; MB = 500 },
        [ordered]@{ ProcessId = 100; Name = 'pwsh'; ThreadCount = 20; MB = 80 }
    )
    $sorted = @(Get-DispatchSortedWave $tieWave)
    $order = (($sorted | ForEach-Object { "$($_.ThreadCount):$($_.ProcessId)" }) -join ',')
    Assert 'I1 tie-break sorts by ThreadCount desc then ProcessId asc' ($order -eq '38:300,20:100,20:200,20:400') "order=$order"

    # I2 PID sort numeric ascending + unique
    $pids = Get-DispatchSortedPids @(33, 2, 10, 2, 1, 100)
    Assert 'I2 PIDs sorted numerically ascending and unique' ((@($pids) -join ',') -eq '1,2,10,33,100') "pids=$(@($pids) -join ',')"

    # I3 baseline capture writes sorted PIDs and canonical JSON (LF, no BOM)
    $bp = Join-Path $work 'baseline-canon.json'
    Write-DispatchBaseline -Path $bp -Pids @(33, 2, 10, 2, 1) -Now $now | Out-Null
    $bytes = [System.IO.File]::ReadAllBytes($bp)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.IO.File]::ReadAllText($bp)
    $hasCr = $text.Contains("`r")
    $j = $text | ConvertFrom-Json
    $tsOk = ($text -match '"capturedAt": "2026-12-22T10:00:00Z"')
    Assert 'I3 baseline canonical: no BOM, LF-only, sorted PIDs, normalized timestamp' ((-not $hasBom) -and (-not $hasCr) -and ((@($j.baselinePids) -join ',') -eq '1,2,10,33') -and $tsOk) "bom=$hasBom cr=$hasCr pids=$(@($j.baselinePids) -join ',') ts=$($j.capturedAt)"

    # I4 repeated baseline writes are byte-identical
    $bpA = Join-Path $work 'baseline-a.json'
    $bpB = Join-Path $work 'baseline-b.json'
    Write-DispatchBaseline -Path $bpA -Pids @(5, 3, 4, 1, 2) -Now $now | Out-Null
    Write-DispatchBaseline -Path $bpB -Pids @(5, 3, 4, 1, 2) -Now $now | Out-Null
    Assert 'I4 repeated baseline writes byte-identical' ((Get-FileBytesHex $bpA) -eq (Get-FileBytesHex $bpB))

    # I5 CLI JSON output byte-identical across two runs with identical snapshot+clock+state
    $snap = Join-Path $work 'snapshot.json'
    $snapObj = [ordered]@{
        cpuPercent   = 10
        logicalCpus  = 16
        waveProcs    = 3
        waveThreads  = 58
        baselinePids = @(100, 200, 300)
        waveProcesses = @(
            [ordered]@{ ProcessId = 400; Name = 'pwsh'; ThreadCount = 20; MB = 100 },
            [ordered]@{ ProcessId = 2000; Name = 'node'; ThreadCount = 20; MB = 90 },
            [ordered]@{ ProcessId = 300; Name = 'godot'; ThreadCount = 38; MB = 500 }
        )
    }
    $snapJson = ConvertTo-DispatchCanonicalJson -Object $snapObj -Depth 6
    Write-DispatchCanonicalText -Path $snap -Text $snapJson
    $stateFixed = New-StatePath 'idem-fixed'
    $baseArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$gate,'-ModelDriftGuardPath',(Join-Path $env:TEMP 'no-such-guard.ps1'),'-TurboPolicyPath',$turboOff,'-SnapshotPath',$snap,'-StatePath',$stateFixed,'-Now',$now,'-NoRecord','-Json','-ChildKind','harness')
    $r1 = Invoke-GateRaw -Exe $hostExe -ArgList $baseArgs
    $r2 = Invoke-GateRaw -Exe $hostExe -ArgList $baseArgs
    Assert 'I5 identical snapshot+clock -> byte-identical JSON stdout' ($r1.ExitCode -eq $r2.ExitCode -and $r1.Stdout -eq $r2.Stdout -and $r1.Stdout.Length -gt 0) "exit1=$($r1.ExitCode) exit2=$($r2.ExitCode) len1=$($r1.Stdout.Length) len2=$($r2.Stdout.Length)"
    Assert 'I5b JSON is LF-only and no BOM' ((-not $r1.Stdout.Contains("`r")) -and ($r1.Stdout.Length -eq 0 -or [int]$r1.Stdout[0] -ne 0xFEFF)) "cr=$($r1.Stdout.Contains("`r")) bom=$($r1.Stdout.Length -gt 0 -and [int]$r1.Stdout[0] -eq 0xFEFF)"
    $j = $r1.Stdout | ConvertFrom-Json
    $topOrder = (($j.topWave | ForEach-Object { "$($_.ThreadCount):$($_.ProcessId)" }) -join ',')
    Assert 'I5c topWave tie-break in JSON is deterministic' ($topOrder -eq '38:300,20:400,20:2000') "order=$topOrder"

    # I6 no wall-clock dependence when clock injected (same clock, different real invocation times)
    $r3 = Invoke-GateRaw -Exe $hostExe -ArgList $baseArgs
    Assert 'I6 repeated run with injected clock is byte-identical' ($r3.Stdout -eq $r1.Stdout -and $r3.ExitCode -eq $r1.ExitCode)

    # I7 snapshot replay with explicit clock produces same verdict/delay as overrides
    $spOver = New-StatePath 'override-ref'
    $spSnap = New-StatePath 'snapshot-ref'
    $outOver = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 58 -WaveProcs 3 -LogicalCpus 16 -ChildKind harness -StatePath $spOver -Now $now -NoRecord -Json 2>&1 | Out-String
    $outSnap = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -SnapshotPath $snap -ChildKind harness -StatePath $spSnap -Now $now -NoRecord -Json 2>&1 | Out-String
    $jOver = $outOver | ConvertFrom-Json
    $jSnap = $outSnap | ConvertFrom-Json
    Assert 'I7 snapshot replay matches override decision' ($jOver.verdict -eq $jSnap.verdict -and $jOver.recommendedDelaySec -eq $jSnap.recommendedDelaySec -and $jOver.costClass -eq $jSnap.costClass -and $jOver.waveProcessTrees -eq $jSnap.waveProcessTrees -and $jOver.waveThreads -eq $jSnap.waveThreads) "over=$($jOver.verdict)/$($jOver.recommendedDelaySec) snap=$($jSnap.verdict)/$($jSnap.recommendedDelaySec)"

    # I8 PS7-only policy (T400/#492): PS5.1 host must reject the gate (#Requires 7.0).
    $otherHost2 = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c2 = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c2) { $otherHost2 = $c2.Source }
    } else {
        $c2 = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c2) { $otherHost2 = $c2.Source }
    }
    if ($otherHost2) {
        $rOther = Invoke-GateRaw -Exe $otherHost2 -ArgList $baseArgs
        if ($PSVersionTable.PSEdition -eq 'Core') {
            Assert 'I8 PS5.1 host rejects PS7-only gate (#Requires)' ($rOther.ExitCode -ne 0 -and ($rOther.Stdout + $rOther.Stderr) -match 'requires|7\.0|version') "hostExit=$($r1.ExitCode) otherExit=$($rOther.ExitCode) otherOut=$($rOther.Stdout)"
        } else {
            Assert 'I8 other PS edition agrees (byte-identical JSON stdout)' ($rOther.ExitCode -eq $r1.ExitCode -and $rOther.Stdout -eq $r1.Stdout) "hostExit=$($r1.ExitCode) otherExit=$($rOther.ExitCode) hostLen=$($r1.Stdout.Length) otherLen=$($rOther.Stdout.Length)"
        }
    } else {
        Write-Host '  SKIP  I8 other PowerShell edition (not installed)'
    }

    # I9 canonical JSON helper emits LF-only + trailing LF
    $canon = ConvertTo-DispatchCanonicalJson -Object ([ordered]@{ b = 2; a = 1 }) -Depth 2
    Assert 'I9 canonical JSON LF-only with trailing LF' ((-not $canon.Contains("`r")) -and $canon.EndsWith("`n") -and $canon.Contains('"b"'))

    # I10 -NoRecord on refresh does not write baseline
    $bpNr = Join-Path $work 'baseline-norecord.json'
    Write-DispatchBaseline -Path $bpNr -Pids @(9, 8) -Now $nowT.AddHours(-48) | Out-Null
    $before = Get-FileBytesHex $bpNr
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RefreshBaseline -BaselinePath $bpNr -StatePath (New-StatePath 'nr-refresh') -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 0 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    $after = Get-FileBytesHex $bpNr
    Assert 'I10 -NoRecord refresh does not write baseline file' ((-not $j.baselineRefreshed) -and $j.baselineRefreshReason -match 'norecord' -and $before -eq $after) "reason=$($j.baselineRefreshReason)"

    # I11 -IdleOnly capture refuses when wave active
    $bpBusy = Join-Path $work 'baseline-busy.json'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CaptureBaseline -IdleOnly -BaselinePath $bpBusy -SnapshotPath $snap -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'I11 -IdleOnly capture refuses when wave active' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and (-not (Test-Path -LiteralPath $bpBusy))) "exit=$code verdict=$($j.verdict) exists=$(Test-Path -LiteralPath $bpBusy)"

    # I12 -IdleOnly capture succeeds when idle
    $bpIdle = Join-Path $work 'baseline-idle.json'
    $snapIdle = Join-Path $work 'snapshot-idle.json'
    $idleObj = [ordered]@{ cpuPercent = 5; logicalCpus = 16; waveProcs = 0; waveThreads = 0; baselinePids = @(30, 10, 20); waveProcesses = @() }
    Write-DispatchCanonicalText -Path $snapIdle -Text (ConvertTo-DispatchCanonicalJson -Object $idleObj -Depth 6)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CaptureBaseline -IdleOnly -BaselinePath $bpIdle -SnapshotPath $snapIdle -Now $now 2>&1 | Out-String
    $code = $LASTEXITCODE
    $b = Read-DispatchBaseline -Path $bpIdle
    Assert 'I12 -IdleOnly capture succeeds when idle with sorted PIDs' ($code -eq 0 -and ((@($b.Pids) -join ',') -eq '10,20,30')) "exit=$code pids=$(@($b.Pids) -join ',')"

    # I13 -NoRecord capture does not write baseline
    $bpNr2 = Join-Path $work 'baseline-norecord-cap.json'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CaptureBaseline -BaselinePath $bpNr2 -SnapshotPath $snapIdle -Now $now -NoRecord 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'I13 -NoRecord capture does not write baseline' ($code -eq 0 -and (-not (Test-Path -LiteralPath $bpNr2)) -and $out -match 'skipped') "exit=$code exists=$(Test-Path -LiteralPath $bpNr2) out=$out"

    # ========================================================================
    Write-Host 'J. memory pressure (thrash signature, T447 / #541)'
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 1400
    Assert 'J1 high page-ins + low free memory -> thrash' ($m.Thrash -and $m.LowFree -and $m.HighPageIn -and $m.Reason -match 'memory pressure thrash') "reason=$($m.Reason)"
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 24000 -TotalMB 32768 -MemoryCompressionMB 100
    Assert 'J2 high page-ins but ample free memory -> no thrash' (-not $m.Thrash)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 20 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 100
    Assert 'J3 low free memory without paging -> no thrash' (-not $m.Thrash)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec -1 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 1400
    Assert 'J4 large Memory Compression + low free -> thrash even without a page-in probe' ($m.Thrash -and $m.HighCompression -and $m.Reason -match 'memory compression')
    $m = Get-DispatchMemoryPressure -PagesInputPerSec -1 -AvailableMB 24000 -TotalMB 32768 -MemoryCompressionMB 1400
    Assert 'J5 large Memory Compression with ample free memory -> no thrash' (-not $m.Thrash)
    $m = Get-DispatchMemoryPressure
    Assert 'J6 no memory inputs -> not measured, no thrash' ((-not $m.Thrash) -and $m.AvailableMB -eq -1 -and $m.FreePercent -eq -1)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 499 -AvailableMB 2048 -TotalMB 32768
    Assert 'J7 page-ins below the default threshold -> no thrash' (-not $m.Thrash)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 500 -AvailableMB 2048 -TotalMB 32768
    Assert 'J8 page-ins exactly at the threshold -> high (>= semantics)' ($m.HighPageIn -and $m.Thrash)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 2048 -TotalMB 32768 -ThrashPageInPerSec 5000
    Assert 'J9 threshold override raises the page-in cutoff -> no thrash' (-not $m.Thrash)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 2048
    Assert 'J10 total memory unknown -> absolute free-MB fallback flags low memory' ($m.LowFree -and $m.Thrash -and $m.FreePercent -eq -1)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 8192
    Assert 'J11 total memory unknown + 8GB free -> not low' (-not $m.LowFree)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 6553 -TotalMB 32768
    Assert 'J12 just below 20% free -> low' ($m.LowFree)
    $m = Get-DispatchMemoryPressure -PagesInputPerSec 2283 -AvailableMB 6554 -TotalMB 32768
    Assert 'J13 just above 20% free -> not low' (-not $m.LowFree)
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -NoRecord -Now $now -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768
    Assert 'J14 memory thrash holds regardless of the CPU verdict' ($d.Verdict -eq 'HOLD' -and $d.MemoryThrash -and $d.RecommendedDelaySec -eq 30 -and $d.Reason -match 'memory pressure thrash') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -ChildKind light -Lightweight -NoRecord -Now $now -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768
    Assert 'J15 memory thrash is not overridden by the lightweight exemption' ($d.Verdict -eq 'HOLD' -and $d.MemoryThrash)
    $sp = New-StatePath 'mem-hold'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -Now $now -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768
    $st = Get-State $sp
    Assert 'J16 memory HOLD records the sample but no lease' (@($st.samples).Count -eq 1 -and @($st.leases).Count -eq 0) "samples=$(@($st.samples).Count) leases=$(@($st.leases).Count)"

    # ========================================================================
    Write-Host 'K. sustained load / wave-thread ratio (T447 / #541)'
    $sp = New-StatePath 'sustained'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K1 3 prior edge samples + current edge sample -> sustained HOLD' ($d.Verdict -eq 'HOLD' -and $d.SustainedHold -and $d.ConsecutiveHighSamples -eq 4 -and $d.Reason -match 'sustained load') "verdict=$($d.Verdict) n=$($d.ConsecutiveHighSamples) reason=$($d.Reason)"
    $sp = New-StatePath 'sustained-short'
    Seed-State -Path $sp -Samples @([ordered]@{ at = (Get-ClockSec -20); cpuPercent = 70; waveThreads = 10; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K2 only one prior edge sample -> GO' ($d.Verdict -eq 'GO' -and -not $d.SustainedHold -and $d.ConsecutiveHighSamples -eq 2) "verdict=$($d.Verdict) n=$($d.ConsecutiveHighSamples)"
    $sp = New-StatePath 'sustained-drop'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 40 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K3 current reading dropped -> no sustained hold from stale history' ($d.Verdict -eq 'GO' -and -not $d.SustainedHold -and $d.ConsecutiveHighSamples -eq 0) "verdict=$($d.Verdict) n=$($d.ConsecutiveHighSamples)"
    $sp = New-StatePath 'sustained-stale'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -200); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -190); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -180); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K4 samples outside the sustained window are ignored' ((-not $d.SustainedHold) -and $d.ConsecutiveHighSamples -eq 1) "n=$($d.ConsecutiveHighSamples)"
    $sp = New-StatePath 'sustained-param'
    Seed-State -Path $sp -Samples @([ordered]@{ at = (Get-ClockSec -20); cpuPercent = 70; waveThreads = 10; waveProcs = 1 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now -SustainedSamples 2
    Assert 'K5 SustainedSamples override (2) holds with one prior sample' ($d.SustainedHold)
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 102 -LogicalCpus 28 -NoRecord -Now $now
    Assert 'K6 waveThreads 102 / 28 CPUs = 3.64 -> ratio HOLD' ($d.Verdict -eq 'HOLD' -and $d.RatioHold -and $d.Reason -match 'wave thread saturation' -and $d.ThreadsPerCpu -eq 3.64) "verdict=$($d.Verdict) ratio=$($d.ThreadsPerCpu)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 40 -LogicalCpus 16 -NoRecord -Now $now
    Assert 'K7 2.5 threads/CPU stays moderate GO (no ratio hold)' ($d.Verdict -eq 'GO' -and (-not $d.RatioHold) -and $d.RecommendedDelaySec -eq 8) "verdict=$($d.Verdict) delay=$($d.RecommendedDelaySec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 102 -LogicalCpus 28 -NoRecord -Now $now -MaxThreadsPerCpu 4.0
    Assert 'K8 MaxThreadsPerCpu override raises the ratio cutoff -> GO' ($d.Verdict -eq 'GO' -and -not $d.RatioHold)
    $sp = New-StatePath 'sustained-cooldown'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    ) -Leases @([ordered]@{ at = $now; expiresAt = (Get-ClockSec 60); childKind = 'godot'; costClass = 'heavy'; threads = 38 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K9 cooldown HOLD keeps precedence over sustained' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'cooldown 60s' -and $d.SustainedHold) "reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 6 -WaveThreads 102 -LogicalCpus 28 -ChildKind light -Lightweight -NoRecord -Now $now
    Assert 'K10 ratio HOLD is not overridden by the lightweight exemption' ($d.Verdict -eq 'HOLD' -and $d.RatioHold)
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 6 -WaveThreads 10 -LogicalCpus 16 -ChildKind light -Lightweight -NoRecord -Now $now
    Assert 'K11 lightweight exemption still applies to a wave-proc HOLD without memory/ratio pressure' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 1) "verdict=$($d.Verdict) delay=$($d.RecommendedDelaySec)"
    $sp = New-StatePath 'sustained-off'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now -SustainedSamples 0
    Assert 'K12 SustainedSamples 0 disables the sustained term' ($d.Verdict -eq 'GO' -and -not $d.SustainedHold)
    $sp = New-StatePath 'sustained-order'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K13 out-of-order samples are sorted before counting' ($d.SustainedHold -and $d.ConsecutiveHighSamples -eq 4) "n=$($d.ConsecutiveHighSamples)"
    $sp = New-StatePath 'sustained-ramp'
    Seed-State -Path $sp -Samples @(
        [ordered]@{ at = (Get-ClockSec -40); cpuPercent = 70; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 71; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 73 -WaveProcs 1 -WaveThreads 40 -LogicalCpus 16 -StatePath $sp -NoRecord -Now $now
    Assert 'K14 burst ramp-up keeps precedence over sustained' ($d.Verdict -eq 'HOLD' -and $d.RampUp -and $d.Reason -match 'burst ramp-up') "reason=$($d.Reason)"

    # ========================================================================
    Write-Host 'L. 2026-12-23 evidence replay fixture (T447 / #541)'
    # Live evidence: gate GO at cpu=71% (cutoff 75), 102 wave threads / 28
    # logical CPUs, 6GB free of 32GB, Pages Input/sec ~2283, Memory Compression
    # 1.37GB, resident-model process 10.7GB. Replayed exactly; must HOLD now.
    $evidenceThrash = Join-Path $work 'snapshot-2026-12-23-thrash.json'
    $evidenceObj = [ordered]@{
        at                  = $now
        cpuPercent          = 71
        logicalCpus         = 28
        waveProcs           = 3
        waveThreads         = 102
        availableMB         = 6144
        totalMB             = 32768
        pagesInputPerSec    = 2283
        memoryCompressionMB = 1400
        baselinePids        = @(4, 100, 200)
        waveProcesses       = @(
            [ordered]@{ ProcessId = 4242; Name = ($residentProvider + '.exe'); ThreadCount = 67; MB = 10960 },
            [ordered]@{ ProcessId = 5555; Name = 'Memory Compression'; ThreadCount = 20; MB = 1400 },
            [ordered]@{ ProcessId = 6666; Name = 'pwsh'; ThreadCount = 15; MB = 210 }
        )
    }
    Write-DispatchCanonicalText -Path $evidenceThrash -Text (ConvertTo-DispatchCanonicalJson -Object $evidenceObj -Depth 6)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -SnapshotPath $evidenceThrash -StatePath (New-StatePath 'replay-thrash') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'L1 evidence replay (thrash) -> HOLD exit 2 with memory fields' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.memoryThrash -and $j.pagesInputPerSec -eq 2283 -and $j.availableMB -eq 6144 -and $j.totalMB -eq 32768 -and $j.memoryCompressionMB -eq 1400 -and $j.reason -match 'memory pressure thrash') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    $evidenceIdle = Join-Path $work 'snapshot-2026-12-23-idle.json'
    $idleEvidenceObj = [ordered]@{
        at                  = $now
        cpuPercent          = 5
        logicalCpus         = 28
        waveProcs           = 0
        waveThreads         = 4
        availableMB         = 24000
        totalMB             = 32768
        pagesInputPerSec    = 20
        memoryCompressionMB = 120
        baselinePids        = @(4, 100, 200)
        waveProcesses       = @()
    }
    Write-DispatchCanonicalText -Path $evidenceIdle -Text (ConvertTo-DispatchCanonicalJson -Object $idleEvidenceObj -Depth 6)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -SnapshotPath $evidenceIdle -StatePath (New-StatePath 'replay-idle') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'L2 evidence replay (idle) -> GO exit 0 without memory fields' ($code -eq 0 -and $j.verdict -eq 'GO' -and (-not $j.memoryThrash) -and $j.pagesInputPerSec -eq 20 -and $j.availableMB -eq 24000) "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 71 -WaveThreads 102 -WaveProcs 3 -LogicalCpus 28 -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 1400 -StatePath (New-StatePath 'replay-overrides') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'L3 same evidence via CLI overrides -> HOLD exit 2' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.memoryThrash) "exit=$code verdict=$($j.verdict)"
    $oldSnapCli = Join-Path $work 'snapshot-old-cli.json'
    Write-DispatchCanonicalText -Path $oldSnapCli -Text (ConvertTo-DispatchCanonicalJson -Object ([ordered]@{ cpuPercent = 5; waveThreads = 4; waveProcs = 0; logicalCpus = 28 }) -Depth 4)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -SnapshotPath $oldSnapCli -StatePath (New-StatePath 'replay-old') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'L4 old snapshot without memory fields still works -> GO' ($code -eq 0 -and $j.verdict -eq 'GO' -and (-not $j.memoryThrash) -and $j.pagesInputPerSec -eq -1) "exit=$code verdict=$($j.verdict)"

    # ========================================================================
    Write-Host 'M. additive output / snapshot schema compatibility'
    $snapNew = Join-Path $work 'snapshot-new-fields.json'
    Write-DispatchCanonicalText -Path $snapNew -Text (ConvertTo-DispatchCanonicalJson -Object ([ordered]@{ cpuPercent = 10; waveThreads = 10; waveProcs = 1; logicalCpus = 16; pagesInputPerSec = 123; availableMB = 8000; totalMB = 16000; memoryCompressionMB = 300 }) -Depth 4)
    $s = Read-DispatchSnapshot -Path $snapNew
    Assert 'M1 new snapshot memory fields roundtrip' ($s.PagesInputPerSec -eq 123 -and $s.AvailableMB -eq 8000 -and $s.TotalMB -eq 16000 -and $s.MemoryCompressionMB -eq 300)
    $s = Read-DispatchSnapshot -Path $oldSnapCli
    Assert 'M2 old snapshot -> memory fields not measured (-1)' ($s.PagesInputPerSec -eq -1 -and $s.AvailableMB -eq -1 -and $s.TotalMB -eq -1 -and $s.MemoryCompressionMB -eq -1)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -PagesInputPerSec 0 -AvailableMB 8192 -TotalMB 16384 -MemoryCompressionMB 0 -StatePath (New-StatePath 'additive') -Now $now -NoRecord -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    $names = @($j.PSObject.Properties.Name)
    $expected = @('at','verdict','cpuPercent','logicalCpus','baselinePids','waveProcessTrees','waveThreads','childKinds','childThreads','costClass','recommendedDelaySec','cooldownRemainingSec','rampUp','rampDeltaThreads','rampDeltaCpu','pagesInputPerSec','availableMB','totalMB','freeMemoryPercent','memoryCompressionMB','memoryThrash','threadsPerCpu','consecutiveHighSamples','sustainedHold','ratioHold','statePath','reason','topWave')
    $missing = @($expected | Where-Object { $names -notcontains $_ })
    Assert 'M3 JSON keeps legacy fields and adds memory/sustained fields additively' ($missing.Count -eq 0) "missing=$($missing -join ',')"

    # ========================================================================
    Write-Host 'N. T541 / #695 sustained-HOLD fixes (idle filter, waiter exclusion, refresh unlock)'
    # N1: idle trees (CPU delta below the floor) are excluded from the counted wave
    $w1 = @(
        [ordered]@{ ProcessId = 100; Name = 'Godot_v4.8-stable_win64'; ThreadCount = 40; MB = 100; CpuDeltaMs = 2 },
        [ordered]@{ ProcessId = 101; Name = 'pwsh'; ThreadCount = 18; MB = 300; CpuDeltaMs = 400 }
    )
    $a = Split-DispatchWaveActivity -Wave $w1 -IdleSampleSec 1 -IdleCpuFloorPercent 1
    Assert 'N1 idle tree (2ms < 10ms floor) excluded, active tree kept' (@($a.Active).Count -eq 1 -and [int]$a.Active[0].ProcessId -eq 101 -and @($a.Idle).Count -eq 1 -and [int]$a.Idle[0].ProcessId -eq 100) "active=$(@($a.Active).Count) idle=$(@($a.Idle).Count)"
    # N2: CPU delta exactly at the floor counts as active (>= comparison)
    $w2 = @([ordered]@{ ProcessId = 200; Name = 'python'; ThreadCount = 12; MB = 50; CpuDeltaMs = 10 })
    $a = Split-DispatchWaveActivity -Wave $w2 -IdleSampleSec 1 -IdleCpuFloorPercent 1
    Assert 'N2 delta at floor (10ms/1s/1%) is active' (@($a.Active).Count -eq 1 -and @($a.Idle).Count -eq 0)
    # N3: waiter/self exclusion: IgnorePids + GatePid are excluded from both buckets
    $w3 = @(
        [ordered]@{ ProcessId = 300; Name = 'pwsh'; ThreadCount = 17; MB = 63; CpuDeltaMs = 900 },
        [ordered]@{ ProcessId = 301; Name = 'pwsh'; ThreadCount = 17; MB = 63; CpuDeltaMs = 900 }
    )
    $a = Split-DispatchWaveActivity -Wave $w3 -IdleSampleSec 1 -IdleCpuFloorPercent 1 -IgnorePids @(300) -GatePid 301
    Assert 'N3 ignored poller + gate PID excluded from both buckets' (@($a.Active).Count -eq 0 -and @($a.Idle).Count -eq 0)
    # N4: un-annotated entries (snapshot/injected replays) stay active (back-compat)
    $w4 = @([ordered]@{ ProcessId = 400; Name = 'Godot'; ThreadCount = 40; MB = 100 })
    $a = Split-DispatchWaveActivity -Wave $w4 -IdleSampleSec 1 -IdleCpuFloorPercent 1
    Assert 'N4 un-annotated snapshot entries stay active' (@($a.Active).Count -eq 1 -and @($a.Idle).Count -eq 0)
    # N5: IdleSampleSec <= 0 disables the CPU filter
    $w5 = @([ordered]@{ ProcessId = 500; Name = 'pwsh'; ThreadCount = 15; MB = 80; CpuDeltaMs = 0 })
    $a = Split-DispatchWaveActivity -Wave $w5 -IdleSampleSec 0
    Assert 'N5 IdleSampleSec 0 disables the idle filter' (@($a.Active).Count -eq 1 -and @($a.Idle).Count -eq 0)
    # N6: baseline refresh unlocked by an idle-dominated wave (#695 circularity)
    $bpN = Join-Path $work 'baseline-n6.json'
    Write-DispatchBaseline -Path $bpN -Pids @(1,2,3) -Now (Get-ClockSec (-3600)) | Out-Null
    $r = Get-DispatchBaselineRefresh -Path $bpN -WaveProcs 5 -MaxAgeMin 1 -Now $now -WaveIdleDominant $true
    Assert 'N6 idle-dominated wave allows refresh (circularity broken)' ($r.Safe -and $r.ShouldRefresh -and $r.Reason -match 'idle-dominated' -and $r.IdleDominant) "reason=$($r.Reason)"
    # N7: owner-authorized -Force refresh with an active wave
    $r = Get-DispatchBaselineRefresh -Path $bpN -WaveProcs 5 -MaxAgeMin 1 -Now $now -Force
    Assert 'N7 -Force refresh allowed with active wave' ($r.Safe -and $r.ShouldRefresh -and $r.Forced) "reason=$($r.Reason)"
    # N8: regression - active wave without idle/force still defers
    $r = Get-DispatchBaselineRefresh -Path $bpN -WaveProcs 5 -MaxAgeMin 1 -Now $now
    Assert 'N8 active wave still defers refresh (no regression)' ((-not $r.Safe) -and (-not $r.ShouldRefresh) -and $r.Reason -match 'wave active')
    # N9 CLI: -RefreshBaseline -Force refreshes even with a wave override
    $bpN9 = Join-Path $work 'baseline-n9.json'
    Write-DispatchBaseline -Path $bpN9 -Pids @(7,8) -Now (Get-ClockSec (-7200)) | Out-Null
    $ctlN = New-StatePath 'n9'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RefreshBaseline -Force -MaxBaselineAgeMin 1 -BaselinePath $bpN9 -StatePath $ctlN -CpuPercent 10 -WaveThreads 10 -WaveProcs 4 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'N9 CLI -RefreshBaseline -Force refreshes with wave override' ($j.baselineRefreshed -and $j.baselineRefreshReason -match 'forced') "refreshed=$($j.baselineRefreshed) reason=$($j.baselineRefreshReason)"
    # N10 CLI: -IgnorePids binds and waveProcessTreesIdle is additive in JSON
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -IgnorePids @($PID) -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -PagesInputPerSec 0 -AvailableMB 8192 -TotalMB 16384 -MemoryCompressionMB 0 -StatePath (New-StatePath 'n10') -Now $now -NoRecord -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'N10 CLI -IgnorePids binds; waveProcessTreesIdle additive in JSON' ($j.PSObject.Properties.Name -contains 'waveProcessTreesIdle' -and $j.waveProcessTreesIdle -eq 0) "hasIdle=$($j.PSObject.Properties.Name -contains 'waveProcessTreesIdle')"
    # N11 CLI: -NoIdleFilter keeps the legacy verdict path with overrides (GO unchanged)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -NoIdleFilter -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -PagesInputPerSec 0 -AvailableMB 8192 -TotalMB 16384 -MemoryCompressionMB 0 -StatePath (New-StatePath 'n11') -Now $now -NoRecord -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'N11 -NoIdleFilter with overrides -> GO, legacy verdict unchanged' ($j.verdict -eq 'GO' -and $j.waveProcessTrees -eq 1) "verdict=$($j.verdict)"
    # N12: DISPATCH_GATE_IGNORE_PIDS env parsing (backward-compatible watcher channel)
    $savedEnv = $env:DISPATCH_GATE_IGNORE_PIDS
    try {
        $env:DISPATCH_GATE_IGNORE_PIDS = '301, 300;;abc 302'
        $pids = @(Get-DispatchEnvIgnorePids)
        Assert 'N12 env ignore-pids parses mixed separators, skips junk, sorts unique' (($pids -join ',') -eq '300,301,302') "pids=$($pids -join ',')"
        $env:DISPATCH_GATE_IGNORE_PIDS = ''
        $pids = @(Get-DispatchEnvIgnorePids)
        Assert 'N12b empty env -> empty ignore list' (@($pids).Count -eq 0)
    }
    finally {
        if ($null -eq $savedEnv) { Remove-Item -Path Env:DISPATCH_GATE_IGNORE_PIDS -ErrorAction SilentlyContinue }
        else { $env:DISPATCH_GATE_IGNORE_PIDS = $savedEnv }
    }

    # ========================================================================
    Write-Host 'O. T946 / #873 Get-DispatchTaskWeight classifier (pure, fail closed)'
    $remoteSel = [ordered]@{ selected_model = $remoteModel; selected_category = 'free' }
    $localSel = [ordered]@{ selected_model = $localModel; selected_category = 'local' }
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'explore'; verify = @(1, 6); files = @() }) -ModelLocality $remoteSel
    Assert 'O1 read-only explore role -> light' ($w.class -eq 'light' -and (-not $w.localModel) -and (-not $w.gpuLocal) -and $w.predictedCpuThreads -eq 2 -and $w.predictedRamMB -gt 0 -and $w.source) "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'plan' })
    Assert 'O2 plan role (no verify/model) -> light' ($w.class -eq 'light' -and $w.predictedCpuThreads -eq 2) "class=$($w.class)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'documenter'; taskKind = 'doc-only'; verify = @(1, 6); files = @('docs/guide.md') }) -ModelLocality $remoteSel
    Assert 'O3 doc-only documenter -> light' ($w.class -eq 'light' -and (-not $w.localModel) -and (-not $w.gpuLocal)) "class=$($w.class) src=$($w.source)"
    $codingTask = [ordered]@{ agent = 'implementer'; verify = @(1, 2, 6); files = @('src/app.py') }
    $w = Get-DispatchTaskWeight -Task $codingTask -ModelLocality $remoteSel
    Assert 'O4 remote-model coding without heavy build/test -> light' ($w.class -eq 'light' -and (-not $w.localModel) -and (-not $w.gpuLocal) -and $w.predictedCpuThreads -eq 2 -and $w.source -match 'remote') "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; verify = @(1, 6); files = @('project.godot', 'scenes/main.tscn') }) -ModelLocality $remoteSel
    Assert 'O5 godot files -> heavy / 38 threads' ($w.class -eq 'heavy' -and $w.predictedCpuThreads -eq 38 -and $w.predictedRamMB -gt 0) "class=$($w.class) threads=$($w.predictedCpuThreads)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; verify = @(1, 6); files = @('tools/dispatch-throttle.ps1') }) -ModelLocality $remoteSel
    Assert 'O6 harness file (.ps1 under tools/) -> heavy' ($w.class -eq 'heavy' -and $w.predictedCpuThreads -ge 24) "class=$($w.class) threads=$($w.predictedCpuThreads)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; verify = @(1, 3, 6); files = @('docs/notes.md') }) -ModelLocality $remoteSel
    Assert 'O7 local build/test verify stage (3) -> heavy' ($w.class -eq 'heavy' -and $w.predictedCpuThreads -ge 24) "class=$($w.class)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; taskKind = 'serve'; verify = @(1, 6) }) -ModelLocality $remoteSel
    Assert 'O8 serve taskKind -> heavy / serve profile' ($w.class -eq 'heavy' -and $w.predictedCpuThreads -eq 12 -and $w.predictedRamMB -eq 512) "class=$($w.class) threads=$($w.predictedCpuThreads) ram=$($w.predictedRamMB)"
    $w = Get-DispatchTaskWeight -Task $codingTask -ModelLocality $localSel
    Assert 'O9 local GPU model -> heavy, localModel/gpuLocal true' ($w.class -eq 'heavy' -and $w.localModel -and $w.gpuLocal -and $w.predictedRamMB -ge 12288) "class=$($w.class) local=$($w.localModel) gpu=$($w.gpuLocal) ram=$($w.predictedRamMB)"
    $w = Get-DispatchTaskWeight -Task $codingTask -SelectedModel $residentModel -SelectedCategory 'local'
    Assert 'O10 resident local model token -> heavy' ($w.class -eq 'heavy' -and $w.localModel -and $w.gpuLocal) "class=$($w.class)"
    $w = Get-DispatchTaskWeight
    Assert 'O11 missing metadata/model -> fail closed standard (not light)' ($w.class -eq 'standard' -and $w.source -match 'fail-closed') "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'mystery-role'; verify = @(1, 6) }) -ModelLocality $remoteSel
    Assert 'O12 unknown role -> fail closed standard' ($w.class -eq 'standard' -and $w.predictedCpuThreads -eq 16) "class=$($w.class)"
    $w = Get-DispatchTaskWeight -Task $codingTask
    Assert 'O13 coding with unknown model locality -> standard (never light)' ($w.class -eq 'standard' -and $w.source -match 'fail-closed') "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'documenter'; taskKind = 'doc-only'; verify = @(1, 6); resourceClass = 'turbo' }) -ModelLocality $remoteSel
    Assert 'O14 unknown explicit resourceClass floors at standard' ($w.class -eq 'standard' -and $w.source -match 'resourceClass-unknown-fail-closed') "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; verify = @(1, 3, 6); resourceClass = 'light' }) -ModelLocality $remoteSel
    Assert 'O15 explicit resourceClass light cannot downgrade heavy metadata' ($w.class -eq 'heavy') "class=$($w.class)"
    $w = Get-DispatchTaskWeight -Task ([ordered]@{ agent = 'implementer'; verify = @(1, 2, 6); childKind = 'light' }) -ModelLocality $localSel
    Assert 'O16 caller childKind light cannot downgrade local model' ($w.class -eq 'heavy' -and (-not (Get-Command Get-DispatchTaskWeight).Parameters.ContainsKey('ChildKind'))) "class=$($w.class)"
    $probeSel = [ordered]@{
        selected_model    = $freeModel
        selected_category = 'free'
        resident_conflict = [ordered]@{ checked = $true; endpoint = 'http://127.0.0.1:8080'; loaded_models = @(); gpu_local_opt_in = $false; excluded = @($localModel); reason = ('resident_conflict: {0} excluded' -f $localModel) }
    }
    $w = Get-DispatchTaskWeight -Task $codingTask -ModelLocality $probeSel
    Assert 'O17 remote selection with excluded-local probe stays light (no false heavy)' ($w.class -eq 'light' -and (-not $w.localModel)) "class=$($w.class) src=$($w.source)"
    $w = Get-DispatchTaskWeight -Task $codingTask -ModelLocality ([ordered]@{ selected_model = $freeModel; selected_category = 'free' }) -ResidentConflict $true
    Assert 'O18 explicit resident_conflict signal -> heavy' ($w.class -eq 'heavy' -and $w.localModel) "class=$($w.class)"
    $wRemote = Get-DispatchTaskWeight -Task $codingTask -ModelLocality $remoteSel
    $wLocal = Get-DispatchTaskWeight -Task $codingTask -ModelLocality ([ordered]@{ selected_model = $localModelSmall; selected_category = 'local'; swapped_from = $remoteModel })
    Assert 'O19 429 remote->local swap reclassifies light -> heavy' ($wRemote.class -eq 'light' -and $wLocal.class -eq 'heavy' -and $wLocal.localModel -and $wLocal.gpuLocal) "remote=$($wRemote.class) local=$($wLocal.class)"

    # ========================================================================
    Write-Host 'P. T947 / #874 class-aware admission (light bypass, heavy headroom, reservations)'
    $wLight = [pscustomobject]@{ class = 'light'; predictedCpuThreads = 2; predictedRamMB = 128; gpuLocal = $false; localModel = $false; source = 'test:light' }
    $wHeavy12 = [pscustomobject]@{ class = 'heavy'; predictedCpuThreads = 12; predictedRamMB = 2048; gpuLocal = $false; localModel = $false; source = 'test:heavy12' }
    $memOk = @{ PagesInputPerSec = 0; AvailableMB = 16384; TotalMB = 32768; MemoryCompressionMB = 0 }

    # --- light class: bypass CPU/wave-procs/ratio/sustained/cooldown ---
    $spL = New-StatePath 't947-light'
    Seed-State -Path $spL -Leases @([ordered]@{ at = $now; expiresAt = (Get-ClockSec 80); childKind = 'godot'; costClass = 'heavy'; threads = 38 }) -Samples @(
        [ordered]@{ at = (Get-ClockSec -30); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -20); cpuPercent = 72; waveThreads = 10; waveProcs = 1 },
        [ordered]@{ at = (Get-ClockSec -10); cpuPercent = 72; waveThreads = 10; waveProcs = 1 }
    )
    $d = Invoke-DispatchThrottleDecision -CpuPercent 72 -WaveProcs 8 -WaveThreads 102 -LogicalCpus 28 -TaskWeight $wLight -StatePath $spL -Now $now
    Assert 'P1 light ignores wave-procs/cooldown/ratio/sustained/moderate CPU -> GO delay <= 1' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -le 1 -and $d.TaskClass -eq 'light' -and $d.Reason -match 'light class') "verdict=$($d.Verdict) delay=$($d.RecommendedDelaySec) reason=$($d.Reason)"
    $st = Get-State $spL
    Assert 'P2 light records no heavy lease and no reservation (seeded lease preserved)' (@($st.leases).Count -eq 1 -and @($st.leases)[0].costClass -eq 'heavy' -and @($st.reservations).Count -eq 0) "leases=$(@($st.leases).Count) res=$(@($st.reservations).Count)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wLight -NoRecord -Now $now -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 1400
    Assert 'P3 light held on memory thrash backstop' ($d.Verdict -eq 'HOLD' -and $d.MemoryThrash -and $d.RecommendedDelaySec -eq 30 -and $d.Reason -match 'light-class emergency backstop') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 96 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wLight -NoRecord -Now $now
    Assert 'P4 light held on extreme CPU >= 95%' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'extreme CPU saturation 96%') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 94 -WaveProcs 8 -WaveThreads 102 -LogicalCpus 16 -TaskWeight $wLight -NoRecord -Now $now
    Assert 'P5 light passes at CPU 94 (< 95) even above MaxLoad 75' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 1) "verdict=$($d.Verdict) delay=$($d.RecommendedDelaySec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wLight -NoRecord -Now $now -PagesInputPerSec 0 -AvailableMB 512 -TotalMB 32768 -MemoryCompressionMB 0
    Assert 'P6 light held on free RAM below safety floor without thrash' ($d.Verdict -eq 'HOLD' -and (-not $d.MemoryThrash) -and $d.Reason -match 'safety floor') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wLight -NoRecord -Now $now -PagesInputPerSec 0 -AvailableMB 4096 -TotalMB 32768 -MemoryCompressionMB 0
    Assert 'P7 light passes at 12.5% free RAM above safety floor' ($d.Verdict -eq 'GO') "verdict=$($d.Verdict) reason=$($d.Reason)"

    # --- gateway weight reservation (heavy -> released via caller) ---
    $spQ = New-StatePath 't947-heavy-headroom'
    Seed-State -Path $spQ -Reservations @([ordered]@{ id = 'r1'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 24; ramMB = 2048; gpuLocal = $false; childKind = 'heavy' })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now @memOk
    Assert 'Q1 heavy held on thread headroom (24 active + 12 > 32 = 2x16)' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'headroom 32' -and $d.ActiveHeavyThreads -eq 24) "verdict=$($d.Verdict) reason=$($d.Reason)"
    $spQ = New-StatePath 't947-heavy-hardcap'
    Seed-State -Path $spQ -Reservations @([ordered]@{ id = 'r1'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 48; ramMB = 2048; gpuLocal = $false; childKind = 'heavy' })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now -NoRecord
    Assert 'Q2 heavy held on hard cap (48 + 12 > 56 = 3.5x16)' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'hard cap 56') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $spQ = New-StatePath 't947-heavy-ok'
    Seed-State -Path $spQ -Reservations @([ordered]@{ id = 'r1'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 20; ramMB = 1024; gpuLocal = $false; childKind = 'heavy' })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now -ReservationId 'res-q3' @memOk
    Assert 'Q3 heavy GO at exact soft headroom (20+12=32 <= 2x16) with reservation' ($d.Verdict -eq 'GO' -and $d.ReservationId -eq 'res-q3' -and $d.Reason -match 'heavy admission ok') "verdict=$($d.Verdict) res=$($d.ReservationId) reason=$($d.Reason)"
    $st = Get-State $spQ
    $r2 = @($st.reservations | Where-Object { $_.id -eq 'res-q3' })
    $ttlSec = -1
    if (@($r2).Count -eq 1) { $ttlSec = ((ConvertTo-DispatchTime $r2[0].expiresAt) - (ConvertTo-DispatchTime $r2[0].at)).TotalSeconds }
    Assert 'Q4 reservation record fields + TTL 300s' (@($r2).Count -eq 1 -and $r2[0].threads -eq 12 -and $r2[0].ramMB -eq 2048 -and $r2[0].costClass -eq 'heavy' -and $ttlSec -eq 300) "count=$(@($r2).Count) ttl=$ttlSec"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -NoRecord -Now $now -PagesInputPerSec 0 -AvailableMB 3000 -TotalMB 32768 -MemoryCompressionMB 0
    Assert 'Q5 heavy held when free RAM < predicted + reserve' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'free RAM 3000MB < predicted 2048MB \+ reserve 2048MB') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -NoRecord -Now $now -PagesInputPerSec 0 -AvailableMB 4096 -TotalMB 32768 -MemoryCompressionMB 0
    Assert 'Q6 heavy GO at exact RAM headroom 4096 = 2048+2048' ($d.Verdict -eq 'GO') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $spQ = New-StatePath 't947-heavy-trees'
    Seed-State -Path $spQ -Reservations @([ordered]@{ id = 'r1'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 8; ramMB = 512; gpuLocal = $false; childKind = 'heavy' })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 0 -WaveThreads 0 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now -MaxWaveProcs 2 -ReservationId 'res-q7' @memOk
    Assert 'Q7 heavy GO while active heavy trees 1 < MaxWaveProcs 2' ($d.Verdict -eq 'GO') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 0 -WaveThreads 0 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now (Get-ClockSec 1) -MaxWaveProcs 2 @memOk
    Assert 'Q8 heavy HOLD at active heavy trees 2 >= MaxWaveProcs 2' ($d.Verdict -eq 'HOLD' -and $d.Reason -match '2 active heavy trees') "verdict=$($d.Verdict) reason=$($d.Reason)"
    $spQ = New-StatePath 't947-heavy-ttl'
    Seed-State -Path $spQ -Reservations @([ordered]@{ id = 'old'; at = (Get-ClockSec -400); expiresAt = (Get-ClockSec -100); costClass = 'heavy'; threads = 38; ramMB = 2048; gpuLocal = $false; childKind = 'godot' })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now -NoRecord
    Assert 'Q9 expired reservation ignored by TTL' ($d.Verdict -eq 'GO' -and $d.ActiveHeavyReservations -eq 0) "verdict=$($d.Verdict) active=$($d.ActiveHeavyReservations)"
    $spQ = New-StatePath 't947-heavy-cd'
    Seed-State -Path $spQ -Leases @([ordered]@{ at = $now; expiresAt = (Get-ClockSec 80); childKind = 'godot'; costClass = 'heavy'; threads = 38 })
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spQ -Now $now -NoRecord
    Assert 'Q10 heavy held on heavy-class cooldown' ($d.Verdict -eq 'HOLD' -and $d.CooldownRemainingSec -eq 80 -and $d.Reason -match 'cooldown 80s') "verdict=$($d.Verdict) cd=$($d.CooldownRemainingSec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wLight -StatePath $spQ -Now $now -NoRecord
    Assert 'Q11 light ignores heavy lease cooldown (class-scoped)' ($d.Verdict -eq 'GO' -and $d.RecommendedDelaySec -eq 1 -and $d.CooldownRemainingSec -eq 0) "verdict=$($d.Verdict) cd=$($d.CooldownRemainingSec)"
    $d = Invoke-DispatchThrottleDecision -CpuPercent 80 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -NoRecord -Now $now
    Assert 'Q12 heavy still held on host CPU saturation' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'CPU load 80%') "verdict=$($d.Verdict)"
    $spQ = New-StatePath 't947-gpu-res'
    $wGpu = [pscustomobject]@{ class = 'heavy'; predictedCpuThreads = 24; predictedRamMB = 12288; gpuLocal = $true; localModel = $true; source = 'test:gpu' }
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 0 -WaveThreads 0 -LogicalCpus 16 -TaskWeight $wGpu -StatePath $spQ -Now $now -ReservationId 'gpu-res' -PagesInputPerSec 0 -AvailableMB 16384 -TotalMB 32768 -MemoryCompressionMB 0
    $st = Get-State $spQ
    Assert 'Q13 gpuLocal heavy reservation records gpuLocal flag' ($d.Verdict -eq 'GO' -and $d.GpuLocal -and @($st.reservations)[0].gpuLocal -eq $true) "verdict=$($d.Verdict) gpu=$($d.GpuLocal)"

    # --- CLI integration: light/heavy classification, reservations, GPU BLOCK ---
    $spC = New-StatePath 't947-cli-light'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 72 -WaveThreads 102 -WaveProcs 8 -LogicalCpus 28 -ChildKind godot -Agent explore -StatePath $spC -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'P8 CLI explore task -> light GO delay 1 despite wave-procs/cooldown' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.recommendedDelaySec -eq 1 -and $j.reservationId -eq '') "exit=$code class=$($j.taskClass) delay=$($j.recommendedDelaySec)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 96 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -Agent explore -StatePath $spC -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'P9 CLI light extreme CPU 96 -> exit 2 HOLD' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.taskClass -eq 'light') "exit=$code verdict=$($j.verdict)"
    $taskJson = '{"agent":"implementer","verify":[1,2,6],"files":["src/app.py"]}'
    $locJson = ('{"selected_model":"' + $remoteModel + '","selected_category":"free"}')
    # T1127 (#1127): Windows PowerShell 5.1 strips embedded double quotes when
    # forwarding a JSON string to a native child process, mangling -TaskJson /
    # -ModelLocalityJson. The gate accepts a JSON fixture path for both args, so
    # pass fixtures (identical parsing/classification on PS5.1 and PS7).
    $taskJsonPath = Join-Path $work 't947-cli-task.json'
    $locJsonPath = Join-Path $work 't947-cli-locality.json'
    [System.IO.File]::WriteAllText($taskJsonPath, $taskJson, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($locJsonPath, $locJson, (New-Object System.Text.UTF8Encoding($false)))
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 70 -WaveThreads 102 -WaveProcs 8 -LogicalCpus 28 -TaskJson $taskJsonPath -ModelLocalityJson $locJsonPath -StatePath (New-StatePath 't947-cli-remote') -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'P10 CLI remote-model coding -> light GO delay 1' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.recommendedDelaySec -eq 1) "exit=$code class=$($j.taskClass) reason=$($j.reason)"
    $spH = New-StatePath 't947-cli-heavy'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -Agent implementer -Verify 3 -Files src/app.py -StatePath $spH -Now $now -Json -ReservationId 'cli-res-1' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'Q14 CLI heavy task (verify stage 3) -> GO heavy with recorded reservation' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'heavy' -and $j.reservationId -eq 'cli-res-1' -and $j.recommendedDelaySec -ge 1) "exit=$code class=$($j.taskClass) res=$($j.reservationId) reason=$($j.reason)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -Agent implementer -Verify 3 -Files src/app.py -StatePath $spH -Now (Get-ClockSec 1) -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'Q15 second heavy dispatch held on reservation headroom (24 + 24 > 32)' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.reason -match 'headroom 32' -and $j.activeHeavyThreads -eq 24) "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    $fixture = Join-Path $work 't947-resident-loaded.json'
    [System.IO.File]::WriteAllText($fixture, ('{"data":[{"id":"' + $residentModel + '","status":{"value":"loaded"}}]}'), (New-Object System.Text.UTF8Encoding($false)))
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -TurboPolicyPath $turboOff -RequestedModel $localModelSmall -RequestedProvider $localGpuProvider -BasaltModelsFixturePath $fixture -Agent implementer -Verify 3 -StatePath (New-StatePath 't947-gpu') -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'Q16 GPU-local residency BLOCK preserved (exit 3) even for heavy task' ($code -eq 3 -and $j.verdict -eq 'BLOCK' -and $j.reason -match 'resident-model conflict') "exit=$code verdict=$($j.verdict)"

    # --- atomic reservations, release, lock hygiene ---
    $spR = New-StatePath 't947-release'
    Seed-State -Path $spR -Reservations @(
        [ordered]@{ id = 'keep'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 8; ramMB = 512; gpuLocal = $false; childKind = 'heavy' },
        [ordered]@{ id = 'drop'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 24; ramMB = 2048; gpuLocal = $false; childKind = 'heavy' }
    )
    $rel = Release-DispatchReservation -Path $spR -Id 'drop' -Now $now
    $st = Get-State $spR
    Assert 'R1 release removes reservation atomically, keeps others' ($rel.Released -and $rel.ActiveReservations -eq 1 -and $rel.ActiveHeavyThreads -eq 8 -and @($st.reservations).Count -eq 1 -and @($st.reservations)[0].id -eq 'keep') "released=$($rel.Released) active=$($rel.ActiveReservations) count=$(@($st.reservations).Count)"
    $rel = Release-DispatchReservation -Path $spR -Id 'missing' -Now $now
    Assert 'R2 release unknown id is a no-op' (-not $rel.Released -and @((Get-State $spR).reservations).Count -eq 1) "released=$($rel.Released)"
    Seed-State -Path $spR -Reservations @(
        [ordered]@{ id = 'expired'; at = (Get-ClockSec -300); expiresAt = (Get-ClockSec -60); costClass = 'heavy'; threads = 24; ramMB = 2048; gpuLocal = $false; childKind = 'heavy' },
        [ordered]@{ id = 'keep2'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 8; ramMB = 512; gpuLocal = $false; childKind = 'heavy' }
    )
    $rel = Release-DispatchReservation -Path $spR -Id 'keep2' -Now $now
    Assert 'R3 release prunes expired reservations too' ($rel.Released -and $rel.ActiveReservations -eq 0 -and @((Get-State $spR).reservations).Count -eq 0)
    $spR = New-StatePath 't947-cli-release'
    Seed-State -Path $spR -Reservations @([ordered]@{ id = 'cli-release-me'; at = $now; expiresAt = (Get-ClockSec 120); costClass = 'heavy'; threads = 24; ramMB = 2048; gpuLocal = $false; childKind = 'heavy' })
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ReleaseReservation 'cli-release-me' -StatePath $spR -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'R4 CLI -ReleaseReservation frees reservation (exit 0 OK, no lock left)' ($code -eq 0 -and $j.verdict -eq 'OK' -and $j.released -and $j.activeReservations -eq 0 -and (-not (Test-Path -LiteralPath "$spR.lock"))) "exit=$code out=$out"
    $spR = New-StatePath 't947-lock'
    Seed-State -Path $spR -Samples @()
    $lk = Enter-DispatchStateLock -Path $spR -TimeoutMs 100
    $lockExists = Test-Path -LiteralPath "$spR.lock"
    $secondFailed = $false
    try { $null = Enter-DispatchStateLock -Path $spR -TimeoutMs 60 } catch { $secondFailed = $true }
    Exit-DispatchStateLock $lk
    Assert 'R5 state lock is exclusive while held and removed on exit' ($lockExists -and $secondFailed -and (-not (Test-Path -LiteralPath "$spR.lock"))) "exists=$lockExists second=$secondFailed"
    $spR = New-StatePath 't947-stale-lock'
    [System.IO.File]::WriteAllText("$spR.lock", 'stale')
    [System.IO.File]::SetLastWriteTimeUtc("$spR.lock", [DateTime]::UtcNow.AddSeconds(-120))
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -StatePath $spR -Now $now
    Assert 'R6 stale state lock broken and decision writes state' ($d.Verdict -eq 'GO' -and (Test-Path -LiteralPath $spR) -and (-not (Test-Path -LiteralPath "$spR.lock"))) "verdict=$($d.Verdict)"
    $spR = New-StatePath 't947-nolock'
    $null = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spR -Now $now -ReservationId 'r-nolock' @memOk
    Assert 'R7 decision leaves no lock file behind' ((-not (Test-Path -LiteralPath "$spR.lock")) -and (Test-Path -LiteralPath $spR))
    $spR = New-StatePath 't947-heavy-norec'
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 0 -WaveThreads 0 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spR -Now $now -NoRecord
    Assert 'R8 -NoRecord heavy GO writes no state and returns no reservationId' ($d.Verdict -eq 'GO' -and $d.ReservationId -eq '' -and (-not (Test-Path -LiteralPath $spR))) "verdict=$($d.Verdict) res=$($d.ReservationId)"
    $spR = New-StatePath 't947-lock-hold'
    [System.IO.File]::WriteAllText("$spR.lock", 'busy')
    $d = Invoke-DispatchThrottleDecision -CpuPercent 10 -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $wHeavy12 -StatePath $spR -Now $now -LockTimeoutMs 60
    Remove-Item -LiteralPath "$spR.lock" -Force -ErrorAction SilentlyContinue
    Assert 'R9 lock timeout fails closed to HOLD with no write' ($d.Verdict -eq 'HOLD' -and $d.Reason -match 'lock unavailable' -and (-not (Test-Path -LiteralPath $spR))) "verdict=$($d.Verdict) reason=$($d.Reason)"

    # ========================================================================
    Write-Host 'S. T1176 remote-wave admission (remote/vercel-routed lightweight waves)'
    $rwGuard = Join-Path $env:TEMP 'no-such-guard.ps1'
    $rwFastGate = Join-Path $PSScriptRoot 'dispatch-gate-fast.ps1'
    $rwVercel = '{"selected_model":"vercel/deepseek/deepseek-v4.1-flash-1214"}'
    $rwStdTask = '{"agent":"implementer","files":["src/app.py"]}'
    # T1396 (#1408): the remote-wave wave-procs cap derives from the board
    # maxParallel via the shared resolver. Pin a hermetic board at 40 so the
    # fast-preset remote-wave assertions stay board-derived (not a code literal).
    $rwBoard40 = Join-Path $work 'rw-board-40'
    New-Item -ItemType Directory -Force -Path (Join-Path $rwBoard40 '.harness') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $rwBoard40 '.harness\tasks.json'), '{"maxParallel":40,"tasks":[]}', (New-Object System.Text.UTF8Encoding($false)))
    # S1: -RemoteWave + vercel evidence + standard (metadata lacks verify) -> light GO, fast preset.
    $spS1 = New-StatePath 't1176-remote'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -Project $rwBoard40 -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 70 -WaveThreads 102 -WaveProcs 20 -LogicalCpus 28 -TaskJson $rwStdTask -ModelLocalityJson $rwVercel -RemoteWave -StatePath $spS1 -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S1 CLI -RemoteWave vercel-routed standard metadata -> light GO delay 1, fast-preset thresholds derived from board maxParallel' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.recommendedDelaySec -eq 1 -and $j.remoteWave -eq $true -and $j.remoteWaveApplied -eq $true -and $j.boardMaxParallel -eq 40 -and $j.thresholds.maxLoadPercent -eq 95 -and $j.thresholds.maxWaveProcs -eq 40 -and $j.thresholds.staggerSec -eq 2 -and $j.thresholds.holdDelaySec -eq 8 -and $j.thresholds.rampWindowSec -eq 45 -and $j.thresholds.rampCpuDelta -eq 25 -and $j.thresholds.rampThreadsDelta -eq 40) "exit=$code verdict=$($j.verdict) class=$($j.taskClass) rw=$($j.remoteWaveApplied) boardMax=$($j.boardMaxParallel) maxWaveProcs=$($j.thresholds.maxWaveProcs) reason=$($j.reason)"
    $stS1 = Get-State $spS1
    Assert 'S2 remote-wave light GO records no heavy lease and no reservation' (@($stS1.leases).Count -eq 0 -and @($stS1.reservations).Count -eq 0) "leases=$(@($stS1.leases).Count) res=$(@($stS1.reservations).Count)"
    # S3: control - identical inputs WITHOUT -RemoteWave stay on legacy standard safety.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 70 -WaveThreads 102 -WaveProcs 20 -LogicalCpus 28 -TaskJson $rwStdTask -ModelLocalityJson $rwVercel -StatePath (New-StatePath 't1176-control') -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S3 control: same inputs without -RemoteWave -> standard HOLD at MaxWaveProcs 6' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.taskClass -eq 'standard' -and $j.remoteWave -eq $false -and $j.remoteWaveApplied -eq $false -and $j.reason -match '20 new heavy process trees >= threshold 6') "exit=$code verdict=$($j.verdict) class=$($j.taskClass) reason=$($j.reason)"
    # S4: 40-way fan-out via -SelectedModel evidence at CPU 80 (above legacy 75, below fast 95).
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -Project $rwBoard40 -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 80 -WaveThreads 400 -WaveProcs 40 -LogicalCpus 28 -Agent implementer -SelectedModel 'vercel/deepseek/deepseek-v4.1-flash-1214' -RemoteWave -StatePath (New-StatePath 't1176-40way') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S4 CLI -RemoteWave 40-way fan-out at CPU 80 -> light GO delay 1 (not capped below board maxParallel 40)' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.recommendedDelaySec -eq 1 -and $j.remoteWaveApplied -eq $true -and $j.boardMaxParallel -eq 40 -and $j.thresholds.maxWaveProcs -eq 40 -and $j.thresholds.maxLoadPercent -eq 95) "exit=$code verdict=$($j.verdict) class=$($j.taskClass) rw=$($j.remoteWaveApplied) boardMax=$($j.boardMaxParallel) maxWaveProcs=$($j.thresholds.maxWaveProcs) reason=$($j.reason)"
    # S5: explicit caller parameter wins over the remote-wave preset default.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 80 -WaveThreads 400 -WaveProcs 40 -LogicalCpus 28 -Agent implementer -SelectedModel 'vercel/deepseek/deepseek-v4.1-flash-1214' -RemoteWave -MaxWaveProcs 12 -MaxLoadPercent 90 -StatePath (New-StatePath 't1176-override') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S5 explicit -MaxWaveProcs/-MaxLoadPercent overrides reported verbatim; light still GO' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.thresholds.maxWaveProcs -eq 12 -and $j.thresholds.maxLoadPercent -eq 90 -and $j.remoteWaveApplied -eq $true) "exit=$code verdict=$($j.verdict) thresholds=$($j.thresholds | ConvertTo-Json -Compress)"
    # S6: light-class extreme-CPU backstop retained even for an applied remote wave.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 96 -WaveThreads 40 -WaveProcs 1 -LogicalCpus 28 -Agent implementer -SelectedModel 'vercel/deepseek/deepseek-v4.1-flash-1214' -RemoteWave -StatePath (New-StatePath 't1176-cpu96') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S6 remote wave still held at extreme CPU 96 (backstop armed)' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.taskClass -eq 'light' -and $j.remoteWaveApplied -eq $true -and $j.reason -match 'extreme CPU saturation 96%') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    # S7: memory-thrash backstop retained even for an applied remote wave.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 28 -PagesInputPerSec 2283 -AvailableMB 6144 -TotalMB 32768 -MemoryCompressionMB 1400 -Agent implementer -SelectedModel 'vercel/deepseek/deepseek-v4.1-flash-1214' -RemoteWave -StatePath (New-StatePath 't1176-thrash') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S7 remote wave still held on memory thrash (backstop armed)' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.memoryThrash -eq $true -and $j.remoteWaveApplied -eq $true -and $j.reason -match 'light-class emergency backstop') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    # S8: local-heavy metadata (verify stage 3 + harness file) -> -RemoteWave INERT, heavy admission.
    $rwHeavyTask = '{"agent":"implementer","verify":[3],"files":["tools/x.ps1"]}'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 80 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 28 -TaskJson $rwHeavyTask -ModelLocalityJson $rwVercel -RemoteWave -StatePath (New-StatePath 't1176-heavy') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S8 local-heavy metadata: -RemoteWave inert, heavy HOLD at CPU 80 (legacy safety kept)' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.taskClass -eq 'heavy' -and $j.remoteWave -eq $true -and $j.remoteWaveApplied -eq $false -and $j.remoteWaveReason -match 'ineligible: task weight is heavy' -and $j.reason -match 'CPU load 80%') "exit=$code verdict=$($j.verdict) class=$($j.taskClass) rw=$($j.remoteWaveReason) reason=$($j.reason)"
    # S9: local model token -> -RemoteWave INERT, heavy/local classification.
    $rwLightTask = '{"agent":"implementer","verify":[1,2,6],"files":["src/app.py"]}'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 28 -TaskJson $rwLightTask -ModelLocalityJson '{"selected_model":"llama-local/qwen3.5-4b"}' -RemoteWave -StatePath (New-StatePath 't1176-local') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S9 local model token: -RemoteWave inert, heavy/local weight, gpuLocal true' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'heavy' -and $j.gpuLocal -eq $true -and $j.remoteWaveApplied -eq $false -and $j.remoteWaveReason -match 'ineligible') "exit=$code verdict=$($j.verdict) class=$($j.taskClass) gpu=$($j.gpuLocal) rw=$($j.remoteWaveReason)"
    # S10: explicit -GpuLocal flag -> -RemoteWave INERT even with light metadata.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 28 -TaskJson $rwLightTask -GpuLocal -RemoteWave -StatePath (New-StatePath 't1176-gpuf') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S10 -GpuLocal flag: -RemoteWave inert (local/GPU model flag set)' ($code -eq 0 -and $j.taskClass -eq 'heavy' -and $j.gpuLocal -eq $true -and $j.remoteWaveApplied -eq $false -and $j.remoteWaveReason -match 'local/GPU model flag set') "exit=$code class=$($j.taskClass) rw=$($j.remoteWaveReason)"
    # S11: heavy child kind -> -RemoteWave INERT, legacy wave-proc HOLD.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 8 -LogicalCpus 16 -Agent implementer -Verify 1 -Files src/app.py -ChildKind godot -RemoteWave -StatePath (New-StatePath 't1176-godot') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S11 heavy child kind godot: -RemoteWave inert, HOLD at MaxWaveProcs 6' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.remoteWaveApplied -eq $false -and $j.remoteWaveReason -match "heavy child kind 'godot'" -and $j.reason -match '8 new heavy process trees >= threshold 6') "exit=$code verdict=$($j.verdict) rw=$($j.remoteWaveReason) reason=$($j.reason)"
    # S12: no remote evidence (no metadata, no locality) -> -RemoteWave fail closed.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 8 -LogicalCpus 16 -ChildKind standard -RemoteWave -StatePath (New-StatePath 't1176-noev') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S12 no remote-routing evidence: -RemoteWave inert, standard HOLD' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.taskClass -eq 'standard' -and $j.remoteWaveApplied -eq $false -and $j.remoteWaveReason -match 'no remote-routing evidence') "exit=$code verdict=$($j.verdict) rw=$($j.remoteWaveReason)"
    # S13: light task weight alone (explore) is remote-wave eligible at 40 trees / CPU 94.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 94 -WaveThreads 400 -WaveProcs 40 -LogicalCpus 28 -Agent explore -RemoteWave -StatePath (New-StatePath 't1176-explore') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S13 explore light weight: -RemoteWave applied via task weight light, GO delay 1 at 40 trees' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.recommendedDelaySec -eq 1 -and $j.remoteWaveApplied -eq $true -and $j.remoteWaveReason -match 'task weight light') "exit=$code verdict=$($j.verdict) delay=$($j.recommendedDelaySec) rw=$($j.remoteWaveReason)"
    # S14: -ChildKind light + remote evidence -> eligible (caller-declared lightweight child).
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 40 -WaveProcs 20 -LogicalCpus 28 -ChildKind light -Agent implementer -SelectedModel 'vercel/deepseek/deepseek-v4.1-flash-1214' -RemoteWave -StatePath (New-StatePath 't1176-lightkind') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S14 -ChildKind light + vercel evidence: -RemoteWave applied, GO' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.remoteWaveApplied -eq $true) "exit=$code verdict=$($j.verdict) rw=$($j.remoteWaveApplied) reason=$($j.reason)"
    # S15: dispatch-gate-fast.ps1 forwards -RemoteWave verbatim.
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $rwFastGate -ModelDriftGuardPath $rwGuard -TurboPolicyPath $turboOff -CpuPercent 80 -WaveThreads 400 -WaveProcs 40 -LogicalCpus 28 -TaskJson $rwStdTask -ModelLocalityJson $rwVercel -RemoteWave -StatePath (New-StatePath 't1176-fast') -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'S15 dispatch-gate-fast.ps1 forwards -RemoteWave -> light GO 40-way' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.taskClass -eq 'light' -and $j.remoteWaveApplied -eq $true -and $j.recommendedDelaySec -eq 1) "exit=$code verdict=$($j.verdict) class=$($j.taskClass) rw=$($j.remoteWaveApplied) reason=$($j.reason)"

    # ========================================================================
    Write-Host 'T1376. task-scoped concurrency: no OWNER-CONFLICT/NO-OWNER, HOLD only on genuine file-claim overlap'
    $gCommon = @('-ModelDriftGuardPath', (Join-Path $env:TEMP 'no-such-guard.ps1'), '-TurboPolicyPath', $turboOff, '-CpuPercent', '10', '-WaveThreads', '10', '-WaveProcs', '1', '-LogicalCpus', '16', '-Now', $now, '-NoRecord', '-Json')
    # T1: missing owner.json at all -> GO (the old NO-OWNER fail-closed verdict is gone)
    $absentOwner = Join-Path $work 't1376-absent\owner.json'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $absentOwner -StatePath (New-StatePath 't1376-absent') -Files 'src/dispatch.txt' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-1 missing owner.json -> GO (no NO-OWNER hold)' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    # T2: board with a v2 presence registry and in-flight tasks; a different session
    # dispatching DISJOINT files -> GO (another live session alone is never a conflict)
    $t1376Dir = Join-Path $work 't1376-board'
    New-Item -ItemType Directory -Force -Path $t1376Dir | Out-Null
    $t1376Owner = Join-Path $t1376Dir 'owner.json'
    $t1376Now = (Get-Date).ToUniversalTime().ToString('o')
    [ordered]@{
        version   = 2
        sessionID = 'other-session'
        host      = 'other-host'
        pid       = 0
        acquiredAt = $t1376Now
        heartbeatAt = $t1376Now
        sessions  = [ordered]@{ 'other-session' = [ordered]@{ sessionID = 'other-session'; host = 'other-host'; pid = 0; acquiredAt = $t1376Now; heartbeatAt = $t1376Now } }
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $t1376Owner -Encoding utf8
    [ordered]@{
        tasks = @(
            [ordered]@{ id = 'T001'; status = 'InProgress'; files = @('src/shared/') },
            [ordered]@{ id = 'T002'; status = 'Assigned'; files = @('src/other.txt') }
        )
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $t1376Dir 'tasks.json') -Encoding utf8
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $t1376Owner -StatePath (New-StatePath 't1376-disjoint') -Files 'src/dispatch.txt' -SessionID 'dispatch-gate-tests-suite' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-2 other live session + disjoint -Files -> GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    # T3: -Files overlapping an in-flight task's claimed directory -> HOLD (exit 2)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $t1376Owner -StatePath (New-StatePath 't1376-overlap-files') -Files 'src/shared/file.ps1' -SessionID 'dispatch-gate-tests-suite' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-3 -Files overlap -> exit 2 HOLD OVERLAP with overlaps list' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.reason -like 'OVERLAP:*' -and @($j.overlaps) -contains 'T001:src/shared/') "exit=$code verdict=$($j.verdict) overlaps=$(@($j.overlaps) -join ',') reason=$($j.reason)"
    # T4: -TaskJson.files overlapping an in-flight task -> HOLD (file path form
    # so the JSON quotes survive both PowerShell 5.1 and 7 -File argument passing)
    $t1376Task4 = Join-Path $t1376Dir 'task-overlap.json'
    [ordered]@{ id = 'T003'; files = @('src/other.txt') } | ConvertTo-Json | Set-Content -LiteralPath $t1376Task4 -Encoding utf8
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $t1376Owner -StatePath (New-StatePath 't1376-overlap-taskjson') -TaskJson $t1376Task4 -SessionID 'dispatch-gate-tests-suite' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-4 -TaskJson overlap -> exit 2 HOLD OVERLAP' ($code -eq 2 -and $j.verdict -eq 'HOLD' -and $j.reason -like 'OVERLAP:*' -and @($j.overlaps) -contains 'T002:src/other.txt') "exit=$code verdict=$($j.verdict) overlaps=$(@($j.overlaps) -join ',') reason=$($j.reason)"
    # T5: same task id as the in-flight task is skipped (no self-overlap) -> GO
    $t1376Task5 = Join-Path $t1376Dir 'task-self.json'
    [ordered]@{ id = 'T001'; files = @('src/shared/') } | ConvertTo-Json | Set-Content -LiteralPath $t1376Task5 -Encoding utf8
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $t1376Owner -StatePath (New-StatePath 't1376-self') -TaskJson $t1376Task5 -SessionID 'dispatch-gate-tests-suite' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-5 same-task id skipped -> GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"
    # T6: legacy single-owner owner.json fixture still readable (no sibling tasks.json -> GO)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -OwnerStatePath $ownerFixture -StatePath (New-StatePath 't1376-legacy') -Files 'src/dispatch.txt' -SessionID 'dispatch-gate-tests-suite' 2>&1 | Out-String
    $code = $LASTEXITCODE; $j = $out | ConvertFrom-Json
    Assert 'T1376-6 legacy single-owner owner.json readable -> GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code verdict=$($j.verdict) reason=$($j.reason)"

    $t1393A = Join-Path $work 't1393-a'
    $t1393B = Join-Path $work 't1393-b'
    New-Item -ItemType Directory -Force -Path (Join-Path $t1393A '.harness'), (Join-Path $t1393B '.harness') | Out-Null
    # Board A: in-flight task claims shared.txt
    @{ version=1; maxParallel=20; tasks=@(@{ id='TA1'; status='InProgress'; files=@('shared.txt') }) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $t1393A '.harness\tasks.json') -Encoding UTF8
    @{ version=1; sessionID='ses-a'; host='h'; pid=1; acquiredAt='2026-01-01T00:00:00Z'; heartbeatAt='2099-01-01T00:00:00Z' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $t1393A '.harness\owner.json') -Encoding UTF8
    # Board B: no overlap
    @{ version=1; maxParallel=20; tasks=@(@{ id='TB1'; status='InProgress'; files=@('other.txt') }) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $t1393B '.harness\tasks.json') -Encoding UTF8
    $taskOverlap = Join-Path $work 't1393-overlap.json'
    @{ id='TX1'; files=@('shared.txt') } | ConvertTo-Json | Set-Content -LiteralPath $taskOverlap -Encoding UTF8

    $outA = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -Project $t1393A -TaskJson $taskOverlap -StatePath (New-StatePath 't1393-a') 2>&1 | Out-String
    $codeA = $LASTEXITCODE; $jA = $outA | ConvertFrom-Json
    Assert 'T1393-1 -Project scopes to target board (A) and overlap HOLDs fail-closed' ($codeA -eq 2 -and $jA.verdict -eq 'HOLD' -and $jA.boardScopeSource -eq 'project' -and $jA.boardScopePath -eq (Join-Path $t1393A '.harness\owner.json')) "exit=$codeA verdict=$($jA.verdict) scope=$($jA.boardScopeSource) path=$($jA.boardScopePath)"

    $outB = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -Project $t1393B -TaskJson $taskOverlap -StatePath (New-StatePath 't1393-b') 2>&1 | Out-String
    $codeB = $LASTEXITCODE; $jB = $outB | ConvertFrom-Json
    Assert 'T1393-2 cross-project dispatch scoped to board B does NOT HOLD on board A overlap' ($codeB -ne 2 -and $jB.verdict -ne 'HOLD' -and $jB.boardScopeSource -eq 'project' -and $jB.boardScopePath -eq (Join-Path $t1393B '.harness\owner.json')) "exit=$codeB verdict=$($jB.verdict) reason=$($jB.reason) scope=$($jB.boardScopeSource)"

    # No-context invocation warns (cwd fallback) when no -Project/-OwnerStatePath/env
    $empty = Join-Path $work 't1393-empty'
    New-Item -ItemType Directory -Force -Path $empty | Out-Null
    $prev = Get-Location
    $prevOwner = $env:HARNESS_OWNER_STATE_PATH
    try {
        Remove-Item Env:\HARNESS_OWNER_STATE_PATH -ErrorAction SilentlyContinue
        Set-Location -LiteralPath $empty
        $outN = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @gCommon -TaskJson $taskOverlap -StatePath (New-StatePath 't1393-n') 2>&1 | Out-String
        $codeN = $LASTEXITCODE
    } finally {
        Set-Location -LiteralPath $prev.Path
        if ($null -ne $prevOwner) { $env:HARNESS_OWNER_STATE_PATH = $prevOwner } else { Remove-Item Env:\HARNESS_OWNER_STATE_PATH -ErrorAction SilentlyContinue }
    }
    $jN = $null; try { $start = $outN.IndexOf('{'); $end = $outN.LastIndexOf('}'); if ($start -ge 0 -and $end -gt $start) { $jN = $outN.Substring($start, $end - $start + 1) | ConvertFrom-Json } } catch {}
    Assert 'T1393-3 no-context invocation warns and reports cwd scope' ($outN -match 'BOARD-SCOPE WARNING' -and $null -ne $jN -and $jN.boardScopeSource -eq 'cwd') "exit=$codeN scope=$($jN.boardScopeSource) out=$outN"
}
finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
