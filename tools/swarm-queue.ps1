#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-inference swarm dispatch queue poller.

.DESCRIPTION
    Polls Ready tasks through the harness engine (`harness.ps1 next -Json`) and
    emits a deterministic list of dispatch-ready work items for the orchestrator.
    No model or LLM is ever invoked: all admission checks are local and
    deterministic.

    Admission respects, in order:
      - caller presence in owner.json (T1376/#1376: liveness only, never a
        whole-board exclusion - another live session, a stale entry, or a
        missing/corrupt presence registry is informational, not a refusal);
      - global pause / refusal flags reported by the harness;
      - board maxParallel and in-flight count;
      - the shared agent budget state (agent-budget.ps1 state file);
      - file-claim conflicts between in-flight and selected tasks;
      - the host-load dispatch gate (`dispatch-gate.ps1 -Json -NoRecord`);
        verdicts other than GO hold the queue.

    This helper is advisory: it never claims, starts, spawns or merges anything
    and never waits on CI merges. The orchestrator (or a zero-token scheduler)
    consumes the emitted items and remains responsible for dispatch.

    Output: deterministic compact JSON (`-Json`) or a short text summary.
    Exit codes:
      0  gate GO and the queue plan was emitted (items may be empty)
      2  HOLD (host load / host budget / no slots / overlap), or a legacy gate
         NO-OWNER / OWNER-CONFLICT verdict
      3  BLOCK (resident-model safeguard), error, or -Loop timeout

.PARAMETER Project
    Harness project root (default: current directory).

.PARAMETER HarnessDir
    Harness state directory (default: <Project>/.harness).

.PARAMETER HarnessScript
    Harness engine entry point (test seam; default: orchestration/harness/harness.ps1).

.PARAMETER GateScript
    dispatch-gate.ps1 path (test seam; default: sibling dispatch-gate.ps1).

.PARAMETER OwnerStatePath
    Owner presence registry (default: $env:HARNESS_OWNER_STATE_PATH, else .harness/owner.json).

.PARAMETER BudgetStatePath
    Agent budget state (default: $env:AGENT_BUDGET_STATE_PATH, else orchestration/state/agent-budget.json).

.PARAMETER SessionID
    Caller session identity (default: $env:OPENCODE_SESSION_ID).

.PARAMETER OwnerTtlMinutes
    Presence idle-TTL in minutes (default 3, same as the engine: a session entry
    is live while its PID is alive and its heartbeat is within this window;
    T1208/#1208). Sub-1 values are clamped to 1 with a warning (T1192/D7).

.PARAMETER MaxParallel
    Optional cap on the board maxParallel (0 = board value).

.PARAMETER MaxItems
    Optional cap on emitted items (0 = all available slots).

.PARAMETER Now
    Fixed ISO-8601 clock value for deterministic runs.

.PARAMETER Once
    Single pass (default when neither -Once nor -Loop is given).

.PARAMETER Loop
    Poll every -IntervalSec until items are ready, a hard stop verdict occurs,
    or -MaxMinutes elapses.

.PARAMETER IntervalSec
    Seconds between passes in -Loop mode (minimum 1; default 45).

.PARAMETER MaxMinutes
    Hard stop for -Loop mode (default 30; fractional values allowed).

.PARAMETER DryRun
    Evaluate and emit the plan with dry_run=true. The helper never mutates board
    state or gate state; the gate is always probed with -NoRecord.

.PARAMETER Json
    Emit compact canonical JSON instead of text.

.EXAMPLE
    pwsh tools/swarm-queue.ps1 -Project . -Once -Json

.EXAMPLE
    pwsh tools/swarm-queue.ps1 -Project . -Loop -IntervalSec 45 -MaxMinutes 30 -DryRun
#>
[CmdletBinding()]
param(
    [string]$Project = (Get-Location).Path,
    [string]$HarnessDir = '',
    [string]$HarnessScript = '',
    [string]$GateScript = '',
    [string]$OwnerStatePath = '',
    [string]$BudgetStatePath = '',
    [string]$SessionID = $(if ($env:OPENCODE_SESSION_ID) { [string]$env:OPENCODE_SESSION_ID } else { '' }),
    [int]$OwnerTtlMinutes = 3, # T1208 (#1208): engine idle-TTL default
    [int]$MaxParallel = 0,
    [int]$MaxItems = 0,
    [string]$Now = '',
    [switch]$Once,
    [switch]$Loop,
    [int]$IntervalSec = 45,
    [double]$MaxMinutes = 30,
    [switch]$DryRun,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$script:SwarmToolsDir = $PSScriptRoot

# T1396 (#1408): board .harness/tasks.json maxParallel is the single source of
# truth for the concurrency cap, resolved through the shared resolver.
$script:SwarmBoardResolver = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\board-max-parallel.ps1'
if (-not (Test-Path -LiteralPath $script:SwarmBoardResolver -PathType Leaf)) {
    throw "swarm-queue: required shared resolver not found: $script:SwarmBoardResolver"
}
. $script:SwarmBoardResolver
# T1192/D7 (#1208): clamp the idle-TTL window to >= 1 minute (the engine clamps
# identically) and warn on sub-1 input - a zero/negative window would make every
# holder look instantly stale.
if ([int]$OwnerTtlMinutes -lt 1) {
    Write-Warning "OwnerTtlMinutes=$OwnerTtlMinutes is invalid; clamped to 1 minute."
    $OwnerTtlMinutes = 1
}

function Get-SwarmRepoRoot {
    return [System.IO.Path]::GetFullPath((Join-Path $script:SwarmToolsDir '..'))
}

function ConvertTo-SwarmInstant {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime]) { return ([DateTimeOffset]$Value).ToUniversalTime() }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, [ref]$parsed)) { return $parsed.ToUniversalTime() }
    return $null
}

