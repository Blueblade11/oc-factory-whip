#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic D-224 same-session model-swap ledger (#513 / T409).

.DESCRIPTION
    On HTTP 429 / quota exhaustion OR explicit owner-directed model cutover,
    the orchestrator swaps the model INSIDE the same subagent session (resume via
    subagent with sessionID + chosen model + identical brief) instead of spawning
    a duplicate worker for the same task. Canonical LF/UTF-8-no-BOM JSON at
    orchestration/state/agent-fallback-ledger.json. Never kills processes or
    mutates the task board. Verbs: record, swap, force-swap, close, audit.

    'swap' advances to the next untried entry of fallback_chain (429 behavior).
    'force-swap' requires -Model and jumps directly to that exact model (owner
    cutover / session-scoped reroute), recording the override in the swap history.
    Both emit the exact resume line: sessionID, agent role, model, brief.

    D-224 audit trail (#1064): every record/swap appends to the entry's `swaps`
    history ({at, action, fromModel, toModel, reason, sessionId}) so each swap
    logs model, reason and timestamp; `audit` reports swaps per active entry.
#>
[CmdletBinding()]
param(
    [ValidateSet('record','swap','force-swap','close','audit')][string]$Action = 'audit',
    [string]$TaskId = '',
    [string]$SessionId = '',
    [string]$Model = '',
    [string]$Agent = '',
    [string[]]$FallbackChain = @(),
    [string]$Reason = '',
    [string]$LedgerPath = '',
    [string]$BudgetPath = '',
    [string]$Now = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
if (-not $LedgerPath) { $LedgerPath = Join-Path $repoRoot '.harness\agent-fallback-ledger.json' }
if (-not $BudgetPath) { $BudgetPath = Join-Path $repoRoot 'orchestration\state\agent-budget.json' }
$nowT = if ($Now) { [DateTimeOffset]::Parse($Now) } else { [DateTimeOffset]::UtcNow }
$stamp = $nowT.ToUniversalTime().ToString('o')

function Read-JsonSafe([string]$Path, $Default) {
    if (-not (Test-Path -LiteralPath $Path)) { return $Default }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
        return ($raw | ConvertFrom-Json)
    } catch { return $Default }
}
function Flatten($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [string] -or $Value -is [bool] -or $Value.GetType().IsPrimitive) { return $Value }
    if ($Value -is [System.Array] -or $Value -is [System.Collections.IList]) {
        $a = New-Object 'System.Collections.Generic.List[object]'
        foreach ($i in @($Value)) { $a.Add((Flatten $i)) }
        return $a.ToArray()
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $Value.Keys) { $h[[string]$k] = Flatten $Value[$k] }
        return $h
    }
    if ($Value -is [pscustomobject]) {
        $h = @{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = Flatten $p.Value }
        return $h
    }
    return [string]$Value
}
function Save-Ledger([string]$Path, [hashtable]$Entries, [string]$Stamp) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $sorted = @{}
    foreach ($k in ($Entries.Keys | Sort-Object)) { $sorted[[string]$k] = Flatten $Entries[$k] }
    $doc = @{ version = 1; updatedAt = $Stamp; entries = $sorted }
    $json = ($doc | ConvertTo-Json -Depth 8 -Compress).Replace("`r`n","`n").Replace("`r","`n")
    [System.IO.File]::WriteAllText($Path, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
}
function Get-DefaultChain {
    $sel = Join-Path $repoRoot 'tools\worker-model-select.ps1'
    if (Test-Path -LiteralPath $sel) {
        try {
            $out = & (Get-Process -Id $PID | Select-Object -ExpandProperty Path) -NoProfile -ExecutionPolicy Bypass -File $sel -Depth 1 2>$null | Out-String
            $j = $out | ConvertFrom-Json
            if ($j -and $j.fallback_chain) { return @($j.fallback_chain | ForEach-Object { [string]$_ }) }
        } catch { }
    }
    return @('opencode-go/beam-contributor','opencode-go/iceman-contributor-free','commandcode/deepseek/deepseek-v4.1-flash')
}

