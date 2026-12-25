#Requires -Version 5.1
<#
.SYNOPSIS
    Fast host telemetry + short-TTL snapshot cache for the dispatch gate family
    (T005 / #634, T006; investigation T001 / #631).

.DESCRIPTION
    Replaces the CIM/WMI hot path in tools/dispatch-gate.ps1 with measured-fast
    .NET / Get-Process probes (T001: Win32_Processor.LoadPercentage ~1.1-1.4 s,
    Win32_Process ~0.27-0.45 s; PerformanceCounter warm ~1-7 ms, Get-Process
    ~10-85 ms, [Environment]::ProcessorCount ~0 ms), with CIM fallback for
    parity on PS 5.1 / PS 7 and non-Windows or restricted environments.

    A short-TTL (default 15 s, configurable) machine-local cache file lets separate pwsh
    dispatch processes reuse one host sample instead of each paying cold WMI /
    PerformanceCounter type initialisation. Cache reads/writes are tolerant:
    corrupt, stale, or unwritable cache never changes a gate verdict.

    PowerShell 5.1 + 7 compatible; no external modules or binaries.
#>

$script:DispatchTelemetryCachePath = Join-Path $PSScriptRoot 'dispatch-telemetry-cache.json'
$script:DispatchTelemetryDefaultTtlSec = 15
$script:DispatchTelemetryCpuSampleMs = 200

function Get-DispatchTelemetryCpuPercent {
    # Two-sample PerformanceCounter delta (a single NextValue() returns 0 or
    # unstable values). Falls back to CIM Win32_Processor.LoadPercentage.
    try {
        $pc = New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total')
        try {
            $null = $pc.NextValue()
            Start-Sleep -Milliseconds $script:DispatchTelemetryCpuSampleMs
            $value = $pc.NextValue()
            if ($null -ne $value -and $value -ge 0 -and $value -le 1000) {
                return [int][Math]::Round($value)
            }
        }
        finally { $pc.Dispose() }
    }
    catch { }
    try {
        $avg = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
        if ($null -ne $avg) { return [int][Math]::Round($avg) }
    }
    catch { }
    return 0
}

function Get-DispatchTelemetryLogicalCpus {
    $n = [int][Environment]::ProcessorCount
    if ($n -ge 1) { return $n }
    try {
        $n = [int](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).NumberOfLogicalProcessors
        if ($n -ge 1) { return $n }
    }
    catch { }
    return 1
}

function Get-DispatchTelemetryHeavyProcesses {
    # Parity with the historical CIM query:
    #   Name matches heavy regex AND (ThreadCount >= 12 OR WorkingSet > 300MB).
    # Get-Process.ProcessName / Threads.Count / WorkingSet64 are equivalent to
    # Win32_Process.Name / ThreadCount / WorkingSetSize (T001 verified identical
    # heavy PID sets on this host). CIM fallback on any failure.
    $rx = '^(godot|godot\.engine|pwsh|powershell|opencode|python|node|ffmpeg|sox|whisper)'
    try {
        $list = @(Get-Process -ErrorAction Stop | Where-Object {
            $_.ProcessName -match $rx -and ($_.Threads.Count -ge 12 -or $_.WorkingSet64 -gt 300MB)
        } | ForEach-Object {
            [ordered]@{
                ProcessId   = [int]$_.Id
                Name        = [string]$_.ProcessName
                ThreadCount = [int]$_.Threads.Count
                MB          = [int][Math]::Round($_.WorkingSet64 / 1MB)
            }
        })
        return $list
    }
    catch { }
    try {
        $list = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $_.Name -match $rx -and ($_.ThreadCount -ge 12 -or $_.WorkingSetSize -gt 300MB)
        } | ForEach-Object {
            [ordered]@{
                ProcessId   = [int]$_.ProcessId
                Name        = [string]$_.Name
                ThreadCount = [int]$_.ThreadCount
                MB          = [int][Math]::Round($_.WorkingSetSize / 1MB)
            }
        })
        return $list
    }
    catch { }
    return @()
}

