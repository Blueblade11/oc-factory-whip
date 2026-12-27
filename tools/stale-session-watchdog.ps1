#Requires -Version 5.1
<#
.SYNOPSIS
    Stale subagent session watchdog: timeout-based stall detection, interrupt and
    fresh re-dispatch on the next worker-model-select.ps1 fallback model (T942 / #916).

.DESCRIPTION
    OpenCode exposes no session-liveness API, so a stalled subagent is detected by
    timeout: a tracked session that has not been marked complete within
    -StallTimeoutMinutes (default 10) after dispatch is considered stalled.

    Flow:
      1. register - the orchestrator records each dispatched subagent session
                    (task id, session id, model, dispatch time; optional agent/brief).
      2. complete - the orchestrator marks the session complete when the subagent
                    returns; a completed session is never treated as stalled.
      3. scan     - default action; a single pass (automation-friendly with -Once).
                    For each active session older than the stall timeout it:
                      a. marks it stalled and records 'stall-detected';
                      b. interrupts it through the running OpenCode server:
                         `opencode api post /api/session/<id>/interrupt`
                         (the CLI counterpart of tools.opencode.session.interrupt);
                      c. queries tools/worker-model-select.ps1 (read-only preview:
                         -NoRotationAdvance -SkipLocalProbe) for the next fallback
                         model, excluding every model already attempted for the task
                         (full id and base id aware; a failed model is never retried
                         in the same rotation);
                      d. emits a fresh re-dispatch directive on that next model (the
                         orchestrator's subagent tool is the only launcher) and records
                         'redispatch' in the audit log. If the selector chain is
                         exhausted the session is marked 'escalation', an
                         'escalation-required' audit line is written and the scan
                         exits 3 (ESCALATION REQUIRED).
      4. status   - read-only summary of tracked sessions.

    Durable state: orchestration/state/stale-session-watchdog.json (gitignored).
    Audit log:     orchestration/state/stale-session-watchdog-audit.jsonl (JSONL).

    -DryRun previews a scan/register/complete without writing state or the audit log
    and without invoking the interrupt endpoint.

    Exit codes:
      0 = success
      2 = usage / input error (missing parameter, corrupt state file, bad timestamp)
      3 = escalation required (one or more stalled sessions had no remaining fallback
          model in the worker-model-select.ps1 chain)
    Compatible with Windows PowerShell 5.1 and PowerShell 7; no external modules.

.PARAMETER Action
    register | complete | scan (default) | status.

.PARAMETER TaskId
    Task id the session belongs to (required for register).

.PARAMETER SessionId
    OpenCode subagent session id (required for register/complete).

.PARAMETER Model
    Model string the session was dispatched on (required for register), e.g.
    `opencode-go/hy4-flash#none`.

.PARAMETER Agent
    Optional agent name recorded for the re-dispatch directive (e.g. implementer).

.PARAMETER Brief
    Optional original brief text kept for the re-dispatch directive (default: the
    directive references the original task brief).

.PARAMETER DispatchedAt
    ISO-8601 dispatch timestamp for register (default: -Now/current UTC).

.PARAMETER StallTimeoutMinutes
    Minutes without a completion notification before a session is considered
    stalled (default 10; scan uses this threshold).

.PARAMETER Depth
    Selector depth used for the fallback chain (1 or 2, default 1). A depth
    recorded at register time is used first during scan.

.PARAMETER StatePath
    Session registry JSON path (default: orchestration/state/stale-session-watchdog.json).

.PARAMETER AuditPath
    JSONL audit log path (default: orchestration/state/stale-session-watchdog-audit.jsonl).

.PARAMETER SelectorScript
    Model selector script (default: tools/worker-model-select.ps1).

.PARAMETER OpenCodeBin
    opencode executable (test seam; default: 'opencode' on PATH).

.PARAMETER CooldownStatePath
    Optional forwarded to the selector (-CooldownStatePath).

.PARAMETER RecordPath
    Optional forwarded to the selector (-RecordPath audit trail).

.PARAMETER Now
    ISO-8601 reference time for deterministic runs (default: current UTC time).

.PARAMETER DryRun
    Preview only: no state/audit writes and no interrupt request.

.PARAMETER Json
    Emit a single machine-readable JSON document.

.PARAMETER Once
    Accepted for automation callers (scan is always a single pass).

.EXAMPLE
    pwsh tools/stale-session-watchdog.ps1 -Action register -TaskId T123 `
        -SessionId ses_abc -Model 'opencode-go/hy4-flash#none' -Agent implementer

.EXAMPLE
    pwsh tools/stale-session-watchdog.ps1 -Action scan -Once -Json

.EXAMPLE
    pwsh tools/stale-session-watchdog.ps1 -Action complete -SessionId ses_abc
#>
[CmdletBinding()]
param(
    [ValidateSet('register', 'complete', 'scan', 'status')]
    [string]$Action = 'scan',

    [string]$TaskId = '',
    [string]$SessionId = '',
    [string]$Model = '',
    [string]$Agent = '',
    [string]$Brief = '',
    [string]$DispatchedAt = '',

    [int]$StallTimeoutMinutes = 10,
    [ValidateSet(1, 2)]
    [int]$Depth = 1,

    [string]$StatePath = '',
    [string]$AuditPath = '',
    [string]$SelectorScript = '',
    [string]$OpenCodeBin = '',
    [string]$CooldownStatePath = '',
    [string]$RecordPath = '',
    [string]$Now = '',
    [switch]$DryRun,
    [switch]$Json,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
if (-not $StatePath) { $StatePath = Join-Path $repoRoot 'orchestration\state\stale-session-watchdog.json' }
if (-not $AuditPath) { $AuditPath = Join-Path $repoRoot 'orchestration\state\stale-session-watchdog-audit.jsonl' }
if (-not $SelectorScript) { $SelectorScript = Join-Path $scriptDir 'worker-model-select.ps1' }
if ($StallTimeoutMinutes -lt 1) { Write-Error '-StallTimeoutMinutes must be >= 1'; exit 2 }

# ------------------------------------------------------------------ helpers

function ConvertTo-UtcOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).UtcDateTime }
        if ($Value -is [datetime]) {
            $dt = [DateTime]$Value
            if ($dt.Kind -eq [DateTimeKind]::Utc) { return $dt }
            if ($dt.Kind -eq [DateTimeKind]::Local) { return $dt.ToUniversalTime() }
            return [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc)
        }
        $text = [string]$Value
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        $dto = [DateTimeOffset]::Parse($text.Trim(),
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal)
        return $dto.UtcDateTime
    } catch { return $null }
}

function Iso([DateTime]$d) {
    return $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Sanitize-Text {
    param([string]$Text)
    if (-not $Text) { return '' }
    $s = [string]$Text
    $s = [regex]::Replace($s, '(?i)(bearer\s+)\S+', '$1[REDACTED]')
    $s = [regex]::Replace($s, '(?i)((?:api[_-]?key|token|authorization|password)\s*[=:]\s*)\S+', '$1[REDACTED]')
    $s = $s -replace "`r?`n", ' '
    if ($s.Length -gt 300) { $s = $s.Substring(0, 300) + '...' }
    return $s.Trim()
}

function Get-BaseModel {
    param([string]$ModelId)
    if (-not $ModelId) { return '' }
    $idx = $ModelId.IndexOf('#')
    if ($idx -ge 0) { return $ModelId.Substring(0, $idx) }
    return $ModelId
}

function ConvertTo-Mutable {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-Mutable $p.Value }
        return $h
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $Value.Keys) { $h[[string]$k] = ConvertTo-Mutable $Value[$k] }
        return $h
    }
    if ($Value -is [System.Array]) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Value) { $list.Add((ConvertTo-Mutable $item)) }
        # unary comma: Windows PowerShell 5.1 unrolls single-element array returns
        return ,$list.ToArray()
    }
    return $Value
}

function Read-StateOrThrow {
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return ,$list }
    $parsed = $null
    try {
        $raw = [System.IO.File]::ReadAllText($StatePath)
        if ([string]::IsNullOrWhiteSpace($raw)) { return ,$list }
        $parsed = $raw | ConvertFrom-Json
    } catch {
        throw "state file is corrupt ($StatePath): $($_.Exception.Message)"
    }
    if ($null -ne $parsed -and $parsed.PSObject.Properties['sessions']) {
        foreach ($s in @($parsed.sessions)) {
            if ($null -eq $s) { continue }
            $m = ConvertTo-Mutable $s
            if ($m -is [System.Collections.IDictionary]) { $list.Add($m) }
        }
    }
    return ,$list
}

function Save-State {
    param($Sessions, [string]$Stamp)
    $doc = [ordered]@{
        version   = 1
        updatedAt = $Stamp
        sessions  = @($Sessions.ToArray())
    }
    $json = $doc | ConvertTo-Json -Depth 14 -Compress
    $dir = Split-Path -Parent $StatePath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$StatePath.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
    try { Move-Item -LiteralPath $tmp -Destination $StatePath -Force }
    catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}

function Find-SessionEntry {
    param($Sessions, [string]$Sid)
    foreach ($e in $Sessions) {
        if ([string]$e['sessionId'] -eq $Sid) { return $e }
    }
    return $null
}

function New-AuditEvent {
    param(
        [string]$Kind, [string]$Stamp, [string]$TaskId = '', [string]$SessionId = '',
        [string]$Model = '', [string]$NextModel = '', [string]$Reason = '', [string]$Detail = ''
    )
    $ev = [ordered]@{
        timestamp = $Stamp
        kind      = $Kind
        taskId    = $TaskId
        sessionId = $SessionId
        model     = $Model
        source    = 'stale-session-watchdog'
    }
    if ($NextModel) { $ev['nextModel'] = $NextModel }
    if ($Reason) { $ev['reason'] = $Reason }
    if ($Detail) { $ev['detail'] = $Detail }
    return $ev
}

function Write-AuditEvents {
    param($Events)
    if ($DryRun) { return }
    if ($null -eq $Events) { return }
    $arr = @()
    if ($Events -is [System.Collections.IDictionary]) {
        $arr = @($Events)
    } elseif ($Events -is [System.Collections.IEnumerable] -and -not ($Events -is [string])) {
        foreach ($item in $Events) {
            if ($null -ne $item) { $arr += $item }
        }
    } else {
        $arr = @($Events)
    }
    if ($arr.Count -eq 0) { return }
    try {
        $dir = Split-Path -Parent $AuditPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $sb = New-Object System.Text.StringBuilder
        foreach ($ev in $arr) {
            [void]$sb.Append(($ev | ConvertTo-Json -Depth 8 -Compress))
            [void]$sb.Append("`n")
        }
        [System.IO.File]::AppendAllText($AuditPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Warning "audit append failed ($AuditPath): $($_.Exception.Message)"
    }
}