function Get-SwarmUtcNow {
    param([string]$FixedNow)
    if (-not [string]::IsNullOrWhiteSpace($FixedNow)) {
        $fixed = ConvertTo-SwarmInstant $FixedNow
        if ($null -eq $fixed) { throw "invalid -Now timestamp: $FixedNow" }
        return $fixed
    }
    return [DateTimeOffset]::UtcNow
}

function Format-SwarmIso {
    param([DateTimeOffset]$Instant)
    return $Instant.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'")
}

function ConvertTo-SwarmHashtable {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $Obj.Keys) { $h[$k] = ConvertTo-SwarmHashtable $Obj[$k] }
        return $h
    }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $Obj.PSObject.Properties) { $h[$p.Name] = ConvertTo-SwarmHashtable $p.Value }
        return $h
    }
    if ($Obj -is [object[]]) {
        $arr = @()
        foreach ($item in $Obj) { $arr += ,(ConvertTo-SwarmHashtable $item) }
        return ,$arr
    }
    return $Obj
}

function Get-SwarmProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function Test-SwarmPathOverlap {
    param([string]$A, [string]$B)
    $a = $A.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    $b = $B.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    if ($a.StartsWith("$b\")) { return $true }
    if ($b.StartsWith("$a\")) { return $true }
    return $false
}

function ConvertTo-SwarmStringArray {
    param($Value)
    $out = @()
    foreach ($v in @($Value)) {
        if ($null -eq $v) { continue }
        $s = [string]$v
        if ($s -ne '') { $out += $s }
    }
    return @($out)
}

function Get-SwarmOwnerLease {
    # T1376 (#1376): owner.json is a multi-session PRESENCE registry (liveness
    # only, NOT a whole-board exclusion). Another live session, a stale entry,
    # a missing registry or a corrupt registry never refuses the queue pass;
    # genuine conflicts stay enforced by the gate overlap probe and the
    # per-item board/file-conflict validation in Invoke-SwarmQueuePass.
    param(
        [string]$Path,
        [string]$CallerSessionID,
        [int]$TtlMinutes,
        [DateTimeOffset]$Now
    )
    $r = [ordered]@{
        statePath        = $Path
        exists           = $false
        live             = $false
        sessionID        = ''
        host             = ''
        pid              = 0
        heartbeatAt      = ''
        ageMinutes       = $null
        callerPresent    = $false
        liveSessionCount = 0
        corrupt          = $false
        status           = 'OK'
        reason           = ''
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $r.reason = "no presence registry at $Path (presence is informational; first guarded mutation registers the caller)"
        return $r
    }
    $r.exists = $true
    $obj = $null
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        }
    }
    catch {
        # Corrupt/unreadable presence = no live presence (never a whole-board
        # refusal); conflict enforcement stays with the gate and board checks.
        $r.corrupt = $true
        $r.reason = "presence registry unreadable/corrupt: $($_.Exception.Message) (treated as no live presence)"
        return $r
    }
    if ($null -eq $obj) {
        $r.corrupt = $true
        $r.reason = 'presence registry is empty (treated as no live presence)'
        return $r
    }

    # v2 registry carries a `sessions` map keyed by sessionID; legacy
    # top-level-only files are normalised to a single-entry map.
    $entries = @()
    $sessionsVal = Get-SwarmProp $obj 'sessions' $null
    if ($null -ne $sessionsVal) {
        foreach ($p in $sessionsVal.PSObject.Properties) {
            if ($null -eq $p.Value) { continue }
            $entries += [ordered]@{ key = [string]$p.Name; entry = $p.Value }
        }
    }
    if ($entries.Count -eq 0) {
        $legacySid = [string](Get-SwarmProp $obj 'sessionID' '')
        if (-not [string]::IsNullOrWhiteSpace($legacySid) -or ($null -ne (Get-SwarmProp $obj 'heartbeatAt' $null))) {
            $entries += [ordered]@{ key = $legacySid; entry = $obj }
        }
    }

    $liveEntries = @()
    $callerLive = $null
    $latestLive = $null
    $latestHb = $null
    foreach ($item in $entries) {
        $e = $item.entry
        $sid = [string](Get-SwarmProp $e 'sessionID' $item.key)
        if ([string]::IsNullOrWhiteSpace($sid)) { $sid = [string]$item.key }
        $hostName = [string](Get-SwarmProp $e 'host' '')
        $ownerPid = 0
        try { $ownerPid = [int](Get-SwarmProp $e 'pid' 0) } catch { $ownerPid = 0 }
        $hb = ConvertTo-SwarmInstant (Get-SwarmProp $e 'heartbeatAt' $null)
        $ageMin = $null
        if ($null -ne $hb) { $ageMin = ($Now - $hb).TotalMinutes }
        $pidAlive = $true
        if ($ownerPid -gt 0) {
            $pidAlive = $null -ne (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)
        }
        $isLive = $pidAlive -and ($null -ne $ageMin) -and ($ageMin -le [double]$TtlMinutes)
        if (-not $isLive) { continue }
        $hbIso = ''
        if ($null -ne $hb) { $hbIso = Format-SwarmIso $hb }
        $ageRounded = $null
        if ($null -ne $ageMin) { $ageRounded = [Math]::Round([double]$ageMin, 2) }
        $info = [ordered]@{
            sessionID   = $sid
            host        = $hostName
            pid         = $ownerPid
            heartbeatAt = $hbIso
            ageMinutes  = $ageRounded
        }
        $liveEntries += $info
        if ($null -eq $latestLive -or ($null -ne $hb -and ($null -eq $latestHb -or $hb -gt $latestHb))) {
            $latestLive = $info
            $latestHb = $hb
        }
        if ($null -eq $callerLive -and -not [string]::IsNullOrWhiteSpace($CallerSessionID) -and ($CallerSessionID.Trim() -eq $sid.Trim())) {
            $callerLive = $info
        }
    }

    $r.liveSessionCount = @($liveEntries).Count
    $r.live = ($r.liveSessionCount -gt 0)
    $r.callerPresent = ($null -ne $callerLive)

    # Legacy mirror fields: caller's live entry when present, else the most
    # recently heartbeated live entry, else the top-level legacy fields.
    $summary = $null
    if ($null -ne $callerLive) { $summary = $callerLive }
    elseif ($null -ne $latestLive) { $summary = $latestLive }
    if ($null -ne $summary) {
        $r.sessionID = $summary.sessionID
        $r.host = $summary.host
        $r.pid = $summary.pid
        $r.heartbeatAt = $summary.heartbeatAt
        $r.ageMinutes = $summary.ageMinutes
    }
    else {
        $r.sessionID = [string](Get-SwarmProp $obj 'sessionID' '')
        $r.host = [string](Get-SwarmProp $obj 'host' '')
        try { $r.pid = [int](Get-SwarmProp $obj 'pid' 0) } catch { $r.pid = 0 }
        $hb0 = ConvertTo-SwarmInstant (Get-SwarmProp $obj 'heartbeatAt' $null)
        if ($null -ne $hb0) {
            $r.heartbeatAt = Format-SwarmIso $hb0
            $r.ageMinutes = [Math]::Round([double](($Now - $hb0).TotalMinutes), 2)
        }
    }

    if ($r.callerPresent) {
        $r.reason = "caller present in live presence registry (sessionID='$($CallerSessionID)', liveSessionCount=$($r.liveSessionCount))"
    }
    elseif ($r.liveSessionCount -gt 0) {
        $r.reason = "presence-only: $($r.liveSessionCount) live session(s) present (caller='$CallerSessionID'); no whole-board exclusion - task/file conflicts are enforced per task and by the dispatch gate"
    }
    else {
        $r.reason = "no live presence entry (caller='$CallerSessionID'); presence is informational"
    }
    return $r
}

function Get-SwarmBudgetStatus {
    param([string]$Path, [DateTimeOffset]$Now, [int]$BoardMax = 0)
    # T1396 (#1408): the cap is the board maxParallel (supplied by the shared
    # resolver); a stored maxTotal in the budget state is never authoritative.
    $cap = if ($BoardMax -gt 0) { $BoardMax } else { [int](Get-BoardMaxParallel) }
    $r = [ordered]@{
        statePath = $Path
        exists    = $false
        corrupt   = $false
        active    = 0
        maxTotal  = $cap
        slots     = $cap
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $r }
    $r.exists = $true
    $obj = $null
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($raw)) { $obj = $raw | ConvertFrom-Json -ErrorAction Stop }
    }
    catch {
        # Fail closed: an unreadable budget state grants no slots.
        $r.corrupt = $true
        $r.slots = 0
        return $r
    }
    if ($null -eq $obj) {
        $r.corrupt = $true
        $r.slots = 0
        return $r
    }
    $slotList = @()
    $rawSlots = Get-SwarmProp $obj 'slots' $null
    if ($null -ne $rawSlots) { $slotList = @($rawSlots) }
    $active = 0
    foreach ($s in $slotList) {
        if ($null -eq $s) { continue }
        $expRaw = Get-SwarmProp $s 'lease_expires_at' $null
        if ($null -eq $expRaw) {
            # Missing expiry: count as active (fail closed).
            $active++
            continue
        }
        $exp = ConvertTo-SwarmInstant $expRaw
        if ($null -ne $exp -and $exp -lt $Now) { continue }
        $active++
    }
    $r.active = $active
    $r.maxTotal = $cap
    $r.slots = [Math]::Max(0, $cap - $active)
    return $r
}

