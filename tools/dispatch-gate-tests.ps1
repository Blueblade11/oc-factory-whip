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
$now = '2026-12-22T10:00:00Z'
$nowT = ConvertTo-DispatchTime $now
$seq = 0
function New-StatePath { param([string]$Label) $script:seq++; return (Join-Path $work ("state-{0}-{1}.json" -f $script:seq, $Label)) }
function Get-ClockSec { param([int]$Seconds) return (Format-DispatchTimestamp $nowT.AddSeconds($Seconds)) }
function Seed-State {
    param([string]$Path, $Samples = @(), $Leases = @())
    Write-DispatchThrottleState -Path $Path -State @{ LastDispatchAt = $null; Leases = @($Leases); Samples = @($Samples) }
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
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CaptureBaseline -BaselinePath $bp2 -Now $now 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'E8 CLI -CaptureBaseline exits 0 and reports' ($code -eq 0 -and $out -match 'Captured \d+ baseline PIDs') "exit=$code out=$out"
    $b = Read-DispatchBaseline -Path $bp2
    Assert 'E9 CLI baseline file contains PIDs' (@($b.Pids).Count -gt 0)
    $ctl = New-StatePath 'baseline-cli'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 0 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'E10 CLI fresh baseline -> not refreshed' ((-not $j.baselineRefreshed) -and $j.baselineRefreshReason -eq 'fresh') "reason=$($j.baselineRefreshReason)"
    Write-DispatchBaseline -Path $bp2 -Pids @(1, 2) -Now $nowT.AddHours(-48) | Out-Null
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 2 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'E11 CLI stale baseline + wave -> deferred' ((-not $j.baselineRefreshed) -and $j.baselineRefreshReason -match 'wave active') "reason=$($j.baselineRefreshReason)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -RefreshBaseline -BaselinePath $bp2 -StatePath $ctl -NoRecord -CpuPercent 10 -WaveThreads 10 -WaveProcs 0 -LogicalCpus 16 -Now $now -Json 2>&1 | Out-String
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
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G1 low load -> exit 0 GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code"
    Assert 'G2 JSON delay 4s, standard child' ($j.recommendedDelaySec -eq 4 -and $j.costClass -eq 'standard' -and (@($j.childKinds) -join ',') -eq 'standard')
    Assert 'G3 GO records the state file' (Test-Path -LiteralPath $sp)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -NoRecord -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G4 CPU saturation -> exit 2 HOLD' ($code -eq 2 -and $j.verdict -eq 'HOLD') "exit=$code"
    $sp = New-StatePath 'cli-heavy'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind godot -StatePath $sp -Now $now
    $code = $LASTEXITCODE
    Assert 'G5 godot dispatch -> exit 0' ($code -eq 0) "exit=$code"
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 5)
    $code = $LASTEXITCODE
    Assert 'G6 next dispatch inside heavy cooldown -> exit 2' ($code -eq 2) "exit=$code"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -ChildKind standard -StatePath $sp -Now (Get-ClockSec 80) -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G7 cooldown drained -> exit 0 with 10s delay' ($code -eq 0 -and $j.recommendedDelaySec -eq 10) "exit=$code delay=$($j.recommendedDelaySec)"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -Now $now -NoRecord 2>&1 | Out-String
    Assert 'G8 human line format' ($out -match '\[GO\] cpu=10% cores=16 waveTrees=1 waveThreads=10 .*child=standard delay=4s cooldown=0s - ') "out=$out"
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -EstimateChildCost godot -Now $now -NoRecord -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'G9 -EstimateChildCost alias classifies godot' ($j.costClass -eq 'heavy' -and $j.childThreads -eq 38) "class=$($j.costClass) threads=$($j.childThreads)"
    $sp = New-StatePath 'cli-norecord'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -Now $now -NoRecord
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
        $out = & $otherHost -NoProfile -ExecutionPolicy Bypass -File $gate -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -Now $now -NoRecord -Json 2>&1 | Out-String
        $code = $LASTEXITCODE
        $j = $out | ConvertFrom-Json
        Assert 'H4 other PowerShell edition agrees (GO/delay 4)' ($code -eq 0 -and $j.verdict -eq 'GO' -and $j.recommendedDelaySec -eq 4) "exit=$code"
    }
    else { Write-Host '  SKIP  H4 other PowerShell edition (not installed)' }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
