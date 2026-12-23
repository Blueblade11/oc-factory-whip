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

function Get-DispatchSortedPids {
    # Canonical PID set: numeric ascending, unique, ints only.
    param($Pids)
    $seen = @{}
    $out = @()
    foreach ($p in @($Pids)) {
        if ($null -eq $p) { continue }
        $n = 0
        try { $n = [int]$p } catch { continue }
        if (-not $seen.ContainsKey($n)) { $seen[$n] = $true; $out += $n }
    }
    return @($out | Sort-Object)
}

function Get-DispatchSortedWave {
    # Canonical diagnostic/top-wave ordering: ThreadCount desc, ProcessId asc.
    param($Wave)
    return @(@($Wave) | Where-Object { $_ } | Sort-Object -Property @{ Expression = { [int]$_.ThreadCount }; Descending = $true }, @{ Expression = { [int]$_.ProcessId }; Descending = $false })
}

function ConvertTo-DispatchJsonValue {
    # Minimal canonical JSON serializer for deterministic cross-edition output.
    # Supports: null, bool, int/long/double/decimal, string, arrays, ordered dicts,
    # hashtables, PSCustomObject. Indentation: 2 spaces. LF line endings.
    param($Value, [int]$Depth = 8, [int]$Level = 0)
    $indent = '  ' * $Level
    $childIndent = '  ' * ($Level + 1)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint32] -or $Value -is [uint64]) { return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)) }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) { return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)) }
    if ($Value -is [string]) {
        $s = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`b", '\b').Replace("`f", '\f').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return '"' + $s + '"'
    }
    # DateTime/DateTimeOffset - should not appear (we normalize), but be safe
    if ($Value -is [DateTime] -or $Value -is [DateTimeOffset]) {
        return (ConvertTo-DispatchJsonValue -Value (Format-DispatchTimestamp $Value) -Depth $Depth -Level $Level)
    }
    if ($Depth -le 0) { return 'null' }
    # Array / enumerable (but not string/dict)
    $isDict = ($Value -is [System.Collections.IDictionary]) -or ($Value -is [System.Management.Automation.PSCustomObject])
    if (-not $isDict) {
        $isEnum = $false
        try { if ($Value -is [System.Collections.IEnumerable]) { $isEnum = $true } } catch { $isEnum = $false }
        if ($isEnum) {
            $items = @()
            foreach ($item in $Value) { $items += (ConvertTo-DispatchJsonValue -Value $item -Depth ($Depth - 1) -Level ($Level + 1)) }
            if ($items.Count -eq 0) { return '[]' }
            return "[`n" + ($childIndent + ($items -join (",`n" + $childIndent))) + "`n" + $indent + "]"
        }
    }
    # Object / dict
    $pairs = @()
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($k in $Value.Keys) {
            $pairs += ($childIndent + (ConvertTo-DispatchJsonValue -Value ([string]$k) -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-DispatchJsonValue -Value $Value[$k] -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    } else {
        foreach ($p in $Value.PSObject.Properties) {
            $pairs += ($childIndent + (ConvertTo-DispatchJsonValue -Value ([string]$p.Name) -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-DispatchJsonValue -Value $p.Value -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    }
    if ($pairs.Count -eq 0) { return '{}' }
    return "{`n" + ($pairs -join (",`n")) + "`n" + $indent + "}"
}

function ConvertTo-DispatchCanonicalJson {
    # Canonical JSON: deterministic serializer, 2-space indent, LF line endings, single trailing LF.
    # Callers are responsible for fixed key order via [ordered] objects.
    param($Object, [int]$Depth = 8)
    $json = ConvertTo-DispatchJsonValue -Value $Object -Depth $Depth -Level 0
    if ($null -eq $json) { $json = '' }
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    if (-not $json.EndsWith("`n")) { $json += "`n" }
    return $json
}

function Write-DispatchCanonicalText {
    # Deterministic file write: UTF-8 without BOM, LF line endings.
    param([string]$Path, [string]$Text)
    if (-not $Path) { throw 'dispatch path is required' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $t = [string]$Text
    $t = $t -replace "`r`n", "`n"
    $t = $t -replace "`r", "`n"
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $t, $enc)
}

function Read-DispatchSnapshot {
    # Read an injectable gate snapshot (for deterministic replay / tests).
    # Accepts cpuPercent/waveThreads/waveProcs/logicalCpus, baselinePids, and
    # waveProcesses (or topWave) entries with ProcessId/Name/ThreadCount/MB.
    param([string]$Path)
    if (-not $Path) { throw 'snapshot path is required' }
    $raw = Get-Content -LiteralPath $Path -Raw
    $j = $raw | ConvertFrom-Json
    $wave = @()
    $rawWave = @()
    if ($null -ne $j.waveProcesses) { $rawWave = @($j.waveProcesses) }
    elseif ($null -ne $j.topWave) { $rawWave = @($j.topWave) }
    foreach ($w in $rawWave) {
        if (-not $w) { continue }
        $wave += [ordered]@{
            ProcessId   = [int]$w.ProcessId
            Name        = [string]$w.Name
            ThreadCount = [int]$w.ThreadCount
            MB          = [int]$w.MB
        }
    }
    $cpu = 0; $waveThreads = 0; $waveProcs = 0; $cores = 1; $basePids = @()
    if ($null -ne $j.cpuPercent) { $cpu = [int]$j.cpuPercent }
    if ($null -ne $j.waveThreads) { $waveThreads = [int]$j.waveThreads }
    if ($null -ne $j.waveProcs) { $waveProcs = [int]$j.waveProcs }
    if ($null -ne $j.logicalCpus) { $cores = [int]$j.logicalCpus }
    if ($null -ne $j.baselinePids) { $basePids = @(Get-DispatchSortedPids $j.baselinePids) }
    if ($wave.Count -gt 0 -and $null -eq $j.waveProcs) { $waveProcs = $wave.Count }
    if ($wave.Count -gt 0 -and $null -eq $j.waveThreads) {
        $sum = ($wave | Measure-Object -Property ThreadCount -Sum).Sum
        if ($null -eq $sum) { $sum = 0 }
        $waveThreads = [int]$sum
    }
    return [pscustomobject]@{
        CpuPercent   = $cpu
        WaveThreads  = $waveThreads
        WaveProcs    = $waveProcs
        LogicalCpus  = $cores
        BaselinePids = @($basePids)
        Wave         = @(Get-DispatchSortedWave $wave)
    }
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

function ConvertTo-DispatchCanonicalLease {
    param($Lease)
    if ($null -eq $Lease) { return $null }
    return [ordered]@{
        at        = (Format-DispatchTimestamp $Lease.at)
        expiresAt = (Format-DispatchTimestamp $Lease.expiresAt)
        childKind = [string]$Lease.childKind
        costClass = [string]$Lease.costClass
        threads   = [int]$Lease.threads
    }
}

function ConvertTo-DispatchCanonicalSample {
    param($Sample)
    if ($null -eq $Sample) { return $null }
    return [ordered]@{
        at          = (Format-DispatchTimestamp $Sample.at)
        cpuPercent  = [int]$Sample.cpuPercent
        waveThreads = [int]$Sample.waveThreads
        waveProcs   = [int]$Sample.waveProcs
    }
}

function Write-DispatchThrottleState {
    # Persist the state file (parent directory created on demand).
    # Canonical: fixed key order, LF line endings, UTF-8 no BOM.
    param([string]$Path, $State)
    if (-not $Path) { throw 'dispatch throttle state path is required' }
    $leases = @()
    foreach ($l in @($State.Leases)) { if ($l) { $leases += (ConvertTo-DispatchCanonicalLease $l) } }
    $samples = @()
    foreach ($s in @($State.Samples)) { if ($s) { $samples += (ConvertTo-DispatchCanonicalSample $s) } }
    $lastDispatchAt = $null
    if ($null -ne $State.LastDispatchAt) { $lastDispatchAt = Format-DispatchTimestamp $State.LastDispatchAt }
    $out = [ordered]@{
        schemaVersion  = $script:DispatchThrottleSchemaVersion
        lastDispatchAt = $lastDispatchAt
        leases         = @($leases)
        samples        = @($samples)
    }
    $json = ConvertTo-DispatchCanonicalJson -Object $out -Depth 8
    Write-DispatchCanonicalText -Path $Path -Text $json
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
                $b.Pids = @(Get-DispatchSortedPids $j.baselinePids)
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
    # Canonical: sorted PIDs (numeric asc, unique), normalized timestamp, LF + UTF-8 no BOM.
    param([string]$Path, [int[]]$Pids, $Now)
    if (-not $Path) { throw 'dispatch baseline path is required' }
    $at = ConvertTo-DispatchTime $Now
    if ($null -eq $at) { $at = [DateTimeOffset]::UtcNow }
    $obj = [ordered]@{
        capturedAt   = (Format-DispatchTimestamp $at)
        baselinePids = @(Get-DispatchSortedPids $Pids)
    }
    $json = ConvertTo-DispatchCanonicalJson -Object $obj -Depth 4
    Write-DispatchCanonicalText -Path $Path -Text $json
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
        [switch]$NoRecord,
        [switch]$Lightweight,
        [switch]$DispatchExempt
    )
    # D-238 / T394: deterministic, task-agnostic always-GO exception.
    # Depends ONLY on -DispatchExempt / tools/dispatch-exempt.json policy;
    # never inspects task id, ticket, brief, priority, queue, agent role,
    # child kind, cost class, or file claims. No state/lease writes, no kills.
    $policyPath = Join-Path $PSScriptRoot 'dispatch-exempt.json'
    $policyExempt = $false
    if (Test-Path -LiteralPath $policyPath) {
        try {
            $pj = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
            $policyExempt = ($null -ne $pj -and $pj.dispatch_exempt -eq $true)
        } catch { $policyExempt = $false }
    }
    if ($DispatchExempt -or $policyExempt) {
        return [pscustomobject]@{
            At                  = Format-DispatchTimestamp $nowT
            Verdict             = 'GO'
            RecommendedDelaySec = 0
            Reason              = 'dispatch-exempt: D-236 remote inference (host load ignored; task-agnostic)'
            CpuPercent          = $CpuPercent
            WaveThreads         = $WaveThreads
            WaveProcs           = $WaveProcs
            LogicalCpus         = $LogicalCpus
            RampUp              = $false
            CooldownRemainingSec = 0
            StateWriteError     = $null
        }
    }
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

    # Lightweight read-only verifier exemption (D-234): when -Lightweight is set and
    # the only blockers are wave-proc count or cooldown (NOT CPU saturation or ramp-up),
    # allow GO with minimal delay and record NO heavy-child lease.
    if ($Lightweight -and $profile.CostClass -eq 'light' -and $profile.Threads -lt 8 -and $verdict -eq 'HOLD' -and $CpuPercent -lt $MaxLoadPercent -and -not $rampUp) {
        $verdict = 'GO'
        $delay = 1
        $reason = "lightweight verifier exemption: $reason (no heavy child lease recorded)"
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
            if ($verdict -eq 'GO' -and -not $Lightweight) {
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
