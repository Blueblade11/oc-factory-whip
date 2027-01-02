#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic 0-token advisory ledger (T1140 / #1152, bridge for #1095).

.DESCRIPTION
    Advisory-capable checks (lint, audit, drift guards) emit findings that
    must always become an actionable: an issue + board task, a fix, or an
    explicit recorded "no action + reason". This ledger records each advisory
    finding so a deterministic consumer (tools/advisory-action-guard.ps1) can
    flag any open entry past its TTL that lacks a recorded action or a
    no-action reason.

    Ledger entry = (id, tool, payload_hash, ts) plus optional lifecycle
    fields (status, resolved_at, action_ref, no_action_reason). The ledger is
    machine-local runtime state (gitignored under .harness/state/ or a
    caller-supplied path), never committed.

    Verbs:
      record  - add or dedupe an advisory finding; idempotent on
                (tool, payload_hash) while the entry is open.
      resolve - close an open entry with action_ref or no_action_reason
                (one of the two is required; never a silent close).
      list    - print entries (optionally only open).

    Read-only with respect to the repository and live config; the ONLY file
    it writes is the ledger path (and nothing at all with -DryRun). Never
    calls a model, the network, or gh.

.PARAMETER Verb
    record | resolve | list (default: list).

.PARAMETER LedgerPath
    Ledger JSON path (default: <Root>/.harness/state/advisory-ledger.json).

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER Id
    Advisory id for record/resolve. For record default: <tool>::<payload_hash prefix>.

.PARAMETER Tool
    Emitting tool/check name (record).

.PARAMETER PayloadHash
    SHA-256 hex of the canonical payload the finding was computed from
    (record). Required for record; drives idempotent dedupe.

.PARAMETER TtlHours
    Hours an open entry may stay without action before the consumer flags it
    (default 24). Stored per entry as ttl_hours.

.PARAMETER ActionRef
    Issue/task/PR reference proving the finding was actioned (resolve).

.PARAMETER NoActionReason
    Explicit recorded reason for taking no action (resolve).

.PARAMETER DryRun
    Compute the decision and print the verdict; write nothing.

.PARAMETER Json
    Emit a single JSON object instead of human-readable lines.

.EXAMPLE
    pwsh -NoProfile -File tools/advisory-ledger.ps1 -Verb record -Tool context-budget-lint -PayloadHash abc123 -TtlHours 24

.EXAMPLE
    pwsh -NoProfile -File tools/advisory-ledger.ps1 -Verb resolve -Id context-budget-lint::abc123 -ActionRef '#1152'

.NOTES
    Exit codes: 0 = ok, 1 = usage/finding error, 2 = IO error.
    Compatible with Windows PowerShell 5.1 and PowerShell 7 (no ternary,
    no ??, no -AsHashtable).
#>
[CmdletBinding()]
param(
    [string]$Verb = 'list',
    [string]$LedgerPath = '',
    [string]$Root = '',
    [string]$Id = '',
    [string]$Tool = '',
    [string]$PayloadHash = '',
    [double]$TtlHours = 24,
    [string]$ActionRef = '',
    [string]$NoActionReason = '',
    [switch]$DryRun,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output 'advisory-ledger: ERROR: root not found'
    exit 2
}
$rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
    $LedgerPath = Join-Path $rootFull '.harness/state/advisory-ledger.json'
}
$ledgerFull = [System.IO.Path]::GetFullPath($LedgerPath)

