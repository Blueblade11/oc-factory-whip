#Requires -Version 5.1
<#
.SYNOPSIS
    Host-load-aware dispatch gate for parallel worker launches (D-232 / #386).

.DESCRIPTION
    Parallel agents are allowed (cap 20). What must be avoided is firing several
    heavy child-process trees in the same instant, which drives wave-shaped CPU
    spikes (Godot headless 34-38 threads each, pwsh harness trees 15-28 threads,
    opencode serve ~100% of a core).

    Baseline host processes (opencode TUI/serve, shell, Defender, indexer) are
    excluded by PID snapshot so the gate measures WAVE load, not idle baseline.
    Use -CaptureBaseline once at session idle to record the baseline PID set.

    On top of the plain load thresholds, tools/dispatch-throttle.ps1 adds:
      * heavy-child classification (-ChildKind/-EstimateChildCost) so known
        CPU/thread-heavy workloads get a longer stagger and cooldown;
      * a wave cooldown persisted in a machine-local ignored state file, which
        staggers consecutive dispatches even while the host reports GO;
      * burst ramp-up detection: if wave threads/CPU jump between samples, the
        gate recommends HOLD instead of adding another child to the burst.

    Advisory only: exit 2 = HOLD, exit 0 = GO. The gate never kills processes
    and never mutates harness state; the parallel cap stays 20.

.PARAMETER CaptureBaseline
    Record current process PIDs as host baseline (writes dispatch-baseline.json).

.PARAMETER RefreshBaseline
    Refresh the baseline only when it is missing/stale AND no wave is running
    (refreshing mid-wave would bake the wave into "idle").

.PARAMETER MaxLoadPercent
    CPU load threshold above which dispatch is HOLD (default 75).

.PARAMETER MaxWaveProcs
    Maximum number of NEW heavy process trees tolerated before HOLD (default 6).

.PARAMETER StaggerSec
    Minimum seconds between consecutive dispatches when load is moderate (default 8).

.PARAMETER HoldDelaySec
    A remaining heavy-child cooldown above this many seconds means HOLD instead
    of GO-with-delay (default 30).

.PARAMETER RampWindowSec / RampCpuDelta / RampThreadsDelta
    Burst ramp-up detection: compare the current reading with the latest sample
    inside the window; a thread or CPU delta at/above the threshold recommends HOLD.

.PARAMETER ChildKind
    Child cost classification for the workload about to be dispatched:
    light | standard | harness | serve | godot, or a plain thread count ("38").
    Default standard. Alias: -EstimateChildCost.

.PARAMETER StatePath
    Machine-local, git-ignored throttle state file
    (default tools/dispatch-gate-state.json).

.PARAMETER BaselinePath
    Baseline PID snapshot path (default tools/dispatch-baseline.json).

.PARAMETER MaxBaselineAgeMin
    Baseline older than this is stale and eligible for -RefreshBaseline (default 1440).

.PARAMETER Now
    Injectable UTC clock for tests/replays (default: current UTC time).

.PARAMETER NoRecord
    Do not write a sample/lease to the state file (pure status check).

.PARAMETER Json
    Emit machine-readable JSON.

.PARAMETER Wait
    Sleep the recommended stagger delay (bounded to StaggerSec * 2) before returning GO.

.PARAMETER CpuPercent / WaveThreads / WaveProcs / LogicalCpus
    Diagnostic sample overrides: when supplied, the corresponding live probe is
    skipped (used by tools/dispatch-gate-tests.ps1 for hermetic CLI tests).
#>
[CmdletBinding()]
param(
    [switch]$CaptureBaseline,
    [switch]$RefreshBaseline,
    [int]$MaxLoadPercent = 75,
    [int]$MaxWaveProcs = 6,
    [int]$StaggerSec = 8,
    [int]$HoldDelaySec = 30,
    [int]$RampWindowSec = 30,
    [int]$RampCpuDelta = 15,
    [int]$RampThreadsDelta = 20,
    [Alias('EstimateChildCost')]
    [string[]]$ChildKind = @(),
    [string]$StatePath,
    [string]$BaselinePath,
    [int]$MaxBaselineAgeMin = 1440,
    [string]$Now,
    [switch]$NoRecord,
    [switch]$Json,
    [switch]$Wait,
    [int]$CpuPercent = -1,
    [int]$WaveThreads = -1,
    [int]$WaveProcs = -1,
    [int]$LogicalCpus = -1
)
$ErrorActionPreference = 'Stop'

$throttlePath = Join-Path $PSScriptRoot 'dispatch-throttle.ps1'
if (-not (Test-Path -LiteralPath $throttlePath)) {
    Write-Error "dispatch throttle helper not found: $throttlePath"
    exit 2
}
. $throttlePath

if (-not $StatePath) { $StatePath = Join-Path $PSScriptRoot 'dispatch-gate-state.json' }
if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot 'dispatch-baseline.json' }

$nowT = ConvertTo-DispatchTime $Now
if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }

if ($CaptureBaseline) {
    $pids = @(Get-CimInstance Win32_Process | ForEach-Object { $_.ProcessId })
    Write-DispatchBaseline -Path $BaselinePath -Pids $pids -Now $nowT | Out-Null
    "Captured $($pids.Count) baseline PIDs -> $BaselinePath"
    exit 0
}

$baseline = Read-DispatchBaseline -Path $BaselinePath