function Invoke-SwarmProcess {
    param([string]$ScriptPath, [string[]]$ScriptArgs)
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + @($ScriptArgs)
    $lines = @()
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $psExe @allArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [ordered]@{
        exitCode = [int]$code
        text     = (@($lines) -join "`n").Trim()
        lines    = @($lines)
    }
}

function Read-SwarmHarnessNext {
    param([string]$HarnessScriptPath, [string]$ProjectPath)
    $r = [ordered]@{
        exitCode = 0
        text     = ''
        parsed   = $null
        error    = ''
    }
    if (-not (Test-Path -LiteralPath $HarnessScriptPath -PathType Leaf)) {
        $r.error = "harness script not found: $HarnessScriptPath"
        $r.exitCode = 2
        return $r
    }
    $run = Invoke-SwarmProcess -ScriptPath $HarnessScriptPath -ScriptArgs @('next', '-Project', $ProjectPath, '-Json')
    $r.exitCode = $run.exitCode
    $r.text = $run.text
    if ($run.exitCode -ne 0) {
        $r.error = "harness next failed (exit $($run.exitCode)): $($run.text)"
        return $r
    }
    try {
        $r.parsed = $run.text | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $first = $run.text.IndexOf('{')
        $last = $run.text.LastIndexOf('}')
        if ($first -ge 0 -and $last -gt $first) {
            try {
                $r.parsed = $run.text.Substring($first, $last - $first + 1) | ConvertFrom-Json -ErrorAction Stop
            }
            catch { $r.error = "harness next JSON unparseable: $($_.Exception.Message)" }
        }
        else {
            $r.error = "harness next JSON unparseable: $($_.Exception.Message)"
        }
    }
    return $r
}

