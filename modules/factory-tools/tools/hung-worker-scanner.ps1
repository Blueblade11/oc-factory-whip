#Requires -Version 5.1
<#
.SYNOPSIS
    Report-only hung-worker scanner: correlates harness board claims with the
    agent-budget ledger and journal activity to surface likely hung workers.

.DESCRIPTION
    Reads (never writes) three inputs:
      * <harness>/tasks.json                  - board claims (status, paused,
                                                claimedAt, workerPid,
                                                workerPidStart, agentSlot)
      * orchestration/state/agent-budget.json - active slots + lease expiry
      * <harness>/journal.jsonl              - last activity per task / overall

    and emits a deterministic JSON report or a human-readable summary.

    It is strictly diagnostic: it never terminates processes, never interrupts
    sessions, and never mutates the board, the budget ledger, the journal or any
    cooldown state. Findings are labelled:
      * deterministic - derived from the persisted state files only;
      * heuristic     - derived from an opt-in live process snapshot or an
                        inference over several signals.

    Signals: Assigned/InProgress claim age, paused-but-claimed holds, missing
    worker pid, expired/invalid budget leases, board<->budget slot mismatches,
    orphan/duplicate/child-parent slot defects and journal activity age.

    Optional read-only enrichment (both off by default, always labelled
    heuristic):
      * -IncludeProcessSnapshot: OS process metadata for the recorded worker pid
        (pid, start time, cpu seconds, thread count, command name only - never
        the command line / arguments).
      * -IncludeOpenCodeSessionMeta: non-secret OpenCode session_v2 metadata
        (id, parent_id, agent, model, title, time_updated, time_busy, time_idle),
        correlated only by an explicit task.sessionID. No session_message /
        session_part payload reads, no token/cost columns, no credential tables.
        Opened with sqlite URI mode=ro (never written).

    Exit codes: 0 = no findings above info, 1 = warning/critical findings,
    2 = input error (a required input is missing/corrupt; the scan still reports
    everything it could read).

.PARAMETER ProjectPath
    Project root containing .harness/. Default: current directory.

.PARAMETER HarnessDir
    Explicit .harness directory (overrides -ProjectPath for board/journal).

.PARAMETER TasksPath
    Explicit tasks.json path (fixtures/tests). Overrides -HarnessDir.

.PARAMETER JournalPath
    Explicit journal.jsonl path (fixtures/tests).

.PARAMETER BudgetPath
    Explicit agent-budget state path (fixtures/tests). Default:
    $env:AGENT_BUDGET_STATE_PATH, else <root>/orchestration/state/agent-budget.json.

.PARAMETER Now
    ISO-8601 reference time for deterministic output and ages. Default: current
    UTC time.

.PARAMETER AssignedStaleMinutes
    Age threshold for Assigned claims (default 60).

.PARAMETER InProgressStaleMinutes
    Age threshold for InProgress claims (default 180).

.PARAMETER JournalStaleMinutes
    Age threshold for "no journal activity" (default 120).

.PARAMETER IncludeProcessSnapshot
    Opt-in read-only process enrichment (pid running / start-time identity plus
    cpu seconds, thread count and command name; never command-line arguments).
    Off by default so tests and reports never depend on live PIDs.

.PARAMETER IncludeOpenCodeSessionMeta
    Opt-in read-only OpenCode session_v2 metadata enrichment (non-secret
    columns only; correlated by explicit task.sessionID; heuristic confidence).
    Off by default.

.PARAMETER SessionDbPath
    Explicit opencode.db path for session metadata (fixtures/tests). Default:
    $env:OPENCODE_SESSION_DB_PATH, else
    $env:USERPROFILE\.local\share\opencode\opencode.db.

.PARAMETER PythonPath
    Explicit python executable used for read-only sqlite3 access (fixtures /
    hosts without python on PATH). Default: python/python3 on PATH, else the
    known Basalt-Ada Python 3.12 install path.

.PARAMETER Json
    Emit the structured JSON report instead of the text summary.

.PARAMETER ReportPath
    Also write the emitted report to this file (UTF-8, no BOM). Only this
    explicit output path is ever written.

.EXAMPLE
    pwsh tools/hung-worker-scanner.ps1 -ProjectPath D:\oc-factory-whip

