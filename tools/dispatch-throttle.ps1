#Requires -Version 5.1
<#
.SYNOPSIS
    Heavy-child throttle + wave cooldown policy for tools/dispatch-gate.ps1 (D-232 / #386).

.DESCRIPTION
    Dot-sourceable helper for the host-load-aware dispatch gate. It adds three
    advisory controls on top of the plain CPU/process-count thresholds:

      * heavy-child classification - known CPU/thread-heavy workloads (Godot
        headless 34-38 threads, pwsh harness trees 15-28 threads, opencode serve
        ~100% of a core) get a larger stagger multiplier and a longer cooldown
        lease before the next dispatch;
      * wave cooldown - dispatch timestamps/leases are persisted in a
        machine-local, git-ignored state file so consecutive dispatches are
        staggered even while the host still reports GO;
      * burst ramp-up detection - consecutive load samples are compared and a
        rapidly rising wave (thread/CPU delta inside a short window) recommends
        HOLD instead of adding another child to the burst.

    Advisory only: nothing here kills processes, changes harness state or
    raises/lowers the parallel cap (stays 20). The gate exits 2 on HOLD and 0
    on GO; callers decide whether to honour the recommendation.

    Every decision function takes its clock, load samples and state path as
    parameters, so tools/dispatch-gate-tests.ps1 drives every branch hermetically
    (no CIM reads, no wall-clock sleeps, no writes outside the temp state file).

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??, no
    -AsHashtable, no Join-Path -AdditionalChildPath).
#>

$script:DispatchThrottleSchemaVersion = 1
$script:DispatchSampleWindowSec = 120
$script:DispatchMaxSamples = 24
$script:DispatchCostRank = @{ light = 0; standard = 1; heavy = 2 }

# Per-child cost profiles. Threads are the observed process-tree sizes from the
# 22 Dec 2026 spikes (#386): Godot headless engine 34-38 threads, pwsh harness
# trees 15-28 threads, opencode serve ~100% of one core (few threads, high CPU).
# StaggerMultiplier scales the minimum stagger; CooldownSec is the advisory lease
# recorded after a dispatch so the next launch waits for the child to settle.
$script:DispatchChildCostProfiles = [ordered]@{
    light    = @{ CostClass = 'light';    Threads = 2;  StaggerMultiplier = 0.5; CooldownSec = 10 }
    standard = @{ CostClass = 'standard'; Threads = 16; StaggerMultiplier = 1.0; CooldownSec = 20 }
    harness  = @{ CostClass = 'heavy';    Threads = 24; StaggerMultiplier = 2.0; CooldownSec = 45 }
    serve    = @{ CostClass = 'heavy';    Threads = 12; StaggerMultiplier = 2.5; CooldownSec = 60 }
    godot    = @{ CostClass = 'heavy';    Threads = 38; StaggerMultiplier = 3.0; CooldownSec = 90 }
}

