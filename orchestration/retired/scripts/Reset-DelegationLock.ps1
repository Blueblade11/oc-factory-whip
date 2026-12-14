<#
.SYNOPSIS
    Recovery tool: releases a stale or orphaned global delegation lock.
.DESCRIPTION
    Task state is NEVER modified by this script. It only removes the lock file
    and records the recovery in state\_recovery.jsonl, so the orchestrator can
    decide how to finish or cancel the interrupted task. Without -Force the
    script refuses to release a lock younger than policy.lock.stale_after_minutes.
.EXAMPLE
    .\Reset-DelegationLock.ps1 -Reason "specialist subagent crashed"
    .\Reset-DelegationLock.ps1 -Reason "known-good state after incident" -Force
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Reason,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')

$Registry = Get-Registry
$lockPath = Get-LockPath
$out = [ordered]@{ ok = $false; reason = $Reason }

if (-not (Test-Path $lockPath)) {
    $out.ok = $true
    $out.note = 'no lock present'
    $out | ConvertTo-Json -Depth 6
    exit 0
}

$lock = Get-GlobalLock
$age_minutes = $null
$stale = $false
if ($null -ne $lock -and -not $lock.corrupted -and $lock.acquired_utc) {
    try {
        $acquired = ConvertTo-UtcDateTime $lock.acquired_utc
        $age_minutes = [math]::Round(((Get-Date).ToUniversalTime() - $acquired).TotalMinutes, 1)
        $stale = $age_minutes -gt $Registry.policy.lock.stale_after_minutes
    }
    catch { }
}

if (-not $stale -and -not $Force) {
    $out.error = "lock is only ${age_minutes} minutes old (stale threshold: $($Registry.policy.lock.stale_after_minutes) min). Re-run with -Force if you are certain no delegation is active."
    $out.lock = $lock
    $out | ConvertTo-Json -Depth 8
    exit 2
}

Release-GlobalLock -LockPath $lockPath
Add-JsonlEvent -Path (Join-Path (Get-StateRoot) '_recovery.jsonl') -Event ([ordered]@{
        utc         = (Get-UtcNow)
        action      = 'lock-released'
        reason      = $Reason
        forced      = [bool]$Force
        age_minutes = $age_minutes
        lock        = $lock
        gpu_used_mib = (Get-GpuUsedMib)
    })

$out.ok = $true
$out.released = $true
$out.lock = $lock
$out.age_minutes = $age_minutes
$out.note = 'Task state was NOT modified. Inspect the interrupted task with Get-DelegationState.ps1 and finish or cancel it explicitly.'
$out | ConvertTo-Json -Depth 8
exit 0
