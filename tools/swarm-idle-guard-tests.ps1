#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/swarm-idle-guard.ps1.

.DESCRIPTION
    Deterministic, zero-inference tests using temp fixtures only. No network,
    no live board, no model calls. Covers:
      - IDLE_CAPACITY verdict + exact task_ids + dispatch plan JSON fields
      - SATURATED / EMPTY / HELD verdicts and exit codes
      - fail-closed parse/IO/usage errors (exit 2, ERROR verdict)
      - -QueueJson inline and file path seams
      - -QueueScript invocation seam (args, prefixes, non-GO exits)
      - deterministic canonical output with -Now
      - bounded -Loop (immediate actionable, transition, timeout, error)
      - MaxParallel=40 queue JSON: effective_slots derives from input, not 20

    Run with either edition:
      pwsh -NoProfile -File tools/swarm-idle-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/swarm-idle-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$guard = Join-Path $scriptDir 'swarm-idle-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) {
    Write-Error "swarm-idle-guard.ps1 not found: $guard"
    exit 2
}
$guard = (Resolve-Path -LiteralPath $guard).Path
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
$script:Failed = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:Pass++
        Write-Host "  PASS  $Name"
    }
    else {
        $script:Fail++
        $script:Failed += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('swarm-idle-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Fixture {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = if ($Object -is [string]) { $Object } else { $Object | ConvertTo-Json -Depth 20 }
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

$script:InlineSeq = 0
function Invoke-Guard {
    param([string[]]$GuardArgs)
    # Windows PowerShell 5.1 strips embedded double quotes when passing
    # arguments to a native child process. Write inline JSON to a temp file
    # on PS5.1 so the same assertions work on both editions (PS7 exercises
    # the raw inline -QueueJson branch).
    $effectiveArgs = @($GuardArgs)
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        for ($i = 0; $i -lt $effectiveArgs.Count - 1; $i++) {
            if ($effectiveArgs[$i] -eq '-QueueJson' -and $effectiveArgs[$i + 1].Trim().StartsWith('{')) {
                $script:InlineSeq++
                $tmpJson = Join-Path $work ("inline-{0}.json" -f $script:InlineSeq)
                [System.IO.File]::WriteAllText($tmpJson, $effectiveArgs[$i + 1], $utf8NoBom)
                $effectiveArgs[$i + 1] = $tmpJson
                break
            }
        }
    }
    $lines = @()
    $code = 0
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard @effectiveArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    $text = (@($lines) -join "`n")
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Exit = [int]$code; Out = $text; Json = $parsed }
}

function New-GoSnapshot {
    param([int]$Slots, $Items, [string]$Status = 'GO')
    $h = [ordered]@{}
    if ($Status -ne '') { $h['status'] = $Status }
    $h['effective_slots'] = $Slots
    $h['items'] = @($Items)
    return $h
}

function New-ItemFixture {
    param([string]$Id, [string]$Title = 'Do work', [string]$Agent = 'implementer', [int]$Priority = 5, $Issue = 123, [string[]]$Files = @('tools/example.ps1'))
    return [ordered]@{
        id           = $Id
        title        = $Title
        agent        = $Agent
        priority     = $Priority
        status       = 'Ready'
        deps         = @()
        files        = @($Files)
        file_claims  = @($Files)
        issue        = $Issue
        model_hint   = ''
        gate_verdict = 'GO'
    }
}

$fixedNow = '2026-12-31T12:00:00Z'

