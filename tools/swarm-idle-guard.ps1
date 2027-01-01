#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic zero-inference idle-capacity guard for swarm dispatch.

.DESCRIPTION
    Reads a canonical swarm-queue snapshot (tools/swarm-queue.ps1 -Once -Json,
    or an injected -QueueJson/-QueueScript seam for tests) and compares
    effective_slots > 0 against the number of dispatch-ready items.

    Verdicts (always emitted as compact canonical JSON):
      IDLE_CAPACITY  free slots exist AND dispatch-ready items exist -> exit 1
                     (actionable: orchestrator/consumer must dispatch now)
      SATURATED      items exist but effective_slots <= 0          -> exit 0
      EMPTY          zero dispatch-ready items                     -> exit 0
      HELD           queue status is not GO (HOLD/NO-OWNER/etc.)   -> exit 0
      ERROR          parse/IO/queue-error/usage failure            -> exit 2

    For IDLE_CAPACITY the result carries exact task_ids and a ready-to-run
    dispatch_plan array (task_id, short brief_template, isolation_reminder).
    The guard never spawns, claims, or mutates anything; it is advisory and
    deterministic (no model/LLM is ever invoked).

    Exit codes:
      1  IDLE_CAPACITY (dispatchable tasks exist with free slots)
      0  SATURATED, EMPTY, or HELD (no action needed)
      2  parse/IO/queue error (fail closed)

.PARAMETER Project
    Project root passed through to swarm-queue.ps1 (default: current directory).

.PARAMETER QueueJson
    Test/consumer seam: either a path to a JSON file or inline queue JSON text.
    When set, -QueueScript is not invoked.

.PARAMETER QueueScript
    Queue script to invoke (default: tools/swarm-queue.ps1 next to this file).

.PARAMETER Now
    Fixed ISO-8601 clock value for deterministic output.

.PARAMETER Once
    Single pass (default). Explicit for scheduler clarity.

.PARAMETER Loop
    Poll every -IntervalSec until IDLE_CAPACITY is observed or -MaxMinutes
    elapses. On timeout the last non-actionable verdict is emitted (exit 0).
    A parse/IO error still exits 2 immediately (fail closed).

.PARAMETER IntervalSec
    Seconds between passes in -Loop mode (minimum 1; default 45).

.PARAMETER MaxMinutes
    Hard stop for -Loop mode (default 30; fractional values allowed).

.PARAMETER Json
    Accepted for scheduler clarity; output is always compact canonical JSON.

.EXAMPLE
    pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Once -Json

.EXAMPLE
    pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Loop -IntervalSec 45 -MaxMinutes 30
#>
[CmdletBinding()]
param(
    [string]$Project = (Get-Location).Path,
    [string]$QueueJson = '',
    [string]$QueueScript = '',
    [string]$Now = '',
    [switch]$Once,
    [switch]$Loop,
    [int]$IntervalSec = 45,
    [double]$MaxMinutes = 30,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$script:GuardScriptDir = $PSScriptRoot
$script:IsolationReminder = 'Work ONLY inside your own worktree directory; NEVER run git -C for any path other than your own worktree, and NEVER reference any path outside your worktree in a command.'

function Test-GuardProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) { return $Obj.Contains($Name) }
    return ($null -ne $Obj.PSObject.Properties[$Name])
}

function Get-GuardProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return ,$Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return ,$p.Value }
    return $Default
}

function Format-GuardIso {
    param([DateTimeOffset]$Instant)
    return $Instant.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'")
}

