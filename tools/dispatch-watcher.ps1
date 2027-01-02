#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-token gate-release watcher for tools/dispatch-queue.json (T542 / #712).

.DESCRIPTION
    Polls dispatch-gate.ps1 -Dequeue -Json on an interval using PowerShell only
    (no model, no tokens) until the requested ticket is released, then writes a
    machine-readable marker. Designed to be called from an OpenCode automation
    with -Once every 2 minutes as a `type: shell` action, or standalone with
    -IntervalSec/-TimeoutSec for a bounded wait.

    On GO, the watcher checks the queue head before dequeuing so that a higher
    priority ticket for another task is never consumed on behalf of -Ticket.

.EXAMPLE
    pwsh -NoProfile -File tools/dispatch-watcher.ps1 -Once -Ticket T540-verifier -Json

.EXAMPLE
    pwsh -NoProfile -File tools/dispatch-watcher.ps1 -Ticket T540-verifier -IntervalSec 15 -TimeoutSec 600 -Json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Ticket,

    [switch]$Once,

    [int]$IntervalSec = 15,

    [int]$TimeoutSec = 0,          # 0 = no timeout unless -Once (single poll)

    [string]$MarkerPath = '',

    [string]$GatePath = (Join-Path $PSScriptRoot 'dispatch-gate.ps1'),
    # T1393/#1387: board scope forwarded to dispatch-gate.ps1
    [string]$Project = '',

    [string]$QueuePath = (Join-Path $PSScriptRoot 'dispatch-queue.json'),

    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ($IntervalSec -lt 1) { throw '-IntervalSec must be >= 1' }
if ($TimeoutSec -lt 0) { throw '-TimeoutSec must be >= 0' }
if (-not (Test-Path -LiteralPath $GatePath)) { throw "dispatch-gate.ps1 not found: $GatePath" }
if (-not $MarkerPath) { $MarkerPath = Join-Path $PSScriptRoot ("$Ticket-released.marker") }

# T541 / #695 item 2: self-exclusion - the watcher must not count against the
# gate threshold it waits on (self-referential deadlock). T541-capable gates
# read DISPATCH_GATE_IGNORE_PIDS (child processes inherit it); pre-T541 gate
# copies ignore the variable, so this stays backward compatible.
if (-not $env:DISPATCH_GATE_IGNORE_PIDS) { $env:DISPATCH_GATE_IGNORE_PIDS = [string]$PID }

function ConvertTo-WatcherJson {
    param($Obj)
    return ($Obj | ConvertTo-Json -Depth 8 -Compress)
}

function Read-QueueTickets {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($null -eq $j.tickets) { return @() }
        return @($j.tickets)
    } catch {
        return @()
    }
}

function Get-HeadTicket {
    param([object[]]$Tickets)
    if (@($Tickets).Count -eq 0) { return $null }
    $sorted = @($Tickets | Sort-Object -Property @{ Expression = { -1 * [int]$_.priority } }, @{ Expression = { [int]$_.seq } })
    if ($sorted.Count -eq 0) { return $null }
    return [string]$sorted[0].ticket
}

$deadline = if ($TimeoutSec -gt 0) { [DateTime]::UtcNow.AddSeconds($TimeoutSec) } else { [datetime]::MaxValue }
$polls = 0
$result = $null

while ($true) {
    $polls++
    $now = [DateTimeOffset]::UtcNow.ToString('o')

    # Inspect the queue head BEFORE consuming anything: -Dequeue releases the
    # highest-priority ticket on GO, so only consume when -Ticket is at the head.
    $head = Get-HeadTicket -Tickets (Read-QueueTickets -Path $QueuePath)
    $gateOutput = $null
    $gateExit = 0

    if ($head -eq $Ticket) {
        $gateArgs = @('-NoProfile','-File',$GatePath,'-Dequeue','-Json'); if ($Project) { $gateArgs += @('-Project',$Project) }; $gateOutput = (& pwsh @gateArgs 2>&1 | Out-String)
        $gateExit = $LASTEXITCODE
    } else {
        # Non-destructive gate probe: HOLD leaves the queue untouched; GO with a
        # different head means our ticket must not be consumed yet.
        $gateArgs = @('-NoProfile','-File',$GatePath,'-QueueStatus','-Json'); if ($Project) { $gateArgs += @('-Project',$Project) }; $gateOutput = (& pwsh @gateArgs 2>&1 | Out-String)
        $gateExit = $LASTEXITCODE
        if ($gateExit -eq 0) {
            $statusObj = $null
            try { $statusObj = $gateOutput.Trim() | ConvertFrom-Json } catch {}
            if ($statusObj -and $statusObj.verdict -eq 'OK' -and $statusObj.releaseReady -eq $true) {
                # Gate is clear; call -Dequeue with -NoRecord so no other ticket is removed,
                # then confirm our ticket is still queued and will be next.
                $gateArgs = @('-NoProfile','-File',$GatePath,'-Dequeue','-NoRecord','-Json'); if ($Project) { $gateArgs += @('-Project',$Project) }; $null = (& pwsh @gateArgs 2>&1 | Out-String)
            }
        }
    }

    $parsed = $null
    try { $parsed = $gateOutput.Trim() | ConvertFrom-Json } catch {}

    $verdict = if ($parsed -and $parsed.verdict) { [string]$parsed.verdict } else { 'UNKNOWN' }
    $released = @()
    if ($parsed -and $parsed.released) { $released = @($parsed.released | ForEach-Object { [string]$_ }) }
    $reason = if ($parsed -and $parsed.reason) { [string]$parsed.reason } else { '' }

    if ($head -eq $Ticket -and $verdict -eq 'GO' -and ($released -contains $Ticket -or @($released).Count -eq 0)) {
        $markerDir = Split-Path -Parent $MarkerPath
        if ($markerDir -and -not (Test-Path -LiteralPath $markerDir)) {
            New-Item -ItemType Directory -Force -Path $markerDir | Out-Null
        }
        $marker = [ordered]@{
            ticket    = $Ticket
            verdict   = 'GO'
            at        = $now
            polls     = $polls
            gateExit  = $gateExit
            reason    = $reason
            markerFor = 'dispatch-verifier'
        }
        Add-Content -LiteralPath $MarkerPath -Value (ConvertTo-WatcherJson $marker) -Encoding UTF8
        $result = [ordered]@{
            at         = $now
            verdict    = 'RELEASED'
            ticket     = $Ticket
            polls      = $polls
            markerPath = $MarkerPath
            reason     = $reason
        }
        if ($Json) { Write-Output (ConvertTo-WatcherJson $result) }
        else { Write-Host "[dispatch-watcher] RELEASED $Ticket -> $MarkerPath" }
        exit 0
    }

    $holdResult = [ordered]@{
        at         = $now
        verdict    = 'HOLD'
        ticket     = $Ticket
        head       = $head
        polls      = $polls
        gateVerdict = $verdict
        reason     = $reason
        markerPath = $MarkerPath
    }

    if ($Once -or [DateTime]::UtcNow -ge $deadline) {
        $result = $holdResult
        if ($Json) { Write-Output (ConvertTo-WatcherJson $result) }
        else { Write-Host "[dispatch-watcher] HOLD $Ticket (head=$head, reason=$reason)" }
        exit 2
    }

    Start-Sleep -Seconds $IntervalSec
}