function ConvertTo-DispatchTime {
    # Normalise anything date-like to a UTC DateTimeOffset; $null when unparsable.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).ToUniversalTime() }
    if ($Value -is [DateTime]) {
        $d = [DateTime]$Value
        if ($d.Kind -eq [DateTimeKind]::Unspecified) { $d = [DateTime]::SpecifyKind($d, [DateTimeKind]::Utc) }
        return ([DateTimeOffset]$d).ToUniversalTime()
    }
    $s = [string]$Value
    if (-not $s.Trim()) { return $null }
    try { return [DateTimeOffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime() }
    catch { return $null }
}

function Format-DispatchTimestamp {
    # Stable UTC timestamp used in the state file and JSON output.
    param($Time)
    $t = ConvertTo-DispatchTime $Time
    if ($null -eq $t) { return $null }
    return $t.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-DispatchChildCostProfile {
    # Aggregate the cost profile of the child kinds about to be dispatched.
    # Known names (light/standard/harness/serve/godot) and plain thread counts
    # ("38") are accepted; an unknown name falls back to standard and is noted.
    param([string[]]$ChildKind)

    $kinds = @()
    foreach ($k in @($ChildKind)) {
        if ($null -ne $k -and ([string]$k).Trim()) { $kinds += ([string]$k).Trim().ToLowerInvariant() }
    }
    if ($kinds.Count -eq 0) { $kinds = @('standard') }

    $threads = 0
    $multiplier = 0.0
    $cooldown = 0
    $class = 'light'
    $notes = @()
    foreach ($k in $kinds) {
        $p = $null
        if ($script:DispatchChildCostProfiles.Contains($k)) {
            $p = $script:DispatchChildCostProfiles[$k]
        }
        elseif ($k -match '^\d+$') {
            $t = [int]$k
            if ($t -lt 8) { $p = @{ CostClass = 'light'; Threads = $t; StaggerMultiplier = 0.5; CooldownSec = 10 } }
            elseif ($t -lt 20) { $p = @{ CostClass = 'standard'; Threads = $t; StaggerMultiplier = 1.0; CooldownSec = 20 } }
            elseif ($t -lt 30) { $p = @{ CostClass = 'heavy'; Threads = $t; StaggerMultiplier = 2.0; CooldownSec = 45 } }
            else { $p = @{ CostClass = 'heavy'; Threads = $t; StaggerMultiplier = 3.0; CooldownSec = [Math]::Min(120, $t * 2) } }
        }
        else {
            $notes += "unknown child kind '$k' treated as standard"
            $p = $script:DispatchChildCostProfiles['standard']
        }
        $threads += [int]$p.Threads
        if ([double]$p.StaggerMultiplier -gt $multiplier) { $multiplier = [double]$p.StaggerMultiplier }
        if ([int]$p.CooldownSec -gt $cooldown) { $cooldown = [int]$p.CooldownSec }
        if ($script:DispatchCostRank[$p.CostClass] -gt $script:DispatchCostRank[$class]) { $class = $p.CostClass }
    }
    return [pscustomobject]@{
        Kinds             = @($kinds)
        Threads           = $threads
        CostClass         = $class
        StaggerMultiplier = $multiplier
        CooldownSec       = $cooldown
        Notes             = @($notes)
    }
}

function Read-DispatchThrottleState {
    # Tolerant read: missing, empty or corrupt state is an empty state, never a
    # terminating error (the gate must keep deciding under partial data).
    param([string]$Path)
    $state = @{
        SchemaVersion  = $script:DispatchThrottleSchemaVersion
        LastDispatchAt = $null
        Leases         = @()
        Samples        = @()
        Corrupt        = $false
        Exists         = $false
    }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $state.Exists = $true
        try {
            $raw = Get-Content -LiteralPath $Path -Raw
            if ($raw -and $raw.Trim()) {
                $j = $raw | ConvertFrom-Json
                $state.LastDispatchAt = $j.lastDispatchAt
                $state.Leases = @($j.leases | Where-Object { $_ })
                $state.Samples = @($j.samples | Where-Object { $_ })
            }
        }
        catch {
            $state.Corrupt = $true
            $state.LastDispatchAt = $null
            $state.Leases = @()
            $state.Samples = @()
        }
    }
    return $state
}

function Write-DispatchThrottleState {
    # Persist the state file (parent directory created on demand).
    param([string]$Path, $State)
    if (-not $Path) { throw 'dispatch throttle state path is required' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $out = [ordered]@{
        schemaVersion  = $script:DispatchThrottleSchemaVersion
        lastDispatchAt = $State.LastDispatchAt
        leases         = @($State.Leases)
        samples        = @($State.Samples)
    }
    $json = $out | ConvertTo-Json -Depth 8
    Set-Content -LiteralPath $Path -Value $json -Encoding utf8
}

function Read-DispatchBaseline {
    # Read the idle-host PID snapshot (tools/dispatch-baseline.json).
    param([string]$Path)
    $b = @{ CapturedAt = $null; Pids = @(); Exists = $false; Corrupt = $false }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $b.Exists = $true
        try {
            $raw = Get-Content -LiteralPath $Path -Raw
            if ($raw -and $raw.Trim()) {
                $j = $raw | ConvertFrom-Json
                $b.CapturedAt = ConvertTo-DispatchTime $j.capturedAt
                $b.Pids = @($j.baselinePids | ForEach-Object { [int]$_ })
            }
        }
        catch {
            $b.Corrupt = $true
            $b.CapturedAt = $null
            $b.Pids = @()
        }
    }
    return [pscustomobject]$b
}

function Write-DispatchBaseline {
    # Write the idle-host PID snapshot (explicit capture or a safe refresh).
    param([string]$Path, [int[]]$Pids, $Now)
    if (-not $Path) { throw 'dispatch baseline path is required' }
    $at = ConvertTo-DispatchTime $Now
    if ($null -eq $at) { $at = [DateTimeOffset]::UtcNow }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $obj = [ordered]@{
        capturedAt   = (Format-DispatchTimestamp $at)
        baselinePids = @(@($Pids) | ForEach-Object { [int]$_ })
    }
    Set-Content -LiteralPath $Path -Value ($obj | ConvertTo-Json -Depth 4) -Encoding utf8
    return $obj
}

function Get-DispatchBaselineRefresh {
    # Decide whether the baseline needs a refresh and whether it is safe now:
    # refreshing while a wave is running would bake the wave into "idle" and
    # permanently hide it from the gate, so it is deferred until the wave drains.
    param([string]$Path, [int]$WaveProcs = 0, [int]$MaxAgeMin = 1440, $Now)
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $b = Read-DispatchBaseline -Path $Path
    $ageMin = $null
    $needed = $true
    $reason = 'missing'
    if ($b.Exists -and -not $b.Corrupt -and $null -ne $b.CapturedAt) {
        $ageMin = [int][Math]::Floor(($nowT - $b.CapturedAt).TotalMinutes)
        if ($ageMin -le $MaxAgeMin) { $needed = $false; $reason = 'fresh' }
        else { $reason = "stale (${ageMin}m > ${MaxAgeMin}m)" }
    }
    elseif ($b.Corrupt) { $reason = 'corrupt' }
    $safe = ($WaveProcs -le 0)
    if ($needed -and -not $safe) { $reason = "$reason; wave active ($WaveProcs process trees) - refresh deferred" }
    return [pscustomobject]@{
        Needed        = $needed
        Safe          = $safe
        ShouldRefresh = ($needed -and $safe)
        AgeMinutes    = $ageMin
        Reason        = $reason
    }
}

function Invoke-DispatchThrottleDecision {
    # Core decision: combine host load, wave size, burst ramp-up, the heavy-child
    # profile and the persisted wave cooldown into one advisory verdict.
    #
    # When StatePath is given and -NoRecord is not set, the call records the load
    # sample (always) and a dispatch lease (GO only) in that file - the only file
    # this helper ever writes.
    [CmdletBinding()]
    param(
        [int]$CpuPercent = 0,
        [int]$WaveProcs = 0,
        [int]$WaveThreads = 0,
        [int]$LogicalCpus = 1,
        [string[]]$ChildKind = @(),
        [int]$MaxLoadPercent = 75,
        [int]$MaxWaveProcs = 6,
        [int]$StaggerSec = 8,
        [int]$HoldDelaySec = 30,
        [int]$RampWindowSec = 30,
        [int]$RampCpuDelta = 15,
        [int]$RampThreadsDelta = 20,
        [string]$StatePath,
        $Now,
        [switch]$NoRecord
    )
    if ($LogicalCpus -lt 1) { $LogicalCpus = 1 }
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $profile = Get-DispatchChildCostProfile -ChildKind $ChildKind
    $state = Read-DispatchThrottleState -Path $StatePath

    # Wave cooldown: the furthest-out lease recorded by a recent dispatch.
    $cooldownRemaining = 0
    foreach ($lease in @($state.Leases)) {
        $expires = ConvertTo-DispatchTime $lease.expiresAt
        if ($null -eq $expires) { continue }
        $remaining = [int][Math]::Ceiling(($expires - $nowT).TotalSeconds)
        if ($remaining -gt $cooldownRemaining) { $cooldownRemaining = $remaining }
    }

    # Burst ramp-up: latest sample inside the window vs the current reading.
    $prev = $null
    $windowStart = $nowT.AddSeconds(-1 * $RampWindowSec)
    foreach ($s in @($state.Samples)) {
        $at = ConvertTo-DispatchTime $s.at
        if ($null -eq $at) { continue }
        if ($at -lt $windowStart -or $at -gt $nowT) { continue }
        if ($null -eq $prev -or $at -ge $prev.At) {
            $prev = [pscustomobject]@{ At = $at; Cpu = [int]$s.cpuPercent; Threads = [int]$s.waveThreads }
        }
    }
    $deltaThreads = 0
    $deltaCpu = 0
    $rampUp = $false
    if ($null -ne $prev) {
        $deltaThreads = $WaveThreads - $prev.Threads
        $deltaCpu = $CpuPercent - $prev.Cpu
        if ($WaveProcs -gt 0 -and ($deltaThreads -ge $RampThreadsDelta -or $deltaCpu -ge $RampCpuDelta)) { $rampUp = $true }
    }

    $baseDelay = [Math]::Max(2, [int]($StaggerSec / 2))
    $moderate = ($CpuPercent -ge ($MaxLoadPercent - 20)) -or ($WaveThreads -ge ($LogicalCpus * 2))
    if ($moderate) { $baseDelay = $StaggerSec }
    $scaledBase = [int][Math]::Ceiling($baseDelay * $profile.StaggerMultiplier)

    $verdict = 'GO'
    $delay = [Math]::Max($cooldownRemaining, $scaledBase)
    $reason = ''
    if ($CpuPercent -ge $MaxLoadPercent) {
        $verdict = 'HOLD'
        $delay = 30
        $reason = "CPU load $CpuPercent% >= threshold $MaxLoadPercent% (wave saturation risk)"
    }
    elseif ($rampUp) {
        $verdict = 'HOLD'
        $delay = [Math]::Max(15, $cooldownRemaining)
        $reason = "burst ramp-up: +$deltaThreads wave threads / +$deltaCpu% CPU within ${RampWindowSec}s (thresholds $RampThreadsDelta threads / $RampCpuDelta%)"
    }
    elseif ($WaveProcs -ge $MaxWaveProcs) {
        $verdict = 'HOLD'
        $delay = 20
        $reason = "$WaveProcs new heavy process trees >= threshold $MaxWaveProcs (thread fan-out risk)"
    }
    elseif ($cooldownRemaining -gt $HoldDelaySec) {
        $verdict = 'HOLD'
        $delay = $cooldownRemaining
        $reason = "heavy-child cooldown ${cooldownRemaining}s remaining (> ${HoldDelaySec}s hold threshold; last child $($profile.CostClass)-class lease)"
    }
    elseif ($moderate) {
        $reason = "moderate load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs); child $($profile.CostClass) -> stagger ${scaledBase}s"
    }
    else {
        $reason = "low load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs); child $($profile.CostClass) -> minimum stagger ${scaledBase}s"
    }
    if ($verdict -eq 'GO' -and $cooldownRemaining -gt 0) {
        $reason = "cooldown ${cooldownRemaining}s from a recent dispatch; $reason"
    }

    # Record the sample (always) and a lease (GO only); prune expired entries.
    $stateWriteError = $null
    if (-not $NoRecord -and $StatePath) {
        try {
            $samples = @($state.Samples)
            $samples += [ordered]@{
                at          = (Format-DispatchTimestamp $nowT)
                cpuPercent  = $CpuPercent
                waveThreads = $WaveThreads
                waveProcs   = $WaveProcs
            }
            $keepSamples = @()
            foreach ($s in $samples) {
                $at = ConvertTo-DispatchTime $s.at
                if ($null -ne $at -and $at -ge $nowT.AddSeconds(-1 * $script:DispatchSampleWindowSec) -and $at -le $nowT) {
                    $keepSamples += $s
                }
            }
            if ($keepSamples.Count -gt $script:DispatchMaxSamples) {
                $keepSamples = @($keepSamples | Select-Object -Last $script:DispatchMaxSamples)
            }
            $state.Samples = $keepSamples

            $leases = @()
            foreach ($l in @($state.Leases)) {
                $exp = ConvertTo-DispatchTime $l.expiresAt
                if ($null -ne $exp -and $exp -gt $nowT) { $leases += $l }
            }
            if ($verdict -eq 'GO') {
                $leaseSec = [Math]::Max([int]$profile.CooldownSec, [int][Math]::Ceiling($StaggerSec * $profile.StaggerMultiplier))
                $leases += [ordered]@{
                    at        = (Format-DispatchTimestamp $nowT)
                    expiresAt = (Format-DispatchTimestamp $nowT.AddSeconds($leaseSec))
                    childKind = (@($profile.Kinds) -join '+')
                    costClass = $profile.CostClass
                    threads   = $profile.Threads
                }
                $state.LastDispatchAt = Format-DispatchTimestamp $nowT
            }
            $state.Leases = $leases
            Write-DispatchThrottleState -Path $StatePath -State $state
        }
        catch { $stateWriteError = $_.Exception.Message }
    }

    return [pscustomobject]@{
        At                  = Format-DispatchTimestamp $nowT
        Verdict             = $verdict
        CpuPercent          = $CpuPercent
        LogicalCpus         = $LogicalCpus
        WaveProcs           = $WaveProcs
        WaveThreads         = $WaveThreads
        ChildKinds          = @($profile.Kinds)
        ChildThreads        = $profile.Threads
        CostClass           = $profile.CostClass
        RecommendedDelaySec = [int]$delay
        CooldownRemainingSec = [int]$cooldownRemaining
        RampUp              = $rampUp
        RampDeltaThreads    = [int]$deltaThreads
        RampDeltaCpu        = [int]$deltaCpu
        StatePath           = $StatePath
        StateCorrupt        = [bool]$state.Corrupt
        StateWriteError     = $stateWriteError
        Reason              = $reason
    }
}
