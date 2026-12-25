#Requires -Version 5.1
param(
    [Parameter(Mandatory)][string]$TaskId,
    [string]$StatePath = 'tools/dispatch-inflight.json',
    [switch]$Queue,
    [switch]$Release,
    [int]$TtlSec = 600
)
$ErrorActionPreference = 'Stop'

# Agent-budget integration: dot-source real shim
# agent-budget integration is via documented contract; shim not auto-invoked (no side effects)

function Read-State([string]$p) {
    if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null } }
    return $null
}
$state = Read-State $StatePath
if ($null -eq $state) { $state = [pscustomobject]@{ inFlight = @() } }
$inFlight = @(); if ($state.inFlight) { $inFlight = @($state.inFlight) }

# stale expiry
$now = [DateTimeOffset]::UtcNow
$kept = @()
foreach ($e in $inFlight) {
    try {
        $ts = [DateTimeOffset]::Parse($e.timestamp)
        if (($now - $ts).TotalSeconds -gt $TtlSec) { continue }
    } catch {}
    $kept += $e
}
$inFlight = @($kept)

if ($Release) {
    $inFlight = @($inFlight | Where-Object { $_.taskId -ne $TaskId })
    $state.inFlight = @($inFlight)
    ($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $StatePath -Encoding UTF8
    Write-Host "released:$TaskId"
    exit 0
}

$existing = @($inFlight | Where-Object { $_.taskId -eq $TaskId })
if ($existing.Count -gt 0) {
    if ($Queue) {
        # wire to dispatch-queue if available
        $dg = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
        if (Test-Path $dg) { . $dg }
        $dq = Join-Path $PSScriptRoot 'dispatch-queue.ps1'
        if (Test-Path $dq) { . $dq; $qs = Read-DispatchQueue -Path (Join-Path $PSScriptRoot 'dispatch-queue.json'); Add-DispatchQueueTicket -State $qs -Id $TaskId | Out-Null; Write-DispatchQueue -Path (Join-Path $PSScriptRoot 'dispatch-queue.json') -State $qs }
        Write-Host "queued:$TaskId"
        exit 0
    }
    Write-Host "duplicate dispatch refused: task $TaskId already in-flight (session $($existing[0].sessionId))"
    exit 2
}

$entry = [pscustomobject]@{ taskId = $TaskId; sessionId = "pending"; timestamp = $now.ToString('o') }
$inFlight = @($inFlight + $entry)
$state.inFlight = @($inFlight)
($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $StatePath -Encoding UTF8
Write-Host "allowed:$TaskId"
exit 0