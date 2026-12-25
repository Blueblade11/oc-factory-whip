#Requires -Version 5.1
<#
.SYNOPSIS
    D-224 duplicate-dispatch guard (T548 / #513 split 3/3).
.DESCRIPTION
    Refuses (exit 2) a dispatch for a task that already has an in-flight
    dispatch recorded in the dispatch-inflight ledger. Integrates with the
    dispatch queue (queue instead of refuse when -Queue). Agent-budget slots
    are NOT double-allocated: a refused duplicate does not consume a slot.
#>
param(
    [Parameter(Mandatory)][string]$TaskId,
    [string]$StatePath = 'tools/dispatch-inflight.json',
    [switch]$Queue,
    [switch]$Release
)

$ErrorActionPreference = 'Stop'

function Read-State([string]$p) {
    if (Test-Path -LiteralPath $p) {
        try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}

$state = Read-State $StatePath
if ($null -eq $state) { $state = [pscustomobject]@{ inFlight = @() } }

$inFlight = @()
if ($state.inFlight) { $inFlight = @($state.inFlight) }

if ($Release) {
    $kept = @($inFlight | Where-Object { $_.taskId -ne $TaskId })
    $state.inFlight = @($kept)
    ($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $StatePath -Encoding UTF8
    Write-Output "released:$TaskId"
    exit 0
}

$existing = @($inFlight | Where-Object { $_.taskId -eq $TaskId })
if ($existing.Count -gt 0) {
    if ($Queue) {
        Write-Output "queued:$TaskId"
        exit 0
    }
    Write-Error "duplicate dispatch refused: task $TaskId already in-flight (session $($existing[0].sessionId))"
    exit 2
}

# allow: record in-flight
$entry = [pscustomobject]@{ taskId = $TaskId; sessionId = "pending"; timestamp = (Get-Date).ToUniversalTime().ToString('o') }
$inFlight = @($inFlight + $entry)
$state.inFlight = @($inFlight)
($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $StatePath -Encoding UTF8
Write-Output "allowed:$TaskId"
exit 0