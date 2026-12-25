# idle-batch-reencode-tests.ps1 - hermetic tests for idle-batch-reencode.ps1
# (T311, issue #353).
#
# No real media, no real encoding and no real R:/E: access: the fixture tree
# lives in TEMP and the ffprobe/ffmpeg shims are script files injected via
# -FfprobePath / -FfmpegPath. They record every invocation and emit plausible
# JSON / exit codes; the idle gate gets injected sample sequences instead of
# real performance counters.
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/idle-batch-reencode-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/idle-batch-reencode-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$tool = Join-Path $PSScriptRoot 'idle-batch-reencode.ps1'
if (-not (Test-Path -LiteralPath $tool)) { throw "tool not found: $tool" }

$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('t311-idle-batch-reencode-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$srcR = Join-Path $work 'crf24'
$srcE = Join-Path $work 'captures'
$nested = Join-Path $srcE 'nested'
$bin = Join-Path $work 'bin'
$stateDir = Join-Path $work 'state'
New-Item -ItemType Directory -Force -Path $srcR, $srcE, $nested, $bin | Out-Null

# --- fixture media (dummy bytes: metadata comes from the ffprobe shim) ----------
$highMkv = Join-Path $srcR 'movie-high.mkv'
$lowMp4 = Join-Path $srcR 'movie-low.mp4'
$doneMp4 = Join-Path $srcR 'movie-done.mp4'
$doneOut = Join-Path $srcR 'movie-done_crf24.mp4'
$orphanOut = Join-Path $srcR 'orphan_crf24.mp4'
$capHigh = Join-Path $srcE 'capture high.mp4'   # a space proves argument preservation
$capLow = Join-Path $srcE 'capture-low.mp4'
$deep = Join-Path $nested 'deep.mkv'
$sourceFiles = @($highMkv, $lowMp4, $doneMp4, $doneOut, $orphanOut, $capHigh, $capLow, $deep)
$content = 'A'
foreach ($f in $sourceFiles) {
    Set-Content -LiteralPath $f -Value ($content * 2048) -Encoding ASCII
    $content = [string][char]([int][char]$content + 1)
}
$highOut = Join-Path $srcR 'movie-high_crf24.mp4'
$capHighOut = Join-Path $srcE 'capture high_crf24.mp4'
$deepOut = Join-Path $nested 'deep_crf24.mp4'

# --- fake ffprobe / ffmpeg shims -------------------------------------------------
$ffprobeShim = Join-Path $bin 'ffprobe-fake.ps1'
$ffmpegShim = Join-Path $bin 'ffmpeg-fake.ps1'
$probeDbPath = Join-Path $bin 'probe-db.json'
$behaviourPath = Join-Path $bin 'ffmpeg-behaviour.json'
$ffprobeCallsLog = Join-Path $bin 'ffprobe-calls.log'
$ffmpegCallsLog = Join-Path $bin 'ffmpeg-calls.jsonl'
$ffmpegCounter = Join-Path $bin 'ffmpeg-counter.txt'

@'
# TEST FIXTURE: fake ffprobe. Records invocations and emits metadata from
# probe-db.json or a <file>.probe.json sidecar. It never reads real media.
$logPath = Join-Path $PSScriptRoot 'ffprobe-calls.log'
[System.IO.File]::AppendAllText($logPath, ((@($args) -join '|') + "`r`n"))
$file = $args[-1]
$sidecar = "$file.probe.json"
if (Test-Path -LiteralPath $sidecar) { Get-Content -LiteralPath $sidecar -Raw; exit 0 }
$db = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'probe-db.json') -Raw | ConvertFrom-Json
$entry = $null
foreach ($prop in $db.PSObject.Properties) { if ($prop.Name -eq $file) { $entry = $prop.Value } }
if (-not $entry) {
    if (Test-Path -LiteralPath $file) {
        Write-Output '{"format":{"bit_rate":"1000000","duration":"60.0","size":"1000"},"streams":[{"codec_type":"video","codec_name":"h264"}]}'
        exit 0
    }
    Write-Output "fake ffprobe: no such file: $file"
    exit 1
}
ConvertTo-Json -InputObject $entry -Depth 6
exit 0
'@ | Set-Content -LiteralPath $ffprobeShim -Encoding ASCII