function Read-SwarmBoardState {
    param([string]$HarnessDirPath)
    $p = Join-Path $HarnessDirPath 'tasks.json'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    }
    catch { return $null }
}

function Get-SwarmTaskFiles {
    param($Task)
    $files = @()
    $f = Get-SwarmProp $Task 'files' $null
    if ($null -ne $f) { $files = @(ConvertTo-SwarmStringArray $f) }
    if ($files.Count -eq 0) {
        $fc = Get-SwarmProp $Task 'file_claims' $null
        if ($null -ne $fc) { $files = @(ConvertTo-SwarmStringArray $fc) }
    }
    return @($files)
}

function Invoke-SwarmGateProbe {
    param(
        [string]$GateScriptPath,
        [string]$NowArg,
        [string]$CallerSessionID,
        [string]$OwnerStatePathResolved,
        [string]$ProjectPath = ''
    )
    $r = [ordered]@{
        verdict = 'ERROR'
        exitCode = 3
        reason = ''
        raw = ''
    }
    if (-not (Test-Path -LiteralPath $GateScriptPath -PathType Leaf)) {
        $r.reason = "dispatch gate script not found: $GateScriptPath (fail closed)"
        return $r
    }
    $gateArgs = @('-Json', '-NoRecord')
    if (-not [string]::IsNullOrWhiteSpace($NowArg)) { $gateArgs += @('-Now', $NowArg) }
    if (-not [string]::IsNullOrWhiteSpace($CallerSessionID)) { $gateArgs += @('-SessionID', $CallerSessionID) }
    # T1393/#1387: scope gate to the board being mutated (explicit -Project takes precedence).
    if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) { $gateArgs += @('-Project', $ProjectPath) }
    if (-not [string]::IsNullOrWhiteSpace($OwnerStatePathResolved)) { $gateArgs += @('-OwnerStatePath', $OwnerStatePathResolved) }
    $run = Invoke-SwarmProcess -ScriptPath $GateScriptPath -ScriptArgs $gateArgs
    $r.exitCode = $run.exitCode
    $r.raw = $run.text
    $verdict = ''
    $reason = ''
    if (-not [string]::IsNullOrWhiteSpace($run.text)) {
        try {
            $j = $run.text | ConvertFrom-Json -ErrorAction Stop
            $v = Get-SwarmProp $j 'verdict' ''
            $rs = Get-SwarmProp $j 'reason' ''
            if ($null -ne $v) { $verdict = [string]$v }
            if ($null -ne $rs) { $reason = [string]$rs }
        }
        catch {
            $first = $run.text.IndexOf('{')
            $last = $run.text.LastIndexOf('}')
            if ($first -ge 0 -and $last -gt $first) {
                try {
                    $j = $run.text.Substring($first, $last - $first + 1) | ConvertFrom-Json -ErrorAction Stop
                    $v = Get-SwarmProp $j 'verdict' ''
                    $rs = Get-SwarmProp $j 'reason' ''
                    if ($null -ne $v) { $verdict = [string]$v }
                    if ($null -ne $rs) { $reason = [string]$rs }
                }
                catch { }
            }
        }
    }
    if ($run.exitCode -eq 0) {
        if ($verdict -in @('NO-OWNER', 'OWNER-CONFLICT', 'BLOCK')) {
            $r.verdict = $verdict
        }
        else {
            $r.verdict = 'GO'
        }
    }
    elseif ($verdict -eq 'NO-OWNER' -or $verdict -eq 'OWNER-CONFLICT') {
        $r.verdict = $verdict
    }
    elseif ($verdict -eq 'BLOCK' -or $run.exitCode -eq 3) {
        $r.verdict = 'BLOCK'
    }
    else {
        $r.verdict = 'HOLD'
    }
    if ([string]::IsNullOrWhiteSpace($reason)) {
        if ($r.verdict -eq 'GO') { $reason = 'gate GO' }
        elseif ([string]::IsNullOrWhiteSpace($run.text)) { $reason = "dispatch gate exited $($run.exitCode) without output" }
        else { $reason = $run.text }
    }
    $r.reason = $reason
    return $r
}