function Get-LedgerModel {
    if (-not (Test-Path -LiteralPath $ledgerFull -PathType Leaf)) {
        return [ordered]@{ schema_version = 1; entries = @() }
    }
    $raw = [System.IO.File]::ReadAllText($ledgerFull)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [ordered]@{ schema_version = 1; entries = @() }
    }
    $parsed = $raw | ConvertFrom-Json
    $entries = @()
    if ($null -ne $parsed.entries) { $entries = @($parsed.entries) }
    # ConvertFrom-Json turns ISO date strings into DateTime objects; rebuild
    # each entry as a mutable ordered hashtable and re-serialize ts/resolved_at
    # as ISO-8601 UTC strings so the ledger is deterministic and parseable by
    # advisory-action-guard.ps1.
    $rebuilt = @()
    foreach ($e in $entries) {
        $h = [ordered]@{
            id               = [string]$e.id
            tool             = [string]$e.tool
            payload_hash     = [string]$e.payload_hash
            ts               = ''
            ttl_hours        = $TtlHours
            status           = 'open'
            resolved_at      = ''
            action_ref       = ''
            no_action_reason = ''
        }
        if ($null -ne $e.ts) {
            if ($e.ts -is [DateTime]) { $h.ts = ([DateTime]$e.ts).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
            else { $h.ts = [string]$e.ts }
        }
        if ($null -ne $e.ttl_hours) { $h.ttl_hours = [double]$e.ttl_hours }
        if ($null -ne $e.status) { $h.status = [string]$e.status }
        if ($null -ne $e.resolved_at) {
            if ($e.resolved_at -is [DateTime]) { $h.resolved_at = ([DateTime]$e.resolved_at).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
            else { $h.resolved_at = [string]$e.resolved_at }
        }
        if ($null -ne $e.action_ref) { $h.action_ref = [string]$e.action_ref }
        if ($null -ne $e.no_action_reason) { $h.no_action_reason = [string]$e.no_action_reason }
        $rebuilt += $h
    }
    return [ordered]@{ schema_version = 1; entries = $rebuilt }
}

function Save-LedgerModel {
    param($Model)
    if ($DryRun) { return }
    $dir = Split-Path -Parent $ledgerFull
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $Model | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($ledgerFull, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-NowIso {
    return [DateTimeOffset]::UtcNow.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')   # T1158: tz-immune UTC
}

function New-EntryId {
    param([string]$ToolName, [string]$Hash)
    $prefix = $Hash
    if ($prefix.Length -gt 12) { $prefix = $prefix.Substring(0, 12) }
    return "$ToolName::$prefix"
}

function Find-Entry {
    param($Model, [string]$EntryId)
    foreach ($e in @($Model.entries)) {
        if ([string]$e.id -eq $EntryId) { return $e }
    }
    return $null
}

$nowIso = Get-NowIso
$model = Get-LedgerModel
$result = $null

switch ($Verb.ToLowerInvariant()) {
    'record' {
        if ([string]::IsNullOrWhiteSpace($Tool)) { Write-Output 'advisory-ledger: ERROR: -Tool required for record'; exit 1 }
        if ([string]::IsNullOrWhiteSpace($PayloadHash)) { Write-Output 'advisory-ledger: ERROR: -PayloadHash required for record'; exit 1 }
        if ($TtlHours -le 0) { Write-Output 'advisory-ledger: ERROR: -TtlHours must be > 0'; exit 1 }
        $entryId = $Id
        if ([string]::IsNullOrWhiteSpace($entryId)) { $entryId = New-EntryId -ToolName $Tool -Hash $PayloadHash }
        $existing = @($model.entries | Where-Object { [string]$_.id -eq $entryId -and [string]$_.status -ne 'resolved' } | Select-Object -First 1)
        if ($existing.Count -gt 0) {
            $result = [ordered]@{ verdict = 'dedupe'; id = $entryId; ts = [string]$existing[0].ts; created = $false }
        }
        else {
            $entry = [ordered]@{
                id               = $entryId
                tool             = $Tool
                payload_hash     = $PayloadHash
                ts               = $nowIso
                ttl_hours        = $TtlHours
                status           = 'open'
                resolved_at      = ''
                action_ref       = ''
                no_action_reason = ''
            }
            $model.entries = @($model.entries) + @($entry)
            Save-LedgerModel -Model $model
            $result = [ordered]@{ verdict = 'recorded'; id = $entryId; ts = $nowIso; created = $true }
        }
    }
    'resolve' {
        if ([string]::IsNullOrWhiteSpace($Id)) { Write-Output 'advisory-ledger: ERROR: -Id required for resolve'; exit 1 }
        if ([string]::IsNullOrWhiteSpace($ActionRef) -and [string]::IsNullOrWhiteSpace($NoActionReason)) {
            Write-Output 'advisory-ledger: ERROR: resolve requires -ActionRef or -NoActionReason'
            exit 1
        }
        $entry = Find-Entry -Model $model -EntryId $Id
        if ($null -eq $entry) {
            Write-Output "advisory-ledger: ERROR: entry not found: $Id"
            exit 1
        }
        # Entries are mutable ordered hashtables (rebuilt in Get-LedgerModel).
        $entry['status'] = 'resolved'
        $entry['resolved_at'] = $nowIso
        $entry['action_ref'] = $ActionRef
        $entry['no_action_reason'] = $NoActionReason
        Save-LedgerModel -Model $model
        $result = [ordered]@{ verdict = 'resolved'; id = $Id; resolved_at = $nowIso; action_ref = $ActionRef; no_action_reason = $NoActionReason }
    }
    'list' {
        $result = [ordered]@{ verdict = 'listed'; count = @($model.entries).Count; entries = @($model.entries) }
    }
    default {
        Write-Output "advisory-ledger: ERROR: unknown verb: $Verb"
        exit 1
    }
}

if ($Json) {
    Write-Output ($result | ConvertTo-Json -Depth 8)
}
else {
    if ($result.verdict -eq 'listed') {
        Write-Host "[advisory-ledger] $($result.count) entries ($ledgerFull)"
        foreach ($e in @($model.entries)) {
            Write-Host ("  {0}  {1}  [{2}]  ts={3}  ttl={4}h" -f $e.status, $e.id, $e.tool, $e.ts, $e.ttl_hours)
        }
    }
    else {
        Write-Host ("advisory-ledger: {0} {1}" -f $result.verdict, $result.id)
    }
}

exit 0