@'
# TEST FIXTURE: fake ffmpeg. Records the exact argument list, honours
# ffmpeg-behaviour.json (FailOnInvocation / ExitCode) and writes a fake output
# plus its probe sidecar. It never encodes anything.
$logPath = Join-Path $PSScriptRoot 'ffmpeg-calls.jsonl'
[System.IO.File]::AppendAllText($logPath, ((ConvertTo-Json -InputObject @($args) -Compress) + "`r`n"))
$counterFile = Join-Path $PSScriptRoot 'ffmpeg-counter.txt'
$n = 0
if (Test-Path -LiteralPath $counterFile) { $n = [int](Get-Content -LiteralPath $counterFile -Raw) }
$n++
[System.IO.File]::WriteAllText($counterFile, [string]$n)
$cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ffmpeg-behaviour.json') -Raw | ConvertFrom-Json
$failOn = @()
if ($cfg.PSObject.Properties['FailOnInvocation']) { $failOn = @($cfg.FailOnInvocation) }
if ($failOn -contains $n) {
    Write-Output "fake ffmpeg: simulated failure on invocation $n"
    exit ([int]$cfg.ExitCode)
}
$src = $args[1]
$out = $args[-1]
Set-Content -LiteralPath $out -Value ('fake-encoded:' + $src) -Encoding ASCII
$db = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'probe-db.json') -Raw | ConvertFrom-Json
$entry = $null
foreach ($prop in $db.PSObject.Properties) { if ($prop.Name -eq $src) { $entry = $prop.Value } }
$duration = '60.0'
$streams = @([ordered]@{ codec_type = 'video'; codec_name = 'h264' })
if ($entry) {
    $duration = [string]$entry.format.duration
    if ($entry.streams) { $streams = @($entry.streams) }
}
$size = (Get-Item -LiteralPath $out).Length
$sidecar = [ordered]@{
    format = [ordered]@{ bit_rate = '15000000'; duration = $duration; size = [string]$size }
    streams = $streams
}
[System.IO.File]::WriteAllText("$out.probe.json", (ConvertTo-Json -InputObject $sidecar -Depth 6))
exit 0
'@ | Set-Content -LiteralPath $ffmpegShim -Encoding ASCII

# Probe metadata: over-threshold, under-threshold, nested and existing-output cases.
function New-ProbeEntry {
    param([double]$BitRate, [double]$Duration, [string[]]$Codecs)
    $streams = @()
    if ($Codecs -contains 'video') { $streams += [ordered]@{ codec_type = 'video'; codec_name = 'h264' } }
    if ($Codecs -contains 'audio') { $streams += [ordered]@{ codec_type = 'audio'; codec_name = 'aac' } }
    return [ordered]@{
        format = [ordered]@{ bit_rate = [string]$BitRate; duration = [string]$Duration; size = '2048' }
        streams = $streams
    }
}
$probeDb = [ordered]@{}
$probeDb[$highMkv] = New-ProbeEntry -BitRate 30000000 -Duration 600 -Codecs @('video', 'audio')
$probeDb[$lowMp4] = New-ProbeEntry -BitRate 10000000 -Duration 300 -Codecs @('video', 'audio')
$probeDb[$doneMp4] = New-ProbeEntry -BitRate 40000000 -Duration 120 -Codecs @('video', 'audio')
$probeDb[$capHigh] = New-ProbeEntry -BitRate 51000000 -Duration 900 -Codecs @('video', 'audio')
$probeDb[$capLow] = New-ProbeEntry -BitRate 5000000 -Duration 100 -Codecs @('video', 'audio')
$probeDb[$deep] = New-ProbeEntry -BitRate 26000000 -Duration 120 -Codecs @('video', 'audio')
$probeDb | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $probeDbPath -Encoding ASCII

function Set-Behaviour {
    param([int[]]$FailOnInvocation = @(), [int]$ExitCode = 1)
    ([ordered]@{ FailOnInvocation = @($FailOnInvocation); ExitCode = $ExitCode } | ConvertTo-Json -Compress) |
        Set-Content -LiteralPath $behaviourPath -Encoding ASCII
}
Set-Behaviour