# Live probes are skipped only for the samples supplied as overrides.
$cpu = $CpuPercent
$cores = $LogicalCpus
$wave = @()
$waveCount = $WaveProcs
$waveThreads = $WaveThreads
$liveNeeded = ($cpu -lt 0 -or $cores -lt 0 -or $waveCount -lt 0 -or $waveThreads -lt 0)

if ($liveNeeded) {
    if ($cpu -lt 0) {
        $cpu = [int][Math]::Round(((Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average))
    }
    if ($cores -lt 0) { $cores = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors }
    $basePids = @($baseline.Pids)
    $allHeavy = @(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -match '^(godot|godot\.engine|pwsh|powershell|opencode|python|node|ffmpeg|sox|whisper)' -and
        ($_.ThreadCount -ge 12 -or $_.WorkingSetSize -gt 300MB)
    } | Select-Object ProcessId, Name, ThreadCount, @{N='MB';E={[Math]::Round($_.WorkingSetSize/1MB)}})
    # Wave = heavy processes NOT present in the idle baseline PID snapshot
    $wave = @($allHeavy | Where-Object { $basePids -notcontains [int]$_.ProcessId })
    if ($waveCount -lt 0) { $waveCount = $wave.Count }
    if ($waveThreads -lt 0) {
        $sum = ($wave | Measure-Object -Property ThreadCount -Sum).Sum
        if ($null -eq $sum) { $sum = 0 }
        $waveThreads = [int]$sum
    }
}
if ($cpu -lt 0) { $cpu = 0 }
if ($cores -lt 1) { $cores = 1 }
if ($waveCount -lt 0) { $waveCount = 0 }
if ($waveThreads -lt 0) { $waveThreads = 0 }

$baselineRefreshed = $false
$baselineRefreshReason = ''
if ($RefreshBaseline) {
    $refresh = Get-DispatchBaselineRefresh -Path $BaselinePath -WaveProcs $waveCount -MaxAgeMin $MaxBaselineAgeMin -Now $nowT
    $baselineRefreshReason = $refresh.Reason
    if ($refresh.ShouldRefresh) {
        $pids = @(Get-CimInstance Win32_Process | ForEach-Object { $_.ProcessId })
        Write-DispatchBaseline -Path $BaselinePath -Pids $pids -Now $nowT | Out-Null
        $baseline = Read-DispatchBaseline -Path $BaselinePath
        $baselineRefreshed = $true
        $baselineRefreshReason = 'refreshed'
    }
}

$decision = Invoke-DispatchThrottleDecision -CpuPercent $cpu -WaveProcs $waveCount -WaveThreads $waveThreads `
    -LogicalCpus $cores -ChildKind $ChildKind -MaxLoadPercent $MaxLoadPercent -MaxWaveProcs $MaxWaveProcs `
    -StaggerSec $StaggerSec -HoldDelaySec $HoldDelaySec -RampWindowSec $RampWindowSec `
    -RampCpuDelta $RampCpuDelta -RampThreadsDelta $RampThreadsDelta -StatePath $StatePath -Now $nowT -NoRecord:$NoRecord

$result = [ordered]@{
    at                   = $decision.At
    verdict              = $decision.Verdict
    cpuPercent           = $decision.CpuPercent
    logicalCpus          = $decision.LogicalCpus
    baselinePids         = @($baseline.Pids).Count
    baselineCapturedAt   = (Format-DispatchTimestamp $baseline.CapturedAt)
    baselineRefreshed    = $baselineRefreshed
    baselineRefreshReason = $baselineRefreshReason
    waveProcessTrees     = $decision.WaveProcs
    waveThreads          = $decision.WaveThreads
    childKinds           = @($decision.ChildKinds)
    childThreads         = $decision.ChildThreads
    costClass            = $decision.CostClass
    recommendedDelaySec  = $decision.RecommendedDelaySec
    cooldownRemainingSec = $decision.CooldownRemainingSec
    rampUp               = $decision.RampUp
    rampDeltaThreads     = $decision.RampDeltaThreads
    rampDeltaCpu         = $decision.RampDeltaCpu
    statePath            = $StatePath
    stateCorrupt         = $decision.StateCorrupt
    stateWriteError      = $decision.StateWriteError
    reason               = $decision.Reason
    topWave              = @($wave | Sort-Object -Property ThreadCount -Descending | Select-Object -First 5)
}
if ($Json) { $result | ConvertTo-Json -Depth 6 }
else {
    "[$($result.verdict)] cpu=$($result.cpuPercent)% cores=$($result.logicalCpus) waveTrees=$($result.waveProcessTrees) waveThreads=$($result.waveThreads) baseline=$($result.baselinePids) child=$($result.costClass) delay=$($result.recommendedDelaySec)s cooldown=$($result.cooldownRemainingSec)s - $($result.reason)"
    foreach ($h in @($result.topWave)) { "  pid=$($h.ProcessId) $($h.Name) threads=$($h.ThreadCount) $($h.MB)MB" }
    if ($result.stateWriteError) { "  state write error: $($result.stateWriteError)" }
}

if ($Wait -and $decision.Verdict -eq 'GO' -and $decision.RecommendedDelaySec -gt 0) {
    Start-Sleep -Seconds ([Math]::Min($decision.RecommendedDelaySec, $StaggerSec * 2))
}
if ($decision.Verdict -ne 'GO') { exit 2 }
