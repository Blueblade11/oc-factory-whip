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

.PARAMETER CaptureBaseline
    Record current process PIDs as host baseline (writes tools/dispatch-baseline.json).

.PARAMETER MaxLoadPercent
    CPU load threshold above which dispatch is HOLD (default 75).

.PARAMETER MaxWaveProcs
    Maximum number of NEW heavy process trees tolerated before HOLD (default 6).

.PARAMETER StaggerSec
    Minimum seconds between consecutive dispatches when load is moderate (default 8).

.PARAMETER Json
    Emit machine-readable JSON.

.PARAMETER Wait
    Sleep the recommended stagger delay (bounded to StaggerSec * 2) before returning GO.
#>
[CmdletBinding()]
param(
    [switch]$CaptureBaseline,
    [int]$MaxLoadPercent = 75,
    [int]$MaxWaveProcs = 6,
    [int]$StaggerSec = 8,
    [switch]$Json,
    [switch]$Wait
)
$ErrorActionPreference = 'Stop'

$baselinePath = Join-Path $PSScriptRoot 'dispatch-baseline.json'
if ($CaptureBaseline) {
    $pids = @(Get-CimInstance Win32_Process | ForEach-Object { $_.ProcessId })
    [ordered]@{ capturedAt = (Get-Date).ToUniversalTime().ToString('o'); baselinePids = $pids } |
        ConvertTo-Json -Depth 4 | Set-Content -Path $baselinePath -Encoding utf8
    "Captured $($pids.Count) baseline PIDs -> $baselinePath"
    exit 0
}
$baseline = @()
if (Test-Path -LiteralPath $baselinePath) {
    $b = Get-Content $baselinePath -Raw | ConvertFrom-Json
    $baseline = @($b.baselinePids | ForEach-Object { [int]$_ })
}

$cpu = [Math]::Round(((Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average))
$cores = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors

$allHeavy = @(Get-CimInstance Win32_Process | Where-Object {
    $_.Name -match '^(godot|godot\.engine|pwsh|powershell|opencode|python|node|ffmpeg|sox|whisper)' -and
    ($_.ThreadCount -ge 12 -or $_.WorkingSetSize -gt 300MB)
} | Select-Object ProcessId, Name, ThreadCount, @{N='MB';E={[Math]::Round($_.WorkingSetSize/1MB)}})

# Wave = heavy processes NOT present in the idle baseline PID snapshot
$wave = @($allHeavy | Where-Object { $baseline -notcontains [int]$_.ProcessId })
$waveCount = $wave.Count
$waveThreads = ($wave | Measure-Object -Property ThreadCount -Sum).Sum
if ($null -eq $waveThreads) { $waveThreads = 0 }

$verdict = 'GO'
$delay = 0
$reason = 'load below threshold; staggered dispatch safe'
if ($cpu -ge $MaxLoadPercent) {
    $verdict = 'HOLD'
    $reason = "CPU load $cpu% >= threshold $MaxLoadPercent% (wave saturation risk)"
    $delay = 30
}
elseif ($waveCount -ge $MaxWaveProcs) {
    $verdict = 'HOLD'
    $reason = "$waveCount new heavy process trees >= threshold $MaxWaveProcs (thread fan-out risk)"
    $delay = 20
}
elseif ($cpu -ge ($MaxLoadPercent - 20) -or $waveThreads -ge ($cores * 2)) {
    $delay = $StaggerSec
    $reason = "moderate load ($cpu%, $waveThreads new heavy threads / $cores logical CPUs); stagger $StaggerSec s"
}
else {
    $delay = [Math]::Max(2, [int]($StaggerSec / 2))
    $reason = "low load ($cpu%, $waveThreads new heavy threads); minimum stagger $delay s"
}

$result = [ordered]@{
    at = (Get-Date).ToUniversalTime().ToString('o')
    verdict = $verdict
    cpuPercent = $cpu
    logicalCpus = $cores
    baselinePids = $baseline.Count
    waveProcessTrees = $waveCount
    waveThreads = [int]$waveThreads
    recommendedDelaySec = $delay
    reason = $reason
    topWave = @($wave | Sort-Object -Property ThreadCount -Descending | Select-Object -First 5)
}
if ($Json) { $result | ConvertTo-Json -Depth 6 }
else {
    "[$verdict] cpu=${cpu}% cores=$cores waveTrees=$waveCount waveThreads=$waveThreads baseline=$($baseline.Count) delay=${delay}s - $reason"
    foreach ($h in @($result.topWave)) { "  pid=$($h.ProcessId) $($h.Name) threads=$($h.ThreadCount) $($h.MB)MB" }
}

if ($Wait -and $verdict -eq 'GO' -and $delay -gt 0) {
    Start-Sleep -Seconds ([Math]::Min($delay, $StaggerSec * 2))
}
if ($verdict -ne 'GO') { exit 2 }