function Get-DispatchTelemetryLivePids {
    # Return a flat numeric PID list (do not wrap in a single-element outer array:
    # callers pass the result to Get-DispatchSortedPids as a scalar param).
    try {
        return @(Get-Process -ErrorAction Stop | ForEach-Object { [int]$_.Id })
    }
    catch { }
    try {
        return @(Get-CimInstance Win32_Process -ErrorAction Stop | ForEach-Object { [int]$_.ProcessId })
    }
    catch { }
    return @()
}

function Get-DispatchTelemetryMemoryLive {
    # Fast memory-pressure probes with CIM fallback, preserving the -1
    # ("not measured") contract of Get-DispatchMemoryLive.
    $pagesIn = -1
    $availMB = -1
    $totalMB = -1
    $compMB = -1
    try {
        $ci = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        if ($ci) {
            if ($null -ne $ci.FreePhysicalMemory) { $availMB = [int]([int64]$ci.FreePhysicalMemory / 1024) }
            if ($null -ne $ci.TotalVisibleMemorySize) { $totalMB = [int]([int64]$ci.TotalVisibleMemorySize / 1024) }
        }
    }
    catch { }
    try {
        $perf = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        if ($perf -and $null -ne $perf.PagesInputPersec) { $pagesIn = [int]$perf.PagesInputPersec }
    }
    catch { }
    if ($pagesIn -lt 0 -and (Get-Command Get-Counter -ErrorAction SilentlyContinue)) {
        try {
            $cs = @((Get-Counter '\Memory\Pages Input/sec' -ErrorAction Stop).CounterSamples)
            if ($cs.Count -gt 0) { $pagesIn = [int][Math]::Round($cs[0].CookedValue) }
        }
        catch { }
    }
    try {
        $mc = @(Get-Process -Name 'Memory Compression' -ErrorAction SilentlyContinue)
        if ($mc.Count -gt 0) {
            $sum = ($mc | Measure-Object -Property WorkingSet64 -Sum).Sum
            if ($null -ne $sum) { $compMB = [int][Math]::Round($sum / 1MB) }
        }
    }
    catch { }
    if ($compMB -lt 0) {
        try {
            $mcp = @(Get-CimInstance Win32_Process -Filter "Name='Memory Compression'" -ErrorAction Stop)
            if ($mcp.Count -gt 0) {
                $sum = ($mcp | Measure-Object -Property WorkingSetSize -Sum).Sum
                if ($null -ne $sum) { $compMB = [int][Math]::Round($sum / 1MB) }
            }
        }
        catch { }
    }
    return [pscustomobject]@{
        PagesInputPerSec    = $pagesIn
        AvailableMB         = $availMB
        TotalMB             = $totalMB
        MemoryCompressionMB = $compMB
    }
}

function Get-DispatchTelemetryCachePath {
    param([string]$Path)
    if ($Path) { return $Path }
    return $script:DispatchTelemetryCachePath
}

function Read-DispatchTelemetryCache {
    # Returns $null on miss / stale / corrupt; never throws.
    param([string]$Path, [int]$TtlSec = $script:DispatchTelemetryDefaultTtlSec)
    $p = Get-DispatchTelemetryCachePath -Path $Path
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -ErrorAction Stop
        if (-not $raw -or -not $raw.Trim()) { return $null }
        $c = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $c -or $null -eq $c.capturedAtEpoch) { return $null }
        $age = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [double]$c.capturedAtEpoch)
        if ($age -lt 0 -or $age -ge $TtlSec) { return $null }
        return $c
    }
    catch { return $null }
}

