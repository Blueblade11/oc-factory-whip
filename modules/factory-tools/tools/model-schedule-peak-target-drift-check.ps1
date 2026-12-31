#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, read-only drift check for the peak-window model target (T1134 / #1142).

.DESCRIPTION
    The DeepSeek UTC peak schedule is driven by the peak-window decision of
    set-time-routed-model.ps1, whose peak target is the script's -PeakModel
    default. OWNER-APPROVED PEAK TARGET (owner decision 2026-12-31):
    vercel/deepseek/deepseek-v4.1-flash-1214 (the repo default). The deployed
    factory-live copy of the same switcher was observed carrying a different
    peak target (commandcode/z-ai/glm-5.3-flash), which silently disagrees with
    the repo tool at every peak boundary.

    This check compares the two targets and reports the mismatch. It is
    REPORT-ONLY: it never edits routing policy, never writes a config, never
    touches the factory-live copy and never starts/stops servers. The
    authoritative reference is the REPO default (the owner-approved target);
    a deployed copy that disagrees is DRIFT, and the finding names the
    owner-approved target and the deployed value explicitly.

    Sources compared:
      * repo peak target   = -PeakModel default of the repo switcher (the
                             owner-approved target)
                             (modules/factory-tools/tools/model-schedule/
                             set-time-routed-model.ps1; root shim resolves to it)
      * deployed peak target = the same -PeakModel default in the deployed
                             factory-live copy
                             (<FactoryLiveDir>\tools\model-schedule\
                             set-time-routed-model.ps1)

    PASS: both sources resolve to the same peak target (exit 0).
    DRIFT: the deployed copy disagrees with the owner-approved repo target
           (exit 1). The finding names the owner-approved target and the
           deployed value.
    USAGE/IO error: missing file / unparseable parameter block (exit 2).

.PARAMETER RepoRoot
    Repo root. Default: parent of this script's directory.

.PARAMETER FactoryLiveDir
    Deployed factory-live root. Default: <home>/.config/opencode/factory-live.

.PARAMETER RepoScriptPath
    Optional explicit repo switcher path (tests use a fixture copy).

.PARAMETER DeployedScriptPath
    Optional explicit deployed switcher path (tests use a fixture copy).

.PARAMETER Json
    Emit machine-readable JSON only on stdout; the human line goes to stderr.

.PARAMETER Help
    Print usage and exit 2.

.EXAMPLE
    pwsh tools/model-schedule-peak-target-drift-check.ps1