function Invoke-SwarmQueuePass {
    param(
        [string]$ProjectPath,
        [string]$HarnessDirPath,
        [string]$HarnessScriptPath,
        [string]$GateScriptPath,
        [string]$OwnerStatePathResolved,
        [string]$BudgetStatePathResolved,
        [string]$CallerSessionID,
        [int]$OwnerTtl,
        [int]$MaxParallelCap,
        [int]$ItemCap,
        [string]$NowArg,
        [bool]$DryRunFlag
    )
    $clock = Get-SwarmUtcNow -FixedNow $NowArg
    $at = Format-SwarmIso $clock

    $out = [ordered]@{
        generated_at = $at
        project      = $ProjectPath
        dry_run      = [bool]$DryRunFlag
        status       = 'HOLD'
        gate_verdict = 'HOLD'
        gate_reason  = ''
        owner        = $null
        board        = [ordered]@{ inFlight = 0; maxParallel = 0; slots = 0 }
        budget       = $null
        effective_slots = 0
        items        = @()
        deferred     = @()
        reason       = ''
    }

    # T1376 (#1376): presence is liveness only - never an early refusal here.
    # Real conflicts surface via the gate probe (HOLD/BLOCK) and per-item
    # board/file-conflict validation below.
    $owner = Get-SwarmOwnerLease -Path $OwnerStatePathResolved -CallerSessionID $CallerSessionID -TtlMinutes $OwnerTtl -Now $clock
    $out.owner = $owner

    $next = Read-SwarmHarnessNext -HarnessScriptPath $HarnessScriptPath -ProjectPath $ProjectPath
    if ($next.exitCode -ne 0 -or $null -eq $next.parsed) {
        $out.status = 'ERROR'
        $out.gate_verdict = 'NOT-PROBED'
        $out.reason = $next.error
        return $out
    }
    $nextObj = $next.parsed

    $pausedVal = Get-SwarmProp $nextObj 'paused' $false
    $refusedVal = Get-SwarmProp $nextObj 'refused' $false
    $inFlight = 0
    try { $inFlight = [int](Get-SwarmProp $nextObj 'inFlight' 0) } catch { $inFlight = 0 }
    # T1396 (#1408): the board maxParallel comes from the shared resolver reading
    # <board>/.harness/tasks.json (single source of truth).
    $boardMax = [int](Get-BoardMaxParallel -Project $ProjectPath)
    $nextTasks = @()
    $rawTasks = Get-SwarmProp $nextObj 'tasks' $null
    if ($null -ne $rawTasks) { $nextTasks = @($rawTasks) }

    if ($pausedVal -eq $true) {
        $out.status = 'HOLD'
        $out.gate_verdict = 'NOT-PROBED'
        $out.reason = 'GLOBAL PAUSE ACTIVE'
        $out.board = [ordered]@{ inFlight = $inFlight; maxParallel = $boardMax; slots = 0 }
        return $out
    }
    if ($refusedVal -eq $true) {
        $out.status = 'HOLD'
        $out.gate_verdict = 'NOT-PROBED'
        $note = [string](Get-SwarmProp $nextObj 'note' 'dispatch refused by harness')
        $out.reason = "harness refused dispatch: $note"
        $out.board = [ordered]@{ inFlight = $inFlight; maxParallel = $boardMax; slots = 0 }
        return $out
    }

    $effectiveMax = $boardMax
    if ($MaxParallelCap -gt 0 -and ($effectiveMax -le 0 -or $MaxParallelCap -lt $effectiveMax)) {
        $effectiveMax = $MaxParallelCap
    }

    $budget = Get-SwarmBudgetStatus -Path $BudgetStatePathResolved -Now $clock -BoardMax $boardMax
    $out.budget = $budget

    $flightSlots = [Math]::Max(0, $effectiveMax - $inFlight)
    $slots = [Math]::Min($flightSlots, [int]$budget.slots)
    if ($ItemCap -gt 0) { $slots = [Math]::Min($slots, $ItemCap) }
    $out.board = [ordered]@{ inFlight = $inFlight; maxParallel = $boardMax; slots = $flightSlots }
    $out.effective_slots = $slots

    $gate = Invoke-SwarmGateProbe -GateScriptPath $GateScriptPath -NowArg $NowArg -CallerSessionID $CallerSessionID -OwnerStatePathResolved $OwnerStatePathResolved -ProjectPath $ProjectPath
    $out.gate_verdict = $gate.verdict
    $out.gate_reason = $gate.reason
    if ($gate.verdict -ne 'GO') {
        $out.status = $gate.verdict
        $out.reason = $gate.reason
        return $out
    }

    $out.status = 'GO'
    $out.reason = 'gate GO'
    if ($slots -le 0) {
        $out.reason = 'no free dispatch slots (board maxParallel / in-flight / agent budget)'
        $out.deferred = @($nextTasks | ForEach-Object { [ordered]@{ id = [string](Get-SwarmProp $_ 'id' ''); reason = 'no-slot' } })
        return $out
    }

    $board = Read-SwarmBoardState -HarnessDirPath $HarnessDirPath
    $boardById = @{}
    $inFlightFiles = @()
    if ($null -ne $board) {
        $boardTasks = @()
        $bt = Get-SwarmProp $board 'tasks' $null
        if ($null -ne $bt) { $boardTasks = @($bt) }
        foreach ($t in $boardTasks) {
            $tid = [string](Get-SwarmProp $t 'id' '')
            if ($tid -ne '') { $boardById[$tid] = $t }
            $status = [string](Get-SwarmProp $t 'status' '')
            if ($status -in @('Assigned', 'InProgress')) {
                foreach ($f in @(Get-SwarmTaskFiles $t)) { $inFlightFiles += [string]$f }
            }
        }
    }

    $items = @()
    $deferred = @()
    $selectedFiles = @()
    $seen = @{}
    foreach ($cand in $nextTasks) {
        $id = [string](Get-SwarmProp $cand 'id' '')
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        if ($items.Count -ge $slots) {
            $deferred += [ordered]@{ id = $id; reason = 'no-slot' }
            continue
        }
        $boardTask = $null
        if ($null -ne $board) {
            if (-not $boardById.ContainsKey($id)) {
                $deferred += [ordered]@{ id = $id; reason = 'task-missing-from-board' }
                continue
            }
            $boardTask = $boardById[$id]
            $bStatus = [string](Get-SwarmProp $boardTask 'status' '')
            if ($bStatus -ne 'Ready') {
                $deferred += [ordered]@{ id = $id; reason = "board-status:$bStatus" }
                continue
            }
            $deps = ConvertTo-SwarmStringArray (Get-SwarmProp $boardTask 'deps' $null)
            $depsOk = $true
            foreach ($d in $deps) {
                if (-not $boardById.ContainsKey($d)) { $depsOk = $false; break }
                if ([string](Get-SwarmProp $boardById[$d] 'status' '') -ne 'Completed') { $depsOk = $false; break }
            }
            if (-not $depsOk) {
                $deferred += [ordered]@{ id = $id; reason = 'deps-unmet' }
                continue
            }
        }
        $files = @()
        if ($null -ne $boardTask) { $files = @(Get-SwarmTaskFiles $boardTask) }
        if ($files.Count -eq 0) { $files = @(Get-SwarmTaskFiles $cand) }

        $conflicts = @()
        foreach ($f in $files) {
            foreach ($g in $inFlightFiles) {
                if (Test-SwarmPathOverlap $f $g) { $conflicts += "in-flight:$g" }
            }
            foreach ($g in $selectedFiles) {
                if (Test-SwarmPathOverlap $f $g) { $conflicts += "selected:$g" }
            }
        }
        if ($conflicts.Count -gt 0) {
            $deferred += [ordered]@{ id = $id; reason = "file-conflict:$(@($conflicts | Select-Object -Unique) -join ',')" }
            continue
        }
        foreach ($f in $files) { $selectedFiles += [string]$f }

        $source = $cand
        if ($null -ne $boardTask) { $source = $boardTask }
        $priority = 0
        try { $priority = [int](Get-SwarmProp $source 'priority' 0) } catch { $priority = 0 }
        $modelHint = [string](Get-SwarmProp $cand 'model_hint' '')
        if ([string]::IsNullOrWhiteSpace($modelHint)) { $modelHint = [string](Get-SwarmProp $boardTask 'model_hint' '') }
        $issueVal = Get-SwarmProp $source 'issue' $null
        if ($null -eq $issueVal) { $issueVal = Get-SwarmProp $cand 'issue' $null }
        $item = [ordered]@{
            id           = $id
            title        = [string](Get-SwarmProp $source 'title' '')
            agent        = [string](Get-SwarmProp $source 'agent' '')
            priority     = $priority
            status       = 'Ready'
            deps         = @(ConvertTo-SwarmStringArray (Get-SwarmProp $source 'deps' $null))
            files        = @($files)
            file_claims  = @($files)
            issue        = $issueVal
            model_hint   = $modelHint
            gate_verdict = 'GO'
        }
        $items += $item
    }

    $out.items = @($items)
    $out.deferred = @($deferred)
    return $out
}

