<#
.SYNOPSIS
    Hermetic inheritance test for the token-cost rules (#303).

.DESCRIPTION
    A fresh factory project gets its OpenCode config from the Factory template
    (modules/factory-config/template/opencode.json.template; the config/
    copy is the compatibility copy and must stay byte-identical). This suite
    renders the template with dummy machine values - never the live config -
    and asserts the inherited token-cost rules:

      1. Oscar (orchestrator) is on opencode-go/hy4-flash, and so is the
         top-level default model (cheaper orchestrator, #300).
      2. Worker agent pins stay free-first (unchanged basalt local pins; no
         paid model promoted ahead of them).
      3. DeepSeek is assigned the evidence-based Perry (plan) role, not kimi.
      4. experimental.subagent_depth stays 2.
      5. The template still bootstraps: every {{PLACEHOLDER}} and provider
         block survives rendering.
      6. No model identifier leaks into agents/** or modules/factory-core/**
         (T067/Q-2 boundary invariant).

    Run with either edition:
      pwsh tests/config/template-token-cost-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/config/template-token-cost-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$renderHelper = Join-Path (Join-Path $repoRoot 'tools') 'profile-render.ps1'
if (-not (Test-Path -LiteralPath $renderHelper)) { throw "renderer not found: $renderHelper" }
. $renderHelper

$configDir = Join-Path $repoRoot 'config'
$moduleConfigDir = Join-Path (Join-Path $repoRoot 'modules') 'factory-config'
$templatePaths = @(
    @{ Label = 'config'; Path = (Join-Path $configDir 'opencode.json.template') },
    @{ Label = 'module'; Path = (Join-Path (Join-Path $moduleConfigDir 'template') 'opencode.json.template') }
)

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-AgentConfig {
    param($Config, [string]$Name)
    return (Get-ObjectMember (Get-ObjectMember $Config 'agents') $Name)
}

$legacyPlaceholders = @('INFERENCE_BASE_URL', 'API_KEY_FILE', 'PYTHONW_PATH', 'UVX_PATH')
# Free-first baseline for worker defaults: local Basalt model, never a paid pin.
$freeWorkerModel = 'basalt/qwen4-local'
$workerAgents = @('build', 'general', 'explore', 'implementer', 'verifier', 'documenter')

$renders = @{}
foreach ($entry in $templatePaths) {
    $label = $entry.Label
    $templatePath = $entry.Path

    Write-Host "=== $label template: $([System.IO.Path]::GetFileName($templatePath)) ==="
    Assert "$label template exists" (Test-Path -LiteralPath $templatePath) $templatePath
    if (-not (Test-Path -LiteralPath $templatePath)) { continue }

    $raw = Get-Content -LiteralPath $templatePath -Raw

    # Rule 5: the template must stay bootstrappable - placeholders and blocks.
    foreach ($ph in $legacyPlaceholders) {
        Assert "$label keeps {{$ph}}" ($raw -match [regex]::Escape('{{' + $ph + '}}'))
    }
    $rawDoc = $raw | ConvertFrom-Json
    $rawProviders = Get-ObjectMember $rawDoc 'providers'
    Assert "$label keeps the basalt provider block" ($null -ne (Get-ObjectMember $rawProviders 'basalt'))
    Assert "$label keeps the qwen35-worker provider block" ($null -ne (Get-ObjectMember $rawProviders 'qwen35-worker'))

    # Render with dummy values only - hermetic, no live config is read or written.
    $cfg = Convert-TemplateToConfig -TemplatePath $templatePath -InferenceBaseUrl 'http://127.0.0.1:9999/v1' `
        -ApiKeyFile 'C:/keys/api-key.txt' -PythonwPath 'C:/py/pythonw.exe' -UvxPath 'C:/py/uvx.exe' `
        -Warn { param($m) }
    $renders[$label] = $cfg
    $text = ConvertTo-CanonicalJson $cfg
    $left = [regex]::Matches($text, '\{\{[A-Za-z_][A-Za-z0-9_]*\}\}')
    Assert "$label renders with no placeholder left" ($left.Count -eq 0) (($left | ForEach-Object { $_.Value }) -join ',')

    # Rule 1: cheaper Oscar - top-level default and orchestrator on hy4-flash.
    Assert "$label top-level model is opencode-go/hy4-flash" ((Get-ObjectMember $cfg 'model') -eq 'opencode-go/hy4-flash') ([string](Get-ObjectMember $cfg 'model'))
    $orchestrator = Get-AgentConfig $cfg 'orchestrator'
    Assert "$label orchestrator model is opencode-go/hy4-flash" ((Get-ObjectMember $orchestrator 'model') -eq 'opencode-go/hy4-flash') ([string](Get-ObjectMember $orchestrator 'model'))

    # Rule 2: worker pins stay free-first (unchanged local pins, no paid promotion).
    foreach ($worker in $workerAgents) {
        $agentCfg = Get-AgentConfig $cfg $worker
        $model = [string](Get-ObjectMember $agentCfg 'model')
        Assert "$label $worker stays on the free-first pin ($freeWorkerModel)" ($model -eq $freeWorkerModel) $model
    }

    # Rule 3: DeepSeek owns the evidence-based Perry (plan) role.
    $plan = Get-AgentConfig $cfg 'plan'
    $planModel = [string](Get-ObjectMember $plan 'model')
    Assert "$label plan (Perry) is opencode-go/deepseek-v4.1-flash" ($planModel -eq 'opencode-go/deepseek-v4.1-flash') $planModel
    Assert "$label plan (Perry) is no longer kimi" ($planModel -notmatch 'kimi')

    # Rule 4: delegation depth for the harness.
    $experimental = Get-ObjectMember $cfg 'experimental'
    Assert "$label experimental.subagent_depth is 2" ((Get-ObjectMember $experimental 'subagent_depth') -eq 2) ([string](Get-ObjectMember $experimental 'subagent_depth'))
}

Write-Host '=== compatibility copy ==='
$configText = ''
$moduleText = ''
if (Test-Path -LiteralPath $templatePaths[0].Path) { $configText = Get-Content -LiteralPath $templatePaths[0].Path -Raw }
if (Test-Path -LiteralPath $templatePaths[1].Path) { $moduleText = Get-Content -LiteralPath $templatePaths[1].Path -Raw }
Assert 'config/ and module template copies are identical' ($configText -eq $moduleText)

Write-Host '=== T067/Q-2 boundary ==='
$boundaryRoots = @()
if (Test-Path -LiteralPath (Join-Path $repoRoot 'agents')) { $boundaryRoots += @{ Label = 'agents'; Path = (Join-Path $repoRoot 'agents') } }
$boundaryRoots += @{ Label = 'modules/factory-core'; Path = (Join-Path (Join-Path $repoRoot 'modules') 'factory-core') }
$modelIdPattern = 'opencode-go/|basalt/|llama-local/|qwen35-worker/'
foreach ($entry in $boundaryRoots) {
    $hits = @(Get-ChildItem -LiteralPath $entry.Path -Recurse -File | Select-String -Pattern $modelIdPattern)
    Assert "no model identifier under $($entry.Label)" ($hits.Count -eq 0) (($hits | ForEach-Object { $_.Path }) -join ',')

}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
