#Requires -Version 5.1
<#
T1196 consumer-existence check: every consumer, check.script, drift_guard.test
and drift_guard.wired_in declared in tools/policy-registry.json, plus whether
CI-declared consumers are actually invoked from .github/workflows/ci.yml.
Read-only; writes only consumer-existence.csv in this evidence folder.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$evidenceDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $evidenceDir '..\..\..'))
$registry = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'tools\policy-registry.json')) | ConvertFrom-Json
$ciPath = Join-Path $repoRoot '.github\workflows\ci.yml'
$ciText = [System.IO.File]::ReadAllText($ciPath)

$rows = New-Object 'System.Collections.Generic.List[object]'
function Add-Row {
    param([string]$PolicyId, [string]$Kind, [string]$RelPath, [string]$InvokedInCi)
    $clean = $RelPath
    if ($clean.StartsWith('pending:')) { $clean = $clean.Substring(8) }
    $exists = Test-Path -LiteralPath (Join-Path $repoRoot $clean) -PathType Leaf
    $rows.Add([pscustomobject]@{
        policy_id = $PolicyId
        kind = $Kind
        path = $RelPath
        exists = $exists
        invoked_in_ci = $InvokedInCi
        verdict = $(if ($exists) { 'PASS' } else { 'FAIL' })
    })
    Write-Host ("{0,-6} {1,-24} {2,-30} {3} exists={4} ci={5}" -f $(if($exists){'PASS'}else{'FAIL'}), $PolicyId, $Kind, $RelPath, $exists, $InvokedInCi)
}

foreach ($pol in @($registry.policies)) {
    $polId = [string]$pol.policy_id
    foreach ($c in @($pol.enforcement.consumers)) {
        $rel = [string]$c
        $ciHit = ''
        if ($rel -match 'ci\.yml') { $ciHit = 'is-ci-file' }
        else {
            $leaf = Split-Path -Leaf $rel
            if ($ciText -match [regex]::Escape($leaf)) { $ciHit = 'referenced-in-ci.yml' } else { $ciHit = 'not-in-ci.yml' }
        }
        Add-Row -PolicyId $polId -Kind 'consumer' -RelPath $rel -InvokedInCi $ciHit
    }
    if ($pol.enforcement.check.script) {
        $rel = [string]$pol.enforcement.check.script
        $leaf = Split-Path -Leaf $rel
        $ciHit = $(if ($ciText -match [regex]::Escape($leaf)) { 'referenced-in-ci.yml' } else { 'not-in-ci.yml' })
        Add-Row -PolicyId $polId -Kind 'check.script' -RelPath $rel -InvokedInCi $ciHit
    }
    if ($pol.drift_guard.test) {
        $rel = [string]$pol.drift_guard.test
        $leaf = Split-Path -Leaf $rel
        $ciHit = $(if ($ciText -match [regex]::Escape($leaf)) { 'referenced-in-ci.yml' } else { 'not-in-ci.yml' })
        Add-Row -PolicyId $polId -Kind 'drift_guard.test' -RelPath $rel -InvokedInCi $ciHit
    }
    if ($pol.drift_guard.wired_in) {
        $rel = [string]$pol.drift_guard.wired_in
        $ciHit = $(if ($rel -match 'ci\.yml') { 'is-ci-file' } else { '' })
        Add-Row -PolicyId $polId -Kind 'drift_guard.wired_in' -RelPath $rel -InvokedInCi $ciHit
    }
}

$rows | Export-Csv -NoTypeInformation -Path (Join-Path $evidenceDir 'consumer-existence.csv') -Encoding UTF8
$missing = @($rows | Where-Object { $_.verdict -ne 'PASS' }).Count
Write-Host ("CONSUMERS total={0} missing={1}" -f $rows.Count, $missing)
Write-Host ("ci.yml policy-validator step present: " + [bool]($ciText -match 'policy-registry-validator\.ps1'))
if ($missing -gt 0) { exit 1 }
exit 0