$loaded = Read-JsonSafe $LedgerPath $null
$entries = @{}
if ($null -ne $loaded -and $null -ne $loaded.entries) {
    foreach ($p in $loaded.entries.PSObject.Properties) {
        $h = @{}
        foreach ($vp in $p.Value.PSObject.Properties) {
            if ($vp.Name -eq 'swaps' -and $vp.Value -is [System.Array]) {
                # Preserve the per-swap audit history as objects, not strings.
                $hist = New-Object System.Collections.Generic.List[object]
                foreach ($item in @($vp.Value)) {
                    if ($null -eq $item) { continue }
                    $row = @{}
                    foreach ($ip in $item.PSObject.Properties) { $row[[string]$ip.Name] = $ip.Value }
                    $hist.Add($row)
                }
                $h[$vp.Name] = $hist.ToArray()
            }
            else {
                $h[$vp.Name] = if ($vp.Value -is [System.Array]) { @($vp.Value | ForEach-Object { [string]$_ }) } else { $vp.Value }
            }
        }
        $entries[[string]$p.Name] = $h
    }
}

switch ($Action) {
    'record' {
        if (-not $TaskId -or -not $SessionId) { throw "record requires -TaskId and -SessionId" }
        if ($entries.ContainsKey($TaskId) -and $entries[$TaskId].status -in @('active','swapped') -and $entries[$TaskId].sessionId -ne $SessionId) {
            throw "D-224 refusal: task '$TaskId' already has active session '$($entries[$TaskId].sessionId)' (next_model=$($entries[$TaskId].nextModel)). Resume that session instead of spawning a new worker."
        }
        $chain = if ($FallbackChain.Count -gt 0) {
            @($FallbackChain | ForEach-Object { ([string]$_ -split ',') } | ForEach-Object { $_.Trim("'","`"",' ') } | Where-Object { $_ })
        } else { Get-DefaultChain }
        $first = if ($Model) { $Model } elseif ($chain.Count -gt 0) { $chain[0] } else { '' }
        $recordReason = if ($Reason) { $Reason } else { 'initial dispatch' }
        $entries[$TaskId] = @{
            taskId = $TaskId; sessionId = $SessionId; worktree = ''
            originalModel = $first; attemptedModels = @($first); fallbackChain = $chain
            nextModel = ''; status = 'active'; recordedAt = $stamp; updatedAt = $stamp
            swaps = @(@{ at = $stamp; action = 'record'; fromModel = ''; toModel = $first; reason = $recordReason; sessionId = $SessionId })
        }
        Save-Ledger $LedgerPath $entries $stamp
        Write-Output "recorded $TaskId -> $SessionId (model=$first, chain=$($chain -join ','))"
    }
    { $_ -in @('swap','force-swap') } {
        if (-not $TaskId) { throw "$Action requires -TaskId" }
        if (-not $entries.ContainsKey($TaskId)) { throw "D-224 refusal: no active ledger entry for '$TaskId'; record the original session first." }
        $e = $entries[$TaskId]
        if ($e.status -notin @('active','swapped')) { throw "D-224 refusal: task '$TaskId' ledger status is '$($e.status)' (closed)." }
        if ($SessionId -and $e.sessionId -ne $SessionId) {
            throw "D-224 refusal: ledger session '$($e.sessionId)' != requested '$SessionId' for '$TaskId'."
        }
        $attempted = @($e.attemptedModels | Where-Object { $_ })
        $chain = @($e.fallbackChain | Where-Object { $_ })
        if ($Action -eq 'force-swap') {
            if (-not $Model) { throw "force-swap requires -Model (owner-directed explicit target)" }
            $next = $Model
            if (-not $Reason) { throw "force-swap requires -Reason (owner-directed cutover)" }
        } elseif ($Model) {
            # Explicit -Model override wins over chain walk (avoids silent route to a quota-exhausted candidate).
            $next = $Model
        } else {
            $next = $null
            foreach ($m in $chain) { if ($attempted -notcontains $m) { $next = $m; break } }
            if (-not $next) {
                Write-Output "ESCALATION REQUIRED: D-224 fallback_chain exhausted for task '$TaskId' ($($attempted -join ',')). Do NOT spawn a duplicate worker - ask owner or reopen with explicit escalation."
                exit 3
            }
        }
        $prevModel = ''
        if (@($attempted).Count -gt 0) { $prevModel = [string]@($attempted)[@($attempted).Count - 1] }
        $attempted += $next
        $e.attemptedModels = @($attempted)
        $e.nextModel = $next
        $e.status = 'swapped'
        $e.updatedAt = $stamp
        $e.lastSwapAt = $stamp
        $swapReason = if ($Reason) { $Reason } else { 'model swap' }
        if ($Reason) { $e.lastReason = $Reason }
        $history = New-Object System.Collections.Generic.List[object]
        foreach ($sw in @($e.swaps)) { if ($null -ne $sw) { $history.Add($sw) } }
        $history.Add(@{ at = $stamp; action = $Action; fromModel = $prevModel; toModel = $next; reason = $swapReason; sessionId = [string]$e.sessionId })
        $e.swaps = $history.ToArray()
        $entries[$TaskId] = $e
        Save-Ledger $LedgerPath $entries $stamp
        $agentRole = if ($Agent) { $Agent } else { 'implementer|verifier (from task board)' }
        $variant = if ($next -match '#') { '' } else { '#none' }
        Write-Output "D-224 SAME-SESSION SWAP (no new worker):"
        Write-Output "1. tools.opencode.session.interrupt(sessionID='$($e.sessionId)')"
        Write-Output "2. subagent(agent='$agentRole', sessionID='$($e.sessionId)', model='$next$variant', brief=<identical original brief for $TaskId>)"
    }
    'close' {
        if (-not $TaskId) { throw "close requires -TaskId" }
        if (-not $entries.ContainsKey($TaskId)) { Write-Output "no entry for '$TaskId'"; exit 0 }
        $e = $entries[$TaskId]
        $e.status = 'closed'; $e.closedAt = $stamp; $e.updatedAt = $stamp
        if ($Reason) { $e.closeReason = $Reason }
        $entries[$TaskId] = $e
        Save-Ledger $LedgerPath $entries $stamp
        Write-Output "closed $TaskId (session=$($e.sessionId))"
    }
    'audit' {
        $budget = Read-JsonSafe $BudgetPath @{ slots = @() }
        $slots = @($budget.slots | Where-Object { $_ })
        $active = @($entries.Values | Where-Object { $_.status -in @('active','swapped') })
        $activeIds = @($active | ForEach-Object { [string]$_.taskId })
        $staleSlots = @($slots | Where-Object { $activeIds -notcontains [string]$_.task_id } | ForEach-Object { [string]$_.task_id } | Sort-Object)
        $missingSlots = @($active | Where-Object { @($slots | Where-Object { [string]$_.task_id -eq [string]$_.taskId }).Count -eq 0 } | ForEach-Object { [string]$_.taskId } | Sort-Object)
        $activeReport = @($active | ForEach-Object {
            [ordered]@{ taskId=$_.taskId; sessionId=$_.sessionId; status=$_.status; nextModel=$_.nextModel; attemptedModels=@($_.attemptedModels); swapCount=@($_.swaps).Count; swaps=@($_.swaps) }
        })
        $report = [ordered]@{
            at = $stamp; activeSessions = $active.Count; budgetSlots = $slots.Count
            staleSlots = @($staleSlots); sessionsWithoutSlot = @($missingSlots); active = $activeReport
        }
        if ($Json) { $report | ConvertTo-Json -Depth 8 }
        else {
            Write-Output "D-224 audit: activeSessions=$($active.Count) budgetSlots=$($slots.Count) staleSlots=$($staleSlots.Count) sessionsWithoutSlot=$($missingSlots.Count)"
            foreach ($a in $report.active) { Write-Output "  $($a.taskId) session=$($a.sessionId) status=$($a.status) next=$($a.nextModel)" }
        }
    }
}