.EXAMPLE
    pwsh tools/hung-worker-scanner.ps1 -HarnessDir .\.harness -Json `
        -BudgetPath .\orchestration\state\agent-budget.json

.EXAMPLE
    pwsh tools/hung-worker-scanner.ps1 -TasksPath .\fixture\tasks.json `
        -JournalPath .\fixture\journal.jsonl -BudgetPath .\fixture\budget.json `
        -Now 2026-01-01T12:00:00Z -IncludeProcessSnapshot
#>
[CmdletBinding()]
param(
    [string]$ProjectPath = '.',
    [string]$HarnessDir = '',
    [string]$TasksPath = '',
    [string]$JournalPath = '',
    [string]$BudgetPath = '',
    [string]$Now = '',
    [int]$AssignedStaleMinutes = 60,
    [int]$InProgressStaleMinutes = 180,
    [int]$JournalStaleMinutes = 120,
    [switch]$IncludeProcessSnapshot,
    [switch]$IncludeOpenCodeSessionMeta,
    [string]$SessionDbPath = '',
    [string]$PythonPath = '',
    [switch]$Json,
    [string]$ReportPath = ''
)

$ErrorActionPreference = 'Stop'

# Captured at load time: functions must not rely on $PSScriptRoot of the caller.
$script:HungScannerScriptRoot = $PSScriptRoot

# ------------------------------------------------------------------ conversions

function ConvertTo-HungScannerUtcDateTime {
    # Normalises a JSON value to a UTC [datetime] (or $null).
    # PS 7 ConvertFrom-Json turns ISO strings into [datetime]; PS 5.1 keeps them
    # as strings - both shapes are handled. A zone-less value is treated as UTC
    # in both editions so the same JSON yields the same ages everywhere.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).UtcDateTime }
    if ($Value -is [DateTime]) {
        $dt = [DateTime]$Value
        if ($dt.Kind -eq [DateTimeKind]::Utc) { return $dt }
        if ($dt.Kind -eq [DateTimeKind]::Local) { return $dt.ToUniversalTime() }
        return [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc)
    }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        $dto = [DateTimeOffset]::Parse($text.Trim(),
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal)
        return $dto.UtcDateTime
    }
    catch { return $null }
}

function Format-HungScannerTime {
    param($Value)
    $dt = ConvertTo-HungScannerUtcDateTime $Value
    if ($null -eq $dt) { return $null }
    return $dt.ToString('o')
}

function ConvertFrom-HungScannerUnixMs {
    # OpenCode DB timestamps are unix epoch milliseconds; returns UTC [datetime]
    # or $null for null/zero/unparseable values. Deterministic across cultures.
    param($Value)
    if ($null -eq $Value) { return $null }
    $n = 0.0
    try { $n = [double]$Value } catch { return $null }
    if ($n -le 0) { return $null }
    $epoch = [DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', [DateTimeKind]::Utc)
    return $epoch.AddMilliseconds($n)
}

function Get-HungScannerAgeMinutes {
    param($From, $To)
    $a = ConvertTo-HungScannerUtcDateTime $From
    $b = ConvertTo-HungScannerUtcDateTime $To
    if ($null -eq $a -or $null -eq $b) { return $null }
    return ($b - $a).TotalMinutes
}

function Format-HungScannerAge {
    param($Minutes)
    if ($null -eq $Minutes) { return 'n/a' }
    $m = [double]$Minutes
    $sign = ''
    if ($m -lt 0) { $sign = '-'; $m = -$m }
    if ($m -lt 120) { return ('{0}{1:N0}m' -f $sign, $m) }
    if ($m -lt 2880) { return ('{0}{1:N1}h' -f $sign, ($m / 60.0)) }
    return ('{0}{1:N1}d' -f $sign, ($m / 1440.0))
}

function ConvertTo-HungScannerPid {
    param($Value)
    if ($null -eq $Value) { return 0 }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
        $d = [double]$Value
        if ($d -gt 0) { return [int]$d }
        return 0
    }
    $n = 0
    if ([int]::TryParse(([string]$Value).Trim(), [ref]$n) -and $n -gt 0) { return $n }
    return 0
}

function Sort-HungScannerStrings {
    # Ordinal sort so output ordering is identical on every host culture.
    param([object[]]$Values)
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($v in @($Values)) {
        if ($null -ne $v) { $list.Add([string]$v) }
    }
    $list.Sort([System.StringComparer]::Ordinal)
    # Unary comma: a single-element array must not unwrap to a scalar on return.
    return ,@($list)
}

# ------------------------------------------------------------------ readers

function Get-HungScannerRepoRoot {
    # Dual layout, same heuristic as agent-budget.ps1:
    #   live install  : <root>\tools                       -> <root>
    #   module source : <repo>\modules\factory-tools\tools -> <repo>
    $root = Split-Path -Parent $script:HungScannerScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'orchestration'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'orchestration')) { $root = $candidate }
    }
    return $root
}

function Read-HungScannerJsonFile {
    # Read-only JSON input reader. Never throws: the caller reports the error.
    param([string]$Path)
    $result = [ordered]@{
        path     = $Path
        present  = $false
        readable = $false
        error    = $null
        data     = $null
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $result.error = 'file not found'
        return $result
    }
    $result.present = $true
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ($null -eq $raw -or [string]::IsNullOrWhiteSpace($raw)) { throw 'empty file' }
        $data = $raw | ConvertFrom-Json
        if ($null -eq $data) { throw 'JSON document is null' }
        $result.data = $data
        $result.readable = $true
    }
    catch { $result.error = $_.Exception.Message }
    return $result
}

function Read-HungScannerJournal {
    # Read-only journal reader: tolerates bad lines (counted, never fatal).
    param([string]$Path)
    $result = [ordered]@{
        path           = $Path
        present        = $false
        readable       = $false
        error          = $null
        events         = 0
        bad_lines      = 0
        last_event_at  = $null
        last_event_cmd = $null
        last_event_task = $null
        per_task       = [ordered]@{}
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $result.error = 'file not found'
        return $result
    }
    $result.present = $true
    try { $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8) }
    catch {
        $result.error = $_.Exception.Message
        return $result
    }
    $result.readable = $true
    foreach ($line in $lines) {
        if (-not $line -or -not $line.Trim()) { continue }
        try { $obj = $line | ConvertFrom-Json }
        catch { $result.bad_lines++; continue }
        $at = ConvertTo-HungScannerUtcDateTime $obj.at
        if ($null -eq $at) { $result.bad_lines++; continue }
        $result.events++
        if ($null -eq $result.last_event_at -or $at -gt $result.last_event_at) {
            $result.last_event_at = $at
            $result.last_event_cmd = [string]$obj.cmd
            $result.last_event_task = [string]$obj.task
        }
        $tid = [string]$obj.task
        if ($tid) {
            if (-not $result.per_task.Contains($tid)) {
                $result.per_task[$tid] = [ordered]@{ last_at = $at; events = 1 }
            }
            else {
                $result.per_task[$tid].events = [int]$result.per_task[$tid].events + 1
                if ($at -gt $result.per_task[$tid].last_at) { $result.per_task[$tid].last_at = $at }
            }
        }
    }
    return $result
}

function Resolve-HungScannerPython {
    # Resolves the python executable used for read-only sqlite3 access.
    param([string]$Explicit = '')
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit -PathType Leaf) { return $Explicit }
        $cmd = Get-Command $Explicit -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { return $cmd.Source }
        return $null
    }
    foreach ($name in @('python', 'python3')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { return $cmd.Source }
    }
    $fallback = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe'
    if (Test-Path -LiteralPath $fallback -PathType Leaf) { return $fallback }
    return $null
}

function Read-HungScannerSessionMeta {
    # Read-only session_v2 metadata reader (opt-in). Uses python's stdlib sqlite3
    # in URI mode=ro and selects ONLY non-secret metadata columns:
    #   id, parent_id, agent, model, title, time_updated, time_busy, time_idle
    # Never reads session_message / session_part payloads, token/cost columns or
    # credential tables. Never throws and never writes the database.
    param([string]$DbPath, [string]$PythonPath = '', [AllowEmptyCollection()][object[]]$SessionIds = @())
    $result = [ordered]@{
        path     = $DbPath
        present  = $false
        readable = $false
        error    = $null
        records  = 0
        rows     = @()
    }
    if (-not $DbPath) { $result.error = 'no session database path'; return $result }
    if (-not (Test-Path -LiteralPath $DbPath -PathType Leaf)) {
        $result.error = 'file not found'
        return $result
    }
    $result.present = $true
    $py = Resolve-HungScannerPython -Explicit $PythonPath
    if (-not $py) {
        $result.error = 'python not found for read-only sqlite session metadata'
        return $result
    }
    $ids = @()
    foreach ($s in @($SessionIds)) {
        $v = [string]$s
        if ($v -and ($ids -notcontains $v)) { $ids += $v }
    }
    $tmpPy = Join-Path ([System.IO.Path]::GetTempPath()) ("hws-session-meta-" + [guid]::NewGuid().ToString('N') + '.py')
    $scriptText = @'
import json, sqlite3, sys
db = sys.argv[1]
ids = [x for x in sys.argv[2:] if x]
cols = "id, parent_id, agent, model, title, time_updated, time_busy, time_idle"
con = sqlite3.connect('file:' + db + '?mode=ro', uri=True)
try:
    if ids:
        placeholders = ','.join('?' for _ in ids)
        cur = con.execute("SELECT " + cols + " FROM session_v2 WHERE id IN (" + placeholders + ")", ids)
    else:
        cur = con.execute("SELECT " + cols + " FROM session_v2 WHERE 0")
    rows = cur.fetchall()
finally:
    con.close()
out = [{"id": r[0], "parent_id": r[1], "agent": r[2], "model": r[3], "title": r[4],
        "time_updated": r[5], "time_busy": r[6], "time_idle": r[7]} for r in rows]
print(json.dumps(out))
'@
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmpPy, $scriptText, $utf8NoBom)
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $rawOut = & $py $tmpPy $DbPath @ids 2>&1 }
        finally { $ErrorActionPreference = $prevEap }
        $exitCode = $LASTEXITCODE
        $text = ((@($rawOut) | ForEach-Object { [string]$_ }) -join "`n").Trim()
        if ($exitCode -ne 0 -or -not $text) {
            $result.error = 'session metadata read error: ' + $text
            return $result
        }
        # Assign first, then wrap: PS 5.1 emits an empty JSON array as an empty
        # object[] pipeline item, so @(pipeline) would count 1 phantom row.
        $parsedRaw = $text | ConvertFrom-Json
        $parsed = @($parsedRaw)
        $result.rows = $parsed
        $result.records = $parsed.Count
        $result.readable = $true
    }
    catch { $result.error = 'session metadata read error: ' + $_.Exception.Message }
    finally { Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue }
    return $result
}