function Resolve-OpenCodeBin {
    param([string]$Bin)
    $candidate = if ($Bin) { $Bin } else { 'opencode' }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-Path -LiteralPath $candidate).Path
    }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        if ($cmd.PSObject.Properties['Source'] -and $cmd.Source) { return [string]$cmd.Source }
        if ($cmd.PSObject.Properties['Path'] -and $cmd.Path) { return [string]$cmd.Path }
    }
    return $null
}

function Invoke-SessionInterrupt {
    param([string]$Bin, [string]$Sid)
    if (-not $Bin) {
        return [ordered]@{ status = 'unavailable'; exitCode = $null; detail = 'opencode CLI not found (pass -OpenCodeBin)' }
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        try {
            $out = (& $Bin api post "/api/session/$Sid/interrupt" 2>&1 | Out-String).Trim()
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
            if ($code -eq 0) {
                return [ordered]@{ status = 'ok'; exitCode = 0; detail = (Sanitize-Text $out) }
            }
            return [ordered]@{ status = 'failed'; exitCode = [int]$code; detail = (Sanitize-Text $out) }
        } catch {
            return [ordered]@{ status = 'failed'; exitCode = 1; detail = (Sanitize-Text $_.Exception.Message) }
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Get-NextFallbackModel {
    param([string]$Selector, [int]$SelDepth, [string[]]$AttemptedModels)
    $result = [ordered]@{
        nextModel  = $null
        chain      = @()
        source     = 'worker-model-select.ps1'
        exitCode   = $null
        error      = $null
    }
    $exclude = New-Object System.Collections.Generic.List[string]
    foreach ($m in $AttemptedModels) {
        if (-not $m) { continue }
        $full = [string]$m
        $base = Get-BaseModel $full
        if (-not $exclude.Contains($full)) { $exclude.Add($full) }
        if ($base -and -not $exclude.Contains($base)) { $exclude.Add($base) }
    }
    if (-not (Test-Path -LiteralPath $Selector -PathType Leaf)) {
        $result.error = "selector not found: $Selector"
        return $result
    }
    $params = @{
        Depth             = $SelDepth
        NoRotationAdvance = $true
        SkipLocalProbe    = $true
    }
    if ($exclude.Count -gt 0) { $params['ExcludeModel'] = [string[]]$exclude.ToArray() }
    if ($CooldownStatePath) { $params['CooldownStatePath'] = $CooldownStatePath }
    if ($RecordPath) { $params['RecordPath'] = $RecordPath }

    $raw = ''
    $code = $null
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        try {
            $raw = (& $Selector @params 2>&1 | Out-String)
            $code = $LASTEXITCODE
        } catch {
            $result.exitCode = 1
            $result.error = "selector invocation failed: $(Sanitize-Text $_.Exception.Message)"
            return $result
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($null -ne $code) { $result.exitCode = $code }

    $parsed = $null
    $trim = ([string]$raw).Trim()
    if ($trim) {
        try { $parsed = $trim | ConvertFrom-Json } catch {
            $start = $trim.IndexOf('{')
            $end = $trim.LastIndexOf('}')
            if ($start -ge 0 -and $end -gt $start) {
                try { $parsed = $trim.Substring($start, $end - $start + 1) | ConvertFrom-Json } catch { }
            }
        }
    }
    if ($null -eq $parsed) {
        $result.error = "selector output not parseable as JSON (exit=$code): $(Sanitize-Text $trim)"
        return $result
    }

    $chain = @()
    if ($parsed.PSObject.Properties['fallback_chain'] -and $null -ne $parsed.fallback_chain) {
        $chain = @($parsed.fallback_chain | ForEach-Object { [string]$_ } | Where-Object { $_ })
    }
    $result.chain = @($chain)
    $selected = ''
    if ($parsed.PSObject.Properties['selected_model'] -and $parsed.selected_model) {
        $selected = [string]$parsed.selected_model
    }

    # Base-id aware exclusion guard: never retry a model already attempted for the
    # task, even if the selector still emitted it (e.g. variant suffix mismatch).
    $attemptedBases = @{}
    foreach ($m in $AttemptedModels) {
        if (-not $m) { continue }
        $b = Get-BaseModel ([string]$m)
        if ($b) { $attemptedBases[$b] = $true }
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($c in (@($chain) + @($selected))) {
        if ($c -and -not $candidates.Contains([string]$c)) { $candidates.Add([string]$c) }
    }
    foreach ($c in $candidates) {
        $base = Get-BaseModel $c
        if (-not $attemptedBases.ContainsKey($base)) {
            $result.nextModel = $c
            return $result
        }
    }
    $result.error = 'worker-model-select fallback chain exhausted for attempted models: ' + ($AttemptedModels -join ', ')
    return $result
}

function Write-Result {
    param($Object, [string]$HumanText)
    if ($Json) {
        Write-Output ($Object | ConvertTo-Json -Depth 12 -Compress)
    } else {
        Write-Host $HumanText
    }
}

# ------------------------------------------------------------------ time

$nowUtc = if ($Now) { ConvertTo-UtcOrNull $Now } else { [DateTime]::UtcNow }
if ($null -eq $nowUtc) { Write-Error "invalid -Now timestamp: $Now"; exit 2 }
$stamp = Iso $nowUtc

# ------------------------------------------------------------------ actions

if ($Action -eq 'register') {
    if (-not $TaskId -or -not $SessionId) { Write-Error 'register requires -TaskId and -SessionId'; exit 2 }
    if (-not $Model) { Write-Error 'register requires -Model (the dispatched model)'; exit 2 }
    $dispatchT = if ($DispatchedAt) { ConvertTo-UtcOrNull $DispatchedAt } else { $nowUtc }
    if ($null -eq $dispatchT) { Write-Error "invalid -DispatchedAt timestamp: $DispatchedAt"; exit 2 }

    $list = $null
    try { $list = Read-StateOrThrow } catch { Write-Error $_.Exception.Message; exit 2 }

    $existing = Find-SessionEntry $list $SessionId
    if ($null -ne $existing) {
        $out = [ordered]@{
            at               = $stamp
            action           = 'register'
            dryRun           = [bool]$DryRun
            statePath        = $StatePath
            auditPath        = $AuditPath
            alreadyRegistered = $true
            session          = $existing
        }
        Write-Result $out ("[stale-session-watchdog] already registered task=$TaskId session=$SessionId model=$([string]$existing['model'])")
        exit 0
    }

    $attempted = New-Object System.Collections.Generic.List[string]
    foreach ($e in $list) {
        if ([string]$e['taskId'] -ne $TaskId) { continue }
        foreach ($m in (@([string]$e['model']) + @($e['attemptedModels'] | Where-Object { $_ }))) {
            if ($m -and -not $attempted.Contains([string]$m)) { $attempted.Add([string]$m) }
        }
    }
    if (-not $attempted.Contains($Model)) { $attempted.Add($Model) }

    $entry = [ordered]@{
        taskId          = $TaskId
        sessionId       = $SessionId
        agent           = $Agent
        model           = $Model
        brief           = $Brief
        depth           = $Depth
        dispatchedAt    = (Iso $dispatchT)
        status          = 'active'
        attemptedModels = @($attempted.ToArray())
        createdAt       = $stamp
        updatedAt       = $stamp
    }
    if (-not $DryRun) {
        $list.Add($entry)
        Save-State $list $stamp
        $events = @(New-AuditEvent -Kind 'session-registered' -Stamp $stamp -TaskId $TaskId -SessionId $SessionId -Model $Model)
        Write-AuditEvents $events
    }
    $out = [ordered]@{
        at                = $stamp
        action            = 'register'
        dryRun            = [bool]$DryRun
        statePath         = $StatePath
        auditPath         = $AuditPath
        alreadyRegistered = $false
        session           = $entry
    }
    Write-Result $out ("[stale-session-watchdog] registered task=$TaskId session=$SessionId model=$Model (stall timeout ${StallTimeoutMinutes}m)")
    exit 0
}

if ($Action -eq 'complete') {
    if (-not $SessionId) { Write-Error 'complete requires -SessionId'; exit 2 }
    $list = $null
    try { $list = Read-StateOrThrow } catch { Write-Error $_.Exception.Message; exit 2 }
    $entry = Find-SessionEntry $list $SessionId
    if ($null -eq $entry) { Write-Error "unknown session: $SessionId"; exit 2 }
    $already = ([string]$entry['status'] -eq 'completed')
    if (-not $already) {
        $entry['status'] = 'completed'
        $entry['completedAt'] = $stamp
        $entry['updatedAt'] = $stamp
        if (-not $DryRun) {
            Save-State $list $stamp
            $events = @(New-AuditEvent -Kind 'session-completed' -Stamp $stamp -TaskId ([string]$entry['taskId']) -SessionId $SessionId -Model ([string]$entry['model']))
            Write-AuditEvents $events
        }
    }
    $out = [ordered]@{
        at               = $stamp
        action           = 'complete'
        dryRun           = [bool]$DryRun
        statePath        = $StatePath
        auditPath        = $AuditPath
        alreadyCompleted = $already
        session          = $entry
    }
    Write-Result $out ("[stale-session-watchdog] completed task=$([string]$entry['taskId']) session=$SessionId")
    exit 0
}

if ($Action -eq 'status') {
    $list = $null
    try { $list = Read-StateOrThrow } catch { Write-Error $_.Exception.Message; exit 2 }
    $counts = [ordered]@{ active = 0; completed = 0; stalled = 0; redispatched = 0; escalation = 0; other = 0 }
    foreach ($e in $list) {
        $st = [string]$e['status']
        if ($counts.Contains($st)) { $counts[$st] = [int]$counts[$st] + 1 } else { $counts['other'] = [int]$counts['other'] + 1 }
    }
    $out = [ordered]@{
        at        = $stamp
        action    = 'status'
        statePath = $StatePath
        auditPath = $AuditPath
        counts    = $counts
        sessions  = @($list.ToArray())
    }
    Write-Result $out ("[stale-session-watchdog] status sessions=$($list.Count) active=$($counts['active']) completed=$($counts['completed']) stalled=$($counts['stalled']) redispatched=$($counts['redispatched']) escalation=$($counts['escalation'])")
    exit 0
}

# ---- scan ----
$list = $null
try { $list = Read-StateOrThrow } catch { Write-Error $_.Exception.Message; exit 2 }

$events = New-Object System.Collections.Generic.List[object]
$stalledOut = New-Object System.Collections.Generic.List[object]
$redispatches = New-Object System.Collections.Generic.List[object]
$escalations = New-Object System.Collections.Generic.List[object]
$inspected = 0
$activeCount = 0
$stateChanged = $false
$script:ResolvedBin = $null
$script:ResolvedBinDone = $false

foreach ($e in $list) {
    if ([string]$e['status'] -ne 'active') { continue }
    $inspected++
    $taskId = [string]$e['taskId']
    $sid = [string]$e['sessionId']
    $model = [string]$e['model']
    $dt = ConvertTo-UtcOrNull $e['dispatchedAt']
    if ($null -eq $dt) {
        $stateChanged = $true
        $e['status'] = 'error'
        $e['error'] = 'invalid dispatchedAt timestamp'
        $e['updatedAt'] = $stamp
        if (-not $DryRun) {
            $events.Add((New-AuditEvent -Kind 'invalid-session' -Stamp $stamp -TaskId $taskId -SessionId $sid -Model $model -Reason 'invalid-dispatched-at'))
        }
        continue
    }
    $ageMin = ($nowUtc - $dt).TotalMinutes
    if ($ageMin -lt $StallTimeoutMinutes) { $activeCount++; continue }

    # --- stalled: build attempted-model union for the task ---
    $attempted = New-Object System.Collections.Generic.List[string]
    foreach ($other in $list) {
        if ([string]$other['taskId'] -ne $taskId) { continue }
        $vals = @([string]$other['model'])
        if ($other['attemptedModels']) { $vals += @($other['attemptedModels']) }
        foreach ($m in $vals) {
            if ($m -and -not $attempted.Contains([string]$m)) { $attempted.Add([string]$m) }
        }
    }
    if ($model -and -not $attempted.Contains($model)) { $attempted.Add($model) }

    # --- interrupt through the running OpenCode server ---
    if ($DryRun) {
        $interrupt = [ordered]@{ status = 'dry-run'; exitCode = $null; detail = '' }
    } else {
        if (-not $script:ResolvedBinDone) {
            $script:ResolvedBin = Resolve-OpenCodeBin $OpenCodeBin
            $script:ResolvedBinDone = $true
        }
        $interrupt = Invoke-SessionInterrupt -Bin $script:ResolvedBin -Sid $sid
    }

    # --- next fallback model from worker-model-select.ps1 ---
    $stateChanged = $true
    $entryDepth = $Depth
    if ($e['depth']) {
        try { $entryDepth = [int]$e['depth'] } catch { $entryDepth = $Depth }
    }
    $sel = Get-NextFallbackModel -Selector $SelectorScript -SelDepth $entryDepth -AttemptedModels ([string[]]$attempted.ToArray())
    $nextModel = $sel.nextModel

    $directiveText = ''
    $directive = $null
    $escalation = $null
    if ($nextModel) {
        $agentDisplay = if ($Agent) { $Agent } elseif ($e['agent']) { [string]$e['agent'] } else { '<agent>' }
        $directiveText = "subagent(agent='$agentDisplay', model='$nextModel', brief='<original brief for $taskId>')"
        $directive = [ordered]@{
            taskId          = $taskId
            agent           = $agentDisplay
            model           = $nextModel
            priorSessionId  = $sid
            priorModel      = $model
            reason          = 'stall-timeout'
            timeoutMinutes  = $StallTimeoutMinutes
            ageMinutes      = [Math]::Round($ageMin, 2)
            at              = $stamp
            chainSource     = $sel.source
            fallbackChain   = @($sel.chain)
            brief           = [string]$e['brief']
            directive       = $directiveText
            freshSession    = $true
        }
        $redispatches.Add($directive)
    } else {
        $escDetail = if ($sel.error) { [string]$sel.error } else { 'fallback chain exhausted' }
        $escalation = [ordered]@{
            taskId          = $taskId
            sessionId       = $sid
            model           = $model
            attemptedModels = @($attempted.ToArray())
            reason          = 'fallback-chain-exhausted'
            detail          = $escDetail
            at              = $stamp
            chainSource     = $sel.source
        }
        $escalations.Add($escalation)
    }

    $plannedStatus = if ($nextModel) { 'redispatched' } else { 'escalation' }
    $reportItem = [ordered]@{
        taskId          = $taskId
        sessionId       = $sid
        model           = $model
        ageMinutes      = [Math]::Round($ageMin, 2)
        timeoutMinutes  = $StallTimeoutMinutes
        stalledAt       = $stamp
        interrupt       = $interrupt
        interruptDirective = [ordered]@{
            tool      = 'tools.opencode.session.interrupt'
            sessionID = $sid
        }
        attemptedModels = @($attempted.ToArray())
        nextModel       = $nextModel
        fallbackChain   = @($sel.chain)
        chainSource     = $sel.source
        status          = $plannedStatus
        directive       = $directive
        escalation      = $escalation
    }
    $stalledOut.Add($reportItem)

    if (-not $DryRun) {
        $events.Add((New-AuditEvent -Kind 'stall-detected' -Stamp $stamp -TaskId $taskId -SessionId $sid -Model $model -Reason 'no-completion-timeout' -Detail ("ageMinutes=" + [Math]::Round($ageMin, 2))))
        $evInt = New-AuditEvent -Kind 'session-interrupt' -Stamp $stamp -TaskId $taskId -SessionId $sid -Model $model
        $evInt['tool'] = 'tools.opencode.session.interrupt'
        $evInt['endpoint'] = "/api/session/$sid/interrupt"
        $evInt['status'] = [string]$interrupt.status
        if ($null -ne $interrupt.exitCode) { $evInt['exitCode'] = $interrupt.exitCode }
        if ($interrupt.detail) { $evInt['detail'] = [string]$interrupt.detail }
        $events.Add($evInt)
        if ($nextModel) {
            $evRe = New-AuditEvent -Kind 'redispatch' -Stamp $stamp -TaskId $taskId -SessionId $sid -Model $model -NextModel $nextModel -Reason 'stall-timeout' -Detail $directiveText
            $evRe['priorSessionId'] = $sid
            $evRe['freshSession'] = $true
            $evRe['chainSource'] = $sel.source
            $events.Add($evRe)
        } else {
            $evEsc = New-AuditEvent -Kind 'escalation-required' -Stamp $stamp -TaskId $taskId -SessionId $sid -Model $model -Reason 'fallback-chain-exhausted' -Detail $escDetail
            $evEsc['attemptedModels'] = @($attempted.ToArray())
            $events.Add($evEsc)
        }

        $e['status'] = $plannedStatus
        $e['stalledAt'] = $stamp
        $e['handledAt'] = $stamp
        $e['updatedAt'] = $stamp
        $e['interrupt'] = $interrupt
        $e['attemptedModels'] = @($attempted.ToArray())
        if ($nextModel) {
            $e['nextModel'] = $nextModel
            $e['fallbackChain'] = @($sel.chain)
            $e['chainSource'] = $sel.source
            $e['redispatch'] = $directive
        } else {
            $e['nextModel'] = $null
            $e['escalation'] = $escalation
            $e['selectorError'] = $escDetail
        }
    }
}

if (-not $DryRun -and $stateChanged) {
    Save-State $list $stamp
    Write-AuditEvents $events
}

$summary = [ordered]@{
    inspected   = $inspected
    active      = $activeCount
    stalled     = $stalledOut.Count
    redispatched = $redispatches.Count
    escalations = $escalations.Count
}
$out = [ordered]@{
    at                 = $stamp
    action             = 'scan'
    dryRun             = [bool]$DryRun
    stallTimeoutMinutes = $StallTimeoutMinutes
    statePath          = $StatePath
    auditPath          = $AuditPath
    inspected          = $inspected
    active             = $activeCount
    stalled            = @($stalledOut.ToArray())
    redispatches       = @($redispatches.ToArray())
    escalations        = @($escalations.ToArray())
    summary            = $summary
}

if ($Json) {
    Write-Output ($out | ConvertTo-Json -Depth 12 -Compress)
} else {
    Write-Host ("[stale-session-watchdog] scan inspected={0} active={1} stalled={2} redispatches={3} escalations={4} (timeout={5}m{6})" -f $inspected, $activeCount, $stalledOut.Count, $redispatches.Count, $escalations.Count, $StallTimeoutMinutes, $(if ($DryRun) { ', dry-run' } else { '' }))
    foreach ($r in $stalledOut) {
        if ($r['nextModel']) {
            Write-Host ("[stale-session-watchdog] stall task={0} session={1} model={2} age={3}m interrupt={4} -> redispatch model={5}" -f $r['taskId'], $r['sessionId'], $r['model'], $r['ageMinutes'], [string]$r['interrupt'].status, $r['nextModel'])
        } else {
            Write-Host ("[stale-session-watchdog] stall task={0} session={1} model={2} age={3}m interrupt={4} -> ESCALATION REQUIRED (fallback chain exhausted)" -f $r['taskId'], $r['sessionId'], $r['model'], $r['ageMinutes'], [string]$r['interrupt'].status)
        }
    }
}

if ($escalations.Count -gt 0) { exit 3 }
exit 0