function ConvertTo-GuardInstant {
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

function Get-GuardCheckedAt {
    param([string]$FixedNow)
    if (-not [string]::IsNullOrWhiteSpace($FixedNow)) {
        $fixed = ConvertTo-GuardInstant $FixedNow
        if ($null -eq $fixed) { throw "invalid -Now timestamp: $FixedNow" }
        return (Format-GuardIso $fixed)
    }
    return (Format-GuardIso ([DateTimeOffset]::UtcNow))
}

function Get-GuardHostExe {
    try {
        $p = (Get-Process -Id $PID).Path
        if (-not [string]::IsNullOrWhiteSpace($p)) { return $p }
    }
    catch { }
    if ($PSVersionTable.PSVersion.Major -ge 6) { return 'pwsh' }
    return 'powershell.exe'
}

function Invoke-GuardQueueScript {
    param([string]$ScriptPath, [string[]]$ScriptArgs)
    $psExe = Get-GuardHostExe
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + @($ScriptArgs)
    $lines = @()
    $code = 0
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $psExe @allArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    catch {
        throw "failed to invoke queue script: $($_.Exception.Message)"
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{
        ExitCode = [int]$code
        Text     = (@($lines) -join "`n").Trim()
    }
}

function Read-GuardQueueJsonInput {
    param([string]$Value)
    if (Test-Path -LiteralPath $Value -PathType Leaf) {
        $full = (Resolve-Path -LiteralPath $Value).Path
        return [System.IO.File]::ReadAllText($full)
    }
    $trim = $Value.Trim()
    if ($trim.StartsWith('{') -or $trim.StartsWith('[')) { return $Value }
    throw "QueueJson is neither an existing file nor inline JSON: $Value"
}

function ConvertFrom-GuardQueueText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'queue output is empty' }
    $candidate = $Text.Trim()
    $parsed = $null
    try {
        $parsed = $candidate | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $first = $candidate.IndexOf('{')
        $last = $candidate.LastIndexOf('}')
        if ($first -ge 0 -and $last -gt $first) {
            try {
                $sub = $candidate.Substring($first, $last - $first + 1)
                $parsed = $sub | ConvertFrom-Json -ErrorAction Stop
            }
            catch {
                throw "invalid queue JSON: $($_.Exception.Message)"
            }
        }
        else {
            throw "invalid queue JSON: $($_.Exception.Message)"
        }
    }
    if ($null -eq $parsed) { throw 'queue JSON parsed to null' }
    if ($parsed -is [System.Array]) { throw 'queue JSON root must be an object' }
    if (-not ($parsed -is [System.Management.Automation.PSCustomObject] -or $parsed -is [System.Collections.IDictionary])) {
        throw 'queue JSON root must be an object'
    }
    return $parsed
}

function New-GuardResult {
    param(
        [string]$CheckedAt,
        [string]$Verdict,
        [bool]$Actionable,
        [int]$ExitCode,
        [string]$QueueStatus,
        [int]$EffectiveSlots,
        [int]$ReadyCount,
        $TaskIds,
        $DispatchPlan,
        [string]$Reason,
        [int]$Run,
        [bool]$LoopFlag,
        [string]$ExitReason,
        [string]$ErrorText = ''
    )
    $idsOut = @()
    if ($null -ne $TaskIds) { $idsOut = @($TaskIds) }
    $planOut = @()
    if ($null -ne $DispatchPlan) { $planOut = @($DispatchPlan) }
    $r = [ordered]@{
        guard           = 'swarm-idle-guard'
        schema_version  = 1
        checked_at      = $CheckedAt
        verdict         = $Verdict
        actionable      = $Actionable
        exit_code       = $ExitCode
        queue_status    = $QueueStatus
        effective_slots = $EffectiveSlots
        idle_slots      = $EffectiveSlots
        ready_count     = $ReadyCount
        task_ids        = $idsOut
        dispatch_plan   = $planOut
        reason          = $Reason
        exit_reason     = $ExitReason
        loop            = $LoopFlag
        run             = $Run
    }
    if (-not [string]::IsNullOrWhiteSpace($ErrorText)) { $r['error'] = $ErrorText }
    return $r
}

function New-GuardErrorResult {
    param([string]$CheckedAt, [string]$Message, [int]$Run, [bool]$LoopFlag)
    return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'ERROR' -Actionable $false -ExitCode 2 `
        -QueueStatus 'ERROR' -EffectiveSlots 0 -ReadyCount 0 -TaskIds @() -DispatchPlan @() `
        -Reason $Message -Run $Run -LoopFlag $LoopFlag -ExitReason 'error' -ErrorText $Message)
}

function Write-GuardResult {
    param($Result)
    $json = $Result | ConvertTo-Json -Depth 20 -Compress
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    [Console]::Out.WriteLine($json)
}

