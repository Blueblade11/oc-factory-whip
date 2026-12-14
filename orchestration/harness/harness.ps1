# harness.ps1 — OpenCode project execution harness: task board engine.
#
# Deterministic state machine for autonomous project execution:
#   statuses: Pending -> Ready -> Assigned -> InProgress -> AwaitingVerification
#             -> Verified -> Completed, with Blocked / Failed side states.
#   Enforces: dependency graph, file-claim conflict control, verification
#             gating (no completion without evidence), retry escalation.
#
# State lives in <project>\.harness\ (tasks.json + journal.jsonl + evidence\),
# so work survives session restarts and context compaction.
#
# Usage: pwsh harness.ps1 <command> [args]   (see `help` / harness README.md)

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',

    [string]$Project = (Get-Location).Path,
    [string]$Id,
    [string]$Title,
    [string]$Desc,
    [string]$Outcome,
    [string]$Accept,
    [string]$Agent,
    [string]$Deps,          # comma-separated task ids
    [int]$Priority = 5,
    [int]$WorkerPid = 0,      # worker process id recorded at claim (0 = not recorded)
    [int]$ThresholdMinutes = 120,  # stale threshold for reap when no pid recorded
    [string]$HealthUrl,            # inference-service URL probed for dispatch admission (opt-in)
    [int]$HealthTtlSec = 300,      # probe result cache lifetime
    [switch]$HealthFailOpen,       # dispatch anyway when the probe says unreachable
    [string]$Files,         # comma-separated project-relative paths
    [string]$Verify,        # comma-separated stage numbers, default 1,2,3,4,5,6
    [int]$MaxParallel = 3,
    [int]$Count = 0,
    [string]$Status,
    [int]$Stage = 0,
    [string]$Result,        # pass | fail | skip
    [string]$Note,
    [string]$Reason,
    [string]$Kind,           # failure kind annotation: transient | permanent (optional)
    [string]$Evidence,
    [switch]$Force,
    [switch]$Register,      # C002: add this project to the central engine registry
    [string]$Registry,      # C002: registry path override (default: <engine>/../state/projects.json)
    [switch]$Json,
    [switch]$Paused,
    [string]$Objective,
    # FR-10 handoff contract (impl-done) + verifier identity (verify)
    [string]$Commands,
    [string]$Tests,
    [string]$Failures,
    [string]$Assumptions,
    [string]$VerifyNeeds,
    [string]$By,
    # FR-09 telemetry (complete/verify tokens, event verb)
    [string]$Tokens,
    [string]$Usage,
    [string]$Type,
    [string]$Detail
)

$ErrorActionPreference = 'Stop'
$script:HarnessVersion = 1        # state-schema version (tasks.json `version`; bumped only by migrations)
$script:EngineVersion = '2.1.0'   # engine version (C001): 2.x = hardening era (lock/pause/checkpoint/telemetry)

# ---------------------------------------------------------------- utilities

function Resolve-HarnessDir {
    param([string]$ProjectPath)
    if (-not (Test-Path $ProjectPath)) { throw "Project path not found: $ProjectPath" }
    $item = Get-Item $ProjectPath
    if (-not $item.PSIsContainer) { throw "Project path is not a directory: $ProjectPath" }
    return (Join-Path $item.FullName '.harness')
}

function Get-StatePath { param([string]$HarnessDir) Join-Path $HarnessDir 'tasks.json' }
function Get-JournalPath { param([string]$HarnessDir) Join-Path $HarnessDir 'journal.jsonl' }

function Convert-JsonToHashtable {
    # PS 5.1 fallback: ConvertFrom-Json -AsHashtable does not exist before PS 6.
    # Recursively converts PSCustomObject / Object[] into mutable hashtables so
    # the engine's mutation code behaves identically on both editions.
    # PS 7+ never calls this (Read-State uses -AsHashtable there).
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($prop in $Obj.PSObject.Properties) { $h[$prop.Name] = Convert-JsonToHashtable $prop.Value }
        return $h
    }
    if ($Obj -is [object[]]) {
        $arr = @()
        foreach ($item in $Obj) { $arr += ,(Convert-JsonToHashtable $item) }
        return ,$arr
    }
    return $Obj
}

function Read-State {
    param([string]$HarnessDir)
    $p = Get-StatePath $HarnessDir
    if (-not (Test-Path $p)) { throw "Harness not initialized in '$HarnessDir'. Run: harness.ps1 init -Project <path>" }
    $raw = Get-Content $p -Raw -Encoding UTF8
    # -AsHashtable: mutable plain hashtables (PSCustomObject from ConvertFrom-Json
    # rejects new property assignment; the engine mutates task records heavily).
    $s = $null
    try {
        if ($PSVersionTable.PSVersion.Major -ge 6) { $s = ($raw | ConvertFrom-Json -AsHashtable) }
        else { $s = (Convert-JsonToHashtable ($raw | ConvertFrom-Json)) }
    }
    catch {
        throw "State file corrupted at '$p': $($_.Exception.Message). Restore from backup, or re-init with -Force (state is rebuilt from journal evidence)."
    }
    # C001 (audit F4 fix): the state-schema version is written but was never validated.
    # A board written by a NEWER engine must not be silently read/written by an OLDER one.
    $sv = 0
    if ($s.version -and [int]::TryParse("$($s.version)", [ref]$sv) -and $sv -gt [int]$script:HarnessVersion) {
        throw "State schema v$sv is NEWER than engine-supported v$($script:HarnessVersion): this engine is too old for this board. Upgrade the engine (newer checkout); breaking schema changes require migration. Refusing to read/write."
    }
    return $s
}

function Write-State {
    param($State, [string]$HarnessDir)
    $State.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    $json = $State | ConvertTo-Json -Depth 25
    $final = Get-StatePath $HarnessDir
    # Atomic write: serialize to a temp file, then rename over the target.
    # Closes the partial-write window (a crash mid-Set-Content can no longer
    # leave a truncated tasks.json behind). Same-volume rename is atomic on NTFS.
    $tmp = "$final.tmp-$PID"
    Set-Content -Path $tmp -Value $json -Encoding utf8
    try {
        Move-Item -Path $tmp -Destination $final -Force
    }
    catch {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        throw "Atomic state write failed for '$final': $($_.Exception.Message)"
    }
}

function Write-Journal {
    param([string]$HarnessDir, [string]$Cmd, [string]$TaskId, [string]$Detail)
    $entry = [ordered]@{
        at   = (Get-Date).ToUniversalTime().ToString('o')
        cmd  = $Cmd
        task = $TaskId
        detail = $Detail
    }
    Add-Content -Path (Get-JournalPath $HarnessDir) -Value ($entry | ConvertTo-Json -Compress -Depth 5) -Encoding utf8
}

# ---------------------------------------------------------------- single-writer lock
# D1 fix (audit 2026-12-14): every command mutates via whole-file read-modify-write,
# so concurrent processes could silently lose claims/adds (last-writer-wins). An
# exclusive OS lock (FileShare.None) around the whole command serialises writers.
# Same-process re-entry never happens (the dispatcher takes it exactly once).

$script:LockStream = $null

