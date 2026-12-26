#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic one-off project issue/board leak guard (#530 / T430).

.DESCRIPTION
    Shift-left guard: work started in a project marked oneOff=true in the central
    projects registry must NEVER create issues or board tasks in the factory repo
    (Blueblade11/oc-factory-whip). T448 (#553): `decide` is factory-scoped-only -
    ONLY the factory root or its `.worktrees` may create factory issues / add
    factory board tasks / edit factory code; one-off, unregistered and registered
    non-factory callers all DENY (owner directive: new projects/one-offs must
    NEVER add tasks to the factory board; a new workspace stays local and is
    private by default). `audit` additionally flags registered projects whose git
    `origin` points at the factory repo without factory scope (push-leak).
    Canonical LF/UTF-8-no-BOM JSON. Live registry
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
    $oneOff = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['oneOff']) { [bool]$entry.oneOff } else { $false }
    # T448 (#553): ONLY factory-scoped callers (factory root or its .worktrees) may
    # create factory issues / add factory board tasks / edit factory code. One-off
    # marks, unregistered workspaces and registered non-factory projects all fail
    # closed: new projects/one-offs must NEVER add tasks to the factory board and a
    # new workspace stays local (owner directive #553).
    $isFactoryScoped = ($n -ieq $f) -or
        $n.StartsWith($f + '.worktrees\', [System.StringComparison]::OrdinalIgnoreCase)
    if (($oneOff -or -not $isFactoryScoped) -and $Intent -in @('create-issue','add-board-task','factory-edit')) {
        return [ordered]@{
            verdict = 'DENY'
            project = $n
            action  = $Intent
            reason  = "Project '$n' is not factory-scoped (oneOff=$oneOff, registered=$($null -ne $entry), factoryScoped=$isFactoryScoped). New projects/one-offs must NEVER add tasks to the factory board; a new workspace stays local. Use the project-local .harness/ board; mark oneOff=true via -Action mark to make one-off status explicit."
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
        $fRootN = Normalize-Path $FactoryRoot
        $gitAvailable = [bool](Get-Command git -ErrorAction SilentlyContinue)
        $rows = @($reg.projects | Where-Object { $_ } | ForEach-Object {
            # T448 (#553): push-leak audit - a registered project whose git origin
            # remote points at the factory repo but which is NOT factory-scoped must
            # never be pushed up; flag it read-only here.
            $rowPath = [string]$_.path
            $rowNorm = Normalize-Path $rowPath
            $rowFactoryScoped = ($rowNorm -ieq $fRootN) -or
                $rowNorm.StartsWith($fRootN + '.worktrees\', [System.StringComparison]::OrdinalIgnoreCase)
            $leak = $false
            if ($gitAvailable -and -not $rowFactoryScoped -and (Test-Path -LiteralPath (Join-Path $rowPath '.git'))) {
                $originUrl = (& git -C $rowPath remote get-url origin 2>$null | Out-String).Trim()
                if ($originUrl -imatch 'Blueblade11/oc-factory-whip') { $leak = $true }
            }
            [ordered]@{
                path = $rowPath
                oneOff = if ($null -ne $_.PSObject.Properties['oneOff']) { [bool]$_.oneOff } else { $false }
                issueTarget = if ($null -ne $_.PSObject.Properties['issueTarget']) { $_.issueTarget } else { $null }
                factoryRemoteLeak = $leak
            }
        })
        $report = [ordered]@{
            registry = $RegistryPath
            factoryRoot = (Normalize-Path $FactoryRoot)
            total = $rows.Count
            oneOffCount = @($rows | Where-Object { $_.oneOff }).Count
            factoryRemoteLeakCount = @($rows | Where-Object { $_.factoryRemoteLeak }).Count
            projects = $rows
        }
        if ($Json) { $report | ConvertTo-Json -Depth 8 }
        else {
            Write-Output "project-scope audit: total=$($report.total) oneOff=$($report.oneOffCount) factoryRemoteLeak=$($report.factoryRemoteLeakCount)"
            foreach ($r in $rows) { Write-Output "  oneOff=$($r.oneOff) issueTarget=$($r.issueTarget) remoteLeak=$($r.factoryRemoteLeak) $($r.path)" }
        }
    }
}