# --- helpers ---------------------------------------------------------------------
function Run-Tool {
    # Invoke the tool in-process with hermetic defaults; -Extra overrides.
    param([hashtable]$Extra = @{})
    $p = @{
        SourcePaths = @($srcR, $srcE)
        MinBitrateMbps = 25
        FfprobePath = $ffprobeShim
        FfmpegPath = $ffmpegShim
        StateDir = $stateDir
        CpuThresholdPercent = 20
        MinFreeRamGB = 8
        WatchedProcesses = @('obs64', 'fakegame')
        IdleSamplesRequired = 3
        SampleIntervalSec = 0
        MaxGateSamples = 6
        CpuSamples = @(5, 5, 5)
        FreeRamSamplesGB = @(64, 64, 64)
        BusyProcessSamples = @('none', 'none', 'none')
    }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    $raw = @()
    $code = $null
    try {
        $raw = @(& $tool @p 2>&1)
        $code = $LASTEXITCODE
    }
    catch {
        $raw = @($_.Exception.Message)
        $code = 2
    }
    if ($code -eq $null) { $code = 2 }
    return [pscustomobject]@{ Exit = [int]$code; Out = ((@($raw) | ForEach-Object { "$_" }) -join "`n") }
}

function Get-Manifest {
    $path = Join-Path $stateDir 'manifest.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-ManifestEntry {
    param($Manifest, [string]$Path)
    if (-not $Manifest) { return $null }
    return (@($Manifest.files) | Where-Object { $_.path -eq $Path } | Select-Object -First 1)
}

function Get-FfmpegCalls {
    # Returns objects with .Args = the exact argument array of each invocation.
    $calls = @()
    if (-not (Test-Path -LiteralPath $ffmpegCallsLog)) { return @() }
    foreach ($line in @(Get-Content -LiteralPath $ffmpegCallsLog)) {
        if (-not $line.Trim()) { continue }
        # Windows PowerShell 5.1's ConvertFrom-Json returns a JSON array as one
        # object (PowerShell 7 unrolls it), so enumerate explicitly.
        $parsed = $line | ConvertFrom-Json
        $argList = @()
        foreach ($a in $parsed) { $argList += [string]$a }
        $calls += [pscustomobject]@{ Args = $argList }
    }
    return @($calls)
}

