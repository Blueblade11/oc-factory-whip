#Requires -Version 5.1
<#
.SYNOPSIS
    Hardware-aware intra-task parallelism hint (T307, issue #347).

.DESCRIPTION
    Returns a safe concurrency number for an embarrassingly-parallel,
    independent-per-item workload running INSIDE one task (hash hundreds of
    files, bulk copy+hash of media, thumbnail generation, inventory diffs).

    This is a different layer from the harness's agent concurrency
    (maxParallel, file-ownership claims) and from subagent-tree depth: it only
    sizes worker threads/runspaces inside a single task. It never changes task
    scheduling and is guidance, not an engine rule.

    Sizing is to the bottleneck, not blindly to core count:

      Workload  Media type     Base workers
      --------  -------------  -------------------------------------------
      Cpu       (not used)     logical processors (work is in memory)
      Io/Disk   SSD            ceil(cores / 2)   (shared-disk contention)
      Io/Disk   HDD            min(4, max(1, ceil(cores / 4)))  (spinning)
      Io/Disk   Unspecified    min(4, max(1, ceil(cores / 2)))  (conservative)

    Memory cap: reserves 2 GB for the OS/agent and assumes 1 GB per worker, so
    a machine with 4 GB is capped at 2 workers. Memory <= 0 means unknown and
    imposes no cap. -Min / -Max clamp the result (both must be >= 1).

    Detection is best-effort and never throws: logical processors come from
    $env:NUMBER_OF_PROCESSORS then Get-CimInstance Win32_Processor, memory from
    Get-CimInstance Win32_OperatingSystem, and media type from
    Get-Partition/Get-PhysicalDisk for the drive holding -Path. When the core
    count cannot be determined at all the safe default is 2 (a warning says
    so); an unknown media type falls back to the conservative shared-disk
    sizing. Nothing is cached between calls, so a result is never stale:
    compute once per task and reuse it.

    Every input can be injected (-LogicalProcessors, -MemoryGB, -MediaType) so
    the sizing is a deterministic pure function of its inputs and tests never
    touch real hardware.

.PARAMETER Path
    Target file or directory. Only used to detect the media type of its drive
    (and only for Io/Disk workloads); ignored when -MediaType is supplied.

.PARAMETER Workload
    Cpu (work bound in memory), Disk or Io (work bound by the target device).
    Default Io (the conservative choice for file-heavy harness work).

.PARAMETER LogicalProcessors
    Override for the detected logical processor count. 0 (default) = detect.

.PARAMETER MemoryGB
    Override for the detected total memory in GB. -1 (default) = detect;
    0 = unknown (no memory cap).

.PARAMETER MediaType
    Override for the detected media type: SSD, HDD or Unspecified.

.PARAMETER Min
    Lower clamp for the result. Must be >= 1. Default 1.

.PARAMETER Max
    Upper clamp for the result. Must be >= 1 when set. 0 (default) = no clamp.

.PARAMETER PassThru
    Emit an object with the full hardware basis instead of a bare int.

.EXAMPLE
    # PowerShell 7: bounded parallel pipeline
    $throttle = Get-ParallelThrottle -Path 'F:\projects' -Workload Io
    $files | ForEach-Object -Parallel { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash } -ThrottleLimit $throttle

.EXAMPLE
    # Windows PowerShell 5.1: runspace pool
    $throttle = Get-ParallelThrottle -Path 'E:\media' -Workload Io
    $pool = [runspacefactory]::CreateRunspacePool(1, $throttle); $pool.Open()
    $jobs = foreach ($f in $files) {
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript({ param($p) (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }).AddArgument($f)
        [pscustomobject]@{ Pipe = $ps; Handle = $ps.BeginInvoke() }
    }
    $hashes = foreach ($j in $jobs) { $j.Pipe.EndInvoke($j.Handle); $j.Pipe.Dispose() }
    $pool.Close(); $pool.Dispose()

.EXAMPLE
    # Log the chosen throttle and hardware basis in the task deliverables
    $hint = Get-ParallelThrottle -Path 'F:\projects' -PassThru
    "intra-task parallelism: throttle=$($hint.Throttle); $($hint.Basis)" | Add-Content .harness/DELIVERABLES.md

.EXAMPLE
    # Script mode
    pwsh tools/parallel-throttle.ps1 -Path F:\projects -Workload Io
    pwsh tools/parallel-throttle.ps1 -Workload Cpu -LogicalProcessors 8 -MemoryGB 32 -MediaType SSD -PassThru

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Dot-sourceable:
    the functions are exported and the CLI block runs only when the script is
    executed directly. Read-only: never writes or deletes anything.
#>
[CmdletBinding()]
param(
    [string]$Path,
    [ValidateSet('Cpu', 'Disk', 'Io')]
    [string]$Workload = 'Io',
    [int]$LogicalProcessors = 0,
    [double]$MemoryGB = -1,
    [ValidateSet('SSD', 'HDD', 'Unspecified')]
    [string]$MediaType,
    [int]$Min = 1,
    [int]$Max = 0,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

# --- sizing constants (documented in docs/workflow/intra-task-parallelism.md) -----
$script:ParallelReservedMemoryGB = 2    # left to the OS / the agent itself
$script:ParallelMemoryPerWorkerGB = 1   # conservative per-worker footprint
$script:ParallelSsdCoresPerWorker = 2   # shared SSD: about half the cores
$script:ParallelHddCoresPerWorker = 4   # spinning disk: a quarter, capped
$script:ParallelHddMaxWorkers = 4
$script:ParallelUnknownMediaMaxWorkers = 4
$script:ParallelSafeDefault = 2         # when the core count cannot be detected

# --- hardware detection (best-effort, never throws) -------------------------------

function Get-ParallelLogicalProcessors {
    # Logical processor count: environment variable first, then CIM. 0 = unknown.
    $count = 0
    $raw = $env:NUMBER_OF_PROCESSORS
    if ($raw -and [int]::TryParse($raw, [ref]$count) -and $count -gt 0) { return [int]$count }
    try {
        $cpus = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
        $sum = ($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        if ($sum -and $sum -gt 0) { return [int]$sum }
    }
    catch { }
    return 0
}

function Get-ParallelMemoryGB {
    # Total visible memory in GB from CIM. 0 = unknown.
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($os -and $os.TotalVisibleMemorySize) {
            return [math]::Round(([double]$os.TotalVisibleMemorySize * 1KB) / 1GB, 1)
        }
    }
    catch { }
    return 0
}

function Get-ParallelMediaType {
    # Best-effort media type (SSD/HDD/Unspecified) of the drive holding -Path.
    # Never throws: a missing cmdlet, a network share, an unreadable path or a
    # storage error all degrade to Unspecified.
    param([string]$Path)
    if (-not $Path) { return 'Unspecified' }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        # A network share has no local media type and must not be touched
        # (Test-Path on a dead UNC path can block for the network timeout).
        if ($full.StartsWith('\\')) { return 'Unspecified' }
        # Walk up to the nearest existing ancestor (bounded: drive roots stop).
        for ($i = 0; $i -lt 64 -and $full; $i++) {
            if (Test-Path -LiteralPath $full) { break }
            $parent = Split-Path -Parent $full
            if (-not $parent -or $parent -eq $full) { $full = $null }
            else { $full = $parent }
        }
        if (-not $full) { return 'Unspecified' }
        $root = [System.IO.Path]::GetPathRoot($full)          # 'D:\' or '\\server\share'
        if (-not $root -or $root.Length -lt 2) { return 'Unspecified' }
        $letter = $root.Substring(0, 1)
        if ($letter -notmatch '^[A-Za-z]$') { return 'Unspecified' }
        $partition = @(Get-Partition -DriveLetter $letter -ErrorAction Stop) | Select-Object -First 1
        if (-not $partition) { return 'Unspecified' }
        $disk = @(Get-PhysicalDisk -ErrorAction Stop |
                Where-Object { [string]$_.DeviceId -eq [string]$partition.DiskNumber }) | Select-Object -First 1
        if (-not $disk) { return 'Unspecified' }
        switch ([string]$disk.MediaType) {
            'SSD' { return 'SSD' }
            'HDD' { return 'HDD' }
            default { return 'Unspecified' }
        }
    }
    catch { return 'Unspecified' }
}

# --- sizing ----------------------------------------------------------------------

function Get-ParallelThrottle {
    <#
    .SYNOPSIS
        Returns a safe concurrency number for an independent-per-item workload.
    .DESCRIPTION
        Pure function of its inputs: every hardware fact can be injected, so
        tests are hermetic and the result is deterministic. See the script
        help for the sizing table and the memory cap.
    .OUTPUTS
        [int], or a basis object with -PassThru.
    #>
    [CmdletBinding()]
    param(
        [string]$Path,
        [ValidateSet('Cpu', 'Disk', 'Io')]
        [string]$Workload = 'Io',
        [int]$LogicalProcessors = 0,
        [double]$MemoryGB = -1,
        [ValidateSet('SSD', 'HDD', 'Unspecified')]
        [string]$MediaType,
        [int]$Min = 1,
        [int]$Max = 0,
        [switch]$PassThru
    )

    if ($Min -lt 1) { throw "Min must be >= 1 (got $Min)" }
    if ($Max -ne 0 -and $Max -lt 1) { throw "Max must be >= 1 when set (got $Max)" }
    if ($Max -ne 0 -and $Max -lt $Min) { throw "Max ($Max) must be >= Min ($Min)" }

    # Cores: injected, else detected; undetectable -> safe default 2.
    $cores = 0
    $usedSafeDefault = $false
    if ($LogicalProcessors -gt 0) { $cores = $LogicalProcessors }
    else { $cores = Get-ParallelLogicalProcessors }
    if ($cores -le 0) {
        $cores = $script:ParallelSafeDefault
        $usedSafeDefault = $true
        Write-Warning "parallel-throttle: could not detect logical processors; using safe default $($script:ParallelSafeDefault)."
    }

    # Memory: injected (>= 0), else detected; 0 = unknown = no cap.
    if ($MemoryGB -ge 0) { $memory = $MemoryGB }
    else { $memory = Get-ParallelMemoryGB }

    # Media type: injected, else detected (not queried for pure CPU work).
    $mediaQueried = $false
    if ($PSBoundParameters.ContainsKey('MediaType')) { $media = $MediaType }
    elseif ($Workload -eq 'Cpu') { $media = 'Unspecified' }
    else { $media = Get-ParallelMediaType -Path $Path; $mediaQueried = $true }

    # Base workers: size to the bottleneck.
    $base = 0
    if ($Workload -eq 'Cpu') {
        $base = $cores
    }
    else {
        switch ($media) {
            'SSD' { $base = [math]::Max(1, [math]::Ceiling($cores / [double]$script:ParallelSsdCoresPerWorker)) }
            'HDD' { $base = [math]::Min($script:ParallelHddMaxWorkers, [math]::Max(1, [math]::Ceiling($cores / [double]$script:ParallelHddCoresPerWorker))) }
            default { $base = [math]::Min($script:ParallelUnknownMediaMaxWorkers, [math]::Max(1, [math]::Ceiling($cores / [double]$script:ParallelSsdCoresPerWorker))) }
        }
    }

    # Memory cap: reserve for the OS/agent, then one GB per worker.
    $memoryCap = [int]::MaxValue
    if ($memory -gt 0) {
        $memoryCap = [int][math]::Max(1, [math]::Floor(($memory - $script:ParallelReservedMemoryGB) / $script:ParallelMemoryPerWorkerGB))
    }

    $throttle = [int][math]::Min([int]$base, $memoryCap)
    $throttle = [int][math]::Max($throttle, $Min)
    if ($Max -gt 0) { $throttle = [int][math]::Min($throttle, $Max) }

    $memText = 'unknown'
    if ($memory -gt 0) { $memText = "$memory GB" }
    $mediaText = $media
    if ($Workload -eq 'Cpu') { $mediaText = 'n/a' }
    elseif ($mediaQueried -and $media -eq 'Unspecified') { $mediaText = 'Unspecified (query failed or unknown)' }
    $capText = 'none'
    if ($memoryCap -ne [int]::MaxValue) { $capText = "$memoryCap" }
    $basis = "workload=$Workload cores=$cores memory=$memText media=$mediaText base=$base memoryCap=$capText throttle=$throttle"
    if ($usedSafeDefault) { $basis += ' (safe default: cores undetectable)' }
    Write-Verbose "parallel-throttle: $basis"

    if ($PassThru) {
        return [pscustomobject]@{
            Throttle          = [int]$throttle
            Workload          = [string]$Workload
            LogicalProcessors = [int]$cores
            MemoryGB          = [double]$memory
            MediaType         = [string]$media
            Base              = [int]$base
            MemoryCap         = $(if ($memoryCap -eq [int]::MaxValue) { $null } else { [int]$memoryCap })
            Min               = [int]$Min
            Max               = [int]$Max
            Path              = [string]$Path
            SafeDefault       = [bool]$usedSafeDefault
            Basis             = [string]$basis
        }
    }
    return [int]$throttle
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------------
if ($MyInvocation.InvocationName -ne '.') {
    Get-ParallelThrottle @PSBoundParameters
}