function ConvertTo-SwarmCanonicalJson {
    param($Obj)
    $json = $Obj | ConvertTo-Json -Depth 20 -Compress
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    return $json
}

function Write-SwarmSnapshot {
    param($Snapshot, [bool]$AsJson)
    if ($AsJson) {
        Write-Output (ConvertTo-SwarmCanonicalJson $Snapshot)
        return
    }
    $itemCount = @($Snapshot.items).Count
    Write-Output ("swarm-queue: status={0} gate={1} items={2} slots={3} inFlight={4}/{5} budget={6}/{7} dry_run={8}" -f `
        $Snapshot.status, $Snapshot.gate_verdict, $itemCount, $Snapshot.effective_slots, `
        $Snapshot.board.inFlight, $Snapshot.board.maxParallel, $Snapshot.budget.active, $Snapshot.budget.maxTotal, $Snapshot.dry_run)
    if ($Snapshot.reason) { Write-Output ("  reason: " + $Snapshot.reason) }
    foreach ($it in @($Snapshot.items)) {
        Write-Output ("  {0} [{1}] p={2} {3}" -f $it.id, $it.agent, $it.priority, $it.title)
    }
    foreach ($d in @($Snapshot.deferred)) {
        Write-Output ("  deferred {0}: {1}" -f $d.id, $d.reason)
    }
}

