#Requires -Version 5.1
<#
.SYNOPSIS
    Idle-gated CRF24 batch re-encode workflow (T311, issue #353).

.DESCRIPTION
    Automates the manual R:\crf24\batch-crf24.ps1 workflow: re-encode
    over-bitrated video captures with libx264 -preset slow -crf 24 while the
    machine is otherwise idle.

    Three stages, all resumable:

      1. Inventory (read-only, the default mode): enumerate .mp4/.mkv under the
         source paths, ffprobe bitrate/duration/streams, select sources above
         -MinBitrateMbps, skip sources whose <name>_crf24.mp4 output already
         exists, and write a JSON manifest (path, bytes, bitrate, duration,
         streams, status). Sources are only ever read - never modified,
         renamed, moved or deleted.

      2. Idle gate (only with -Apply): before every file the workflow samples
         CPU load (Get-Counter '\Processor(_Total)\% Processor Time'), OS free
         RAM and a heavy-process watchlist (OBS, Vegas, games, ...). It waits
         for -IdleSamplesRequired consecutive idle samples before starting,
         logs every decision and re-checks between files. If a watched
         application is present the batch hard-stops after the current file:
         an in-progress encode is NEVER interrupted. Every probe can be
         injected (-CpuSamples / -FreeRamSamplesGB / -BusyProcessSamples) so
         the gate is testable without real counters.

      3. Encode (only with -Apply): one file at a time, exactly
         ffmpeg -i <src> -map 0:v:0 -map "0:a?" -c:v libx264 -preset slow
                -crf 24 -pix_fmt yuv420p -c:a copy -movflags +faststart
                <name>_crf24.mp4
         (output beside the source; the argument list is unchanged from the
         issue). Exit codes are checked: a failed file is recorded and the
         batch continues. Each output is verified with ffprobe (duration,
         stream counts, size) and savings are written to a report.

    Resumability: the manifest records per-file status; a rerun skips
    completed outputs (an existing <name>_crf24.mp4 is never re-encoded and
    sources are never overwritten).

    Opt-in only: without -Apply nothing is encoded. There is no automatic
    NVENC switch (the encoder benchmark showed NVENC produces ~2x larger files
    at equivalent nominal quality), no engine change and no model identifier.

    This workflow encodes ONE file at a time on purpose: x264 already
    saturates every core, so intra-task parallelism (parallel-throttle.ps1)
    does not apply here - the bottleneck is the single encoder process, and
    the idle gate exists to keep the machine responsive for the owner.

.PARAMETER SourcePaths
    Directories to scan (recursively). Default R:\crf24 and E:\Captures.

.PARAMETER MinBitrateMbps
    Select sources whose probed bitrate is strictly above this value, in
    Mb/s. Default 25.

.PARAMETER FfprobePath
    ffprobe executable. Empty = resolve from PATH; a clear error is reported
    when it cannot be found.

.PARAMETER FfmpegPath
    ffmpeg executable (required for -Apply). Empty = resolve from PATH.

.PARAMETER Apply
    Actually encode. Without it the run is inventory/dry-run only.

.PARAMETER StateDir
    Directory for manifest.json, report.md and encode.log.
    Default %LOCALAPPDATA%\factory-idle-batch-reencode.

.PARAMETER ManifestPath / ReportPath / LogPath
    Individual overrides for the three state files (tests use these).

.PARAMETER CpuThresholdPercent
    Maximum CPU load considered idle. Default 20.

.PARAMETER MinFreeRamGB
    Minimum free OS RAM considered idle. Default 8.

.PARAMETER WatchedProcesses
    Process-name patterns (wildcards allowed) that mean "owner is busy".
    Default obs*, vegas*, steam*, EpicGamesLauncher, Battle.net,
    RiotClientServices, javaw.

.PARAMETER IdleSamplesRequired
    Consecutive idle samples needed before an encode starts. Default 6
    (about one minute at the default 10 s sampling interval; raise to 30 for
    the ~5 minute example in the issue).

.PARAMETER SampleIntervalSec
    Seconds between gate samples. Default 10; 0 = no sleep (tests).

.PARAMETER MaxGateSamples
    Give up waiting (pause the batch) after this many samples. Default 60.

.PARAMETER CpuSamples / FreeRamSamplesGB / BusyProcessSamples
    Injected sample sequences for tests. Each check consumes the next value
    (the last value repeats). BusyProcessSamples items are comma-separated
    process names, 'none' for an idle sample. Empty = probe the real machine.

.PARAMETER DurationToleranceSec
    Allowed output/source duration difference after encoding. Default 1 s
    (a 1% relative tolerance is used when larger).

.EXAMPLE
    # Read-only inventory of the default scope
    pwsh tools/idle-batch-reencode.ps1

.EXAMPLE
    # Encode overnight, only while idle, resumable
    pwsh tools/idle-batch-reencode.ps1 -Apply

.EXAMPLE
    # Different threshold and watchlist
    pwsh tools/idle-batch-reencode.ps1 -Apply -MinBitrateMbps 30 -WatchedProcesses obs64,vegas200

.OUTPUTS
    JSON manifest (default), Markdown report and a text log in the state dir.

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Dot-sourceable:
    the functions are exported and the CLI block runs only when the script is
    executed directly. Exit codes: 0 = done/clean, 1 = at least one encode or
    verification failure, 2 = usage/environment error, 3 = paused by the idle
    gate (rerun to resume).
#>
[CmdletBinding()]
param(
    [string[]]$SourcePaths = @(),
    [double]$MinBitrateMbps = 25,
    [string]$FfprobePath = '',
    [string]$FfmpegPath = '',
    [switch]$Apply,
    [string]$StateDir = '',
    [string]$ManifestPath = '',
    [string]$ReportPath = '',
    [string]$LogPath = '',
    [double]$CpuThresholdPercent = 20,
    [double]$MinFreeRamGB = 8,
    [string[]]$WatchedProcesses = @(),
    [int]$IdleSamplesRequired = 6,
    [int]$SampleIntervalSec = 10,
    [int]$MaxGateSamples = 60,
    [double[]]$CpuSamples = @(),
    [double[]]$FreeRamSamplesGB = @(),
    [string[]]$BusyProcessSamples = @(),
    [double]$DurationToleranceSec = 1.0
)

$ErrorActionPreference = 'Stop'

# --- constants (documented in docs/workflow/idle-batch-reencode.md) --------------
$script:ReencodeDefaultSourcePaths = @('R:\crf24', 'E:\Captures')
$script:ReencodeDefaultWatchedProcesses = @('obs*', 'vegas*', 'steam*', 'EpicGamesLauncher', 'Battle.net', 'RiotClientServices', 'javaw')
# The exact x264 argument list from issue #353 (between -i <src> and <output>):
$script:ReencodeVideoArgs = @('-map', '0:v:0', '-map', '0:a?', '-c:v', 'libx264', '-preset', 'slow', '-crf', '24', '-pix_fmt', 'yuv420p', '-c:a', 'copy', '-movflags', '+faststart')
$script:ReencodeSourceExtensions = @('.mp4', '.mkv')
$script:ReencodeOutputSuffix = '_crf24'
$script:ReencodeSampleIndex = 0

# --- small helpers ---------------------------------------------------------------

function Write-ReencodeLog {
    # Append one timestamped line to the log file (and the host) - never throws
    # on a log problem, the batch itself must keep going.
    param([string]$Message, [string]$LogPath)
    $line = ("{0:yyyy-MM-dd HH:mm:ss}Z {1}" -f (Get-Date).ToUniversalTime(), $Message)
    Write-Host $line
    if (-not $LogPath) { return }
    try {
        $parent = Split-Path -Parent $LogPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        [System.IO.File]::AppendAllText($LogPath, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { Write-Warning "could not write log '$LogPath': $($_.Exception.Message)" }
}

function Write-ReencodeJsonFile {
    param([string]$Path, $Value, [int]$Depth = 10)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $json = ConvertTo-Json -InputObject $Value -Depth $Depth
    [System.IO.File]::WriteAllText($Path, $json + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Write-ReencodeTextFile {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Resolve-ReencodeExecutable {
    # Explicit override wins (must exist); otherwise PATH. $null = not found.
    param([string]$Name, [string]$Override)
    if ($Override) {
        if (-not (Test-Path -LiteralPath $Override -PathType Leaf)) { return $null }
        return (Resolve-Path -LiteralPath $Override).Path
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandType -in @('Application', 'ExternalScript') } |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-ReencodeOutputPath {
    # <dir>\<name>_crf24.mp4 beside the source (never a source path itself).
    param([string]$SourcePath)
    $dir = Split-Path -Parent $SourcePath
    $base = [System.IO.Path]::GetFileNameWithoutExtension($SourcePath)
    return (Join-Path $dir ($base + $script:ReencodeOutputSuffix + '.mp4'))
}

function Get-ReencodeFfmpegArguments {
    # The exact argument list from issue #353.
    param([string]$SourcePath, [string]$OutputPath)
    return @(@('-i', $SourcePath) + $script:ReencodeVideoArgs + @($OutputPath))
}

# --- media probing ---------------------------------------------------------------

function Get-ReencodeProbe {
    # ffprobe one file. Returns Error ($null on success), BitRate, DurationSec,
    # SizeBytes, VideoStreams, AudioStreams, Streams (compact summary).
    param([string]$Path, [string]$FfprobePath)
    $empty = [pscustomobject]@{
        Error = $null; BitRate = 0.0; DurationSec = 0.0; SizeBytes = 0.0
        VideoStreams = 0; AudioStreams = 0; OtherStreams = 0; Streams = ''
    }
    $probeArgs = @('-v', 'error', '-of', 'json',
        '-show_entries', 'format=bit_rate,duration,size',
        '-show_entries', 'stream=codec_type,codec_name', $Path)
    $raw = @()
    $code = 0
    $prevEap = $ErrorActionPreference
    try {
        # Native stderr under EA Stop is a terminating error on Windows
        # PowerShell 5.1 - capture it as text instead.
        $ErrorActionPreference = 'Continue'
        $raw = @(& $FfprobePath @probeArgs 2>&1)
        $code = $LASTEXITCODE
    }
    catch {
        $empty.Error = "ffprobe could not run: $($_.Exception.Message)"
        return $empty
    }
    finally { $ErrorActionPreference = $prevEap }
    $text = (@($raw) | ForEach-Object { "$_" }) -join "`n"
    if ($code -ne 0) {
        $empty.Error = "ffprobe exit $code on '$Path': $($text.Trim())"
        return $empty
    }
    $obj = $null
    try { $obj = $text | ConvertFrom-Json }
    catch {
        $empty.Error = "ffprobe returned invalid JSON for '$Path': $($_.Exception.Message)"
        return $empty
    }
    $bitRate = 0.0; $duration = 0.0; $size = 0.0
    if ($obj -and $obj.PSObject.Properties['format'] -and $obj.format) {
        if ($obj.format.PSObject.Properties['bit_rate'] -and $obj.format.bit_rate) { $bitRate = [double]$obj.format.bit_rate }
        if ($obj.format.PSObject.Properties['duration'] -and $obj.format.duration) { $duration = [double]$obj.format.duration }
        if ($obj.format.PSObject.Properties['size'] -and $obj.format.size) { $size = [double]$obj.format.size }
    }
    $video = 0; $audio = 0; $other = 0
    $streamParts = @()
    foreach ($s in @($obj.streams)) {
        if (-not $s) { continue }
        switch ([string]$s.codec_type) {
            'video' { $video++ }
            'audio' { $audio++ }
            default { $other++ }
        }
        $name = [string]$s.codec_type
        if ($s.codec_name) { $name += ':' + [string]$s.codec_name }
        $streamParts += $name
    }
    $fileBytes = 0.0
    if (Test-Path -LiteralPath $Path -PathType Leaf) { $fileBytes = [double](Get-Item -LiteralPath $Path).Length }
    if ($size -le 0) { $size = $fileBytes }
    # Matroska often has no container bit_rate: fall back to size/duration.
    if ($bitRate -le 0 -and $duration -gt 0) { $bitRate = ($fileBytes * 8) / $duration }
    return [pscustomobject]@{
        Error = $null; BitRate = $bitRate; DurationSec = $duration; SizeBytes = $size
        VideoStreams = $video; AudioStreams = $audio; OtherStreams = $other
        Streams = ($streamParts -join ',')
    }
}

# --- inventory -------------------------------------------------------------------

function Invoke-ReencodeInventory {
    # Read-only enumeration + probe + selection. Returns manifest entries.
    param(
        [string[]]$SourcePaths,
        [string]$FfprobePath,
        [double]$MinBitrateMbps,
        [string]$LogPath
    )
    $entries = @()
    $seen = @{}
    foreach ($root in @($SourcePaths)) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            Write-ReencodeLog "inventory: source path not available, skipped: $root" $LogPath
            continue
        }
        $files = @(Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $script:ReencodeSourceExtensions -contains $_.Extension.ToLowerInvariant() } |
            Sort-Object FullName)
        foreach ($f in $files) {
            $full = $f.FullName
            $key = $full.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $entry = [pscustomobject]@{
                path = $full
                bytes = [long]$f.Length
                bitrateMbps = $null
                durationSec = $null
                outputPath = (Get-ReencodeOutputPath $full)
                videoStreams = 0
                audioStreams = 0
                streams = ''
                status = ''
                detail = ''
                outputBytes = $null
                savedBytes = $null
                savedPercent = $null
                encodedUtc = $null
            }
            if ($f.BaseName -match ($script:ReencodeOutputSuffix + '$')) {
                $entry.status = 'existing-output'
                $entry.detail = 'file is itself a _crf24 output'
                $entries += $entry
                continue
            }
            if (Test-Path -LiteralPath $entry.outputPath -PathType Leaf) {
                $entry.status = 'output-exists'
                $entry.detail = "output already present: $($entry.outputPath)"
                $entries += $entry
                continue
            }
            $probe = Get-ReencodeProbe -Path $full -FfprobePath $FfprobePath
            if ($probe.Error) {
                $entry.status = 'probe-failed'
                $entry.detail = $probe.Error
                $entries += $entry
                continue
            }
            $entry.bitrateMbps = [math]::Round($probe.BitRate / 1000000.0, 2)
            $entry.durationSec = [math]::Round($probe.DurationSec, 2)
            $entry.videoStreams = $probe.VideoStreams
            $entry.audioStreams = $probe.AudioStreams
            $entry.streams = $probe.Streams
            if ($probe.BitRate -gt ($MinBitrateMbps * 1000000.0)) {
                $entry.status = 'selected'
                $entry.detail = ("bitrate {0} Mb/s > {1} Mb/s" -f $entry.bitrateMbps, $MinBitrateMbps)
            }
            else {
                $entry.status = 'below-threshold'
                $entry.detail = ("bitrate {0} Mb/s <= {1} Mb/s" -f $entry.bitrateMbps, $MinBitrateMbps)
            }
            $entries += $entry
        }
    }
    return @($entries)
}

function Read-ReencodePriorManifest {
    # path(lower) -> prior entry, so completed work survives a rerun.
    param([string]$ManifestPath)
    $map = @{}
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return $map }
    try {
        $prior = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($e in @($prior.files)) {
            if (-not $e -or -not $e.path) { continue }
            $map[([string]$e.path).ToLowerInvariant()] = $e
        }
    }
    catch { }
    return $map
}

function Merge-ReencodePriorStatus {
    # An existing output recorded as completed before stays completed
    # ("resume: skip"), with its savings recomputed from the real file.
    param([object[]]$Entries, [hashtable]$PriorByPath)
    foreach ($e in @($Entries)) {
        if ($e.status -ne 'output-exists') { continue }
        $prior = $PriorByPath[$e.path.ToLowerInvariant()]
        if (-not $prior -or $prior.status -ne 'completed') { continue }
        $e.status = 'completed'
        $e.detail = 'resume: output already encoded and verified in a previous run'
        if (Test-Path -LiteralPath $e.outputPath -PathType Leaf) {
            $actual = [long](Get-Item -LiteralPath $e.outputPath).Length
            $e.outputBytes = $actual
            $e.savedBytes = [long]$e.bytes - $actual
            if ($e.bytes -gt 0) { $e.savedPercent = [math]::Round(100.0 * $e.savedBytes / $e.bytes, 1) }
        }
    }
}

function Get-ReencodeTotals {
    param([object[]]$Entries)
    $completed = @($Entries | Where-Object { $_.status -eq 'completed' })
    $failed = @($Entries | Where-Object { $_.status -in @('failed', 'verify-failed', 'probe-failed') })
    $pending = @($Entries | Where-Object { $_.status -in @('selected', 'pending') })
    $sourceBytes = 0
    $outputBytes = 0
    foreach ($e in $completed) {
        $sourceBytes += [long]$e.bytes
        if ($e.outputBytes -ne $null) { $outputBytes += [long]$e.outputBytes }
    }
    $saved = $sourceBytes - $outputBytes
    $pct = 0.0
    if ($sourceBytes -gt 0) { $pct = [math]::Round(100.0 * $saved / $sourceBytes, 1) }
    return [pscustomobject]@{
        selected = @($Entries | Where-Object { $_.status -eq 'selected' }).Count
        completed = $completed.Count
        failed = $failed.Count
        pending = $pending.Count
        sourceBytes = $sourceBytes
        outputBytes = $outputBytes
        savedBytes = $saved
        savedPercent = $pct
    }
}

function Save-ReencodeManifest {
    param(
        [object[]]$Entries,
        [string]$ManifestPath,
        [string]$Mode,
        [string[]]$SourcePaths,
        [double]$MinBitrateMbps
    )
    $manifest = [pscustomobject]@{
        schema = 1
        generatedUtc = ("{0:yyyy-MM-ddTHH:mm:ssZ}" -f (Get-Date).ToUniversalTime())
        mode = $Mode
        sourcePaths = @($SourcePaths)
        minBitrateMbps = $MinBitrateMbps
        files = @($Entries)
        totals = (Get-ReencodeTotals -Entries $Entries)
    }
    Write-ReencodeJsonFile -Path $ManifestPath -Value $manifest
}

# --- idle gate -------------------------------------------------------------------

function Get-ReencodeCpuPercent {
    # $null = unprobeable (the gate then fails closed, never guesses "idle").
    try {
        $counter = Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop
        $sample = @($counter.CounterSamples) | Select-Object -First 1
        if ($sample) { return [double]$sample.CookedValue }
    }
    catch { return $null }
    return $null
}

function Get-ReencodeFreeRamGB {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($os -and $os.FreePhysicalMemory) { return [double]$os.FreePhysicalMemory / 1MB }
    }
    catch { return $null }
    return $null
}

function Get-ReencodeBusyProcesses {
    param([string[]]$WatchedProcesses)
    $busy = @()
    $procs = @(Get-Process -ErrorAction SilentlyContinue)
    foreach ($pattern in @($WatchedProcesses)) {
        if (-not $pattern) { continue }
        foreach ($p in $procs) {
            if ($p.ProcessName -like $pattern) { $busy += $p.ProcessName }
        }
    }
    return @($busy | Sort-Object -Unique)
}

function Get-ReencodeResourceSample {
    # One resource sample: injected sequence values when provided (tests),
    # otherwise live probes. The sequence index advances on every call.
    param(
        [double[]]$CpuSamples = @(),
        [double[]]$FreeRamSamplesGB = @(),
        [string[]]$BusyProcessSamples = @(),
        [string[]]$WatchedProcesses = @()
    )
    $i = $script:ReencodeSampleIndex
    $cpu = $null
    if (@($CpuSamples).Count -gt 0) { $cpu = [double]$CpuSamples[[math]::Min($i, @($CpuSamples).Count - 1)] }
    else { $cpu = Get-ReencodeCpuPercent }
    $ram = $null
    if (@($FreeRamSamplesGB).Count -gt 0) { $ram = [double]$FreeRamSamplesGB[[math]::Min($i, @($FreeRamSamplesGB).Count - 1)] }
    else { $ram = Get-ReencodeFreeRamGB }
    $busy = @()
    if (@($BusyProcessSamples).Count -gt 0) {
        $raw = [string]$BusyProcessSamples[[math]::Min($i, @($BusyProcessSamples).Count - 1)]
        $busy = @($raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'none' })
    }
    else { $busy = @(Get-ReencodeBusyProcesses -WatchedProcesses $WatchedProcesses) }
    $script:ReencodeSampleIndex = $i + 1
    return [pscustomobject]@{ CpuPercent = $cpu; FreeRamGB = $ram; BusyProcesses = @($busy) }
}

function Test-ReencodeIdleGate {
    # Pure decision over a sample sequence: the machine is idle only after
    # RequiredConsecutive samples in a row with low CPU, enough free RAM and no
    # watched process. A watched process blocks immediately (hard stop); high
    # CPU / low memory reset the consecutive count.
    param(
        [object[]]$Samples = @(),
        [double]$CpuThresholdPercent = 20,
        [double]$MinFreeRamGB = 8,
        [int]$RequiredConsecutive = 6
    )
    if ($RequiredConsecutive -lt 1) { throw 'RequiredConsecutive must be >= 1' }
    $consecutive = 0
    $lastReason = 'no_samples'
    $log = @()
    $i = 0
    foreach ($s in @($Samples)) {
        $i++
        $cpuText = 'unprobeable'
        $cpu = $null
        if ($s.CpuPercent -ne $null) { $cpu = [double]$s.CpuPercent; $cpuText = ("{0:N1}%" -f $cpu) }
        $ramText = 'unprobeable'
        $ram = $null
        if ($s.FreeRamGB -ne $null) { $ram = [double]$s.FreeRamGB; $ramText = ("{0:N1}GB" -f $ram) }
        $busy = @($s.BusyProcesses)
        $busyText = 'none'
        if ($busy.Count -gt 0) { $busyText = ($busy -join ',') }
        if ($busy.Count -gt 0) {
            $log += ("sample {0}: cpu={1} ram={2} busy={3} -> BLOCKED (watched process running)" -f $i, $cpuText, $ramText, $busyText)
            return [pscustomobject]@{ Allowed = $false; Reason = 'watched_process'; ConsecutiveIdle = 0; SamplesUsed = $i; Log = @($log) }
        }
        if ($cpu -eq $null) {
            $consecutive = 0; $lastReason = 'cpu_unprobeable'
            $log += ("sample {0}: cpu={1} ram={2} busy={3} -> not idle (cpu unprobeable)" -f $i, $cpuText, $ramText, $busyText)
            continue
        }
        if ($cpu -gt $CpuThresholdPercent) {
            $consecutive = 0; $lastReason = 'cpu_high'
            $log += ("sample {0}: cpu={1} ram={2} busy={3} -> not idle (cpu > {4}%)" -f $i, $cpuText, $ramText, $busyText, $CpuThresholdPercent)
            continue
        }
        if ($ram -eq $null) {
            $consecutive = 0; $lastReason = 'memory_unprobeable'
            $log += ("sample {0}: cpu={1} ram={2} busy={3} -> not idle (memory unprobeable)" -f $i, $cpuText, $ramText, $busyText)
            continue
        }
        if ($ram -lt $MinFreeRamGB) {
            $consecutive = 0; $lastReason = 'low_memory'
            $log += ("sample {0}: cpu={1} ram={2} busy={3} -> not idle (free RAM < {4}GB)" -f $i, $cpuText, $ramText, $busyText, $MinFreeRamGB)
            continue
        }
        $consecutive++
        $lastReason = 'idle'
        $log += ("sample {0}: cpu={1} ram={2} busy={3} -> idle ({4}/{5})" -f $i, $cpuText, $ramText, $busyText, $consecutive, $RequiredConsecutive)
        if ($consecutive -ge $RequiredConsecutive) {
            return [pscustomobject]@{ Allowed = $true; Reason = 'idle'; ConsecutiveIdle = $consecutive; SamplesUsed = $i; Log = @($log) }
        }
    }
    return [pscustomobject]@{ Allowed = $false; Reason = $lastReason; ConsecutiveIdle = $consecutive; SamplesUsed = $i; Log = @($log) }
}

function Wait-ReencodeIdle {
    # Collect samples until the gate allows, a watched process appears (hard
    # stop) or MaxSamples is exhausted. Returns the final gate decision.
    param(
        [double]$CpuThresholdPercent = 20,
        [double]$MinFreeRamGB = 8,
        [int]$RequiredConsecutive = 6,
        [int]$MaxSamples = 60,
        [double]$SampleIntervalSec = 10,
        [string[]]$WatchedProcesses = @(),
        [double[]]$CpuSamples = @(),
        [double[]]$FreeRamSamplesGB = @(),
        [string[]]$BusyProcessSamples = @()
    )
    $samples = @()
    $decision = $null
    for ($n = 0; $n -lt $MaxSamples; $n++) {
        if ($n -gt 0 -and $SampleIntervalSec -gt 0) { Start-Sleep -Seconds ([int]$SampleIntervalSec) }
        $samples += @(Get-ReencodeResourceSample -CpuSamples $CpuSamples -FreeRamSamplesGB $FreeRamSamplesGB -BusyProcessSamples $BusyProcessSamples -WatchedProcesses $WatchedProcesses)
        $decision = Test-ReencodeIdleGate -Samples $samples -CpuThresholdPercent $CpuThresholdPercent -MinFreeRamGB $MinFreeRamGB -RequiredConsecutive $RequiredConsecutive
        if ($decision.Allowed -or $decision.Reason -eq 'watched_process') { break }
    }
    if (-not $decision) {
        $decision = [pscustomobject]@{ Allowed = $false; Reason = 'no_samples'; ConsecutiveIdle = 0; SamplesUsed = 0; Log = @('gate: no samples collected') }
    }
    return $decision
}

# --- encoding and verification ---------------------------------------------------

function Invoke-ReencodeEncode {
    # Run one encode with the exact issue argument list. Never overwrites: the
    # caller checked the output does not exist, and stdin is closed so ffmpeg
    # can never hang on an overwrite prompt.
    param([string]$FfmpegPath, [string]$SourcePath, [string]$OutputPath)
    $ffArgs = @(Get-ReencodeFfmpegArguments -SourcePath $SourcePath -OutputPath $OutputPath)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $output = @()
    $exitCode = 0
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @($null | & $FfmpegPath @ffArgs 2>&1)
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq $null) { $exitCode = 0 }
    }
    catch {
        $exitCode = 1
        $output = @($_.Exception.Message)
    }
    finally {
        $ErrorActionPreference = $prevEap
        $sw.Stop()
    }
    return [pscustomobject]@{
        ExitCode = [int]$exitCode
        ElapsedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Output = @($output | ForEach-Object { "$_" })
    }
}