function Get-HungScannerProcessState {
    # Read-only process snapshot (opt-in). Mirrors the engine's pid + start-time
    # identity check; never terminates or signals anything. Exposes metadata
    # only (pid, start, cpu seconds, thread count, command name); never the
    # command line / arguments (those may carry secrets).
    param([int]$ProcessId, [string]$RecordedStart)
    $state = [ordered]@{
        pid          = $ProcessId
        running      = $false
        process_name = $null
        command_name = $null
        start_time   = $null
        cpu_seconds  = $null
        threads      = $null
        identity     = 'none'
        detail       = ''
    }
    if ($ProcessId -le 0) {
        $state.detail = 'no worker pid recorded'
        return $state
    }
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $proc) {
        $state.identity = 'dead'
        $state.detail = 'process is not running'
        return $state
    }
    $state.running = $true
    $state.process_name = [string]$proc.ProcessName
    $state.command_name = [string]$proc.ProcessName
    try { $state.cpu_seconds = [math]::Round($proc.TotalProcessorTime.TotalSeconds, 2) } catch { $state.cpu_seconds = $null }
    try { $state.threads = [int]@($proc.Threads).Count } catch { $state.threads = $null }
    try { $procStart = $proc.StartTime.ToUniversalTime() }
    catch {
        $state.identity = 'unknown'
        $state.detail = 'process start time unavailable (access denied)'
        return $state
    }
    $state.start_time = $procStart.ToString('o')
    $recStart = ConvertTo-HungScannerUtcDateTime $RecordedStart
    if ($null -eq $recStart) {
        $state.identity = 'unknown'
        $state.detail = 'no recorded worker start time; pid identity unconfirmable'
        return $state
    }
    if ([Math]::Abs(($procStart - $recStart).TotalSeconds) -lt 2) {
        $state.identity = 'verified'
        $state.detail = 'pid alive and start-time identity verified'
    }
    else {
        $state.identity = 'reused'
        $state.detail = 'pid alive but start time differs from the recorded worker (pid reuse)'
    }
    return $state
}

function New-HungScannerFinding {
    param(
        [string]$Code,
        [string]$Severity,
        [string]$Confidence,
        [string]$Subject,
        [string]$Message,
        [string]$TaskId = '',
        [string]$SlotId = '',
        $Evidence = $null
    )
    $ev = [ordered]@{}
    if ($null -ne $Evidence) {
        foreach ($k in @($Evidence.Keys)) { $ev[[string]$k] = $Evidence[$k] }
    }
    return [ordered]@{
        code       = $Code
        severity   = $Severity
        confidence = $Confidence
        subject    = $Subject
        task       = $TaskId
        slot       = $SlotId
        message    = $Message
        evidence   = $ev
    }
}

# ------------------------------------------------------------------ scan

