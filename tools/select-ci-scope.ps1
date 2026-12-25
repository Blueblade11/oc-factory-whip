#Requires -Version 5.1
<#
.SYNOPSIS
    Change-scoped CI selector for agent-facing PRs (T525 / issue #684).

.DESCRIPTION
    Classifies a list of changed paths into CI scopes so that harness-tests.ps1
    and module-layout-tests.ps1 run only when relevant. Pure function over path
    lists: no git, no network. Fail-closed: an unmapped .ps1 path forces
    full_fallback = true (run everything).

    Scopes (booleans):
      harness        - changed paths touch harness-core
      module_layout  - changed paths touch module layout inputs
      targeted_tools - changed paths touch tools/*.ps1 (targeted tool tests, #689)
      docs_only      - changed paths are docs/non-code only
      full_fallback  - unknown/unmapped .ps1 -> run everything

    Usage:
      pwsh -File tools/select-ci-scope.ps1 -Paths a.ps1,b.md -Json
      pwsh -File tools/select-ci-scope.ps1 -PathFile changed.txt -Json
      Get-Content changed.txt | pwsh -File tools/select-ci-scope.ps1 -Json
#>
[CmdletBinding()]
param(
    [string[]]$Paths = @(),
    [string]$PathFile = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Normalize-CiPath([string]$Path) {
    if ($null -eq $Path) { return '' }
    $p = $Path.Trim()
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    $p = $p -replace '\\', '/'
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    return $p
}

function Test-HarnessPath([string]$Path) {
    $p = (Normalize-CiPath $Path).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ($p -like 'modules/factory-core/engine/*') { return $true }
    if ($p -like 'orchestration/harness/*') { return $true }
    if ($p -eq 'tools/decision-gate.ps1') { return $true }
    if ($p -like '*/engine/state_index.*' -or $p -like 'engine/state_index.*') { return $true }
    if ($p -like '*harness*test*' -or $p -like '*test*harness*') { return $true }
    return $false
}

function Test-ModuleLayoutPath([string]$Path) {
    $p = (Normalize-CiPath $Path).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ($p -like 'modules/*') { return $true }
    if ($p -like '*manifest*') { return $true }
    if ($p -eq 'tools/bootstrap.ps1') { return $true }
    if ($p -eq 'tools/doctor.ps1') { return $true }
    if ($p -like 'config/agents*') { return $true }
    if ($p -like 'config/local/*') { return $true }
    return $false
}

function Test-TargetedToolPath([string]$Path) {
    $p = (Normalize-CiPath $Path).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    # tools/*.ps1 or modules/**/tools/*.ps1
    if ($p -like '*/tools/*.ps1' -or $p -like 'tools/*.ps1') { return $true }
    return $false
}

function Get-CiScope {
    param([string[]]$InputPaths = @())
    $norm = @()
    foreach ($p in @($InputPaths)) {
        $n = Normalize-CiPath $p
        if (-not [string]::IsNullOrWhiteSpace($n)) { $norm += $n }
    }
    $harness = $false
    $moduleLayout = $false
    $targetedTools = $false
    $dispatch = $false
    $fullFallback = $false
    foreach ($p in $norm) {
        $isHarness = Test-HarnessPath $p
        $isModule = Test-ModuleLayoutPath $p
        $isTargeted = Test-TargetedToolPath $p
        if ($isHarness) { $harness = $true }
        if ($isModule) { $moduleLayout = $true }
        if ($isTargeted) { $targetedTools = $true }
        if ($p -match 'dispatch|turbo|agent-budget') { $dispatch = $true }
        $isKnown = $isHarness -or $isModule -or $isTargeted
        $isPs1 = $p.ToLowerInvariant().EndsWith('.ps1')
        if ($isPs1 -and -not $isKnown) { $fullFallback = $true }
    }
    $docsOnly = ($norm.Count -gt 0) -and -not ($harness -or $moduleLayout -or $targetedTools -or $dispatch -or $fullFallback)
    return [ordered]@{
        harness = [bool]$harness
        module_layout = [bool]$moduleLayout
        targeted_tools = [bool]$targetedTools
        dispatch = [bool]$dispatch
        docs_only = [bool]$docsOnly
        full_fallback = [bool]$fullFallback
    }
}

# Dot-sourced: expose functions only.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

# Main (CLI) execution.
if ($PathFile) {
    $filePaths = @(Get-Content -LiteralPath $PathFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $Paths = $filePaths
}
if ((-not $Paths) -or ($Paths.Count -eq 0)) {
    try {
        $stdin = [Console]::In.ReadToEnd()
    } catch { $stdin = '' }
    if (-not [string]::IsNullOrWhiteSpace($stdin)) {
        $Paths = @($stdin -split "`r?`n")
    }
}
$scope = Get-CiScope -InputPaths $Paths

if ($Json) {
    $scope | ConvertTo-Json -Compress
} else {
    Write-Host ("scope: harness={0} module_layout={1} targeted_tools={2} docs_only={3} full_fallback={4}" -f `
        $scope.harness, $scope.module_layout, $scope.targeted_tools, $scope.docs_only, $scope.full_fallback)
}
exit 0