function Enter-HarnessLock {
    param([string]$HarnessDir, [int]$TimeoutSec = 10)
    $lockPath = Join-Path $HarnessDir 'state.lock'
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $script:LockStream = [System.IO.File]::Open($lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
            return
        }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) {
                throw "Harness state is locked by another command (waited ${TimeoutSec}s): $lockPath. A writer is active; retry shortly. Do not delete the lock file while any command may be running."
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Release-HarnessLock {
    if ($script:LockStream) {
        try { $script:LockStream.Dispose() } catch { }
        $script:LockStream = $null
    }
}

function Remove-OrphanTmpState {
    # F1 residual: tasks.json.tmp-* orphans from crashed writes are never GC'd.
    # Remove only stale ones (>1h) so a live writer's tmp is never touched.
    param([string]$HarnessDir)
    $final = Get-StatePath $HarnessDir
    $dir = Split-Path $final -Parent
    $prefix = [System.IO.Path]::GetFileName($final) + '.tmp-*'
    Get-ChildItem -Path $dir -Filter $prefix -ErrorAction SilentlyContinue |
        Where-Object { ((Get-Date) - $_.LastWriteTime).TotalHours -ge 1 } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Find-Task {
    param($State, [string]$TaskId)
    if (-not $TaskId) { throw 'Missing -Id' }
    $t = $State.tasks | Where-Object { $_.id -eq $TaskId }
    if (-not $t) { throw "Task not found: $TaskId" }
    return $t
}

function Test-PathOverlap {
    # True when two claimed paths are equal or one lies inside the other's directory.
    param([string]$A, [string]$B)
    $a = $A.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    $b = $B.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    if ($a.StartsWith("$b\")) { return $true }
    if ($b.StartsWith("$a\")) { return $true }
    return $false
}

function Get-InFlightTasks {
    param($State)
    return @($State.tasks | Where-Object { $_.status -in @('Assigned', 'InProgress') })
}

function Test-FileConflict {
    param($State, $Task)
    $conflicts = @()
    foreach ($other in (Get-InFlightTasks $State)) {
        if ($other.id -eq $Task.id) { continue }
        foreach ($f in @($Task.files)) {
            foreach ($g in @($other.files)) {
                if (Test-PathOverlap $f $g) { $conflicts += "$($other.id):$g" }
            }
        }
    }
    return @($conflicts | Select-Object -Unique)
}

function Sync-Statuses {
    # Promote Pending -> Ready when all dependencies are Completed.
    param($State, [string]$HarnessDir)
    $changed = $false
    foreach ($t in $State.tasks) {
        if ($t.status -ne 'Pending') { continue }
        $depsOk = $true
        foreach ($d in @($t.deps)) {
            $dep = $State.tasks | Where-Object { $_.id -eq $d }
            if (-not $dep -or $dep.status -ne 'Completed') { $depsOk = $false; break }
        }
        if ($depsOk) { $t.status = 'Ready'; $changed = $true }
    }
    if ($changed) { Write-State $State $HarnessDir }
    return $changed
}

function Set-TaskStatus {
    param($State, $Task, [string]$NewStatus, [string]$HarnessDir, [string]$Cmd, [string]$Detail)
    $Task.status = $NewStatus
    $Task.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    Write-State $State $HarnessDir
    Write-Journal $HarnessDir $Cmd $Task.id $Detail
}

# ---------------------------------------------------------------- commands

function Init-Harness {
    param([string]$ProjectPath, [int]$MaxParallel)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if ((Test-Path (Get-StatePath $harnessDir)) -and -not $Force) {
        throw "Harness already initialized at $harnessDir (use -Force to re-init state, templates are preserved)."
    }
    New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $harnessDir 'evidence') | Out-Null

    $templateDir = Join-Path $PSScriptRoot 'templates'
    $projectRoot = (Get-Item $ProjectPath).FullName

    # Seed agent-owned docs only when missing (never clobber authored content).
    foreach ($name in @('PROJECT.md', 'DECISIONS.md', 'TEST_RESULTS.md', 'CHANGELOG.md')) {
        $dest = Join-Path $projectRoot ".harness\$name"
        $src = Join-Path $templateDir $name
        if (-not (Test-Path $dest) -and (Test-Path $src)) { Copy-Item $src $dest }
    }

    if (-not (Test-Path (Get-StatePath $harnessDir))) {
        $state = [ordered]@{
            version     = $script:HarnessVersion
            project     = $projectRoot
            maxParallel = $MaxParallel
            createdAt   = (Get-Date).ToUniversalTime().ToString('o')
            updatedAt   = (Get-Date).ToUniversalTime().ToString('o')
            tasks       = @()
        }
        $state | ConvertTo-Json -Depth 10 | Set-Content (Get-StatePath $harnessDir) -Encoding utf8
        Write-Journal $harnessDir 'init' '' "initialized harness (maxParallel=$MaxParallel)"
    }

    # Optional health-aware admission (opt-in; absent = unchanged legacy behavior).
    if ($HealthUrl) {
        $State = Read-State $harnessDir
        $State.health = [ordered]@{
            url       = $HealthUrl
            enabled   = $true
            ttlSec    = $HealthTtlSec
            failOpen  = [bool]$HealthFailOpen
            lastProbe = $null
            lastOk    = $null
        }
        Write-State $State $harnessDir
        Write-Journal $harnessDir 'health-config' '' "health probe enabled url=$HealthUrl ttl=${HealthTtlSec}s failOpen=$([bool]$HealthFailOpen)"
    }
    # C002 (issue #23): central registry. Default lives beside the engine's
    # orchestration dir (state\projects.json) — live install:
    # ~/.config/opencode/orchestration/state/projects.json. Manual edit OK.
    if ($Register) {
        $regPath = $Registry
        if (-not $regPath) { $regPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'state\projects.json' }
        $regDir = Split-Path -Parent $regPath
        if ($regDir -and -not (Test-Path -LiteralPath $regDir)) { New-Item -ItemType Directory -Force -Path $regDir | Out-Null }
        $reg = $null
        if (Test-Path -LiteralPath $regPath) {
            $raw = Get-Content -LiteralPath $regPath -Raw -Encoding UTF8
            try { $reg = $raw | ConvertFrom-Json }
            catch { throw "Project registry corrupted at '$regPath': $($_.Exception.Message). Fix or remove it, then re-run." }
        }
        if (-not $reg) { $reg = [ordered]@{ version = 1; projects = @() } }
        $projRoot = (Get-Item $ProjectPath).FullName
        $existing = @($reg.projects | Where-Object { $_ -and $_.path -eq $projRoot })
        if ($existing.Count -gt 0) {
            Write-Output "Registered (already present): $projRoot"
        }
        else {
            $list = New-Object System.Collections.ArrayList
            if ($reg.projects) { foreach ($prev in @($reg.projects)) { [void]$list.Add($prev) } }
            [void]$list.Add([ordered]@{ path = $projRoot; registeredAt = (Get-Date).ToUniversalTime().ToString('o') })
            $reg.projects = @($list)
            $tmp = "$regPath.tmp"
            ($reg | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $tmp -Encoding utf8
            Move-Item -LiteralPath $tmp -Destination $regPath -Force
            Write-Output "Registered in '$regPath': $projRoot"
        }
    }
    Write-Output "Harness initialized: $harnessDir"
}

function Add-Task {
    param([string]$ProjectPath)
    if (-not $Title) { throw 'Missing -Title' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir

    $nextNum = 1
    foreach ($t in $State.tasks) {
        if ($t.id -match '^T(\d+)$') { $nextNum = [Math]::Max($nextNum, [int]$Matches[1] + 1) }
    }
    $taskId = $Id
    if (-not $taskId) { $taskId = 'T{0:d3}' -f $nextNum }
    if ($State.tasks | Where-Object { $_.id -eq $taskId }) { throw "Task id already exists: $taskId" }

    $depList = @()
    if ($Deps) { $depList = @($Deps -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    foreach ($d in $depList) {
        if (-not ($State.tasks | Where-Object { $_.id -eq $d })) { throw "Dependency not found: $d" }
    }
    $verifyStages = @(1, 2, 3, 4, 5, 6)
    if ($Verify) { $verifyStages = @($Verify -split ',' | ForEach-Object { [int]$_.Trim() }) }
    $fileList = @()
    if ($Files) { $fileList = @($Files -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

    $task = [ordered]@{
        id           = $taskId
        title        = $Title
        description  = $Desc
        outcome      = $Outcome
        accept       = $Accept
        agent        = $(if ($Agent) { $Agent } else { 'implementer' })
        deps         = $depList
        priority     = $Priority
        status       = 'Pending'
        files        = $fileList
        verify       = $verifyStages
        attempts     = 0
        maxAttempts  = 3
        verification = @()
        handoff      = $null
        usage        = $null
        deliverables = @()
        blockReason  = $null
        paused       = [bool]$Paused
        notes        = $null
        createdAt    = (Get-Date).ToUniversalTime().ToString('o')
        updatedAt    = (Get-Date).ToUniversalTime().ToString('o')
    }
    $State.tasks += $task
    Write-State $State $harnessDir
    Write-Journal $harnessDir 'add' $taskId "title='$Title' deps=[$($depList -join ',')] files=[$($fileList -join ',')] verify=[$($verifyStages -join ',')]"
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $new = Find-Task $State $taskId
    Write-Output "$taskId -> $($new.status)"
}

function Sync-Only {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
}

function List-Tasks {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $tasks = $State.tasks
    if ($Status) { $tasks = @($tasks | Where-Object { $_.status -eq $Status }) }
    if ($Json) {
        $tasks | ConvertTo-Json -Depth 10
        return
    }
    if (-not $tasks -or $tasks.Count -eq 0) { Write-Output 'No tasks.'; return }
    $tasks | ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
        Sort-Object k | ForEach-Object { $_.t } |
        ForEach-Object { [pscustomobject]@{ id = $_.id; status = $_.status; agent = $_.agent; priority = $_.priority; attempts = $_.attempts; title = $_.title } } |
        Format-Table -AutoSize
}

function Test-ServiceReachable {
    # Deterministic reachability probe: any HTTP response (even 4xx/5xx/auth)
    # proves the service is up and answering; only connection-level failures
    # (refused / DNS / timeout) count as unreachable. No GPU metrics involved.
    param([string]$Url, [int]$TimeoutSec = 5)
    try {
        $null = Invoke-RestMethod -Uri $Url -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $true
    }
    catch {
        $ex = $_.Exception
        # PS7: status-code errors (HttpResponseException) mean the service answered.
        if ($ex.GetType().Name -eq 'HttpResponseException') { return $true }
        # PS5.1: WebException with a Response = HTTP status received.
        if ($ex -is [System.Net.WebException]) { return ($null -ne $ex.Response) }
        return $false
    }
}

function Get-NextTasks {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir

    # Health-aware admission gate (opt-in via init -HealthUrl; absent = unchanged).
    $healthNote = $null
    $refuse = $false
    if ($State.health -and $State.health.enabled) {
        $nowU = (Get-Date).ToUniversalTime()
        $last = $null
        if ($State.health.lastProbe) { $last = [datetime]$State.health.lastProbe }
        $probeStale = ($null -eq $last) -or (($nowU - $last).TotalSeconds -gt [int]$State.health.ttlSec)
        if ($probeStale) {
            $ok = Test-ServiceReachable -Url $State.health.url
            $State.health.lastProbe = $nowU.ToString('o')
            $State.health.lastOk = $ok
            Write-State $State $harnessDir
            Write-Journal $harnessDir 'health-probe' '' "url=$($State.health.url) reachable=$ok"
        }
        if (-not $State.health.lastOk) {
            if ($State.health.failOpen) {
                $healthNote = 'health probe: service unreachable - dispatching anyway (failOpen=true)'
                Write-Journal $harnessDir 'health-warn' '' $healthNote
            }
            else {
                $refuse = $true
                $healthNote = 'health probe: service unreachable - dispatch paused; queued work resumes automatically when capacity returns (failOpen=false)'
                Write-Journal $harnessDir 'health-refuse' '' $healthNote
            }
        }
    }
    if ($refuse) {
        if ($Json) { [ordered]@{ inFlight = @(Get-InFlightTasks $State).Count; maxParallel = $State.maxParallel; refused = $true; note = $healthNote; tasks = @() } | ConvertTo-Json -Depth 10; return }
        Write-Output "Dispatch paused: $healthNote"
        return
    }

    $inFlight = @(Get-InFlightTasks $State)
    $slots = [Math]::Max(0, $State.maxParallel - $inFlight.Count)
    if ($Count -gt 0) { $slots = [Math]::Min($slots, $Count) }

    # NB: PS 5.1 Sort-Object misorders hashtables; project through PSCustomObject
    # wrappers so dispatch order is deterministic on every edition.
    $candidates = @($State.tasks | Where-Object { $_.status -eq 'Ready' } |
        ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
        Sort-Object k | ForEach-Object { $_.t })
    $selected = @()
    foreach ($t in $candidates) {
        if ($selected.Count -ge $slots) { break }
        $conflicts = Test-FileConflict $State $t
        if ($conflicts.Count -gt 0) { continue }
        $selected += $t
    }
    if ($Json) {
        $out = [ordered]@{ inFlight = $inFlight.Count; maxParallel = $State.maxParallel; tasks = $selected }
        if ($healthNote) { $out['healthNote'] = $healthNote }
        $out | ConvertTo-Json -Depth 10
        return
    }
    Write-Output "In flight: $($inFlight.Count)/$($State.maxParallel)  (dispatchable slots: $slots)"
    if ($healthNote) { Write-Output "NOTE: $healthNote" }
    if ($selected.Count -eq 0) { Write-Output 'No dispatchable tasks (dependencies unmet, file conflicts, or no free slots).' }
    $selected |
        ForEach-Object { [pscustomobject]@{ id = $_.id; status = $_.status; agent = $_.agent; priority = $_.priority; title = $_.title } } |
        Format-Table -AutoSize
}

function Claim-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Ready') { throw "Cannot claim task '$Id' in status $($t.status); must be Ready." }
    if (-not $Agent) { throw 'Missing -Agent' }
    $conflicts = Test-FileConflict $State $t
    if ($conflicts.Count -gt 0 -and -not $Force) {
        throw "File-ownership conflict for '$Id' with in-flight task(s): $($conflicts -join ', '). Resolve overlap or pass -Force."
    }
    $t.status = 'Assigned'
    $t.assignedAgent = $Agent
    $t.claimedAt = (Get-Date).ToUniversalTime().ToString('o')
    if ($WorkerPid -gt 0) {
        $t.workerPid = $WorkerPid
        # Record process identity (pid + start time) so reap can distinguish the
        # original owner from a recycled pid. Start time may be unavailable
        # (access denied / process already gone): then reap falls back to
        # fail-safe behaviour.
        $t.workerPidStart = $null
        $wp = Get-Process -Id $WorkerPid -ErrorAction SilentlyContinue
        if ($wp) {
            try { $t.workerPidStart = $wp.StartTime.ToUniversalTime().ToString('o') } catch { $t.workerPidStart = $null }
        }
    }
    else { $t.workerPid = $null; $t.workerPidStart = $null }
    Write-State $State $harnessDir
    Write-Journal $harnessDir 'claim' $Id "agent=$Agent pid=$WorkerPid conflicts=[$($conflicts -join ';')]"
    Write-Output "$Id -> Assigned ($Agent)"
}

function Start-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Assigned') { throw "Cannot start task '$Id' in status $($t.status); must be Assigned." }
    Set-TaskStatus $State $t 'InProgress' $harnessDir 'start' "started by $($t.assignedAgent)"
    Write-Output "$Id -> InProgress"
}

function Complete-Impl {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'InProgress') { throw "Cannot mark impl-done for '$Id' in status $($t.status); must be InProgress." }
    # FR-10 (issue #18): structured completion report is REQUIRED before acceptance —
    # an implementer must declare what changed, what was run, and what verification needs.
    if (-not $Files) { throw "impl-done for '$Id' requires -Files (FR-10 handoff): the files actually changed." }
    if (-not $Tests) { throw "impl-done for '$Id' requires -Tests (FR-10 handoff): what was run and the result." }
    $t.claimedAt = $null
    $t.workerPid = $null
    $t.workerPidStart = $null
    $t.implDoneAt = (Get-Date).ToUniversalTime().ToString('o')
    $t.handoff = [ordered]@{
        files       = $Files
        commands    = $Commands
        tests       = $Tests
        failures    = $Failures
        assumptions = $Assumptions
        verifyNeeds = $VerifyNeeds
        at          = (Get-Date).ToUniversalTime().ToString('o')
    }
    $hd = "implementation complete; file claims released; handoff files='$Files' tests='$Tests'"
    if ($VerifyNeeds) { $hd += " verifyNeeds='$VerifyNeeds'" }
    if ($Failures) { $hd += " failures='$Failures'" }
    Set-TaskStatus $State $t 'AwaitingVerification' $harnessDir 'impl-done' $hd
    Write-Output "$Id -> AwaitingVerification"
}

function Record-Verify {
    param([string]$ProjectPath)
    if ($Stage -lt 1 -or $Stage -gt 6) { throw '-Stage must be 1..6' }
    if ($Result -notin @('pass', 'fail', 'skip')) { throw '-Result must be pass|fail|skip' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -notin @('AwaitingVerification', 'InProgress')) {
        throw "Cannot record verification for '$Id' in status $($t.status); must be InProgress or AwaitingVerification."
    }
    if ($Stage -notin @($t.verify)) { throw "Stage $Stage is not declared for task '$Id' (declares: $($t.verify -join ','))" }
    if ($Result -eq 'skip' -and -not $Note) { throw 'skip requires -Note justification (never downgrade acceptance silently).' }

    # Remove any previous record for this stage (re-runs replace).
    $t.verification = @($t.verification | Where-Object { $_.stage -ne $Stage })
    $rec = [ordered]@{
        stage    = $Stage
        result   = $Result
        note     = $Note
        evidence = $Evidence
        by       = $(if ($By) { $By } else { $null })   # FR-10 (L1 half): verifier identity attribution (optional; absent -> null)
        usage    = $(if ($Tokens) { $Tokens } else { $null })   # FR-09: optional token telemetry on verification records
        at       = (Get-Date).ToUniversalTime().ToString('o')
    }
    $t.verification += $rec
    $detail = "stage=$Stage result=$Result note='$Note' evidence='$Evidence' by='$By'"
    if ($Tokens) { $detail += " tokens='$Tokens'" }

    if ($Result -eq 'fail') {
        if ($Kind -and $Kind -notin @('transient', 'permanent')) { throw "-Kind must be transient|permanent" }
        $t.attempts = [int]$t.attempts + 1
        $t.failedAt = (Get-Date).ToUniversalTime().ToString('o')
        $t.lastFailureKind = if ($Kind) { $Kind } else { $null }
        $t.status = 'Failed'
        Write-State $State $harnessDir
        Write-Journal $harnessDir 'verify-fail' $Id "$detail kind='$Kind'"
        Write-Output "$Id -> Failed (verification stage $Stage failed; attempts=$($t.attempts)/$($t.maxAttempts)). Create a corrective task or reopen."
        return
    }

    $declared = @($t.verify)
    $resolved = @($t.verification | Where-Object { $_.stage -in $declared -and $_.result -in @('pass', 'skip') })
    if ($resolved.Count -eq $declared.Count) {
        Set-TaskStatus $State $t 'Verified' $harnessDir 'verify' "$detail; all declared stages resolved"
        Write-Output "$Id -> Verified (all declared stages resolved)"
    }
    else {
        Write-State $State $harnessDir
        Write-Journal $harnessDir 'verify' $Id $detail
        Write-Output "${Id}: stage $Stage recorded ($Result); pending stages: $((($declared | Where-Object { $_ -notin @($resolved.stage) }) | Sort-Object) -join ',')"
    }
}

function Complete-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Verified') {
        $pending = @($t.verify) | Where-Object { $_ -notin @($t.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }
        throw "Cannot complete '$Id' in status $($t.status) — verification gating: unresolved stages: $($pending -join ','). Never complete without verification."
    }
    $deliverableRefs = @()
    if ($Files) { $deliverableRefs = @($Files -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($deliverableRefs.Count -gt 0) { $t.deliverables = @($t.deliverables + $deliverableRefs | Select-Object -Unique) }
    if ($Note) { $t.notes = $Note }
    # FR-09 (issue #17): optional token/usage telemetry on completion.
    if ($Tokens) { $t.usage = [ordered]@{ tokens = $Tokens; raw = $Usage; at = (Get-Date).ToUniversalTime().ToString('o') } }
    $cd = "deliverables=[$($t.deliverables -join ',')]"
    if ($Tokens) { $cd += " tokens='$Tokens'" }
    if ($Usage) { $cd += " usage='$Usage'" }
    Set-TaskStatus $State $t 'Completed' $harnessDir 'complete' $cd
    # Release dependents immediately.
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    Write-Output "$Id -> Completed"
}

function Fail-Task {
    param([string]$ProjectPath)
    if (-not $Reason) { throw 'Missing -Reason' }
    if ($Kind -and $Kind -notin @('transient', 'permanent')) { throw "-Kind must be transient|permanent" }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -notin @('Assigned', 'InProgress', 'AwaitingVerification')) {
        throw "Cannot fail task '$Id' in status $($t.status)."
    }
    $t.attempts = [int]$t.attempts + 1
    $t.claimedAt = $null
    $t.workerPid = $null
    $t.workerPidStart = $null
    $t.failedAt = (Get-Date).ToUniversalTime().ToString('o')
    $t.failureReason = $Reason
    $t.lastFailureKind = if ($Kind) { $Kind } else { $null }
    if ($Note) { $t.rootCause = $Note }
    $t.status = 'Failed'
    Write-State $State $harnessDir
    Write-Journal $harnessDir 'fail' $Id "reason='$Reason' rootCause='$Note' kind='$Kind' attempts=$($t.attempts)"
    Write-Output "$Id -> Failed (attempts=$($t.attempts)/$($t.maxAttempts))"
}

function Reopen-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Failed') { throw "Only Failed tasks can be reopened (status: $($t.status))." }
    if ([int]$t.attempts -ge [int]$t.maxAttempts) {
        $t.status = 'Blocked'
        $t.blockReason = "Escalation: attempt limit reached ($($t.attempts)/$($t.maxAttempts)). Orchestrator must re-strategize (split task, change approach) or escalate to the user."
        Write-State $State $harnessDir
        Write-Journal $harnessDir 'reopen-escalated' $Id $t.blockReason
        throw $t.blockReason
    }
    $t.verification = @()   # fresh verification pass required after rework
    if ($Note) { $t.notes = $Note }
    Set-TaskStatus $State $t 'Ready' $harnessDir 'reopen' "reopened (attempts=$($t.attempts)/$($t.maxAttempts))"
    $kindHint = if ($t.lastFailureKind) { "; previous failure kind: $($t.lastFailureKind)" } else { '' }
    Write-Output "$Id -> Ready (attempt $($t.attempts + 1) of $($t.maxAttempts); previous verification records cleared$kindHint)"
}

function Block-Task {
    param([string]$ProjectPath)
    if (-not $Reason) { throw 'Missing -Reason' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -in @('Completed')) { throw "Cannot block completed task '$Id'." }
    $t.blockReason = $Reason
    Set-TaskStatus $State $t 'Blocked' $harnessDir 'block' "reason='$Reason'"
    Write-Output "$Id -> Blocked ($Reason)"
}

function Unblock-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Blocked') { throw "Only Blocked tasks can be unblocked (status: $($t.status))." }
    $t.blockReason = $null
    Set-TaskStatus $State $t 'Ready' $harnessDir 'unblock' $(if ($Note) { "note='$Note'" } else { '' })
    Write-Output "$Id -> Ready"
}

function Pause-Task {
    # D11 fix: mark a task as a deliberate hold so reap never requeues it,
    # WITHOUT changing its status (a paused worker keeps its Assigned/InProgress).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -eq 'Completed') { throw "Cannot pause completed task '$Id'." }
    if ($t.paused) { Write-Output "$Id already paused."; return }
    $t.paused = $true
    $t.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    Write-State $State $harnessDir
    Write-Journal $harnessDir 'pause' $Id $(if ($Reason) { "reason='$Reason'" } else { 'deliberate hold' })
    Write-Output "$Id -> paused (reap-proof)"
}

function Resume-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if (-not $t.paused) { Write-Output "$Id not paused."; return }
    $t.paused = $false
    $t.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    Write-State $State $harnessDir
    Write-Journal $harnessDir 'resume' $Id $(if ($Note) { "note='$Note'" } else { 'hold released' })
    Write-Output "$Id -> resumed"
}

function Write-Event {
    # FR-09 (issue #17): journal-only event for dispatch/merge/notes — records an
    # external fact without mutating board state (no Write-State call).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not $Type) { $Type = 'note' }
    Write-Journal $harnessDir 'event' $Id "type=$Type detail=$Detail"
    Write-Output "event journalled: type=$Type task=$Id"
}

function Show-Stats {
    # FR-09 (issue #17): read-only telemetry aggregate. Reads state as-is (no
    # Sync-Statuses — stats never mutates) and the journal window.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path (Join-Path $harnessDir 'tasks.json'))) { throw 'No board state found; run init first.' }
    $State = Read-State $harnessDir
    $tasks = @($State.tasks)
    Write-Output "Engine: v$($script:EngineVersion) (state schema v$($script:HarnessVersion))"
    Write-Output "Tasks: $($tasks.Count)"
    foreach ($s in @('Pending', 'Ready', 'Assigned', 'InProgress', 'AwaitingVerification', 'Verified', 'Completed', 'Failed', 'Blocked')) {
        $c = @($tasks | Where-Object { $_.status -eq $s }).Count
        if ($c -gt 0) { Write-Output ("  {0}: {1}" -f $s, $c) }
    }
    $att = @{}
    foreach ($t in $tasks) { $k = [int]$t.attempts; if (-not $att.ContainsKey($k)) { $att[$k] = 0 }; $att[$k] = $att[$k] + 1 }
    if ($att.Count) { Write-Output ("Attempts histogram: " + (($att.Keys | Sort-Object | ForEach-Object { "$_=>$($att[$_])" }) -join ', ')) }
    $tokTotal = 0; $tokCount = 0
    foreach ($t in $tasks) {
        if ($t.usage -and $t.usage.tokens) {
            $digits = ($t.usage.tokens -replace '\D', '')
            $v = 0
            if ($digits -and [int]::TryParse($digits, [ref]$v)) { $tokTotal += $v; $tokCount++ }
        }
    }
    if ($tokCount -gt 0) { Write-Output "Tokens recorded: $tokTotal across $tokCount task(s)" }
    else { Write-Output 'Tokens recorded: none' }
    $jrnPath = Get-JournalPath $harnessDir
    if (Test-Path $jrnPath) {
        $lines = @(Get-Content $jrnPath | Where-Object { $_ })
        if ($lines.Count -gt 0) {
            $first = ($lines[0] | ConvertFrom-Json)
            $last = ($lines[-1] | ConvertFrom-Json)
            $completes = @($lines | Where-Object { $_ -like '*"cmd":"complete"*' }).Count
            Write-Output "Journal: $($lines.Count) events ($($first.at) .. $($last.at)); complete events: $completes"
        }
        else { Write-Output 'Journal: empty' }
    }
}

function Write-Checkpoint {
    # FR-07 (issue #15): durable continuation snapshot for compaction/interruption
    # recovery. Board-derived + git-state; the board stays the source of truth -
    # CHECKPOINT.md is a reconstruction aid, never the authority.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $projectRoot = (Get-Item $ProjectPath).FullName

    $active = @($State.tasks | Where-Object { $_.status -in @('Assigned', 'InProgress', 'AwaitingVerification', 'Verified') })
    $queued = @($State.tasks | Where-Object { $_.status -in @('Ready', 'Pending') })
    $blocked = @($State.tasks | Where-Object { $_.status -in @('Blocked', 'Failed') })

    # Dispatchable now (Ready, dep-satisfied by promotion above, no file conflicts, slots left).
    $inFlight = @(Get-InFlightTasks $State)
    $slots = [Math]::Max(0, [int]$State.maxParallel - $inFlight.Count)
    $dispatchable = @()
    foreach ($t in @($queued | Where-Object { $_.status -eq 'Ready' })) {
        if ($dispatchable.Count -ge $slots) { break }
        if ((Test-FileConflict $State $t).Count -gt 0) { continue }
        $dispatchable += $t
    }

    # Git state (best effort; never fatal).
    $gitInfo = 'not a git repository / git unavailable'
    try {
        $branch = (git -C $projectRoot rev-parse --abbrev-ref HEAD 2>$null)
        $head = (git -C $projectRoot rev-parse --short HEAD 2>$null)
        if ($branch -and $head) {
            $dirty = @(git -C $projectRoot status --porcelain 2>$null).Count
            $gitInfo = "branch=$branch head=$head dirtyFiles=$dirty"
        }
    }
    catch { $gitInfo = 'git probe failed (non-fatal)' }

    $now = (Get-Date).ToUniversalTime().ToString('o')
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!-- engine-rendered by harness.ps1 checkpoint; reconstruction aid, NOT the source of truth (the board is) -->")
    [void]$sb.AppendLine("# Harness checkpoint — $(Split-Path $projectRoot -Leaf)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("_Generated: $($now)_$(if ($Objective) { "  |  Objective: $Objective" })")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Active work (ownership + state)")
    [void]$sb.AppendLine("")
    if ($active.Count) { foreach ($t in $active) { [void]$sb.AppendLine("- **$($t.id)** $($t.title) — $($t.status)$(if ($t.assignedAgent) { " (agent: $($t.assignedAgent))" })$(if ($t.paused) { " [PAUSED hold]" })") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Outstanding verification")
    [void]$sb.AppendLine("")
    $pendingVerify = @($active | Where-Object { $_.status -in @('AwaitingVerification', 'Verified') -and @($_.verify | Where-Object { $_ -notin @($_.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }).Count -gt 0 })
    if ($pendingVerify.Count) { foreach ($t in $pendingVerify) { [void]$sb.AppendLine("- **$($t.id)**: unresolved stages $((@($t.verify) | Where-Object { $_ -notin @($t.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }) -join ',')") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Blockers / failures")
    [void]$sb.AppendLine("")
    if ($blocked.Count) { foreach ($t in $blocked) { [void]$sb.AppendLine("- **$($t.id)** $($t.status)$(if ($t.blockReason) { ": $($t.blockReason)" })") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Next actions (dispatchable now)")
    [void]$sb.AppendLine("")
    if ($dispatchable.Count) { foreach ($t in $dispatchable) { [void]$sb.AppendLine("- **$($t.id)** $($t.title) (agent: $($t.agent), priority $($t.priority))") } }
    else { [void]$sb.AppendLine("- (none — slots full, conflicts, or deps unmet)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Git state")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("- $gitInfo")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Resume procedure")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("1. Board is the source of truth: `harness.ps1 list` (never trust this file or any generated summary alone).")
    [void]$sb.AppendLine("2. `harness.ps1 reap` to reconcile stale claims (paused holds are protected).")
    [void]$sb.AppendLine("3. Validate the git state above against reality (`git status`, `git worktree list`); investigate divergences before continuing.")
    [void]$sb.AppendLine("4. Continue with the dispatchable tasks above, in priority order.")

    $final = Join-Path $harnessDir 'CHECKPOINT.md'
    $tmp = "$final.tmp-$PID"
    Set-Content -Path $tmp -Value $sb.ToString() -Encoding utf8
    Move-Item -Path $tmp -Destination $final -Force
    Write-Journal $harnessDir 'checkpoint' '' "rendered CHECKPOINT.md (active=$($active.Count) blocked=$($blocked.Count) dispatchable=$($dispatchable.Count))"
    Write-Output "Checkpoint rendered: .harness\CHECKPOINT.md"
}

# ---------------------------------------------------------------- recovery

function Reap-StaleTasks {
    # Reconcile Assigned/InProgress claims with actual worker liveness.
    #   - worker pid recorded + alive            -> held (worker active; never touched)
    #   - worker pid recorded + dead             -> conclusively abandoned -> requeued
    #   - no pid + age >= ThresholdMinutes       -> treated as abandoned -> requeued
    #   - no pid + age <  ThresholdMinutes       -> held (slow-but-possible)
    # Requeue = Ready with claim released; attempts, verification history and
    # deliverables are preserved. Completed tasks are never touched; a task is
    # never marked completed here. Every decision is journalled. Idempotent.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $now = Get-Date
    $reaped = @(); $held = 0; $changed = $false
    foreach ($t in @($State.tasks)) {
        if ($t.status -notin @('Assigned', 'InProgress')) { continue }
        if ($t.paused) {
            # D11 fix: deliberate holds (paused workers) are never requeued.
            $held++
            Write-Journal $harnessDir 'reap-hold' $t.id 'paused marker set - deliberately held (not stale)'
            continue
        }
        $ref = if ($t.claimedAt) { $t.claimedAt } else { $t.updatedAt }
        $ageMin = 0.0
        if ($ref) {
            $refUtc = [datetime]$ref
            if ($refUtc.Kind -ne 'Utc') { $refUtc = $refUtc.ToUniversalTime() }
            $ageMin = ($now.ToUniversalTime() - $refUtc).TotalMinutes
        }
        $pid0 = [int]$t.workerPid
        if ($pid0 -gt 0) {
            $proc = Get-Process -Id $pid0 -ErrorAction SilentlyContinue
            if ($proc) {
                # Pid alive: confirm identity (pid + start time) before trusting it.
                $identityVerified = $false
                $identityUnknown = $false
                if ($t.workerPidStart) {
                    try {
                        $recStart = [datetime]$t.workerPidStart
                        # PS5.1 [datetime] cast mislabels a 'Z'-suffixed ISO string
                        # as Local kind; normalise to UTC before comparing.
                        if ($recStart.Kind -ne 'Utc') { $recStart = $recStart.ToUniversalTime() }
                        $identityVerified = ([Math]::Abs(($proc.StartTime.ToUniversalTime() - $recStart).TotalSeconds) -lt 2)
                    }
                    catch { $identityUnknown = $true }
                }
                if ($identityVerified) {
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "worker pid $pid0 alive, identity verified (age $([int]$ageMin)m) - task active"
                    continue
                }
                if ($identityUnknown) {
                    # Recorded start time unparseable (tampered/corrupt state): identity
                    # unknown -> fail safe by holding, never requeue on a guess.
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "recorded start time unparseable for pid $pid0 - identity unknown, held (fail-safe)"
                    continue
                }
                if (-not $t.workerPidStart) {
                    # Legacy record (no start time): identity cannot be confirmed
                    # while the pid is alive -> fail safe by holding.
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "pid $pid0 alive but no recorded start time - identity unconfirmable, held (fail-safe)"
                    continue
                }
                $why = "worker pid $pid0 now belongs to a different process (start-time mismatch) - original owner abandoned (pid reuse)"
            }
            else {
                $why = "worker pid $pid0 no longer running (age $([int]$ageMin)m) - ownership conclusively abandoned"
            }
        }
        else {
            if ($ageMin -lt $ThresholdMinutes) {
                $held++
                Write-Journal $harnessDir 'reap-hold' $t.id "no worker pid; age $([int]$ageMin)m < threshold ${ThresholdMinutes}m - held"
                continue
            }
            $why = "no worker pid recorded; age $([int]$ageMin)m >= threshold ${ThresholdMinutes}m - treated as abandoned"
        }
        $t.status = 'Ready'
        $t.claimedAt = $null
        $t.workerPid = $null
        $t.workerPidStart = $null
        $t.assignedAgent = $null
        $t.reapedAt = $now.ToUniversalTime().ToString('o')
        $changed = $true
        $reaped += $t.id
        Write-Journal $harnessDir 'reap' $t.id "requeued to Ready: $why"
    }
    if ($changed) { $State.updatedAt = $now.ToUniversalTime().ToString('o'); Write-State $State $harnessDir }
    if ($reaped.Count) { Write-Output "Reaped (requeued to Ready): $($reaped -join ', ')" } else { Write-Output 'No stale tasks to reap.' }
    Write-Output "Held (active or too young): $held"
}

# ---------------------------------------------------------------- reporting

function Update-Report {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $projectRoot = (Get-Item $ProjectPath).FullName
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $tasks = @($State.tasks | ForEach-Object { [pscustomobject]@{ k = [string]$_.id; t = $_ } } | Sort-Object k | ForEach-Object { $_.t })
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC'

    # ---- TASKS.md (engine-rendered)
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!-- engine-rendered by harness.ps1 report; do not edit by hand -->")
    [void]$sb.AppendLine("# Tasks — $(Split-Path $projectRoot -Leaf)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("_Generated: ${now}_")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("| ID | Status | Agent | Prio | Attempts | Deps | Title |")
    [void]$sb.AppendLine("|----|--------|-------|------|----------|------|-------|")
    foreach ($t in $tasks) {
        [void]$sb.AppendLine("| $($t.id) | $($t.status) | $($t.agent) | $($t.priority) | $($t.attempts)/$($t.maxAttempts) | $(@($t.deps) -join ', ') | $($t.title) |")
    }
    [void]$sb.AppendLine("")
    foreach ($t in $tasks) {
        [void]$sb.AppendLine("## $($t.id) — $($t.title)")
        [void]$sb.AppendLine("- **Status:** $($t.status)  |  **Agent:** $($t.agent)  |  **Priority:** $($t.priority)  |  **Attempts:** $($t.attempts)/$($t.maxAttempts)")
        if ($t.description) { [void]$sb.AppendLine("- **Description:** $($t.description)") }
        if ($t.outcome) { [void]$sb.AppendLine("- **Expected outcome:** $($t.outcome)") }
        if ($t.accept) { [void]$sb.AppendLine("- **Acceptance criteria:** $($t.accept)") }
        if (@($t.files).Count) { [void]$sb.AppendLine("- **Files:** $(@($t.files) -join ', ')") }
        if (@($t.verification).Count) {
            [void]$sb.AppendLine("- **Verification:**")
            foreach ($v in @($t.verification)) {
                [void]$sb.AppendLine("  - stage $($v.stage): **$($v.result)**$(if ($v.note) { " — $($v.note)" })$(if ($v.evidence) { " [evidence: $($v.evidence)]" })")
            }
        }
        if ($t.blockReason) { [void]$sb.AppendLine("- **Block reason:** $($t.blockReason)") }
        if ($t.failureReason) { [void]$sb.AppendLine("- **Failure:** $($t.failureReason)$(if ($t.rootCause) { " — root cause: $($t.rootCause)" })") }
        [void]$sb.AppendLine("")
    }
    Set-Content (Join-Path $projectRoot '.harness\TASKS.md') $sb.ToString() -Encoding utf8

    # ---- PROJECT_STATE.md (PROJECT.md brief + engine status)
    $brief = ''
    $briefPath = Join-Path $projectRoot '.harness\PROJECT.md'
    if (Test-Path $briefPath) { $brief = (Get-Content $briefPath -Raw -Encoding UTF8).Trim() }
    $counts = $tasks | Group-Object status | ForEach-Object { "$($_.Name): $($_.Count)" }
    $active = @($tasks | Where-Object { $_.status -in @('Assigned', 'InProgress', 'AwaitingVerification') })
    $blockers = @($tasks | Where-Object { $_.status -in @('Blocked', 'Failed') })
    $sb2 = [System.Text.StringBuilder]::new()
    [void]$sb2.AppendLine("<!-- engine-rendered sections by harness.ps1 report; project brief from .harness/PROJECT.md -->")
    [void]$sb2.AppendLine("# Project State — $(Split-Path $projectRoot -Leaf)")
    [void]$sb2.AppendLine("")
    if ($brief) { [void]$sb2.AppendLine($brief); [void]$sb2.AppendLine("") }
    [void]$sb2.AppendLine("## Status snapshot")
    [void]$sb2.AppendLine("")
    [void]$sb2.AppendLine("_Generated: ${now}_  |  $(if ($counts) { $counts -join ' · ' } else { 'no tasks yet' })")
    [void]$sb2.AppendLine("")
    [void]$sb2.AppendLine("## Active work")
    [void]$sb2.AppendLine("")
    if ($active.Count) { foreach ($t in $active) { [void]$sb2.AppendLine("- **$($t.id)** $($t.title) — $($t.status) ($($t.agent))" ) } }
    else { [void]$sb2.AppendLine("- (none)") }
    [void]$sb2.AppendLine("")
    [void]$sb2.AppendLine("## Blockers / failures")
    [void]$sb2.AppendLine("")
    if ($blockers.Count) { foreach ($t in $blockers) { [void]$sb2.AppendLine("- **$($t.id)** $($t.title) — $($t.status): $(if ($t.blockReason) { $t.blockReason } else { $t.failureReason })" ) } }
    else { [void]$sb2.AppendLine("- (none)") }
    [void]$sb2.AppendLine("")
    [void]$sb2.AppendLine("## Completed milestones")
    [void]$sb2.AppendLine("")
    $done = @($tasks | Where-Object { $_.status -eq 'Completed' })
    if ($done.Count) { foreach ($t in $done) { [void]$sb2.AppendLine("- **$($t.id)** $($t.title)$(if (@($t.deliverables).Count) { " — deliverables: $(@($t.deliverables) -join ', ')" })") } }
    else { [void]$sb2.AppendLine("- (none yet)") }
    Set-Content (Join-Path $projectRoot '.harness\PROJECT_STATE.md') $sb2.ToString() -Encoding utf8

    # ---- DELIVERABLES.md (engine-rendered)
    $sb3 = [System.Text.StringBuilder]::new()
    [void]$sb3.AppendLine("<!-- engine-rendered by harness.ps1 report; do not edit by hand -->")
    [void]$sb3.AppendLine("# Deliverables — $(Split-Path $projectRoot -Leaf)")
    [void]$sb3.AppendLine("")
    [void]$sb3.AppendLine("_Generated: ${now}_")
    [void]$sb3.AppendLine("")
    foreach ($t in $done) {
        [void]$sb3.AppendLine("## $($t.id) — $($t.title)  [Verified]")
        [void]$sb3.AppendLine("- **What/why:** $($t.description)")
        [void]$sb3.AppendLine("- **Files:** $(@($t.files) -join ', ')")
        [void]$sb3.AppendLine("- **Verification:** $(@($t.verification | ForEach-Object { "stage $($_.stage)=$($_.result)" }) -join ', ')")
        $ev = @($t.verification | Where-Object { $_.evidence } | ForEach-Object { $_.evidence }) -join ', '
        if (-not $ev) { $ev = '(inline results in TASKS.md)' }
        [void]$sb3.AppendLine("- **Evidence:** $ev")
        [void]$sb3.AppendLine("")
    }
    $notDone = @($tasks | Where-Object { $_.status -ne 'Completed' })
    [void]$sb3.AppendLine("## Outstanding work")
    [void]$sb3.AppendLine("")
    if ($notDone.Count) { foreach ($t in $notDone) { [void]$sb3.AppendLine("- **$($t.id)** $($t.title) — $($t.status)") } }
    else { [void]$sb3.AppendLine("- (none)") }
    Set-Content (Join-Path $projectRoot '.harness\DELIVERABLES.md') $sb3.ToString() -Encoding utf8

    Write-Journal $harnessDir 'report' '' 'rendered TASKS.md, PROJECT_STATE.md, DELIVERABLES.md'
    Write-Output "Report rendered: .harness\TASKS.md, PROJECT_STATE.md, DELIVERABLES.md"
}

# ---------------------------------------------------------------- dispatcher

# D1 fix: serialise ALL writers through the single-writer lock (every command can
# mutate state, including list/next/report via Sync-Statuses). Read of the lock
# target dir happens first; init creates .harness if absent.
$harnessDirLock = Resolve-HarnessDir $Project
New-Item -ItemType Directory -Force -Path $harnessDirLock | Out-Null
Enter-HarnessLock -HarnessDir $harnessDirLock
Remove-OrphanTmpState -HarnessDir $harnessDirLock
$unknownCommand = $false
try {
    switch ($Command) {
        'init'       { Init-Harness -ProjectPath $Project -MaxParallel $MaxParallel }
        'add'        { Add-Task -ProjectPath $Project }
        'sync'       { Sync-Only -ProjectPath $Project; Write-Output 'Statuses synced.' }
        'list'       { List-Tasks -ProjectPath $Project }
        'next'       { Get-NextTasks -ProjectPath $Project }
        'claim'      { Claim-Task -ProjectPath $Project }
        'start'      { Start-Task -ProjectPath $Project }
        'impl-done'  { Complete-Impl -ProjectPath $Project }
        'verify'     { Record-Verify -ProjectPath $Project }
        'complete'   { Complete-Task -ProjectPath $Project }
        'fail'       { Fail-Task -ProjectPath $Project }
        'reopen'     { Reopen-Task -ProjectPath $Project }
        'block'      { Block-Task -ProjectPath $Project }
        'unblock'    { Unblock-Task -ProjectPath $Project }
        'pause'      { Pause-Task -ProjectPath $Project }
        'resume'     { Resume-Task -ProjectPath $Project }
        'checkpoint' { Write-Checkpoint -ProjectPath $Project }
        'event'      { Write-Event -ProjectPath $Project }
        'stats'      { Show-Stats -ProjectPath $Project }
        'reap'       { Reap-StaleTasks -ProjectPath $Project }
        'report'     { Update-Report -ProjectPath $Project }
        default {
            $unknownCommand = $true
            @"
harness.ps1 — task board engine for the OpenCode execution harness (engine v$($script:EngineVersion), state schema v$($script:HarnessVersion))

  init      -Project <path> [-MaxParallel N] [-Force]
            [-HealthUrl <url>] [-HealthTtlSec N] [-HealthFailOpen]  create .harness state;
            HealthUrl opts into health-aware dispatch admission (opt-in; default unchanged)
            [-Register] [-Registry <path>]  C002: add this project to the central engine
            registry (default <engine>/../state/projects.json) for update discovery
  add       -Project <path> -Title .. [-Desc ..] [-Outcome ..] [-Accept ..]
            [-Agent implementer] [-Deps T001,T002] [-Priority 1] [-Files a,b]
            [-Verify 1,2,3,4,5,6] [-Id T00x] [-Paused]            register a task
  list      -Project <path> [-Status <s>] [-Json]       show task board
  next      -Project <path> [-Count N] [-Json]          dispatchable tasks now
  claim     -Project <path> -Id .. -Agent .. [-WorkerPid N] [-Force]  Ready -> Assigned (conflict-checked; -WorkerPid records worker process)
  start     -Project <path> -Id ..                      Assigned -> InProgress
  impl-done -Project <path> -Id .. -Files .. -Tests .. [-Commands ..] [-Failures ..]
            [-Assumptions ..] [-VerifyNeeds ..]         InProgress -> AwaitingVerification
            (FR-10: structured handoff required - files changed + what was run)
  verify    -Project <path> -Id .. -Stage 1..6 -Result pass|fail|skip [-Note ..] [-Evidence ..] [-Kind transient|permanent] [-By <verifier>]
  complete  -Project <path> -Id .. [-Note ..] [-Tokens ..] [-Usage ..]
                                                       Verified -> Completed (gated; optional token telemetry, FR-09)
  fail      -Project <path> -Id .. -Reason .. [-Note <root cause>] [-Kind transient|permanent]
  reopen    -Project <path> -Id .. [-Note ..]           Failed -> Ready (escalates at attempt limit)
  block     -Project <path> -Id .. -Reason ..           -> Blocked
  unblock   -Project <path> -Id .. [-Note ..]           Blocked -> Ready
  pause     -Project <path> -Id .. [-Reason ..]         deliberate hold: reap-proof, status unchanged
  resume    -Project <path> -Id .. [-Note ..]           release a pause
  checkpoint -Project <path> [-Objective ..]            render .harness/CHECKPOINT.md (resume aid; board stays source of truth)
  event     -Project <path> [-Id ..] -Type dispatch|merge|note -Detail ..
                                                       journal-only event (no state mutation); FR-09
  stats     -Project <path>                             read-only telemetry: status counts, attempts, tokens, journal window
  reap      -Project <path> [-ThresholdMinutes 120]     reconcile stale claims (pid-liveness checks; skips paused; idempotent)
  report    -Project <path>                             render TASKS/PROJECT_STATE/DELIVERABLES
  sync      -Project <path>                             promote Pending -> Ready where deps Completed (implicit in list/next/add)

All commands serialised through an exclusive state lock (.harness/state.lock, 10s wait).
Verification stages: 1 implementation, 2 static, 3 tests, 4 build, 5 runtime, 6 independent review.
"@ | Write-Output
        }
    }
}
finally { Release-HarnessLock }
if ($unknownCommand) { exit 1 }