function Get-HungWorkerScan {
    param(
        [string]$HarnessDir = '',
        [string]$TasksPath = '',
        [string]$JournalPath = '',
        [string]$BudgetPath = '',
        [string]$Now = '',
        [int]$AssignedStaleMinutes = 60,
        [int]$InProgressStaleMinutes = 180,
        [int]$JournalStaleMinutes = 120,
        [switch]$IncludeProcessSnapshot,
        [switch]$IncludeOpenCodeSessionMeta,
        [string]$SessionDbPath = '',
        [string]$PythonPath = ''
    )

    $nowUtc = ConvertTo-HungScannerUtcDateTime $Now
    if ($null -eq $nowUtc) { $nowUtc = [DateTime]::UtcNow }   # T1158: tz-immune UTC fallback

    if (-not $TasksPath) {
        if (-not $HarnessDir) { $HarnessDir = Join-Path (Get-Location).Path '.harness' }
        $TasksPath = Join-Path $HarnessDir 'tasks.json'
    }
    if (-not $JournalPath) {
        if ($HarnessDir) { $JournalPath = Join-Path $HarnessDir 'journal.jsonl' }
        else { $JournalPath = Join-Path (Split-Path -Parent $TasksPath) 'journal.jsonl' }
    }
    if (-not $BudgetPath) {
        if ($env:AGENT_BUDGET_STATE_PATH) { $BudgetPath = $env:AGENT_BUDGET_STATE_PATH }
        else { $BudgetPath = Join-Path (Get-HungScannerRepoRoot) 'orchestration\state\agent-budget.json' }
    }

    # ---- read inputs (never throws; errors are reported in the report)
    $tasksFile = Read-HungScannerJsonFile -Path $TasksPath
    $boardTasks = @()
    if ($tasksFile.readable) {
        $tasksProp = $tasksFile.data.PSObject.Properties['tasks']
        if ($null -eq $tasksProp) {
            $tasksFile.readable = $false
            $tasksFile.error = "missing 'tasks' array"
        }
        else { $boardTasks = @($tasksProp.Value) }
    }

    $budgetFile = Read-HungScannerJsonFile -Path $BudgetPath
    $budgetSlots = @()
    if ($budgetFile.readable) {
        $slotsProp = $budgetFile.data.PSObject.Properties['slots']
        if ($null -eq $slotsProp) {
            $budgetFile.readable = $false
            $budgetFile.error = "missing 'slots' array"
        }
        else { $budgetSlots = @($slotsProp.Value) }
    }

    $journal = Read-HungScannerJournal -Path $JournalPath

    $findings = New-Object 'System.Collections.Generic.List[object]'

    # ---- indexes
    $taskById = [ordered]@{}
    $duplicateTaskIds = @()
    $missingTaskIds = 0
    foreach ($t in $boardTasks) {
        if ($null -eq $t) { continue }
        $id = [string]$t.id
        if (-not $id) { $missingTaskIds++; continue }
        if ($taskById.Contains($id)) { $duplicateTaskIds += $id }
        $taskById[$id] = $t
    }

    $slotById = [ordered]@{}
    $slotsByTask = [ordered]@{}
    foreach ($s in $budgetSlots) {
        if ($null -eq $s) { continue }
        $sid = [string]$s.slot_id
        if ($sid) { $slotById[$sid] = $s }
        $tid = [string]$s.task_id
        if ($tid) {
            if (-not $slotsByTask.Contains($tid)) {
                $slotsByTask[$tid] = New-Object 'System.Collections.Generic.List[object]'
            }
            $slotsByTask[$tid].Add($s)
        }
    }

    # ---- optional OpenCode session metadata (read-only, opt-in)
    $sessionMeta = [ordered]@{
        enabled       = [bool]$IncludeOpenCodeSessionMeta
        path          = $null
        present       = $false
        readable      = $false
        error         = $null
        records       = 0
        matched_tasks = 0
        by_id         = [ordered]@{}
    }
    if ($IncludeOpenCodeSessionMeta) {
        $sessionDb = ''
        if ($SessionDbPath) { $sessionDb = $SessionDbPath }
        elseif ($env:OPENCODE_SESSION_DB_PATH) { $sessionDb = [string]$env:OPENCODE_SESSION_DB_PATH }
        else { $sessionDb = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db' }
        $wantedSessions = @()
        foreach ($t in $boardTasks) {
            if ($null -eq $t) { continue }
            if (([string]$t.status) -notin @('Assigned', 'InProgress')) { continue }
            $sid0 = [string]$t.sessionID
            if ($sid0 -and ($wantedSessions -notcontains $sid0)) { $wantedSessions += $sid0 }
        }
        $sm = Read-HungScannerSessionMeta -DbPath $sessionDb -PythonPath $PythonPath -SessionIds $wantedSessions
        $sessionMeta.path = $sm.path
        $sessionMeta.present = $sm.present
        $sessionMeta.readable = $sm.readable
        $sessionMeta.error = $sm.error
        $sessionMeta.records = $sm.records
        if ($sm.readable) {
            foreach ($srow in @($sm.rows)) {
                if ($null -eq $srow) { continue }
                $rid = [string]$srow.id
                if ($rid) { $sessionMeta.by_id[$rid] = $srow }
            }
        }
    }

    # ---- board-level findings
    if ($duplicateTaskIds.Count -gt 0) {
        foreach ($dup in (Sort-HungScannerStrings @($duplicateTaskIds | Select-Object -Unique))) {
            $findings.Add((New-HungScannerFinding -Code 'board-duplicate-task-id' -Severity 'critical' `
                -Confidence 'deterministic' -Subject "board:$dup" -TaskId $dup `
                -Message "task id '$dup' appears more than once in tasks.json (claims are ambiguous)")) | Out-Null
        }
    }
    if ($missingTaskIds -gt 0) {
        $findings.Add((New-HungScannerFinding -Code 'board-task-missing-id' -Severity 'info' `
            -Confidence 'deterministic' -Subject 'board' `
            -Message "$missingTaskIds task record(s) have no id and were skipped")) | Out-Null
    }

    $knownStatuses = @('Pending', 'Ready', 'Assigned', 'InProgress', 'AwaitingVerification', 'Verified', 'Completed', 'Blocked', 'Failed', 'Paused')
    $activeCount = 0
    $pausedActiveCount = 0
    $taskRows = New-Object 'System.Collections.Generic.List[object]'

    foreach ($id in (Sort-HungScannerStrings @($taskById.Keys))) {
        $t = $taskById[$id]
        $status = [string]$t.status
        $paused = ([bool]$t.paused) -or ($status -eq 'Paused')
        $isActive = $status -in @('Assigned', 'InProgress')
        if ($isActive) {
            $activeCount++
            if ($paused) { $pausedActiveCount++ }
        }

        $claimAt = ConvertTo-HungScannerUtcDateTime $t.claimedAt
        $updatedAt = ConvertTo-HungScannerUtcDateTime $t.updatedAt
        $refAt = if ($null -ne $claimAt) { $claimAt } else { $updatedAt }
        $ageMin = Get-HungScannerAgeMinutes -From $refAt -To $nowUtc
        $pid0 = ConvertTo-HungScannerPid $t.workerPid
        $slotId = [string]$t.agentSlot
        $journalTask = $null
        if ($journal.readable -and $journal.per_task.Contains($id)) { $journalTask = $journal.per_task[$id] }
        $journalAgeMin = $null
        if ($null -ne $journalTask) { $journalAgeMin = Get-HungScannerAgeMinutes -From $journalTask.last_at -To $nowUtc }

        $row = [ordered]@{
            id                 = $id
            status             = $status
            paused             = $paused
            agent              = [string]$(if ($t.assignedAgent) { $t.assignedAgent } else { $t.agent })
            slot               = $(if ($slotId) { $slotId } else { $null })
            worker_pid         = $(if ($pid0 -gt 0) { $pid0 } else { $null })
            claimed_at         = (Format-HungScannerTime $t.claimedAt)
            age_reference      = $(if ($null -ne $claimAt) { 'claimedAt' } elseif ($null -ne $updatedAt) { 'updatedAt' } else { $null })
            age_minutes        = $(if ($null -ne $ageMin) { [math]::Round([double]$ageMin, 1) } else { $null })
            journal_last_at    = $(if ($journalTask) { Format-HungScannerTime $journalTask.last_at } else { $null })
            journal_age_minutes = $(if ($null -ne $journalAgeMin) { [math]::Round([double]$journalAgeMin, 1) } else { $null })
            suspect            = $false
            process            = $null
            session            = $null
        }
        $taskRows.Add($row) | Out-Null

        if ($status -and $status -notin $knownStatuses) {
            $findings.Add((New-HungScannerFinding -Code 'board-unknown-status' -Severity 'info' `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                -Message "task has unknown status '$status'")) | Out-Null
        }

        if (-not $isActive) { continue }

        if ($paused) {
            # Deliberate hold: visible, but excluded from hung heuristics.
            $findings.Add((New-HungScannerFinding -Code 'task-paused' -Severity 'info' `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                -Message "task is $status with a paused marker; excluded from hung age checks (deliberate hold)")) | Out-Null
            continue
        }

        $threshold = if ($status -eq 'Assigned') { $AssignedStaleMinutes } else { $InProgressStaleMinutes }

        # ---- optional OpenCode session metadata (heuristic enrichment)
        $taskSessionId = [string]$t.sessionID
        if ($IncludeOpenCodeSessionMeta -and $taskSessionId -and $sessionMeta.readable) {
            if ($sessionMeta.by_id.Contains($taskSessionId)) {
                $srow = $sessionMeta.by_id[$taskSessionId]
                $sUpd = ConvertFrom-HungScannerUnixMs $srow.time_updated
                $sBusy = ConvertFrom-HungScannerUnixMs $srow.time_busy
                $sIdle = ConvertFrom-HungScannerUnixMs $srow.time_idle
                $sState = 'unknown'
                if ($null -ne $sBusy -and ($null -eq $sIdle -or $sBusy -ge $sIdle)) { $sState = 'busy' }
                elseif ($null -ne $sIdle -and ($null -eq $sBusy -or $sIdle -gt $sBusy)) { $sState = 'idle' }
                $updAge = if ($null -ne $sUpd) { Get-HungScannerAgeMinutes -From $sUpd -To $nowUtc } else { $null }
                $busyAge = if ($null -ne $sBusy) { Get-HungScannerAgeMinutes -From $sBusy -To $nowUtc } else { $null }
                $idleAge = if ($null -ne $sIdle) { Get-HungScannerAgeMinutes -From $sIdle -To $nowUtc } else { $null }
                $row.session = [ordered]@{
                    id                 = [string]$srow.id
                    parent_id          = $(if ($srow.parent_id) { [string]$srow.parent_id } else { $null })
                    agent              = $(if ($srow.agent) { [string]$srow.agent } else { $null })
                    model              = $(if ($srow.model) { [string]$srow.model } else { $null })
                    title              = $(if ($srow.title) { [string]$srow.title } else { $null })
                    state              = $sState
                    time_updated       = (Format-HungScannerTime $sUpd)
                    time_busy          = (Format-HungScannerTime $sBusy)
                    time_idle          = (Format-HungScannerTime $sIdle)
                    update_age_minutes = $(if ($null -ne $updAge) { [math]::Round([double]$updAge, 1) } else { $null })
                    busy_age_minutes   = $(if ($null -ne $busyAge) { [math]::Round([double]$busyAge, 1) } else { $null })
                    idle_age_minutes   = $(if ($null -ne $idleAge) { [math]::Round([double]$idleAge, 1) } else { $null })
                }
                $sessionMeta.matched_tasks = [int]$sessionMeta.matched_tasks + 1
                $sEv = [ordered]@{
                    session_id         = [string]$srow.id
                    state              = $sState
                    update_age_minutes = $row.session.update_age_minutes
                    busy_age_minutes   = $row.session.busy_age_minutes
                    idle_age_minutes   = $row.session.idle_age_minutes
                }
                if ($sState -eq 'busy' -and $null -ne $updAge -and $updAge -gt $threshold) {
                    $findings.Add((New-HungScannerFinding -Code 'task-session-busy-stale' -Severity 'warning' `
                        -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                        -Message ("opencode session '{0}' is busy with no update for {1} while task is {2} (threshold {3}m)" -f [string]$srow.id, (Format-HungScannerAge $updAge), $status, $threshold) `
                        -Evidence $sEv)) | Out-Null
                }
                elseif ($sState -eq 'idle' -and $null -ne $idleAge -and $idleAge -gt $threshold) {
                    $findings.Add((New-HungScannerFinding -Code 'task-session-idle' -Severity 'warning' `
                        -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                        -Message ("opencode session '{0}' is idle for {1} while task is still {2} (threshold {3}m)" -f [string]$srow.id, (Format-HungScannerAge $idleAge), $status, $threshold) `
                        -Evidence $sEv)) | Out-Null
                }
            }
            else {
                $findings.Add((New-HungScannerFinding -Code 'task-session-missing' -Severity 'info' `
                    -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                    -Message ("task sessionID '{0}' was not found in session_v2 metadata (cannot correlate)" -f $taskSessionId) `
                    -Evidence ([ordered]@{ session_id = $taskSessionId }))) | Out-Null
            }
        }

        # ---- claim age
        if ($null -eq $refAt) {
            $findings.Add((New-HungScannerFinding -Code 'task-missing-claim-time' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                -Message "$status task has neither claimedAt nor updatedAt; age is unverifiable")) | Out-Null
        }
        elseif ($null -ne $ageMin -and $ageMin -lt 0) {
            $futureMsg = "claim reference time is $(Format-HungScannerAge (-$ageMin)) in the future (clock skew or tampered state)"
            $findings.Add((New-HungScannerFinding -Code 'task-claim-time-future' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                -Message $futureMsg)) | Out-Null
        }
        elseif ($null -ne $ageMin -and $ageMin -gt $threshold) {
            $severity = if ($ageMin -gt (2 * $threshold)) { 'critical' } else { 'warning' }
            $findings.Add((New-HungScannerFinding -Code 'task-stale-claim' -Severity $severity `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                -Message ("{0} for {1} (threshold {2}m)" -f $status, (Format-HungScannerAge $ageMin), $threshold) `
                -Evidence ([ordered]@{ status = $status; age_minutes = [math]::Round([double]$ageMin, 1); threshold_minutes = $threshold }))) | Out-Null
        }

        # ---- worker pid presence / identity
        if ($pid0 -le 0) {
            if ($null -ne $ageMin -and $ageMin -gt $threshold) {
                $findings.Add((New-HungScannerFinding -Code 'task-no-worker-pid' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                    -Message ("{0} for {1} with no workerPid recorded" -f $status, (Format-HungScannerAge $ageMin)))) | Out-Null
            }
            else {
                $findings.Add((New-HungScannerFinding -Code 'task-no-worker-pid' -Severity 'info' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                    -Message ("{0} with no workerPid recorded, but still young (held)" -f $status))) | Out-Null
            }
        }
        elseif ($IncludeProcessSnapshot) {
            $procState = Get-HungScannerProcessState -ProcessId $pid0 -RecordedStart ([string]$t.workerPidStart)
            $row.process = [ordered]@{
                pid          = $pid0
                running      = $procState.running
                command_name = $procState.command_name
                start_time   = $procState.start_time
                cpu_seconds  = $procState.cpu_seconds
                threads      = $procState.threads
                identity     = $procState.identity
            }
            $procEvidence = [ordered]@{
                pid          = $pid0
                identity     = $procState.identity
                running      = $procState.running
                process_name = $procState.process_name
                command_name = $procState.command_name
                start_time   = $procState.start_time
                cpu_seconds  = $procState.cpu_seconds
                threads      = $procState.threads
            }
            if ($procState.identity -eq 'dead') {
                $findings.Add((New-HungScannerFinding -Code 'task-worker-pid-dead' -Severity 'warning' `
                    -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                    -Message "recorded worker pid $pid0 is not running while the task is $status" -Evidence $procEvidence)) | Out-Null
            }
            elseif ($procState.identity -eq 'reused') {
                $findings.Add((New-HungScannerFinding -Code 'task-worker-pid-reused' -Severity 'critical' `
                    -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                    -Message "recorded worker pid $pid0 now belongs to a different process (pid reuse); original owner is gone" -Evidence $procEvidence)) | Out-Null
            }
            elseif ($procState.identity -eq 'unknown') {
                $findings.Add((New-HungScannerFinding -Code 'task-worker-pid-identity-unknown' -Severity 'info' `
                    -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                    -Message "worker pid $pid0 liveness/identity is indeterminate (fail-safe interpretation: unknown)" -Evidence $procEvidence)) | Out-Null
            }
            elseif ($procState.identity -eq 'verified' -and $null -ne $ageMin -and $ageMin -gt $threshold) {
                $findings.Add((New-HungScannerFinding -Code 'task-worker-alive-stale' -Severity 'warning' `
                    -Confidence 'heuristic' -Subject "task:$id" -TaskId $id `
                    -Message ("worker pid {0} is alive (identity verified) but the {1} claim is {2} old - likely hung or long-running" -f $pid0, $status, (Format-HungScannerAge $ageMin)) `
                    -Evidence $procEvidence)) | Out-Null
            }
        }

        # ---- board <-> budget slot link
        if (-not $slotId) {
            if ($slotsByTask.Contains($id)) {
                $findings.Add((New-HungScannerFinding -Code 'task-slot-unlinked' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                    -Message ("budget has {0} slot(s) for this task but the board record has no agentSlot" -f $slotsByTask[$id].Count))) | Out-Null
            }
        }
        elseif (-not $slotById.Contains($slotId)) {
            $findings.Add((New-HungScannerFinding -Code 'task-slot-missing' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "task:$id" -TaskId $id -SlotId $slotId `
                -Message "board references agentSlot '$slotId' but the budget ledger has no such slot")) | Out-Null
        }
        else {
            $linkedSlot = $slotById[$slotId]
            $linkedTask = [string]$linkedSlot.task_id
            if ($linkedTask -ne $id) {
                $findings.Add((New-HungScannerFinding -Code 'task-slot-mismatch' -Severity 'critical' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id -SlotId $slotId `
                    -Message ("board agentSlot '{0}' belongs to task '{1}', not '{2}'" -f $slotId, $linkedTask, $id) `
                    -Evidence ([ordered]@{ slot_task_id = $linkedTask; board_task_id = $id }))) | Out-Null
            }
        }

        # ---- journal activity for this task
        if ($journal.readable) {
            if ($null -eq $journalTask) {
                $findings.Add((New-HungScannerFinding -Code 'task-no-journal' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                    -Message "no journal event references this $status task")) | Out-Null
            }
            elseif ($null -ne $journalAgeMin -and $journalAgeMin -gt $JournalStaleMinutes) {
                $journalMsg = "last journal event for the task was $(Format-HungScannerAge $journalAgeMin) ago (threshold ${JournalStaleMinutes}m)"
                $findings.Add((New-HungScannerFinding -Code 'task-journal-stale' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "task:$id" -TaskId $id `
                    -Message $journalMsg)) | Out-Null
            }
        }
    }

    # ---- budget slot findings
    $expiredSlots = 0
    $orphanSlots = 0
    $slotRows = New-Object 'System.Collections.Generic.List[object]'

    foreach ($sid in (Sort-HungScannerStrings @($slotById.Keys))) {
        $s = $slotById[$sid]
        $tid = [string]$s.task_id
        $kind = [string]$s.kind
        $task = $null
        if ($tid -and $taskById.Contains($tid)) { $task = $taskById[$tid] }
        $taskActive = ($null -ne $task) -and ([string]$task.status -in @('Assigned', 'InProgress'))
        $taskHeld = $taskActive -and (([bool]$task.paused) -or ([string]$task.status -eq 'Paused'))

        $leaseAt = ConvertTo-HungScannerUtcDateTime $s.lease_expires_at
        $leaseRemainingMin = $null
        if ($null -ne $leaseAt) { $leaseRemainingMin = ($leaseAt - $nowUtc).TotalMinutes }
        $expired = ($null -ne $leaseRemainingMin) -and ($leaseRemainingMin -le 0)
        if ($expired) { $expiredSlots++ }

        $slotRows.Add([ordered]@{
            slot_id                = $sid
            kind                   = $(if ($kind) { $kind } else { $null })
            task                   = $(if ($tid) { $tid } else { $null })
            owner                  = [string]$s.owner
            parent_slot            = $(if ($s.parent_slot) { [string]$s.parent_slot } else { $null })
            acquired_at            = (Format-HungScannerTime $s.acquired_at)
            lease_expires_at       = (Format-HungScannerTime $s.lease_expires_at)
            lease_remaining_minutes = $(if ($null -ne $leaseRemainingMin) { [math]::Round([double]$leaseRemainingMin, 1) } else { $null })
            lease_expired          = $expired
            task_on_board          = ($null -ne $task)
            task_status            = $(if ($task) { [string]$task.status } else { $null })
        }) | Out-Null

        if (-not $tid) {
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-no-task' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                -Message 'budget slot has no task_id')) | Out-Null
        }
        elseif ($null -eq $task) {
            $orphanSlots++
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-orphan-task' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                -Message ("budget slot references task '{0}' which is not on the board" -f $tid) `
                -Evidence ([ordered]@{ task_id = $tid }))) | Out-Null
        }
        elseif (-not $taskActive) {
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-task-not-active' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "slot:$sid" -TaskId $tid -SlotId $sid `
                -Message ("budget slot is held for task '{0}' in status {1} (not Assigned/InProgress)" -f $tid, [string]$task.status))) | Out-Null
        }

        if ($null -eq $leaseAt) {
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-lease-invalid' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                -Message ("lease_expires_at is missing or unparseable ('{0}')" -f [string]$s.lease_expires_at))) | Out-Null
        }
        elseif ($expired) {
            $severity = if ($taskActive -and -not $taskHeld) { 'warning' } else { 'info' }
            $heldNote = if ($taskHeld) { ', task is paused/held' } else { '' }
            $leaseMsg = "lease expired $(Format-HungScannerAge (-$leaseRemainingMin)) ago (held by owner '$([string]$s.owner)'$heldNote)"
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-lease-expired' -Severity $severity `
                -Confidence 'deterministic' -Subject "slot:$sid" -TaskId $(if ($taskActive) { $tid } else { '' }) -SlotId $sid `
                -Message $leaseMsg `
                -Evidence ([ordered]@{ task_id = $tid; lease_expires_at = (Format-HungScannerTime $s.lease_expires_at) }))) | Out-Null
        }

        if ($kind -eq 'child') {
            $parentId = [string]$s.parent_slot
            if (-not $parentId) {
                $findings.Add((New-HungScannerFinding -Code 'budget-slot-parent-missing' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                    -Message 'child slot has no parent_slot')) | Out-Null
            }
            elseif (-not $slotById.Contains($parentId)) {
                $findings.Add((New-HungScannerFinding -Code 'budget-slot-parent-missing' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                    -Message ("child slot parent '{0}' is not in the budget ledger" -f $parentId))) | Out-Null
            }
            elseif ([string]$slotById[$parentId].kind -ne 'top-level') {
                $findings.Add((New-HungScannerFinding -Code 'budget-slot-parent-not-top-level' -Severity 'info' `
                    -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                    -Message ("child slot parent '{0}' is kind '{1}' (expected top-level)" -f $parentId, [string]$slotById[$parentId].kind))) | Out-Null
            }
        }
        elseif ($kind -and $kind -notin @('top-level', 'child')) {
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-kind-invalid' -Severity 'info' `
                -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                -Message ("slot kind '{0}' is not top-level/child" -f $kind))) | Out-Null
        }

        if (-not [string]$s.owner) {
            $findings.Add((New-HungScannerFinding -Code 'budget-slot-owner-missing' -Severity 'info' `
                -Confidence 'deterministic' -Subject "slot:$sid" -SlotId $sid `
                -Message 'budget slot has no owner')) | Out-Null
        }
    }

    # duplicate top-level slots per task (child slots may legitimately share a task)
    foreach ($tid in (Sort-HungScannerStrings @($slotsByTask.Keys))) {
        $top = @($slotsByTask[$tid] | Where-Object { [string]$_.kind -eq 'top-level' })
        if ($top.Count -gt 1) {
            $slotIds = @($top | ForEach-Object { [string]$_.slot_id })
            $findings.Add((New-HungScannerFinding -Code 'budget-duplicate-top-level-slot' -Severity 'warning' `
                -Confidence 'deterministic' -Subject "task:$tid" -TaskId $tid `
                -Message ("task has {0} top-level budget slots ({1})" -f $top.Count, ($slotIds -join ', ')) `
                -Evidence ([ordered]@{ slot_ids = $slotIds }))) | Out-Null
        }
    }

    # ---- journal-wide activity
    if ($journal.readable) {
        if ($null -eq $journal.last_event_at) {
            $findings.Add((New-HungScannerFinding -Code 'journal-empty' -Severity 'info' `
                -Confidence 'deterministic' -Subject 'journal' `
                -Message 'journal has no parsable events')) | Out-Null
        }
        else {
            $globalAge = Get-HungScannerAgeMinutes -From $journal.last_event_at -To $nowUtc
            if ($activeCount -gt 0 -and $null -ne $globalAge -and $globalAge -gt $JournalStaleMinutes) {
                $globalMsg = "last journal event was $(Format-HungScannerAge $globalAge) ago while $activeCount task(s) are active (threshold ${JournalStaleMinutes}m)"
                $findings.Add((New-HungScannerFinding -Code 'journal-stale-with-active-tasks' -Severity 'warning' `
                    -Confidence 'deterministic' -Subject 'journal' `
                    -Message $globalMsg)) | Out-Null
            }
            elseif ($activeCount -eq 0 -and $null -ne $globalAge -and $globalAge -gt $JournalStaleMinutes) {
                $idleMsg = "no active tasks; last journal event was $(Format-HungScannerAge $globalAge) ago"
                $findings.Add((New-HungScannerFinding -Code 'journal-idle' -Severity 'info' `
                    -Confidence 'deterministic' -Subject 'journal' `
                    -Message $idleMsg)) | Out-Null
            }
        }
    }

    # ---- input errors (fail-safe: reported, never guessed away)
    $inputErrors = @()
    if (-not $tasksFile.readable) { $inputErrors += ('tasks: ' + [string]$tasksFile.error) }
    if (-not $budgetFile.readable) { $inputErrors += ('budget: ' + [string]$budgetFile.error) }
    if (-not $journal.readable) { $inputErrors += ('journal: ' + [string]$journal.error) }
    if ($IncludeOpenCodeSessionMeta -and -not $sessionMeta.readable) {
        $inputErrors += ('session_meta: ' + [string]$sessionMeta.error)
    }

    # ---- suspect aggregation (per active board task)
    $findingsArray = $findings.ToArray()
    $taskFindingMap = [ordered]@{}
    foreach ($f in $findingsArray) {
        $tid = [string]$f.task
        if (-not $tid) { continue }
        if (-not $taskById.Contains($tid)) { continue }
        if ([string]$taskById[$tid].status -notin @('Assigned', 'InProgress')) { continue }
        if (-not $taskFindingMap.Contains($tid)) {
            $taskFindingMap[$tid] = New-Object 'System.Collections.Generic.List[object]'
        }
        $taskFindingMap[$tid].Add($f)
    }

    $strongWarnings = @(
        'task-stale-claim',
        'task-no-worker-pid',
        'budget-slot-lease-expired',
        'budget-duplicate-top-level-slot',
        'task-worker-pid-dead',
        'task-worker-pid-reused',
        'task-worker-alive-stale',
        'task-session-busy-stale',
        'task-session-idle',
        'task-slot-mismatch',
        'task-slot-missing'
    )
    $suspects = New-Object 'System.Collections.Generic.List[object]'
    foreach ($tid in (Sort-HungScannerStrings @($taskFindingMap.Keys))) {
        $fs = $taskFindingMap[$tid].ToArray()
        $warnings = @($fs | Where-Object { $_.severity -eq 'warning' })
        $criticals = @($fs | Where-Object { $_.severity -eq 'critical' })
        $strong = @($warnings | Where-Object { $strongWarnings -contains $_.code })
        if ($criticals.Count -eq 0 -and $warnings.Count -lt 2 -and $strong.Count -eq 0) { continue }

        $reasons = New-Object 'System.Collections.Generic.List[string]'
        $confidence = 'deterministic'
        foreach ($f in $fs) {
            if ($f.severity -eq 'info') { continue }
            if (-not $reasons.Contains([string]$f.code)) { $reasons.Add([string]$f.code) }
            if ($f.confidence -eq 'heuristic') { $confidence = 'heuristic' }
        }
        $reasons.Sort([System.StringComparer]::Ordinal)
        $suspects.Add([ordered]@{
            task       = $tid
            severity   = $(if ($criticals.Count -gt 0) { 'critical' } else { 'warning' })
            confidence = $confidence
            reasons    = $reasons.ToArray()
        }) | Out-Null
    }

    $suspectIds = @($suspects | ForEach-Object { $_.task })
    foreach ($row in $taskRows) {
        if ($suspectIds -contains $row.id) { $row.suspect = $true }
    }

    # ---- summary
    $severityCounts = [ordered]@{ info = 0; warning = 0; critical = 0 }
    $confidenceCounts = [ordered]@{ deterministic = 0; heuristic = 0 }
    foreach ($f in $findingsArray) {
        $severityCounts[$f.severity] = [int]$severityCounts[$f.severity] + 1
        $confidenceCounts[$f.confidence] = [int]$confidenceCounts[$f.confidence] + 1
    }
    $verdict = 'ok'
    if ($inputErrors.Count -gt 0) { $verdict = 'input-error' }
    elseif ($suspects.Count -gt 0) { $verdict = 'suspected-hung' }
    elseif ($severityCounts.warning -gt 0 -or $severityCounts.critical -gt 0) { $verdict = 'attention' }

    return [ordered]@{
        schema = 1
        tool   = 'hung-worker-scanner'
        mode   = 'report-only'
        as_of  = $nowUtc.ToString('o')
        settings = [ordered]@{
            assigned_stale_minutes    = $AssignedStaleMinutes
            in_progress_stale_minutes = $InProgressStaleMinutes
            journal_stale_minutes     = $JournalStaleMinutes
            process_snapshot          = [bool]$IncludeProcessSnapshot
            session_meta              = [bool]$IncludeOpenCodeSessionMeta
        }
        inputs = [ordered]@{
            tasks = [ordered]@{
                path     = $tasksFile.path
                present  = $tasksFile.present
                readable = $tasksFile.readable
                error    = $tasksFile.error
                records  = @($boardTasks).Count
            }
            budget = [ordered]@{
                path     = $budgetFile.path
                present  = $budgetFile.present
                readable = $budgetFile.readable
                error    = $budgetFile.error
                records  = @($budgetSlots).Count
            }
            journal = [ordered]@{
                path            = $journal.path
                present         = $journal.present
                readable        = $journal.readable
                error           = $journal.error
                events          = $journal.events
                bad_lines       = $journal.bad_lines
                last_event_at   = (Format-HungScannerTime $journal.last_event_at)
                last_event_cmd  = $journal.last_event_cmd
                last_event_task = $journal.last_event_task
            }
            session_meta = [ordered]@{
                enabled       = [bool]$IncludeOpenCodeSessionMeta
                path          = $(if ($IncludeOpenCodeSessionMeta) { $sessionMeta.path } else { $null })
                present       = [bool]$sessionMeta.present
                readable      = [bool]$sessionMeta.readable
                error         = $sessionMeta.error
                records       = [int]$sessionMeta.records
                matched_tasks = [int]$sessionMeta.matched_tasks
            }
        }
        summary = [ordered]@{
            verdict                = $verdict
            active_tasks           = $activeCount
            paused_active_tasks    = $pausedActiveCount
            budget_slots           = @($budgetSlots).Count
            expired_budget_slots   = $expiredSlots
            orphan_budget_slots    = $orphanSlots
            findings               = $findingsArray.Count
            by_severity            = $severityCounts
            by_confidence          = $confidenceCounts
            suspects               = $suspectIds
            input_errors           = @($inputErrors)
        }
        suspects    = $suspects.ToArray()
        findings    = @($findingsArray)
        tasks       = $taskRows.ToArray()
        budget_slots = $slotRows.ToArray()
        boundary = [ordered]@{
            report_only         = $true
            board_mutation      = $false
            budget_mutation     = $false
            journal_mutation    = $false
            session_interrupt   = $false
            process_termination = $false
            session_db_mutation = $false
            session_payload_read = $false
            credential_read      = $false
        }
    }
}

# ------------------------------------------------------------------ text report

function Format-HungWorkerScanReport {
    param($Report)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('# Hung worker scan (report-only)') | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add(('- as_of:   {0}' -f $Report.as_of)) | Out-Null
    $lines.Add(('- verdict: {0}' -f $Report.summary.verdict)) | Out-Null
    $lines.Add('') | Out-Null

    $lines.Add('## Inputs') | Out-Null
    foreach ($name in @('tasks', 'budget', 'journal')) {
        $i = $Report.inputs[$name]
        $state = if ($i.readable) { 'readable' } else { 'ERROR: ' + [string]$i.error }
        if ($name -eq 'tasks') {
            $lines.Add(('- tasks.json: {0} ({1} record(s), {2})' -f $i.path, $i.records, $state)) | Out-Null
        }
        elseif ($name -eq 'budget') {
            $lines.Add(('- agent-budget.json: {0} ({1} record(s), {2})' -f $i.path, $i.records, $state)) | Out-Null
        }
        else {
            $last = if ($i.last_event_at) { $i.last_event_at } else { 'n/a' }
            $lines.Add(('- journal.jsonl: {0} ({1} event(s), {2} bad line(s), last {3}, {4})' -f $i.path, $i.events, $i.bad_lines, $last, $state)) | Out-Null
        }
    }
    if ($Report.settings.session_meta) {
        $sm = $Report.inputs.session_meta
        $smState = if ($sm.readable) { 'readable' } else { 'ERROR: ' + [string]$sm.error }
        $lines.Add(('- opencode session meta: {0} ({1} record(s), {2} matched task(s), {3})' -f $sm.path, $sm.records, $sm.matched_tasks, $smState)) | Out-Null
    }
    $lines.Add('') | Out-Null

    $lines.Add('## Summary') | Out-Null
    $lines.Add(('- active tasks: {0} (paused/held: {1})' -f $Report.summary.active_tasks, $Report.summary.paused_active_tasks)) | Out-Null
    $lines.Add(('- budget slots: {0} (expired leases: {1}, orphan slots: {2})' -f $Report.summary.budget_slots, $Report.summary.expired_budget_slots, $Report.summary.orphan_budget_slots)) | Out-Null
    $lines.Add(('- findings: {0} (info={1}, warning={2}, critical={3}; deterministic={4}, heuristic={5})' -f `
        $Report.summary.findings, $Report.summary.by_severity.info, $Report.summary.by_severity.warning, $Report.summary.by_severity.critical, `
        $Report.summary.by_confidence.deterministic, $Report.summary.by_confidence.heuristic)) | Out-Null
    $suspectText = if (@($Report.summary.suspects).Count -gt 0) { @($Report.summary.suspects) -join ', ' } else { 'none' }
    $lines.Add(('- suspects: {0}' -f $suspectText)) | Out-Null
    if (@($Report.summary.input_errors).Count -gt 0) {
        foreach ($e in @($Report.summary.input_errors)) { $lines.Add(('- input error: {0}' -f $e)) | Out-Null }
    }
    $lines.Add('') | Out-Null

    if (@($Report.suspects).Count -gt 0) {
        $lines.Add('## Suspects') | Out-Null
        foreach ($s in @($Report.suspects)) {
            $lines.Add(('- {0} [{1}, {2}] reasons: {3}' -f $s.task, $s.severity, $s.confidence, (@($s.reasons) -join ', '))) | Out-Null
        }
        $lines.Add('') | Out-Null
    }

    if (@($Report.findings).Count -gt 0) {
        $lines.Add('## Findings') | Out-Null
        foreach ($f in @($Report.findings)) {
            $where = if ($f.task) { 'task ' + $f.task } elseif ($f.slot) { 'slot ' + $f.slot } else { [string]$f.subject }
            $lines.Add(('- [{0}][{1}] {2} ({3}): {4}' -f $f.severity, $f.confidence, $f.code, $where, $f.message)) | Out-Null
        }
        $lines.Add('') | Out-Null
    }

    $lines.Add('## Boundary') | Out-Null
    $lines.Add('- report-only: no board/budget/journal mutation, no session interrupt, no process termination') | Out-Null
    return ($lines -join [Environment]::NewLine)
}

# ------------------------------------------------------------------ main

if ($MyInvocation.InvocationName -ne '.') {
    $resolvedHarness = $HarnessDir
    if (-not $resolvedHarness -and $ProjectPath) { $resolvedHarness = Join-Path $ProjectPath '.harness' }

    $report = Get-HungWorkerScan `
        -HarnessDir $resolvedHarness `
        -TasksPath $TasksPath `
        -JournalPath $JournalPath `
        -BudgetPath $BudgetPath `
        -Now $Now `
        -AssignedStaleMinutes $AssignedStaleMinutes `
        -InProgressStaleMinutes $InProgressStaleMinutes `
        -JournalStaleMinutes $JournalStaleMinutes `
        -IncludeProcessSnapshot:$IncludeProcessSnapshot `
        -IncludeOpenCodeSessionMeta:$IncludeOpenCodeSessionMeta `
        -SessionDbPath $SessionDbPath `
        -PythonPath $PythonPath

    if ($Json) { $out = $report | ConvertTo-Json -Depth 12 }
    else { $out = Format-HungWorkerScanReport -Report $report }

    if ($ReportPath) {
        $fullPath = $ReportPath
        if (-not [System.IO.Path]::IsPathRooted($fullPath)) {
            $fullPath = Join-Path (Get-Location).Path $fullPath
        }
        $parent = Split-Path -Parent $fullPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($fullPath, $out, $encoding)
    }

    Write-Output $out
    if ($report.summary.verdict -eq 'input-error') { exit 2 }
    if ($report.summary.verdict -in @('suspected-hung', 'attention')) { exit 1 }
    exit 0
}