function Write-DispatchTelemetryCache {
    # Best-effort atomic write via same-directory temp file + rename; unwritable
    # cache never changes a verdict and readers tolerate corrupt/stale content.
    param([string]$Path, $Snapshot)
    $p = Get-DispatchTelemetryCachePath -Path $Path
    if (-not $p) { return }
    $tmp = "$p.$PID.tmp"
    try {
        $json = $Snapshot | ConvertTo-Json -Depth 6 -Compress
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmp, $json, $enc)
        if (Test-Path -LiteralPath $p) {
            [System.IO.File]::Copy($tmp, $p, $true)
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        else {
            [System.IO.File]::Move($tmp, $p)
        }
    }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Get-DispatchHostSnapshot {
    # Single entry point for a complete host sample.
    # -TtlSec 0 disables cache read (still writes a fresh snapshot for the next
    #   caller). -IncludeMemory $false skips memory probes when the caller injects
    #   or snapshots memory values; a cache lacking measured memory (>= 0) is
    #   rejected on an -IncludeMemory hit so -1 never poisons memory probing.
    param(
        [int]$TtlSec = $script:DispatchTelemetryDefaultTtlSec,
        [string]$CachePath,
        [switch]$IncludeMemory,
        [switch]$NoCacheWrite
    )
    if ($TtlSec -gt 0) {
        $cached = Read-DispatchTelemetryCache -Path $CachePath -TtlSec $TtlSec
        if ($null -ne $cached) {
            # A cache written without memory probes has availableMB/totalMB = -1.
            # Never reuse it as a measured-memory hit.
            $memoryUsable = (-not $IncludeMemory) -or
                ([int]$cached.availableMB -ge 0 -and [int]$cached.totalMB -ge 0)
            if ($memoryUsable) {
                return [pscustomobject]@{
                    CpuPercent          = [int]$cached.cpuPercent
                    LogicalCpus         = [int]$cached.logicalCpus
                    AllHeavy            = @($cached.allHeavy)
                    PagesInputPerSec    = $(if ($null -ne $cached.pagesInputPerSec) { [int]$cached.pagesInputPerSec } else { -1 })
                    AvailableMB         = $(if ($null -ne $cached.availableMB) { [int]$cached.availableMB } else { -1 })
                    TotalMB             = $(if ($null -ne $cached.totalMB) { [int]$cached.totalMB } else { -1 })
                    MemoryCompressionMB = $(if ($null -ne $cached.memoryCompressionMB) { [int]$cached.memoryCompressionMB } else { -1 })
                    FromCache           = $true
                }
            }
        }
    }
    $cpu = Get-DispatchTelemetryCpuPercent
    $cores = Get-DispatchTelemetryLogicalCpus
    $heavy = Get-DispatchTelemetryHeavyProcesses
    if ($null -eq $heavy) { $heavy = @() }
    $flatHeavy = @()
    foreach ($item in @($heavy)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Array]) { $flatHeavy += @($item) }
        else { $flatHeavy += $item }
    }
    $heavy = $flatHeavy
    $mem = if ($IncludeMemory) { Get-DispatchTelemetryMemoryLive } else {
        [pscustomobject]@{ PagesInputPerSec = -1; AvailableMB = -1; TotalMB = -1; MemoryCompressionMB = -1 }
    }
    if (-not $NoCacheWrite) {
        Write-DispatchTelemetryCache -Path $CachePath -Snapshot ([ordered]@{
            capturedAtEpoch     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            cpuPercent          = $cpu
            logicalCpus         = $cores
            allHeavy            = @($heavy)
            pagesInputPerSec    = [int]$mem.PagesInputPerSec
            availableMB         = [int]$mem.AvailableMB
            totalMB             = [int]$mem.TotalMB
            memoryCompressionMB = [int]$mem.MemoryCompressionMB
        })
    }
    return [pscustomobject]@{
        CpuPercent          = $cpu
        LogicalCpus         = $cores
        AllHeavy            = $heavy
        PagesInputPerSec    = [int]$mem.PagesInputPerSec
        AvailableMB         = [int]$mem.AvailableMB
        TotalMB             = [int]$mem.TotalMB
        MemoryCompressionMB = [int]$mem.MemoryCompressionMB
        FromCache           = $false
    }
}