function Test-ReencodeOutputFile {
    # ffprobe the output and compare duration / stream counts / size to the source.
    param(
        [string]$FfprobePath,
        [string]$SourcePath,
        [int]$SourceVideoStreams,
        [int]$SourceAudioStreams,
        [double]$SourceDurationSec,
        [string]$OutputPath,
        [double]$DurationToleranceSec = 1.0
    )
    if (-not (Test-Path -LiteralPath $OutputPath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Detail = 'output file missing' }
    }
    $size = [long](Get-Item -LiteralPath $OutputPath).Length
    if ($size -le 0) {
        return [pscustomobject]@{ Ok = $false; Detail = 'output file is empty' }
    }
    $probe = Get-ReencodeProbe -Path $OutputPath -FfprobePath $FfprobePath
    if ($probe.Error) {
        return [pscustomobject]@{ Ok = $false; Detail = "output probe failed: $($probe.Error)" }
    }
    $tolerance = [math]::Max($DurationToleranceSec, $SourceDurationSec * 0.01)
    $diff = [math]::Abs($probe.DurationSec - $SourceDurationSec)
    if ($SourceDurationSec -gt 0 -and $diff -gt $tolerance) {
        return [pscustomobject]@{ Ok = $false; Detail = ("duration mismatch: source {0}s output {1}s (tolerance {2}s)" -f $SourceDurationSec, $probe.DurationSec, [math]::Round($tolerance, 2)) }
    }
    if ($probe.VideoStreams -lt 1) {
        return [pscustomobject]@{ Ok = $false; Detail = 'output has no video stream' }
    }
    if ($probe.VideoStreams -ne $SourceVideoStreams) {
        return [pscustomobject]@{ Ok = $false; Detail = ("video stream count mismatch: source {0} output {1}" -f $SourceVideoStreams, $probe.VideoStreams) }
    }
    if ($probe.AudioStreams -ne $SourceAudioStreams) {
        return [pscustomobject]@{ Ok = $false; Detail = ("audio stream count mismatch: source {0} output {1}" -f $SourceAudioStreams, $probe.AudioStreams) }
    }
    return [pscustomobject]@{
        Ok = $true
        Detail = ("duration {0}s, streams {1}, size {2} bytes" -f $probe.DurationSec, $probe.Streams, $size)
    }
}

