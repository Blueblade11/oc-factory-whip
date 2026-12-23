#Requires -Version 5.1
<#
.SYNOPSIS
    Guarded wrapper for factory-repo issue creation (#530 / T430).

.DESCRIPTION
    Wraps `gh issue create --repo Blueblade11/oc-factory-whip` and refuses
    unless the ACTIVE project is factory-scoped: a registry entry with
    oneOff=false, or an unregistered path under the factory root / its
    worktree directory (D:\oc-factory-whip + D:\oc-factory-whip.worktrees).
    Fail-closed: a missing or corrupt project registry denies issue creation.
    One-off projects (oneOff=true) never file factory issues; track their
    work on the project-local .harness/ board or a local ops tracker.

    Read-only: never mutates the registry.

.PARAMETER Title
    Issue title (passed to gh).

.PARAMETER Project
    Active project path. Defaults to the current working directory.

.PARAMETER DryRun
    Decide and print only; never invokes gh.

.EXAMPLE
    tools\issue-target-guard.ps1 -Title "T431: audit" -BodyFile body.md
    tools\issue-target-guard.ps1 -Title x -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Title,
    [string]$BodyFile = '',
    [string]$Body = '',
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [string]$Project = '',
    [string]$RegistryPath = '',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$factoryRoot = ([System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))).TrimEnd('\','/')
if (-not $Project) { $Project = (Get-Location).Path }
if (-not $RegistryPath) {
    $RegistryPath = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json'
}
function Normalize([string]$p) {
    if (-not $p) { return '' }
    return ([System.IO.Path]::GetFullPath($p)).TrimEnd('\','/')
}
$proj = Normalize $Project
$fRoot = $factoryRoot
$wtRoot = $factoryRoot + '.worktrees'

if (-not (Test-Path -LiteralPath $RegistryPath)) {
    Write-Output "[DENY] create-issue repo=$Repo project=$proj - project registry missing ($RegistryPath); issue creation blocked fail-closed. Register the project first (harness init -Register) or fix the registry."
    exit 2
}
try { $reg = Get-Content -LiteralPath $RegistryPath -Raw | ConvertFrom-Json }
catch {
    Write-Output "[DENY] create-issue repo=$Repo project=$proj - project registry corrupt ($RegistryPath): $($_.Exception.Message); issue creation blocked fail-closed."
    exit 2
}
if ($null -eq $reg -or $null -eq $reg.projects) {
    Write-Output "[DENY] create-issue repo=$Repo project=$proj - project registry invalid (missing projects): $RegistryPath; issue creation blocked fail-closed."
    exit 2
}
$entry = $null
foreach ($p in @($reg.projects | Where-Object { $_ })) {
    if ((Normalize ([string]$p.path)) -ieq $proj) { $entry = $p; break }
}
$oneOff = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['oneOff']) { [bool]$entry.oneOff } else { $false }
$factoryScoped = $false
$reason = ''
if ($null -ne $entry) {
    if ($oneOff) {
        $reason = "project '$proj' is marked oneOff=true; one-off projects must never file factory issues. Track work on the project-local .harness/ board or a local ops tracker."
    }
    else {
        $factoryScoped = $true
        $reason = 'registered project with oneOff=false'
    }
}
else {
    $underFactory = $proj.StartsWith($fRoot + '\', [System.StringComparison]::OrdinalIgnoreCase) -or
                  $proj.StartsWith($wtRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)
    if ($underFactory) {
        $factoryScoped = $true
        $reason = 'unregistered path under factory root/worktrees'
    }
    else {
        $reason = "project '$proj' is not registered in the project registry; unregistered projects fail closed for issue creation."
    }
}
if (-not $factoryScoped) {
    Write-Output "[DENY] create-issue repo=$Repo - $reason"
    exit 2
}
$ghArgs = @('issue', 'create', '--repo', $Repo, '--title', $Title)
if ($BodyFile) { $ghArgs += @('--body-file', $BodyFile) }
elseif ($Body) { $ghArgs += @('--body', $Body) }
Write-Output "[ALLOW] create-issue repo=$Repo - $reason"
if ($DryRun) {
    Write-Output "dry-run: would execute: gh $($ghArgs -join ' ')"
    exit 0
}
& gh @ghArgs
exit $LASTEXITCODE