function Get-SwarmExitCode {
    param($Snapshot)
    if ($Snapshot.status -eq 'GO') { return 0 }
    if ($Snapshot.status -eq 'HOLD' -or $Snapshot.status -eq 'NO-OWNER' -or $Snapshot.status -eq 'OWNER-CONFLICT') { return 2 }
    return 3
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $repoRoot = Get-SwarmRepoRoot
        $projectFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Project)
        if (-not (Test-Path -LiteralPath $projectFull -PathType Container)) {
            [Console]::Error.WriteLine("swarm-queue: project directory not found: $projectFull")
            exit 3
        }
        if ([string]::IsNullOrWhiteSpace($HarnessDir)) {
            $harnessDirFull = Join-Path $projectFull '.harness'
        }
        else {
            $harnessDirFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($HarnessDir)
        }

        if ([string]::IsNullOrWhiteSpace($HarnessScript)) {
            $candidate = Join-Path $repoRoot 'orchestration\harness\harness.ps1'
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                $candidate = Join-Path $repoRoot 'modules\factory-core\engine\harness.ps1'
            }
            $harnessScriptFull = $candidate
        }
        else {
            $harnessScriptFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($HarnessScript)
        }

        if ([string]::IsNullOrWhiteSpace($GateScript)) {
            $gateScriptFull = Join-Path $script:SwarmToolsDir 'dispatch-gate.ps1'
        }
        else {
            $gateScriptFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($GateScript)
        }

        $ownerPathResolved = $OwnerStatePath
        if ([string]::IsNullOrWhiteSpace($ownerPathResolved) -and -not [string]::IsNullOrWhiteSpace($env:HARNESS_OWNER_STATE_PATH)) {
            $ownerPathResolved = $env:HARNESS_OWNER_STATE_PATH
        }
        if ([string]::IsNullOrWhiteSpace($ownerPathResolved)) {
            $ownerPathResolved = Join-Path $harnessDirFull 'owner.json'
        }
        $ownerPathResolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ownerPathResolved)

        $budgetPathResolved = $BudgetStatePath
        if ([string]::IsNullOrWhiteSpace($budgetPathResolved) -and -not [string]::IsNullOrWhiteSpace($env:AGENT_BUDGET_STATE_PATH)) {
            $budgetPathResolved = $env:AGENT_BUDGET_STATE_PATH
        }
        if ([string]::IsNullOrWhiteSpace($budgetPathResolved)) {
            # T1396 (#1408): board-scoped agent-budget state path.
            $swarmBoardRoot = Resolve-BoardRoot -Project $projectFull
            $budgetBase = if ($swarmBoardRoot) { $swarmBoardRoot } else { $repoRoot }
            $budgetPathResolved = Join-Path $budgetBase 'orchestration\state\agent-budget.json'
        }
        $budgetPathResolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($budgetPathResolved)

        $loopMode = ($Loop -and -not $Once)
        $deadline = $null
        if ($loopMode) {
            $minutes = [Math]::Max(0.0005, [double]$MaxMinutes)
            $deadline = (Get-Date).AddMinutes($minutes)
        }
        $run = 0
        $last = $null
        while ($true) {
            $run++
            $snapshot = Invoke-SwarmQueuePass -ProjectPath $projectFull -HarnessDirPath $harnessDirFull `
                -HarnessScriptPath $harnessScriptFull -GateScriptPath $gateScriptFull `
                -OwnerStatePathResolved $ownerPathResolved -BudgetStatePathResolved $budgetPathResolved `
                -CallerSessionID $SessionID -OwnerTtl $OwnerTtlMinutes -MaxParallelCap $MaxParallel `
                -ItemCap $MaxItems -NowArg $Now -DryRunFlag ([bool]$DryRun)
            $last = $snapshot
            if (-not $loopMode) {
                Write-SwarmSnapshot -Snapshot $snapshot -AsJson ([bool]$Json)
                exit (Get-SwarmExitCode $snapshot)
            }
            $snapshot['run'] = $run
            if ($snapshot.status -eq 'GO' -and @($snapshot.items).Count -gt 0) {
                $snapshot['exit_reason'] = 'items-ready'
                Write-SwarmSnapshot -Snapshot $snapshot -AsJson ([bool]$Json)
                exit 0
            }
            if ($snapshot.status -in @('NO-OWNER', 'OWNER-CONFLICT', 'BLOCK', 'ERROR')) {
                $snapshot['exit_reason'] = $snapshot.status.ToLowerInvariant()
                Write-SwarmSnapshot -Snapshot $snapshot -AsJson ([bool]$Json)
                exit (Get-SwarmExitCode $snapshot)
            }
            if ($null -ne $deadline -and (Get-Date) -ge $deadline) {
                $snapshot['exit_reason'] = 'timeout'
                Write-SwarmSnapshot -Snapshot $snapshot -AsJson ([bool]$Json)
                exit 3
            }
            if (-not $Json) {
                Write-Output ("swarm-queue: run={0} status={1} gate={2} items=0 - waiting {3}s" -f $run, $snapshot.status, $snapshot.gate_verdict, [Math]::Max(1, $IntervalSec))
            }
            Start-Sleep -Seconds ([Math]::Max(1, $IntervalSec))
        }
    }
    catch {
        [Console]::Error.WriteLine("swarm-queue: $($_.Exception.Message)")
        exit 3
    }
}