function Invoke-GuardEvaluation {
    param(
        [string]$Text,
        [string]$CheckedAt,
        [int]$Run,
        [bool]$LoopFlag
    )
    $obj = ConvertFrom-GuardQueueText -Text $Text

    $status = 'GO'
    if (Test-GuardProp $obj 'status') {
        $sv = Get-GuardProp $obj 'status' ''
        if ($null -eq $sv -or [string]::IsNullOrWhiteSpace([string]$sv)) {
            throw 'queue snapshot has empty status'
        }
        $status = [string]$sv
    }

    if (-not (Test-GuardProp $obj 'effective_slots')) {
        throw 'queue snapshot missing effective_slots'
    }
    $slotsRaw = Get-GuardProp $obj 'effective_slots' $null
    if ($null -eq $slotsRaw) { throw 'queue snapshot effective_slots is null' }
    if ($slotsRaw -is [bool]) { throw 'queue snapshot effective_slots is not an integer' }
    $slots = 0
    try { $slots = [int]$slotsRaw }
    catch { throw "queue snapshot effective_slots is not an integer: $slotsRaw" }
    if ($slots -lt 0) { throw "queue snapshot effective_slots is negative: $slots" }

    if (-not (Test-GuardProp $obj 'items')) {
        throw 'queue snapshot missing items'
    }
    $itemsRaw = Get-GuardProp $obj 'items' $null
    if ($null -eq $itemsRaw) { throw 'queue snapshot items is null' }
    if ($itemsRaw -is [string]) { throw 'queue snapshot items must be an array' }
    $items = @($itemsRaw)

    $queueReasonRaw = Get-GuardProp $obj 'reason' ''
    $queueReason = ''
    if ($null -ne $queueReasonRaw) { $queueReason = [string]$queueReasonRaw }

    if ($status -eq 'ERROR') {
        $msg = 'queue status ERROR'
        if (-not [string]::IsNullOrWhiteSpace($queueReason)) { $msg = "queue status ERROR: $queueReason" }
        return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'ERROR' -Actionable $false -ExitCode 2 `
            -QueueStatus $status -EffectiveSlots $slots -ReadyCount @($items).Count -TaskIds @() -DispatchPlan @() `
            -Reason $msg -Run $Run -LoopFlag $LoopFlag -ExitReason 'error' -ErrorText $msg)
    }

    if ($status -ne 'GO') {
        $reason = "queue status $status; no dispatch action"
        if (-not [string]::IsNullOrWhiteSpace($queueReason)) { $reason = "$reason ($queueReason)" }
        return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'HELD' -Actionable $false -ExitCode 0 `
            -QueueStatus $status -EffectiveSlots $slots -ReadyCount @($items).Count -TaskIds @() -DispatchPlan @() `
            -Reason $reason -Run $Run -LoopFlag $LoopFlag -ExitReason 'held')
    }

    $taskIds = @()
    foreach ($it in $items) {
        if ($null -eq $it) { throw 'queue item is null' }
        if (-not (Test-GuardProp $it 'id')) { throw 'queue item missing id' }
        $id = [string](Get-GuardProp $it 'id' '')
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'queue item has empty id' }
        $taskIds += $id
    }
    $count = @($items).Count

    if ($count -eq 0) {
        return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'EMPTY' -Actionable $false -ExitCode 0 `
            -QueueStatus $status -EffectiveSlots $slots -ReadyCount 0 -TaskIds @() -DispatchPlan @() `
            -Reason 'no dispatch-ready tasks' -Run $Run -LoopFlag $LoopFlag -ExitReason 'empty')
    }

    if ($slots -le 0) {
        return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'SATURATED' -Actionable $false -ExitCode 0 `
            -QueueStatus $status -EffectiveSlots 0 -ReadyCount $count -TaskIds $taskIds -DispatchPlan @() `
            -Reason "$count dispatch-ready task(s) but 0 free slots" -Run $Run -LoopFlag $LoopFlag -ExitReason 'saturated')
    }

    $plan = @()
    foreach ($it in $items) {
        $id = [string](Get-GuardProp $it 'id' '')
        $title = [string](Get-GuardProp $it 'title' '')
        $agent = [string](Get-GuardProp $it 'agent' '')
        $priority = 0
        try { $priority = [int](Get-GuardProp $it 'priority' 0) } catch { $priority = 0 }
        $issue = Get-GuardProp $it 'issue' $null
        $issueRef = ''
        if ($null -ne $issue -and -not [string]::IsNullOrWhiteSpace([string]$issue)) {
            $issueRef = " (issue #" + [string]$issue + ")"
        }
        $files = @()
        $filesRaw = Get-GuardProp $it 'files' @()
        foreach ($f in @($filesRaw)) {
            if ($null -eq $f) { continue }
            $fs = [string]$f
            if ($fs -ne '') { $files += $fs }
        }
        $brief = ("Task {0}{1}: {2}. Read the issue/board acceptance criteria, make the smallest change, run the matching tests, commit only changed files on your worktree branch, and report the branch name plus git diff --stat. {3}" -f $id, $issueRef, $title, $script:IsolationReminder)
        $plan += [ordered]@{
            task_id            = $id
            title              = $title
            agent              = $agent
            priority           = $priority
            issue              = $issue
            files              = @($files)
            brief_template     = $brief
            isolation_reminder = $script:IsolationReminder
        }
    }

    return (New-GuardResult -CheckedAt $CheckedAt -Verdict 'IDLE_CAPACITY' -Actionable $true -ExitCode 1 `
        -QueueStatus $status -EffectiveSlots $slots -ReadyCount $count -TaskIds $taskIds -DispatchPlan $plan `
        -Reason "$count dispatch-ready task(s) with $slots free slot(s)" -Run $Run -LoopFlag $LoopFlag -ExitReason 'idle-capacity')
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------
if ($MyInvocation.InvocationName -ne '.') {
    $loopMode = ($Loop -and -not $Once)
    $run = 0

    try {
        $checkedAt = Get-GuardCheckedAt -FixedNow $Now
    }
    catch {
        $errResult = New-GuardErrorResult -CheckedAt (Format-GuardIso ([DateTimeOffset]::UtcNow)) -Message $_.Exception.Message -Run 0 -LoopFlag $loopMode
        Write-GuardResult -Result $errResult
        exit 2
    }

    $resolvedQueueScript = $QueueScript
    if ([string]::IsNullOrWhiteSpace($QueueJson)) {
        if ([string]::IsNullOrWhiteSpace($resolvedQueueScript)) {
            $resolvedQueueScript = Join-Path $script:GuardScriptDir 'swarm-queue.ps1'
        }
        if (Test-Path -LiteralPath $resolvedQueueScript -PathType Leaf) {
            $resolvedQueueScript = (Resolve-Path -LiteralPath $resolvedQueueScript).Path
        }
    }

    $deadline = $null
    if ($loopMode) {
        $minutes = [Math]::Max(0.0005, [double]$MaxMinutes)
        $deadline = (Get-Date).AddMinutes($minutes)
    }

    $lastResult = $null
    while ($true) {
        $run++
        $result = $null
        try {
            $passCheckedAt = Get-GuardCheckedAt -FixedNow $Now
            $text = ''
            if (-not [string]::IsNullOrWhiteSpace($QueueJson)) {
                $text = Read-GuardQueueJsonInput -Value $QueueJson
            }
            else {
                if (-not (Test-Path -LiteralPath $resolvedQueueScript -PathType Leaf)) {
                    throw "queue script not found: $resolvedQueueScript"
                }
                $projectFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Project)
                $qrun = Invoke-GuardQueueScript -ScriptPath $resolvedQueueScript -ScriptArgs @('-Project', $projectFull, '-Once', '-Json')
                if ($qrun.ExitCode -notin @(0, 2, 3)) {
                    throw "queue script exited $($qrun.ExitCode): $($qrun.Text)"
                }
                $text = $qrun.Text
            }
            $result = Invoke-GuardEvaluation -Text $text -CheckedAt $passCheckedAt -Run $run -LoopFlag $loopMode
        }
        catch {
            $result = New-GuardErrorResult -CheckedAt $checkedAt -Message $_.Exception.Message -Run $run -LoopFlag $loopMode
        }

        $code = [int]$result['exit_code']
        if ($code -eq 2) {
            Write-GuardResult -Result $result
            exit 2
        }
        if ($result['verdict'] -eq 'IDLE_CAPACITY') {
            Write-GuardResult -Result $result
            exit 1
        }
        if (-not $loopMode) {
            Write-GuardResult -Result $result
            exit 0
        }

        $lastResult = $result
        $nowDt = Get-Date
        if ($null -ne $deadline -and $nowDt -ge $deadline) {
            $lastResult['exit_reason'] = 'timeout'
            Write-GuardResult -Result $lastResult
            exit 0
        }
        $sleepSec = [Math]::Max(1, $IntervalSec)
        if ($null -ne $deadline) {
            $remaining = ($deadline - $nowDt).TotalSeconds
            if ($remaining -le 0) {
                $lastResult['exit_reason'] = 'timeout'
                Write-GuardResult -Result $lastResult
                exit 0
            }
            if ($remaining -lt $sleepSec) { $sleepSec = $remaining }
        }
        $ms = [int][Math]::Max(1, [Math]::Round($sleepSec * 1000))
        Start-Sleep -Milliseconds $ms
    }
}
