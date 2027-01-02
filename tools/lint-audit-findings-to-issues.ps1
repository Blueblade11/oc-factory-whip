#Requires -Version 7.0
<#
.SYNOPSIS
    Turn deduped lint/audit JSON findings into issue payloads (T006 / #1095).
.DESCRIPTION
    Reads a JSON file produced by lint/audit tools (array of findings or
    { findings: [...] }) and emits issue payloads { title, body, label }.
    With -DryRun (default) prints payloads only. For Blueblade11/OscarOcHarness
    repos may file via tools/issue-create-dedup.ps1; other repos stay draft-only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$InputJson,
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [switch]$DryRun,
    [switch]$File
)
$ErrorActionPreference = 'Stop'
$raw = Get-Content -Raw -Path $InputJson | ConvertFrom-Json
$findings = if ($raw -is [array]) { $raw } elseif ($raw.findings) { $raw.findings } else { @() }
$carveout = ($Repo -match '^(Blueblade11|OscarOcHarness)/')
$results = @()
foreach ($f in $findings) {
    $title = "lint/audit: $($f.rule ?? $f.id ?? 'finding') - $($f.message ?? $f.description ?? '')"
    $title = $title.Substring(0, [Math]::Min(120, $title.Length))
    $body = "Source: $InputJson`n`nRule: $($f.rule ?? $f.id)`nSeverity: $($f.severity)`nFile: $($f.file ?? $f.path)`nMessage: $($f.message ?? $f.description)"
    $label = if ($f.severity -eq 'error') { 'bug' } else { 'chore' }
    $payload = [ordered]@{ title = $title; body = $body; label = $label; action = 'none' }
    if ($DryRun -or -not $File) { $payload.action = 'dry-run' }
    elseif (-not $carveout) { $payload.action = 'draft-only (no publish grant)' }
    else {
        $tmp = New-TemporaryFile
        Set-Content -Path $tmp -Value $body
        & "$PSScriptRoot/issue-create-dedup.ps1" -Repo $Repo -Title $title -BodyFile $tmp.FullName -PassThru 2>&1 | Out-Null
        $payload.action = 'filed'
    }
    $results += [pscustomobject]$payload
}
$results | ConvertTo-Json -Depth 5