function Get-FileHashMap {
    param([string[]]$Paths)
    $map = [ordered]@{}
    foreach ($p in @($Paths)) { $map[$p] = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
    return $map
}

function Test-FileHashMapUnchanged {
    param($Map)
    foreach ($k in $Map.Keys) {
        if (-not (Test-Path -LiteralPath $k -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $k -Algorithm SHA256).Hash -ne $Map[$k]) { return $false }
    }
    return $true
}

function Get-SourceSet {
    # Media sources only (generated _crf24 outputs and probe sidecars excluded).
    return @(Get-ChildItem -LiteralPath $srcR, $srcE -Recurse -File |
        Where-Object { $_.Name -notlike '*_crf24.mp4' -and $_.Name -notlike '*.probe.json' } |
        ForEach-Object { $_.FullName } | Sort-Object)
}

function Reset-Scenario {
    foreach ($root in @($srcR, $srcE)) {
        Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
            (($_.Name -like '*_crf24.mp4') -and $_.FullName -ne $doneOut -and $_.FullName -ne $orphanOut) -or
            ($_.Name -like '*.probe.json')
        } | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $stateDir) { Remove-Item -LiteralPath $stateDir -Recurse -Force }
    foreach ($f in @($ffmpegCallsLog, $ffprobeCallsLog, $ffmpegCounter)) {
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
    Set-Behaviour
}

$logPath = Join-Path $stateDir 'encode.log'
$reportPath = Join-Path $stateDir 'report.md'

try {
    $baselineHashes = Get-FileHashMap -Paths $sourceFiles
    $baselineSet = Get-SourceSet

    # ============================================================================
    Write-Host 'A. inventory / dry-run (read-only)'
    Reset-Scenario
    $r = Run-Tool
    Assert 'A1 inventory exits 0' ($r.Exit -eq 0) "exit=$($r.Exit)"
    $m = Get-Manifest
    Assert 'A2 manifest JSON parses with 8 media entries' ($null -ne $m -and @($m.files).Count -eq 8)
    Assert 'A3 high-bitrate mkv selected' ((Get-ManifestEntry $m $highMkv).status -eq 'selected')
    Assert 'A4 high-bitrate capture selected' ((Get-ManifestEntry $m $capHigh).status -eq 'selected')
    Assert 'A5 nested 26 Mb/s source selected (recursive)' ((Get-ManifestEntry $m $deep).status -eq 'selected')
    Assert 'A6 low-bitrate mp4 below threshold' ((Get-ManifestEntry $m $lowMp4).status -eq 'below-threshold')
    Assert 'A7 low-bitrate capture below threshold' ((Get-ManifestEntry $m $capLow).status -eq 'below-threshold')
    Assert 'A8 source with existing _crf24 output skipped' ((Get-ManifestEntry $m $doneMp4).status -eq 'output-exists')
    Assert 'A9 _crf24 file itself is not a source' ((Get-ManifestEntry $m $orphanOut).status -eq 'existing-output')
    $sel = Get-ManifestEntry $m $highMkv
    $fields = @('path', 'bytes', 'bitrateMbps', 'durationSec', 'status')
    $missing = @($fields | Where-Object { $sel.PSObject.Properties.Name -notcontains $_ })
    Assert 'A10 manifest entry carries path/bytes/bitrate/duration/status' ($missing.Count -eq 0) "missing=$($missing -join ',')"
    Assert 'A11 probed bitrate and duration are recorded' ($sel.bitrateMbps -eq 30 -and $sel.durationSec -eq 600) "bitrate=$($sel.bitrateMbps) duration=$($sel.durationSec)"
    Assert 'A12 dry-run creates no output files' (-not (Test-Path -LiteralPath $highOut) -and -not (Test-Path -LiteralPath $capHighOut) -and -not (Test-Path -LiteralPath $deepOut))
    Assert 'A13 dry-run never invokes ffmpeg' (@(Get-FfmpegCalls).Count -eq 0)
    Assert 'A14 ffprobe was invoked' (Test-Path -LiteralPath $ffprobeCallsLog)
    Assert 'A15 sources unmodified after inventory (hashes)' (Test-FileHashMapUnchanged $baselineHashes)
    Assert 'A16 report written in inventory mode' (Test-Path -LiteralPath $reportPath)

    # ============================================================================
    Write-Host 'B. -Apply encodes one file at a time with the exact command'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true }
    Assert 'B1 apply exits 0' ($r.Exit -eq 0) "exit=$($r.Exit)"
    $calls = @(Get-FfmpegCalls)
    Assert 'B2 exactly one ffmpeg call per selected file (3)' ($calls.Count -eq 3) "calls=$($calls.Count)"
    $expected = @('-i', $highMkv, '-map', '0:v:0', '-map', '0:a?', '-c:v', 'libx264', '-preset', 'slow', '-crf', '24', '-pix_fmt', 'yuv420p', '-c:a', 'copy', '-movflags', '+faststart', $highOut)
    $firstCall = @($calls | Where-Object { $_.Args[1] -eq $highMkv } | Select-Object -First 1)
    Assert 'B3 exact ffmpeg argument list for a selected source' ($firstCall.Count -eq 1 -and (($firstCall[0].Args) -join '|') -eq ($expected -join '|')) "got=$(if ($firstCall.Count) { $firstCall[0].Args -join '|' })"
    $besideSource = $true
    foreach ($c in $calls) {
        $srcDir = [System.IO.Path]::GetDirectoryName($c.Args[1])
        $outDir = [System.IO.Path]::GetDirectoryName($c.Args[-1])
        if ($srcDir -ne $outDir -or $c.Args[-1] -notmatch '_crf24\.mp4$') { $besideSource = $false }
    }
    Assert 'B4 every output sits beside its source and is named _crf24.mp4' $besideSource
    $spacedCall = @($calls | Where-Object { $_.Args[1] -eq $capHigh })
    Assert 'B4b source path with a space stays one argument' ($spacedCall.Count -eq 1 -and $spacedCall[0].Args[-1] -eq $capHighOut)
    Assert 'B5 outputs exist for every encoded file' ((Test-Path -LiteralPath $highOut) -and (Test-Path -LiteralPath $capHighOut) -and (Test-Path -LiteralPath $deepOut))
    $m = Get-Manifest
    Assert 'B6 manifest marks encoded files completed' ((Get-ManifestEntry $m $highMkv).status -eq 'completed' -and (Get-ManifestEntry $m $capHigh).status -eq 'completed' -and (Get-ManifestEntry $m $deep).status -eq 'completed')
    Assert 'B7 manifest records output size and savings' ($null -ne (Get-ManifestEntry $m $highMkv).savedBytes -and (Get-ManifestEntry $m $highMkv).savedBytes -gt 0)
    Assert 'B8 skipped sources were never encoded' (@($calls | Where-Object { $_.Args[1] -in @($lowMp4, $capLow, $doneMp4, $orphanOut) }).Count -eq 0)
    $report = ''
    if (Test-Path -LiteralPath $reportPath) { $report = Get-Content -LiteralPath $reportPath -Raw }
    Assert 'B9 report records per-file and total savings' ($report -match 'movie-high\.mkv' -and $report -match 'savedBytes=\d+' -and $report -match 'savedPercent=')
    Assert 'B10 sources unmodified after apply (hashes)' (Test-FileHashMapUnchanged $baselineHashes)
    Assert 'B11 sources never deleted or moved' ((@(Get-SourceSet) -join '|') -eq ($baselineSet -join '|'))

    # ============================================================================
    Write-Host 'C. idle gate blocks on high CPU (injected samples)'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true; CpuSamples = @(90, 90, 90); MaxGateSamples = 3 }
    Assert 'C1 high CPU pauses the batch (exit 3)' ($r.Exit -eq 3) "exit=$($r.Exit)"
    Assert 'C2 no encode while the gate is blocked' (@(Get-FfmpegCalls).Count -eq 0)
    $log = ''
    if (Test-Path -LiteralPath $logPath) { $log = Get-Content -LiteralPath $logPath -Raw }
    Assert 'C3 gate decision logged (cpu_high)' ($log -match 'cpu_high')
    $m = Get-Manifest
    Assert 'C4 selected files stay pending after a pause' ((Get-ManifestEntry $m $highMkv).status -eq 'pending')

    # ============================================================================
    Write-Host 'D. idle gate blocks when a watched process is present'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true; BusyProcessSamples = @('obs64'); MaxGateSamples = 3 }
    Assert 'D1 watched process pauses the batch (exit 3)' ($r.Exit -eq 3) "exit=$($r.Exit)"
    Assert 'D2 no encode while a watched process runs' (@(Get-FfmpegCalls).Count -eq 0)
    $log = ''
    if (Test-Path -LiteralPath $logPath) { $log = Get-Content -LiteralPath $logPath -Raw }
    Assert 'D3 gate decision logged (watched_process)' ($log -match 'watched_process')

    # ============================================================================
    Write-Host 'E. idle gate allows after N consecutive idle samples'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true; CpuSamples = @(90, 5, 5, 5); IdleSamplesRequired = 3 }
    Assert 'E1 batch runs after N consecutive idle samples' ($r.Exit -eq 0) "exit=$($r.Exit)"
    Assert 'E2 encodes ran' (@(Get-FfmpegCalls).Count -eq 3) "calls=$(@(Get-FfmpegCalls).Count)"
    $log = ''
    if (Test-Path -LiteralPath $logPath) { $log = Get-Content -LiteralPath $logPath -Raw }
    Assert 'E3 first gate needed 4 samples (1 busy + 3 idle)' ($log -match 'samples=4')

    # ============================================================================
    Write-Host 'F. gate is re-checked between files'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true; CpuSamples = @(5, 5, 5, 90, 90, 90); MaxGateSamples = 3 }
    Assert 'F1 busy machine pauses the batch after the first file' ($r.Exit -eq 3) "exit=$($r.Exit)"
    Assert 'F2 exactly one file encoded before the pause' (@(Get-FfmpegCalls).Count -eq 1) "calls=$(@(Get-FfmpegCalls).Count)"
    Assert 'F3 the encoded file is complete (encode was not interrupted)' (Test-Path -LiteralPath $highOut)

    # ============================================================================
    Write-Host 'G. watched app launch hard-stops without interrupting the encode'
    Reset-Scenario
    $r = Run-Tool @{ Apply = $true; BusyProcessSamples = @('none', 'none', 'none', 'obs64'); MaxGateSamples = 3 }
    Assert 'G1 hard stop pauses the batch (exit 3)' ($r.Exit -eq 3) "exit=$($r.Exit)"
    Assert 'G2 only the current file was encoded' (@(Get-FfmpegCalls).Count -eq 1) "calls=$(@(Get-FfmpegCalls).Count)"
    Assert 'G3 the in-progress encode finished before the stop' (Test-Path -LiteralPath $highOut)

    # ============================================================================
    Write-Host 'H. resumability: rerun skips completed files'
    Reset-Scenario
    $r1 = Run-Tool @{ Apply = $true }
    $countAfterFirst = @(Get-FfmpegCalls).Count
    $r2 = Run-Tool @{ Apply = $true }
    Assert 'H1 first run exits 0' ($r1.Exit -eq 0) "exit=$($r1.Exit)"
    Assert 'H2 rerun exits 0' ($r2.Exit -eq 0) "exit=$($r2.Exit)"
    Assert 'H3 rerun encodes nothing' (@(Get-FfmpegCalls).Count -eq $countAfterFirst) "before=$countAfterFirst after=$(@(Get-FfmpegCalls).Count)"
    $m = Get-Manifest
    Assert 'H4 manifest keeps completed status on rerun' ((Get-ManifestEntry $m $highMkv).status -eq 'completed')

    # ============================================================================
    Write-Host 'I. ffmpeg failure marks the file failed and the batch continues'
    Reset-Scenario
    Set-Behaviour -FailOnInvocation @(2) -ExitCode 1
    $r = Run-Tool @{ Apply = $true }
    Assert 'I1 failure is reported (exit 1)' ($r.Exit -eq 1) "exit=$($r.Exit)"
    $m = Get-Manifest
    Assert 'I2 exactly one file failed' (@($m.files | Where-Object { $_.status -eq 'failed' }).Count -eq 1)
    Assert 'I3 the remaining files were still encoded' (@($m.files | Where-Object { $_.status -eq 'completed' }).Count -eq 2)
    $report = ''
    if (Test-Path -LiteralPath $reportPath) { $report = Get-Content -LiteralPath $reportPath -Raw }
    Assert 'I4 report records the failure' ($report -match 'failed=1')
    Assert 'I5 sources unmodified after a failed encode (hashes)' (Test-FileHashMapUnchanged $baselineHashes)

    # ============================================================================
    Write-Host 'J. missing ffprobe is a clear environment error'
    Reset-Scenario
    $r = Run-Tool @{ FfprobePath = (Join-Path $bin 'no-such-ffprobe.exe') }
    Assert 'J1 missing ffprobe exits 2' ($r.Exit -eq 2) "exit=$($r.Exit)"
    $log = ''
    if (Test-Path -LiteralPath $logPath) { $log = Get-Content -LiteralPath $logPath -Raw }
    Assert 'J2 error names ffprobe and how to fix it' ($log -match 'ffprobe not found' -and $log -match 'FfprobePath')

    # ============================================================================
    Write-Host 'K. gate function is directly testable without real counters'
    $gateResults = & {
        . $tool
        $out = [ordered]@{}
        $idleSamples = @(
            [pscustomobject]@{ CpuPercent = 5; FreeRamGB = 32; BusyProcesses = @() },
            [pscustomobject]@{ CpuPercent = 7; FreeRamGB = 32; BusyProcesses = @() },
            [pscustomobject]@{ CpuPercent = 6; FreeRamGB = 32; BusyProcesses = @() }
        )
        $d = Test-ReencodeIdleGate -Samples $idleSamples -CpuThresholdPercent 20 -MinFreeRamGB 8 -RequiredConsecutive 3
        $out['allowsAfterN'] = ($d.Allowed -and $d.SamplesUsed -eq 3)
        # two idle, one busy, one idle: without the reset the count would reach 3 and allow.
        $mixed = @($idleSamples[0], $idleSamples[1], [pscustomobject]@{ CpuPercent = 90; FreeRamGB = 32; BusyProcesses = @() }, $idleSamples[2])
        $d = Test-ReencodeIdleGate -Samples $mixed -CpuThresholdPercent 20 -MinFreeRamGB 8 -RequiredConsecutive 3
        $out['cpuResets'] = ((-not $d.Allowed) -and $d.ConsecutiveIdle -eq 1)
        $d = Test-ReencodeIdleGate -Samples @([pscustomobject]@{ CpuPercent = 5; FreeRamGB = 2; BusyProcesses = @() }) -CpuThresholdPercent 20 -MinFreeRamGB 8 -RequiredConsecutive 1
        $out['lowRamBlocks'] = ((-not $d.Allowed) -and $d.Reason -eq 'low_memory')
        $d = Test-ReencodeIdleGate -Samples @($idleSamples[0], [pscustomobject]@{ CpuPercent = 5; FreeRamGB = 32; BusyProcesses = @('obs64') }) -CpuThresholdPercent 20 -MinFreeRamGB 8 -RequiredConsecutive 2
        $out['watchedHardStops'] = ((-not $d.Allowed) -and $d.Reason -eq 'watched_process')
        return [pscustomobject]$out
    }
    Assert 'K1 N consecutive idle samples allow' $gateResults.allowsAfterN
    Assert 'K2 high CPU resets the consecutive count' $gateResults.cpuResets
    Assert 'K3 low free RAM blocks' $gateResults.lowRamBlocks
    Assert 'K4 watched process hard-stops' $gateResults.watchedHardStops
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