try {
    # ========================================================================
    Write-Host 'A. IDLE_CAPACITY verdict, task ids, dispatch plan'
    $idleSnap = New-GoSnapshot -Slots 20 -Items @(
        (New-ItemFixture -Id 'T101' -Title 'Fix idle guard' -Agent 'implementer' -Priority 9 -Issue 501 -Files @('tools/foo.ps1')),
        (New-ItemFixture -Id 'T102' -Title 'Add drain doc' -Agent 'documenter' -Priority 3 -Issue 502 -Files @('docs/workflow/x.md'))
    )
    $idleJson = $idleSnap | ConvertTo-Json -Depth 20 -Compress
    $r = Invoke-Guard @('-QueueJson', $idleJson, '-Now', $fixedNow)
    Assert 'A1 idle capacity exit 1' ($r.Exit -eq 1) ("exit=$($r.Exit) out=$($r.Out)")
    Assert 'A2 verdict IDLE_CAPACITY actionable' ($null -ne $r.Json -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and $r.Json.actionable -eq $true -and $r.Json.exit_code -eq 1) $r.Out
    Assert 'A3 exact task_ids' ((@($r.Json.task_ids) -join ',') -eq 'T101,T102') ("ids=" + (@($r.Json.task_ids) -join ','))
    Assert 'A4 ready_count/effective_slots/idle_slots' ($r.Json.ready_count -eq 2 -and $r.Json.effective_slots -eq 20 -and $r.Json.idle_slots -eq 20) $r.Out
    Assert 'A5 dispatch_plan count 2' (@($r.Json.dispatch_plan).Count -eq 2) ("count=" + @($r.Json.dispatch_plan).Count)
    $p0 = @($r.Json.dispatch_plan)[0]
    $p1 = @($r.Json.dispatch_plan)[1]
    Assert 'A6 plan task_id/agent/priority/issue/files' ($p0.task_id -eq 'T101' -and $p0.agent -eq 'implementer' -and $p0.priority -eq 9 -and $p0.issue -eq 501 -and @($p0.files)[0] -eq 'tools/foo.ps1') $r.Out
    Assert 'A7 plan brief_template names task + title' (([string]$p0.brief_template).Contains('T101') -and ([string]$p0.brief_template).Contains('Fix idle guard') -and ([string]$p0.brief_template).Contains('#501')) $r.Out
    Assert 'A8 plan isolation_reminder present' (([string]$p0.isolation_reminder).Contains('Work ONLY inside your own worktree directory') -and ([string]$p0.isolation_reminder).Contains('git -C')) $r.Out
    Assert 'A9 second plan entry T102' ($p1.task_id -eq 'T102' -and $p1.agent -eq 'documenter' -and @($r.Json.task_ids)[1] -eq 'T102') $r.Out
    Assert 'A10 checked_at honors -Now' ($r.Out.Contains('"checked_at":"2026-12-31T12:00:00.0000000Z"')) $r.Out

    $rDet1 = Invoke-Guard @('-QueueJson', $idleJson, '-Now', $fixedNow)
    $rDet2 = Invoke-Guard @('-QueueJson', $idleJson, '-Now', $fixedNow)
    Assert 'A11 deterministic identical output' ($rDet1.Out -eq $rDet2.Out -and $rDet1.Exit -eq $rDet2.Exit) $rDet1.Out

    $minimal = '{"effective_slots":2,"items":[{"id":"T900"}]}'
    $r = Invoke-Guard @('-QueueJson', $minimal, '-Now', $fixedNow)
    Assert 'A12 missing status defaults GO and item defaults safe' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and $r.Json.task_ids[0] -eq 'T900' -and ([string]$r.Json.dispatch_plan[0].brief_template).Contains('T900')) $r.Out

    # ========================================================================
    Write-Host 'B. non-actionable verdicts (exit 0) and queue ERROR (exit 2)'
    $sat = New-GoSnapshot -Slots 0 -Items @((New-ItemFixture -Id 'T201'), (New-ItemFixture -Id 'T202'))
    $r = Invoke-Guard @('-QueueJson', ($sat | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B1 saturated exit 0 SATURATED' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'SATURATED' -and $r.Json.actionable -eq $false -and $r.Json.exit_code -eq 0) $r.Out
    Assert 'B2 saturated keeps exact ids, no plan' ((@($r.Json.task_ids) -join ',') -eq 'T201,T202' -and @($r.Json.dispatch_plan).Count -eq 0) $r.Out

    $empty = New-GoSnapshot -Slots 20 -Items @()
    $r = Invoke-Guard @('-QueueJson', ($empty | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B3 empty queue with slots exit 0 EMPTY' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'EMPTY' -and $r.Json.actionable -eq $false -and @($r.Json.task_ids).Count -eq 0 -and @($r.Json.dispatch_plan).Count -eq 0) $r.Out

    $emptyZero = New-GoSnapshot -Slots 0 -Items @()
    $r = Invoke-Guard @('-QueueJson', ($emptyZero | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B4 empty queue zero slots exit 0 EMPTY' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'EMPTY') $r.Out

    $holdSnap = [ordered]@{ status = 'HOLD'; effective_slots = 20; items = @(); reason = 'GLOBAL PAUSE ACTIVE' }
    $r = Invoke-Guard @('-QueueJson', ($holdSnap | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B5 HOLD status => HELD exit 0' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'HELD' -and $r.Json.queue_status -eq 'HOLD' -and ([string]$r.Json.reason).Contains('GLOBAL PAUSE ACTIVE')) $r.Out

    $noOwner = [ordered]@{ status = 'NO-OWNER'; effective_slots = 0; items = @(); reason = 'no live owner lease' }
    $r = Invoke-Guard @('-QueueJson', ($noOwner | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B6 NO-OWNER status => HELD exit 0' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'HELD' -and $r.Json.queue_status -eq 'NO-OWNER') $r.Out

    $errSnap = [ordered]@{ status = 'ERROR'; effective_slots = 0; items = @(); reason = 'harness failed' }
    $r = Invoke-Guard @('-QueueJson', ($errSnap | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'B7 queue ERROR status => exit 2 fail closed' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and $r.Json.actionable -eq $false -and ([string]$r.Json.error).Contains('harness failed')) $r.Out

    # ========================================================================
    Write-Host 'C. parse/IO fail-closed errors (exit 2)'
    $r = Invoke-Guard @('-QueueJson', '{not valid json', '-Now', $fixedNow)
    Assert 'C1 malformed JSON exit 2 ERROR' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and -not [string]::IsNullOrWhiteSpace([string]$r.Json.error)) $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"items":[]}', '-Now', $fixedNow)
    Assert 'C2 missing effective_slots exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and ([string]$r.Json.error).Contains('effective_slots')) $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":4}', '-Now', $fixedNow)
    Assert 'C3 missing items exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and ([string]$r.Json.error).Contains('items')) $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":"abc","items":[]}', '-Now', $fixedNow)
    Assert 'C4 non-numeric slots exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":-1,"items":[]}', '-Now', $fixedNow)
    Assert 'C5 negative slots exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":2,"items":[{"title":"no id"}]}', '-Now', $fixedNow)
    Assert 'C6 item missing id exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and ([string]$r.Json.error).Contains('id')) $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":2,"items":null}', '-Now', $fixedNow)
    Assert 'C7 items null exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

    $missingFile = Join-Path $work 'does-not-exist.json'
    $r = Invoke-Guard @('-QueueJson', $missingFile, '-Now', $fixedNow)
    Assert 'C8 missing QueueJson path exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

    $r = Invoke-Guard @('-QueueJson', $idleJson, '-Now', 'not-a-timestamp')
    Assert 'C9 invalid -Now exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and ([string]$r.Json.error).Contains('-Now')) $r.Out

    $fixturePath = Join-Path $work 'idle-queue.json'
    Write-Fixture $fixturePath $idleSnap
    $r = Invoke-Guard @('-QueueJson', $fixturePath, '-Now', $fixedNow)
    Assert 'C10 QueueJson file path accepted' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and (@($r.Json.task_ids) -join ',') -eq 'T101,T102') $r.Out

    $r = Invoke-Guard @('-QueueJson', '{"effective_slots":4,"items":"not-an-array"}', '-Now', $fixedNow)
    Assert 'C11 items string exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

    # ========================================================================
    Write-Host 'D. QueueScript seam'
    $mockQueue = Join-Path $work 'mock-queue.ps1'
    @'
param(
    [string]$Project = '',
    [switch]$Once,
    [switch]$Json
)
if ($env:MOCK_QUEUE_LOG) {
    $line = "Project=$Project Once=$($Once.IsPresent) Json=$($Json.IsPresent)"
    Add-Content -LiteralPath $env:MOCK_QUEUE_LOG -Value $line -Encoding Ascii
}
$code = 0
if ($env:MOCK_QUEUE_EXIT) { $code = [int]$env:MOCK_QUEUE_EXIT }
$jsonFile = [string]$env:MOCK_QUEUE_JSON_FILE
if ($env:MOCK_QUEUE_SEQ_FILE -and $env:MOCK_QUEUE_ALT_FILE) {
    $n = 0
    if (Test-Path -LiteralPath $env:MOCK_QUEUE_SEQ_FILE) {
        try { $n = [int](Get-Content -LiteralPath $env:MOCK_QUEUE_SEQ_FILE -Raw) } catch { $n = 0 }
    }
    $n++
    Set-Content -LiteralPath $env:MOCK_QUEUE_SEQ_FILE -Value $n -Encoding Ascii
    $until = 0
    if ($env:MOCK_QUEUE_ALT_AFTER) { $until = [int]$env:MOCK_QUEUE_ALT_AFTER }
    if ($n -gt $until) { $jsonFile = [string]$env:MOCK_QUEUE_ALT_FILE }
}
if ($env:MOCK_QUEUE_TEXT) { Write-Output ([string]$env:MOCK_QUEUE_TEXT) }
elseif ($jsonFile -and (Test-Path -LiteralPath $jsonFile -PathType Leaf)) {
    [System.IO.File]::ReadAllText($jsonFile)
}
exit $code
'@ | Set-Content -LiteralPath $mockQueue -Encoding Ascii

    $logPath = Join-Path $work 'mock-queue.log'
    $prevLog = $env:MOCK_QUEUE_LOG
    $prevJson = $env:MOCK_QUEUE_JSON_FILE
    $prevExit = $env:MOCK_QUEUE_EXIT
    $prevText = $env:MOCK_QUEUE_TEXT
    $prevSeq = $env:MOCK_QUEUE_SEQ_FILE
    $prevAlt = $env:MOCK_QUEUE_ALT_FILE
    $prevAfter = $env:MOCK_QUEUE_ALT_AFTER
    try {
        $env:MOCK_QUEUE_LOG = $logPath
        $env:MOCK_QUEUE_JSON_FILE = $fixturePath
        $env:MOCK_QUEUE_EXIT = '0'
        $env:MOCK_QUEUE_TEXT = ''
        $env:MOCK_QUEUE_SEQ_FILE = ''
        $env:MOCK_QUEUE_ALT_FILE = ''
        $env:MOCK_QUEUE_ALT_AFTER = ''

        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Once', '-Now', $fixedNow)
        Assert 'D1 QueueScript invocation => IDLE_CAPACITY exit 1' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and (@($r.Json.task_ids) -join ',') -eq 'T101,T102') $r.Out
        $logText = ''
        if (Test-Path -LiteralPath $logPath -PathType Leaf) { $logText = (Get-Content -LiteralPath $logPath -Raw) }
        Assert 'D2 QueueScript receives -Project/-Once/-Json' ($logText.Contains('Once=True') -and $logText.Contains('Json=True') -and $logText.Contains('Project=')) $logText

        $r = Invoke-Guard @('-QueueScript', (Join-Path $work 'missing-queue.ps1'), '-Project', $work, '-Now', $fixedNow)
        Assert 'D3 missing QueueScript exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and ([string]$r.Json.error).Contains('queue script not found')) $r.Out

        $env:MOCK_QUEUE_EXIT = '1'
        $env:MOCK_QUEUE_TEXT = 'boom'
        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Now', $fixedNow)
        Assert 'D4 QueueScript exit 1 => exit 2 fail closed' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR') $r.Out

        $env:MOCK_QUEUE_EXIT = '0'
        $env:MOCK_QUEUE_TEXT = "warning prefix line`n" + $idleJson
        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Now', $fixedNow)
        Assert 'D5 QueueScript prefixed JSON parsed' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY') $r.Out

        $holdFile = Join-Path $work 'hold-queue.json'
        Write-Fixture $holdFile $holdSnap
        $env:MOCK_QUEUE_JSON_FILE = $holdFile
        $env:MOCK_QUEUE_TEXT = ''
        $env:MOCK_QUEUE_EXIT = '2'
        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Now', $fixedNow)
        Assert 'D6 QueueScript HOLD exit 2 with valid JSON => HELD exit 0' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'HELD' -and $r.Json.queue_status -eq 'HOLD') $r.Out

        $blockSnap = [ordered]@{ status = 'BLOCK'; effective_slots = 0; items = @(); reason = 'resident model guard' }
        $blockFile = Join-Path $work 'block-queue.json'
        Write-Fixture $blockFile $blockSnap
        $env:MOCK_QUEUE_JSON_FILE = $blockFile
        $env:MOCK_QUEUE_EXIT = '3'
        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Now', $fixedNow)
        Assert 'D7 QueueScript BLOCK exit 3 with valid JSON => HELD exit 0' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'HELD' -and $r.Json.queue_status -eq 'BLOCK') $r.Out

        # ====================================================================
        Write-Host 'E. bounded -Loop mode'
        $env:MOCK_QUEUE_JSON_FILE = $fixturePath
        $env:MOCK_QUEUE_EXIT = '0'
        $env:MOCK_QUEUE_TEXT = ''
        $r = Invoke-Guard @('-QueueJson', $idleJson, '-Loop', '-IntervalSec', '1', '-MaxMinutes', '1', '-Now', $fixedNow)
        Assert 'E1 loop returns immediately on IDLE_CAPACITY' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and $r.Json.loop -eq $true -and $r.Json.run -eq 1) $r.Out

        $emptySnap = New-GoSnapshot -Slots 20 -Items @()
        $emptyFile = Join-Path $work 'empty-queue.json'
        Write-Fixture $emptyFile $emptySnap
        $r = Invoke-Guard @('-QueueJson', $emptyFile, '-Loop', '-IntervalSec', '1', '-MaxMinutes', '0.005', '-Now', $fixedNow)
        Assert 'E2 loop timeout emits last verdict exit 0' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'EMPTY' -and $r.Json.exit_reason -eq 'timeout' -and $r.Json.loop -eq $true -and [int]$r.Json.run -ge 1) $r.Out

        $r = Invoke-Guard @('-QueueJson', '{broken', '-Loop', '-IntervalSec', '1', '-MaxMinutes', '5', '-Now', $fixedNow)
        Assert 'E3 loop parse error fails immediately exit 2' ($r.Exit -eq 2 -and $r.Json.verdict -eq 'ERROR' -and $r.Json.run -eq 1) $r.Out

        $seqFile = Join-Path $work 'seq.txt'
        $env:MOCK_QUEUE_JSON_FILE = $emptyFile
        $env:MOCK_QUEUE_ALT_FILE = $fixturePath
        $env:MOCK_QUEUE_ALT_AFTER = '1'
        $env:MOCK_QUEUE_SEQ_FILE = $seqFile
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-Guard @('-QueueScript', $mockQueue, '-Project', $work, '-Loop', '-IntervalSec', '1', '-MaxMinutes', '0.1', '-Now', $fixedNow)
        $sw.Stop()
        Assert 'E4 loop waits then detects IDLE_CAPACITY' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'IDLE_CAPACITY' -and $r.Json.run -eq 2 -and $r.Json.loop -eq $true) $r.Out
        Assert 'E5 loop transition bounded (~1s)' ($sw.Elapsed.TotalSeconds -lt 8 -and $sw.Elapsed.TotalSeconds -ge 0.5) ("elapsed=" + $sw.Elapsed.TotalSeconds)

        $r = Invoke-Guard @('-QueueJson', $idleJson, '-Loop', '-Once', '-IntervalSec', '1', '-MaxMinutes', '1', '-Now', $fixedNow)
        Assert 'E6 -Once overrides -Loop' ($r.Exit -eq 1 -and $r.Json.loop -eq $false -and $r.Json.run -eq 1) $r.Out
    }
    finally {
        $env:MOCK_QUEUE_LOG = $prevLog
        $env:MOCK_QUEUE_JSON_FILE = $prevJson
        $env:MOCK_QUEUE_EXIT = $prevExit
        $env:MOCK_QUEUE_TEXT = $prevText
        $env:MOCK_QUEUE_SEQ_FILE = $prevSeq
        $env:MOCK_QUEUE_ALT_FILE = $prevAlt
        $env:MOCK_QUEUE_ALT_AFTER = $prevAfter
    }

    # ========================================================================
    Write-Host 'F. MaxParallel=40 board config (slots derived from queue JSON, not hardcoded 20)'
    $ready40 = @()
    for ($i = 1; $i -le 40; $i++) {
        $ready40 += (New-ItemFixture -Id ('T40{0:d2}' -f $i) -Title ("Ready task $i") -Agent 'implementer' -Priority 5 -Issue (600 + $i) -Files @("tools/t$i.ps1"))
    }
    $snap40 = [ordered]@{
        status          = 'GO'
        gate_verdict    = 'GO'
        effective_slots = 40
        board           = [ordered]@{ inFlight = 0; maxParallel = 40; slots = 40 }
        budget          = [ordered]@{ active = 0; maxTotal = 50; slots = 50 }
        items           = @($ready40)
        dry_run         = $false
    }
    $r40 = Invoke-Guard @('-QueueJson', ($snap40 | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'F1 40-slot board queue => IDLE_CAPACITY exit 1' ($r40.Exit -eq 1 -and $r40.Json.verdict -eq 'IDLE_CAPACITY' -and $r40.Json.actionable -eq $true) $r40.Out
    Assert 'F2 effective_slots/idle_slots echo 40 from queue JSON' ($r40.Json.effective_slots -eq 40 -and $r40.Json.idle_slots -eq 40) $r40.Out
    Assert 'F3 reason names 40 free slots' (([string]$r40.Json.reason).Contains('40 free slot(s)') -and -not ([string]$r40.Json.reason).Contains('20 free slot(s)')) ([string]$r40.Json.reason)
    Assert 'F4 40-slot queue plans all 40 ready items' (@($r40.Json.task_ids).Count -eq 40 -and @($r40.Json.dispatch_plan).Count -eq 40 -and $r40.Json.ready_count -eq 40) ("ids=" + @($r40.Json.task_ids).Count)

    $snap20 = [ordered]@{
        status          = 'GO'
        gate_verdict    = 'GO'
        effective_slots = 20
        board           = [ordered]@{ inFlight = 0; maxParallel = 20; slots = 20 }
        budget          = [ordered]@{ active = 0; maxTotal = 50; slots = 50 }
        items           = @($ready40)
        dry_run         = $false
    }
    $r20 = Invoke-Guard @('-QueueJson', ($snap20 | ConvertTo-Json -Depth 20 -Compress), '-Now', $fixedNow)
    Assert 'F5 same items, 20-slot queue => effective_slots 20 (input-driven)' ($r20.Exit -eq 1 -and $r20.Json.verdict -eq 'IDLE_CAPACITY' -and $r20.Json.effective_slots -eq 20 -and $r20.Json.idle_slots -eq 20) $r20.Out
}
finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ("swarm-idle-guard tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("failed: " + ($script:Failed -join ', '))
    exit 1
}
exit 0