.EXAMPLE
    pwsh tools/model-schedule-peak-target-drift-check.ps1 `
        -RepoScriptPath fixture/repo.ps1 -DeployedScriptPath fixture/live.ps1 -Json

.OUTPUTS
    Exit codes: 0 = PASS, 1 = DRIFT (owner decision required), 2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$FactoryLiveDir = '',
    [string]$RepoScriptPath = '',
    [string]$DeployedScriptPath = '',
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

function Show-Usage {
    $text = @(
        'Usage: model-schedule-peak-target-drift-check.ps1 [-RepoRoot <path>] [-FactoryLiveDir <path>]',
        '         [-RepoScriptPath <path>] [-DeployedScriptPath <path>] [-Json] [-Help]'
        '  Read-only. Exit 0 = PASS, 1 = DRIFT (owner decision required), 2 = usage/IO error.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict       = 'USAGE'
        reason        = $Message
        repoPeak      = $null
        deployedPeak  = $null
        repoScript    = ''
        deployedScript = ''
        ownerDecision = ''
        errors        = @($Message)
    }
    $jsonText = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] model-schedule-peak-target-drift-check: $Message")
    [Console]::Error.WriteLine("DRIFT_JSON=$jsonText")
    exit 2
}

function Read-Text {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    return $text
}

function Get-PeakModelDefault {
    <#
        Extract the -PeakModel parameter default from a set-time-routed-model.ps1
        source text. Returns the model string or $null. Only the param() block is
        inspected (the first [string]$PeakModel = '...' assignment).
    #>
    param([string]$Text)
    $rx = [regex]'\[\s*string\s*\]\s*\$PeakModel\s*=\s*''([^'']*)'''
    $m = $rx.Match($Text)
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

if ($Help) { Show-Usage; exit 2 }

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
    Write-UsageError "repo root not found: $RepoRoot"
}
if ([string]::IsNullOrWhiteSpace($RepoScriptPath)) {
    $RepoScriptPath = Join-Path $RepoRoot 'modules\factory-tools\tools\model-schedule\set-time-routed-model.ps1'
    if (-not (Test-Path -LiteralPath $RepoScriptPath -PathType Leaf)) {
        $RepoScriptPath = Join-Path $RepoRoot 'tools\model-schedule\set-time-routed-model.ps1'
    }
}
if ([string]::IsNullOrWhiteSpace($DeployedScriptPath)) {
    if ([string]::IsNullOrWhiteSpace($FactoryLiveDir)) {
        $FactoryLiveDir = Join-Path $env:USERPROFILE '.config\opencode\factory-live'
    }
    $DeployedScriptPath = Join-Path $FactoryLiveDir 'tools\model-schedule\set-time-routed-model.ps1'
}

if (-not (Test-Path -LiteralPath $RepoScriptPath -PathType Leaf)) {
    Write-UsageError "repo switcher not found: $RepoScriptPath"
}
if (-not (Test-Path -LiteralPath $DeployedScriptPath -PathType Leaf)) {
    Write-UsageError "deployed factory-live switcher not found: $DeployedScriptPath"
}

$repoPeak = $null
$deployedPeak = $null
try {
    $repoPeak = Get-PeakModelDefault (Read-Text $RepoScriptPath)
    $deployedPeak = Get-PeakModelDefault (Read-Text $DeployedScriptPath)
}
catch {
    Write-UsageError "cannot read switcher source: $($_.Exception.Message)"
}
if ([string]::IsNullOrEmpty($repoPeak)) {
    Write-UsageError "repo switcher has no [string]`$PeakModel default: $RepoScriptPath"
}
if ([string]::IsNullOrEmpty($deployedPeak)) {
    Write-UsageError "deployed switcher has no [string]`$PeakModel default: $DeployedScriptPath"
}

$verdict = $(if ($repoPeak -ceq $deployedPeak) { 'PASS' } else { 'DRIFT' })
$ownerDecision = ''
if ($verdict -eq 'DRIFT') {
    $ownerDecision = ("OWNER DECISION REQUIRED: the deployed factory-live peak target ('{0}') disagrees with the owner-approved repo default ('{1}'). " -f $deployedPeak, $repoPeak) +
        "The owner-approved peak target is the repo -PeakModel default (vercel/deepseek/deepseek-v4.1-flash-1214, owner decision 2026-12-31). " +
        "The check is report-only and does not change routing policy; re-sync factory-live to the owner-approved target (or record a new owner decision)."
}

$obj = [ordered]@{
    verdict        = $verdict
    repoPeak       = $repoPeak
    deployedPeak   = $deployedPeak
    repoScript     = $RepoScriptPath
    deployedScript = $DeployedScriptPath
    ownerDecision  = $ownerDecision
    errors         = @()
}
$jsonText = ($obj | ConvertTo-Json -Depth 6 -Compress)

if ($verdict -eq 'PASS') {
    $human = "PASS: peak target agrees with the owner-approved target (repo='$repoPeak', deployed='$deployedPeak')"
    if ($Json) { [Console]::Out.WriteLine($jsonText); [Console]::Error.WriteLine($human) }
    else { [Console]::Out.WriteLine($human); [Console]::Out.WriteLine("DRIFT_JSON=$jsonText") }
    exit 0
}

$human = "DRIFT: deployed factory-live peak target ('$deployedPeak') disagrees with the owner-approved repo target ('$repoPeak')"
if ($Json) { [Console]::Out.WriteLine($jsonText); [Console]::Error.WriteLine($human) }
else { [Console]::Out.WriteLine($human); [Console]::Out.WriteLine("DRIFT_JSON=$jsonText") }
exit 1