# --- report ----------------------------------------------------------------------

function Write-ReencodeReport {
    param([object[]]$Entries, [string]$ReportPath, [string]$Mode)
    $totals = Get-ReencodeTotals -Entries $Entries
    $lines = @()
    $lines += '# Idle-gated CRF24 batch re-encode report'
    $lines += ''
    $lines += ("Generated: {0:yyyy-MM-dd HH:mm:ss}Z" -f (Get-Date).ToUniversalTime())
    $lines += ("Mode: {0}" -f $Mode)
    $lines += ''
    $lines += '| Source | Duration (s) | Bitrate (Mb/s) | Source bytes | Output bytes | Saved | Status |'
    $lines += '| --- | --- | --- | --- | --- | --- | --- |'
    foreach ($e in @($Entries)) {
        $dur = ''; if ($e.durationSec -ne $null) { $dur = $e.durationSec }
        $rate = ''; if ($e.bitrateMbps -ne $null) { $rate = $e.bitrateMbps }
        $outBytes = ''; if ($e.outputBytes -ne $null) { $outBytes = $e.outputBytes }
        $saved = ''; if ($e.savedBytes -ne $null) { $saved = ("{0} ({1}%)" -f $e.savedBytes, $e.savedPercent) }
        $lines += ("| {0} | {1} | {2} | {3} | {4} | {5} | {6} |" -f $e.path, $dur, $rate, $e.bytes, $outBytes, $saved, $e.status)
    }
    $lines += ''
    $lines += ("Totals: completed={0} failed={1} pending={2} sourceBytes={3} outputBytes={4} savedBytes={5} savedPercent={6}%" -f `
            $totals.completed, $totals.failed, $totals.pending, $totals.sourceBytes, $totals.outputBytes, $totals.savedBytes, $totals.savedPercent)
    Write-ReencodeTextFile -Path $ReportPath -Text (($lines -join "`r`n") + "`r`n")
}

# --- main ------------------------------------------------------------------------

function Invoke-IdleBatchReencode {
    <#
    .SYNOPSIS
        Runs inventory, optional gated encoding, verification and reporting.
    .OUTPUTS
        Exit code: 0 done/clean, 1 failures, 2 usage/environment, 3 paused by gate.
    #>
    [CmdletBinding()]
    param(
        [string[]]$SourcePaths = @(),
        [double]$MinBitrateMbps = 25,
        [string]$FfprobePath = '',
        [string]$FfmpegPath = '',
        [switch]$Apply,
        [string]$StateDir = '',
        [string]$ManifestPath = '',
        [string]$ReportPath = '',
        [string]$LogPath = '',
        [double]$CpuThresholdPercent = 20,
        [double]$MinFreeRamGB = 8,
        [string[]]$WatchedProcesses = @(),
        [int]$IdleSamplesRequired = 6,
        [int]$SampleIntervalSec = 10,
        [int]$MaxGateSamples = 60,
        [double[]]$CpuSamples = @(),
        [double[]]$FreeRamSamplesGB = @(),
        [string[]]$BusyProcessSamples = @(),
        [double]$DurationToleranceSec = 1.0
    )

    try {
        if (-not $SourcePaths -or @($SourcePaths).Count -eq 0) { $SourcePaths = @($script:ReencodeDefaultSourcePaths) }
        if (-not $WatchedProcesses -or @($WatchedProcesses).Count -eq 0) { $WatchedProcesses = @($script:ReencodeDefaultWatchedProcesses) }
        if ($IdleSamplesRequired -lt 1) { throw 'IdleSamplesRequired must be >= 1' }
        if ($MaxGateSamples -lt 1) { throw 'MaxGateSamples must be >= 1' }
        if ($MinBitrateMbps -lt 0) { throw 'MinBitrateMbps must be >= 0' }
        if (-not $StateDir) {
            $base = $env:LOCALAPPDATA
            if (-not $base) { $base = $env:TEMP }
            $StateDir = Join-Path $base 'factory-idle-batch-reencode'
        }
        if (-not $ManifestPath) { $ManifestPath = Join-Path $StateDir 'manifest.json' }
        if (-not $ReportPath) { $ReportPath = Join-Path $StateDir 'report.md' }
        if (-not $LogPath) { $LogPath = Join-Path $StateDir 'encode.log' }

        $existing = @($SourcePaths | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
        if ($existing.Count -eq 0) {
            Write-ReencodeLog "error: no source path exists: $($SourcePaths -join ', ')" $LogPath
            return 2
        }
        $probeExe = Resolve-ReencodeExecutable -Name 'ffprobe' -Override $FfprobePath
        if (-not $probeExe) {
            $hint = ''
            if ($FfprobePath) { $hint = " (given path does not exist: $FfprobePath)" }
            Write-ReencodeLog "error: ffprobe not found$hint - pass -FfprobePath or put ffprobe on PATH" $LogPath
            return 2
        }
        $ffmpegExe = $null
        if ($Apply) {
            $ffmpegExe = Resolve-ReencodeExecutable -Name 'ffmpeg' -Override $FfmpegPath
            if (-not $ffmpegExe) {
                $hint = ''
                if ($FfmpegPath) { $hint = " (given path does not exist: $FfmpegPath)" }
                Write-ReencodeLog "error: ffmpeg not found$hint - required for -Apply; pass -FfmpegPath or put ffmpeg on PATH" $LogPath
                return 2
            }
        }

        $mode = 'inventory'
        if ($Apply) { $mode = 'apply' }
        Write-ReencodeLog ("start: mode={0} sources={1} minBitrate={2}Mb/s state={3}" -f $mode, ($SourcePaths -join ';'), $MinBitrateMbps, $StateDir) $LogPath

        $prior = Read-ReencodePriorManifest -ManifestPath $ManifestPath
        $entries = @(Invoke-ReencodeInventory -SourcePaths $SourcePaths -FfprobePath $probeExe -MinBitrateMbps $MinBitrateMbps -LogPath $LogPath)
        Merge-ReencodePriorStatus -Entries $entries -PriorByPath $prior
        foreach ($e in $entries) { Write-ReencodeLog ("inventory: {0} [{1}] {2}" -f $e.status, $e.detail, $e.path) $LogPath }
        Save-ReencodeManifest -Entries $entries -ManifestPath $ManifestPath -Mode $mode -SourcePaths $SourcePaths -MinBitrateMbps $MinBitrateMbps

        $exitCode = 0
        if ($Apply) {
            $script:ReencodeSampleIndex = 0
            $queue = @($entries | Where-Object { $_.status -eq 'selected' })
            if ($queue.Count -eq 0) {
                Write-ReencodeLog 'apply: nothing to encode (all files are below threshold, already have output, or are completed)' $LogPath
            }
            $failures = 0
            $paused = $false
            for ($i = 0; $i -lt $queue.Count; $i++) {
                $e = $queue[$i]
                $gate = Wait-ReencodeIdle -CpuThresholdPercent $CpuThresholdPercent -MinFreeRamGB $MinFreeRamGB `
                    -RequiredConsecutive $IdleSamplesRequired -MaxSamples $MaxGateSamples -SampleIntervalSec $SampleIntervalSec `
                    -WatchedProcesses $WatchedProcesses -CpuSamples $CpuSamples -FreeRamSamplesGB $FreeRamSamplesGB -BusyProcessSamples $BusyProcessSamples
                foreach ($line in @($gate.Log)) { Write-ReencodeLog "gate: $line" $LogPath }
                Write-ReencodeLog ("gate: allowed={0} reason={1} samples={2} before {3}" -f $gate.Allowed, $gate.Reason, $gate.SamplesUsed, $e.path) $LogPath
                if (-not $gate.Allowed) {
                    $paused = $true
                    for ($j = $i; $j -lt $queue.Count; $j++) {
                        $queue[$j].status = 'pending'
                        $queue[$j].detail = ("paused by idle gate ({0}); rerun to resume" -f $gate.Reason)
                    }
                    Write-ReencodeLog ("apply: paused by idle gate ({0}); current encode (if any) was left to finish" -f $gate.Reason) $LogPath
                    break
                }
                # Race guard: never overwrite an output that appeared meanwhile.
                if (Test-Path -LiteralPath $e.outputPath -PathType Leaf) {
                    $e.status = 'output-exists'
                    $e.detail = "output appeared before encoding: $($e.outputPath)"
                    Write-ReencodeLog ("apply: skip {0} (output appeared before encoding)" -f $e.path) $LogPath
                    Save-ReencodeManifest -Entries $entries -ManifestPath $ManifestPath -Mode $mode -SourcePaths $SourcePaths -MinBitrateMbps $MinBitrateMbps
                    continue
                }
                Write-ReencodeLog ("apply: encoding {0}/{1}: {2} -> {3}" -f ($i + 1), $queue.Count, $e.path, $e.outputPath) $LogPath
                $enc = Invoke-ReencodeEncode -FfmpegPath $ffmpegExe -SourcePath $e.path -OutputPath $e.outputPath
                if ($enc.ExitCode -ne 0) {
                    $e.status = 'failed'
                    $e.detail = ("ffmpeg exit code {0} after {1}s" -f $enc.ExitCode, $enc.ElapsedSec)
                    $failures++
                    Write-ReencodeLog ("apply: FAILED {0} ({1})" -f $e.path, $e.detail) $LogPath
                    $tail = @($enc.Output | Select-Object -Last 20)
                    foreach ($l in $tail) { Write-ReencodeLog "ffmpeg: $l" $LogPath }
                }
                else {
                    Write-ReencodeLog ("apply: ffmpeg finished in {0}s, verifying output" -f $enc.ElapsedSec) $LogPath
                    $sourceDuration = 0.0
                    if ($e.durationSec -ne $null) { $sourceDuration = [double]$e.durationSec }
                    $ver = Test-ReencodeOutputFile -FfprobePath $probeExe -SourcePath $e.path -SourceVideoStreams $e.videoStreams `
                        -SourceAudioStreams $e.audioStreams -SourceDurationSec $sourceDuration -OutputPath $e.outputPath -DurationToleranceSec $DurationToleranceSec
                    if (-not $ver.Ok) {
                        $e.status = 'verify-failed'
                        $e.detail = $ver.Detail
                        $failures++
                        Write-ReencodeLog ("apply: VERIFY FAILED {0}: {1}" -f $e.path, $ver.Detail) $LogPath
                    }
                    else {
                        $outBytes = [long](Get-Item -LiteralPath $e.outputPath).Length
                        $e.outputBytes = $outBytes
                        $e.savedBytes = [long]$e.bytes - $outBytes
                        if ($e.bytes -gt 0) { $e.savedPercent = [math]::Round(100.0 * $e.savedBytes / $e.bytes, 1) }
                        $e.status = 'completed'
                        $e.detail = ("verified: {0}; {1} -> {2} bytes" -f $ver.Detail, $e.bytes, $outBytes)
                        $e.encodedUtc = ("{0:yyyy-MM-ddTHH:mm:ssZ}" -f (Get-Date).ToUniversalTime())
                        Write-ReencodeLog ("apply: completed {0} (saved {1} bytes, {2}%)" -f $e.path, $e.savedBytes, $e.savedPercent) $LogPath
                    }
                }
                # Checkpoint after each file so a crash/stop stays resumable.
                Save-ReencodeManifest -Entries $entries -ManifestPath $ManifestPath -Mode $mode -SourcePaths $SourcePaths -MinBitrateMbps $MinBitrateMbps
            }
            if ($paused) { $exitCode = 3 }
            elseif ($failures -gt 0) { $exitCode = 1 }
        }

        Save-ReencodeManifest -Entries $entries -ManifestPath $ManifestPath -Mode $mode -SourcePaths $SourcePaths -MinBitrateMbps $MinBitrateMbps
        Write-ReencodeReport -Entries $entries -ReportPath $ReportPath -Mode $mode
        $totals = Get-ReencodeTotals -Entries $entries
        Write-ReencodeLog ("done: exit={0} selected={1} completed={2} failed={3} pending={4} saved={5} bytes ({6}%) manifest={7} report={8}" -f `
                $exitCode, $totals.selected, $totals.completed, $totals.failed, $totals.pending, $totals.savedBytes, $totals.savedPercent, $ManifestPath, $ReportPath) $LogPath
        return $exitCode
    }
    catch {
        Write-ReencodeLog "error: $($_.Exception.Message)" $LogPath
        return 2
    }
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------------
if ($MyInvocation.InvocationName -ne '.') {
    $code = Invoke-IdleBatchReencode @PSBoundParameters
    exit ([int]$code)
}
