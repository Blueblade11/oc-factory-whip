#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic one-off project issue/board leak guard (#530 / T430).

.DESCRIPTION
    Shift-left guard: work started in a project marked oneOff=true in the central
    projects registry must NEVER create issues or board tasks in the factory repo
    (Blueblade11/oc-factory-whip). Canonical LF/UTF-8-no-BOM JSON. Live registry
    is NEVER mutated by `decide`/`audit`; `mark` requires explicit -RegistryPath.

    Verbs:
      mark   -Project <path> -OneOff -RegistryPath <path>
      decide -Project <path> -Action <create-issue|add-board-task|factory-edit>
             -RegistryPath <path> -FactoryRoot <path> -> ALLOW or DENY (exit 0/2)
      audit  -RegistryPath <path> -> read-only flag summary
#>
[CmdletBinding()]
param(
    [ValidateSet('mark','decide','audit')][string]$Action = 'audit',
    [string]$Project = '',
    [switch]$OneOff,
    [ValidateSet('create-issue','add-board-task','factory-edit','')][string]$Intent = '',
    [string]$RegistryPath = '',
    [string]$FactoryRoot = 'D:\oc-factory-whip',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
# NOTE: registry defaulting is action-scoped below - only `decide`/`audit` fall
# back to the canonical registry; `mark` REQUIRES an explicit -RegistryPath so it
# can never implicitly mutate the live registry (verifier T430 blocker fix).
function Normalize-Path([string]$p) {
    if (-not $p) { return '' }
    return ([System.IO.Path]::GetFullPath($p)).TrimEnd('\','/')
}
function Load-Registry([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Project registry not found: $Path" }
    try { $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { throw "Corrupt project registry: $Path" }
    if ($null -eq $j -or $null -eq $j.projects) { throw "Invalid project registry (missing projects): $Path" }
    return $j
}
function Save-Registry([string]$Path, $Obj) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $raw = ($Obj | ConvertTo-Json -Depth 8).Replace("`r`n","`n").Replace("`r","`n")
    [System.IO.File]::WriteAllText($Path, $raw + "`n", (New-Object System.Text.UTF8Encoding($false)))
}
function Get-ProjectEntry($Reg, [string]$Path) {
    $n = Normalize-Path $Path
    foreach ($p in @($Reg.projects | Where-Object { $_ })) {
        if ((Normalize-Path ([string]$p.path)) -ieq $n) { return $p }
    }
    return $null
}
function Get-ScopeDecision([string]$Path, [string]$Intent, $Reg, [string]$FactoryRoot) {
    $n = Normalize-Path $Path
    $f = Normalize-Path $FactoryRoot
    $entry = Get-ProjectEntry $Reg $Path
    $isFactory = ($n -ieq $f)
    $oneOff = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['oneOff']) { [bool]$entry.oneOff } else { $false }
    # Unregistered non-factory project fails closed (treated as one-off until explicitly registered + marked)
    $isOneOff = $oneOff -or (-not $isFactory -and $null -eq $entry)
    if ($isOneOff -and $Intent -in @('create-issue','add-board-task','factory-edit')) {
        return [ordered]@{
            verdict = 'DENY'
            project = $n
            action  = $Intent
            reason  = "One-off/local project '$n' (oneOff=$isOneOff, registered=$($null -ne $entry)) is forbidden from creating factory issues or board tasks. Use the project's own local .harness/ board; mark oneOff=true in the central projects registry."
        }
    }
    return [ordered]@{ verdict='ALLOW'; project=$n; action=$Intent; reason='Factory-scoped project' }
}

switch ($Action) {
    'mark' {
        if (-not $Project -or -not $OneOff) { throw "mark requires -Project and -OneOff" }
        if (-not $RegistryPath) { throw "mark requires explicit -RegistryPath (never mutate live registry implicitly)" }
        $reg = Load-Registry $RegistryPath
        $bak = "$RegistryPath.bak-$(Get-Date -Format yyyyMMddTHHmmssZ)"
        Copy-Item -LiteralPath $RegistryPath -Destination $bak -Force
        $entry = Get-ProjectEntry $reg $Project
        if ($null -eq $entry) {
            $reg.projects += [pscustomobject]@{
                path = (Normalize-Path $Project)
                registeredAt = [DateTimeOffset]::UtcNow.ToString('o')
                oneOff = $true
                issueTarget = $null
            }
        } else {
            $entry.oneOff = $true
            $entry.issueTarget = $null
        }
        Save-Registry $RegistryPath $reg
        Write-Output "marked oneOff=true: $(Normalize-Path $Project) (backup=$bak)"
    }
    'decide' {
        if (-not $Project -or -not $Intent) { throw "decide requires -Project and -Intent" }
        if (-not $RegistryPath) { $RegistryPath = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json' }
        $reg = Load-Registry $RegistryPath
        $d = Get-ScopeDecision $Project $Intent $reg $FactoryRoot
        if ($Json) { $d | ConvertTo-Json -Compress }
        else { "[$($d.verdict)] $($d.action) project=$($d.project) - $($d.reason)" }
        if ($d.verdict -eq 'DENY') { exit 2 }
    }
    'audit' {
        if (-not $RegistryPath) { $RegistryPath = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json' }
        $reg = Load-Registry $RegistryPath
        $rows = @($reg.projects | Where-Object { $_ } | ForEach-Object {
            [ordered]@{
                path = [string]$_.path
                oneOff = if ($null -ne $_.PSObject.Properties['oneOff']) { [bool]$_.oneOff } else { $false }
                issueTarget = if ($null -ne $_.PSObject.Properties['issueTarget']) { $_.issueTarget } else { $null }
            }
        })
        $report = [ordered]@{
            registry = $RegistryPath
            factoryRoot = (Normalize-Path $FactoryRoot)
            total = $rows.Count
            oneOffCount = @($rows | Where-Object { $_.oneOff }).Count
            projects = $rows
        }
        if ($Json) { $report | ConvertTo-Json -Depth 8 }
        else {
            Write-Output "project-scope audit: total=$($report.total) oneOff=$($report.oneOffCount)"
            foreach ($r in $rows) { Write-Output "  oneOff=$($r.oneOff) issueTarget=$($r.issueTarget) $($r.path)" }
        }
    }
}
