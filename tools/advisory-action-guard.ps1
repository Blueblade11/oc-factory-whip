#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic advisory->actionable guard (T1140 / #1152, bridge for #1095).

.DESCRIPTION
    Reads the machine-local advisory ledger written by tools/advisory-ledger.ps1
    and flags every OPEN entry that is past its TTL and lacks a recorded
    action (action_ref) or explicit no-action reason. This is the consumer side
    of the "advisories always produce an actionable" rule: a dangling advisory
    becomes a failing guard verdict, never a silent flag.

    Idempotent: the guard only reads the ledger and computes a verdict; it
    never creates issues/tasks itself and never mutates the ledger. The
    orchestrator/cron consumer acts on non-zero exit by filing ONE issue +
    board task per unique (tool, payload_hash), then resolving the entry via
    tools/advisory-ledger.ps1 -Verb resolve.

    CI-safe: -CheckOnly (default) is side-effect-free; it exits non-zero when
    overdue entries exist. Pass -Summary to print the actionable list.

    Read-only with respect to the repository and live config. Never calls a
    model, the network, or gh.

.PARAMETER LedgerPath
    Ledger JSON path (default: <Root>/.harness/state/advisory-ledger.json).

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER Now
    Override the current UTC time (ISO-8601) for deterministic tests.

.PARAMETER Json
    Emit a single JSON object instead of human-readable lines.

.EXAMPLE
    pwsh -NoProfile -File tools/advisory-action-guard.ps1 -Root . -Summary

.NOTES
    Exit codes: 0 = no overdue open entries, 1 = overdue entries found
    (advisory->actionable required), 2 = usage/IO error.
    Compatible with Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$LedgerPath = '',
    [string]$Root = '',
    [string]$Now = '',
    [switch]$Summary,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output 'advisory-action-guard: ERROR: root not found'
    exit 2
}
$rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
    $LedgerPath = Join-Path $rootFull '.harness/state/advisory-ledger.json'
}
$ledgerFull = [System.IO.Path]::GetFullPath($LedgerPath)

$nowUtc = [DateTime]::UtcNow   # T1158: tz-immune UTC (Get-Date shifts on corrupt tzdata)
if (-not [string]::IsNullOrWhiteSpace($Now)) {
    try { $nowUtc = [DateTime]::Parse($Now).ToUniversalTime() }
    catch {
        Write-Output "advisory-action-guard: ERROR: invalid -Now value: $Now"
        exit 2
    }
}

$overdue = New-Object 'System.Collections.Generic.List[object]'
$openCount = 0
$resolvedCount = 0
$total = 0

if (Test-Path -LiteralPath $ledgerFull -PathType Leaf) {
    try { $parsed = ([System.IO.File]::ReadAllText($ledgerFull)) | ConvertFrom-Json }
    catch {
        Write-Output "advisory-action-guard: ERROR: ledger not valid JSON: $($_.Exception.Message)"
        exit 2
    }
    $entries = @()
    if ($null -ne $parsed.entries) { $entries = @($parsed.entries) }
    $total = $entries.Count
    foreach ($e in $entries) {
        if ([string]$e.status -eq 'resolved') { $resolvedCount++; continue }
        $openCount++
        $hasAction = -not [string]::IsNullOrWhiteSpace([string]$e.action_ref)
        $hasReason = -not [string]::IsNullOrWhiteSpace([string]$e.no_action_reason)
        if ($hasAction -or $hasReason) { continue }
        $ttl = 24.0
        if ($null -ne $e.ttl_hours) { $ttl = [double]$e.ttl_hours }
        $ts = [DateTime]::MinValue
        if ($null -ne $e.ts) {
            if ($e.ts -is [DateTime]) {
                $ts = ([DateTime]$e.ts).ToUniversalTime()
            }
            elseif (-not [string]::IsNullOrWhiteSpace([string]$e.ts)) {
                try { $ts = [DateTime]::Parse([string]$e.ts).ToUniversalTime() } catch { $ts = [DateTime]::MinValue }
            }
        }
        if ($ts -eq [DateTime]::MinValue) {
            $overdue.Add([pscustomobject]@{ id = [string]$e.id; tool = [string]$e.tool; payload_hash = [string]$e.payload_hash; ts = [string]$e.ts; ttl_hours = $ttl; reason = 'missing-or-invalid-ts' })
            continue
        }
        $ageHours = ($nowUtc - $ts).TotalHours
        if ($ageHours -gt $ttl) {
            $overdue.Add([pscustomobject]@{
                id           = [string]$e.id
                tool         = [string]$e.tool
                payload_hash = [string]$e.payload_hash
                ts           = [string]$e.ts
                ttl_hours    = $ttl
                age_hours    = [Math]::Round($ageHours, 2)
                reason       = 'open-past-ttl-without-action'
            })
        }
    }
}

$status = $(if ($overdue.Count -eq 0) { 'PASS' } else { 'FAIL' })

if ($Json) {
    $out = [ordered]@{
        status     = $status
        ledger     = $ledgerFull
        now        = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
        total      = $total
        open       = $openCount
        resolved   = $resolvedCount
        overdue    = $overdue.ToArray()
        action_required = ($overdue.Count -gt 0)
    }
    Write-Output ($out | ConvertTo-Json -Depth 6)
}
else {
    Write-Host '[advisory-action-guard] advisory->actionable bridge (read-only, 0 tokens)'
    if ($overdue.Count -eq 0) {
        Write-Host ("advisory-action-guard: PASS (open=$openCount resolved=$resolvedCount total=$total)")
    }
    else {
        foreach ($o in $overdue) {
            Write-Host ("FAIL  {0}  tool={1}  age={2}h ttl={3}h  {4}" -f $o.id, $o.tool, $o.age_hours, $o.ttl_hours, $o.reason)
        }
        Write-Host ("advisory-action-guard: FAIL ({0} overdue open entries over {1} total)" -f $overdue.Count, $total)
        if ($Summary) {
            Write-Host 'ACTION REQUIRED: file ONE issue + board task per unique (tool, payload_hash), then resolve the entry:'
            Write-Host '  pwsh -NoProfile -File tools/advisory-ledger.ps1 -Verb resolve -Id <id> -ActionRef <issue#|task#>'
            Write-Host '  or  pwsh -NoProfile -File tools/advisory-ledger.ps1 -Verb resolve -Id <id> -NoActionReason "<reason>"'
        }
    }
}

if ($status -eq 'FAIL') { exit 1 }
exit 0
