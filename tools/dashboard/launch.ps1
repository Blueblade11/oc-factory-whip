<#
Compatibility shim (T930): the factory-monitor dashboard moved to
modules/factory-monitor/dashboard/. This shim forwards all arguments.
#>
param(
    [string]$RepoRoot,
    [string]$BoardPath,
    [int]$Port = 0,
    [switch]$NoBrowser,
    [switch]$SmokeTest
)
$target = Join-Path $PSScriptRoot '..\..\modules\factory-monitor\dashboard\launch.ps1'
& $target @PSBoundParameters
exit $LASTEXITCODE