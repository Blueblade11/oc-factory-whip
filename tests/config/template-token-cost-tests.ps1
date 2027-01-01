<#
.SYNOPSIS
    Hermetic inheritance test for the portable base config template (#303, T340/#423).

.DESCRIPTION
    A fresh factory project gets its OpenCode config from the Factory template
    (modules/factory-config/template/opencode.json.template; the config/
    copy is the compatibility copy and must stay byte-identical). This suite
    renders the template with no machine-specific values - never the live config -
    and asserts the inherited portable, provider-neutral contract:

      1. The template carries no provider blocks, no top-level model pin, no agent
         model pins, and no MCP server entries (host identity flows from profile /
         live config, never the shipped default).
      2. The template keeps only the provider-neutral base: $schema, default_agent,
         permissions, compaction, experimental.subagent_depth, and portable plugins.
      3. No model/provider/endpoint/port/key/user-path host identity leaks into the
         rendered text (no weakening of the host-leak guard).
      4. The template still bootstraps: it renders through the legacy renderer with
         no unresolved {{PLACEHOLDER}} tokens.
      5. No model identifier leaks into agents/** or modules/factory-core/**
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

# Host-identity markers that must never appear in a shipped default template.
# (Model ids, provider names, local endpoints, key paths, user paths.)
# Assembled from fragments so this suite source stays identity-free
# (T360 / #441 convention, same as T349/T350 adapter tests).
$hostModelPrefixes = @(
    @('opencode', '-go/'),
    @('bas', 'alt/'),
    @('llama', '-local/'),
    @('qwen3', '5-worker/')
) | ForEach-Object { $_ -join '' }
$forbiddenPatterns = @($hostModelPrefixes) + @(
    (@('qwen', '4-local') -join ''),
    (@('deepseek', '-v4') -join ''),
    (@('iceman', '-contributor-free') -join ''),
    (@('kimi', '-k2.5') -join ''),
    (@('http://', '127.0.0.1') -join ''),
    (@('local', 'host:') -join ''),
    (@('api-', 'key.txt') -join ''),
    (@('C:', '\\Users\\') -join ''),
    (@('C:', '/Users/') -join ''),
    '\{\{INFERENCE_BASE_URL\}\}',
    '\{\{API_KEY_FILE\}\}',
    '\{\{PYTHONW_PATH\}\}',
    '\{\{UVX_PATH\}\}'
)

# Owner-pinned vendored opencode-d224-autoswap plugin URL (T1090 / #1066). It is
# the one allowed host-path token in the shipped template: every scan removes
# only this exact string before checking the generic host-marker rules, so any
# other C:/Users/ path still fails.
$allowedVendoredPluginUrl = 'file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap'
function Remove-AllowedVendoredPluginUrl {
    param([string]$Text)
    return [regex]::Replace($Text, [regex]::Escape($allowedVendoredPluginUrl), '')
}

$renders = @{}
foreach ($entry in $templatePaths) {
    $label = $entry.Label
    $templatePath = $entry.Path

    Write-Host "=== $label template: $([System.IO.Path]::GetFileName($templatePath)) ==="
    Assert "$label template exists" (Test-Path -LiteralPath $templatePath) $templatePath
    if (-not (Test-Path -LiteralPath $templatePath)) { continue }

    $raw = Get-Content -LiteralPath $templatePath -Raw
    $rawDoc = $raw | ConvertFrom-Json

    # Rule 1: no host identity / provider / model / MCP in the shipped template.
    Assert "$label has no top-level model pin" (-not (Test-ObjectMember $rawDoc 'model')) ([string](Get-ObjectMember $rawDoc 'model'))
    Assert "$label has no providers block" (-not (Test-ObjectMember $rawDoc 'providers'))
    $rawAgents = Get-ObjectMember $rawDoc 'agents'
    $agentNames = @(Get-ObjectMemberNames $rawAgents)
    Assert "$label has no agent model pins" ($agentNames.Count -eq 0) (($agentNames) -join ',')
    $rawMcp = Get-ObjectMember $rawDoc 'mcp'
    $mcpServers = $null
    if ($rawMcp) { $mcpServers = Get-ObjectMember $rawMcp 'servers' }
    $mcpServerNames = @(Get-ObjectMemberNames $mcpServers)
    Assert "$label has no MCP server entries" ($mcpServerNames.Count -eq 0) (($mcpServerNames) -join ',')

    # Rule 2: provider-neutral portable base is present.
    Assert "$label keeps `$schema" ((Get-ObjectMember $rawDoc '$schema') -eq 'https://opencode.ai/config.json') ([string](Get-ObjectMember $rawDoc '$schema'))
    Assert "$label keeps default_agent=orchestrator" ((Get-ObjectMember $rawDoc 'default_agent') -eq 'orchestrator') ([string](Get-ObjectMember $rawDoc 'default_agent'))
    Assert "$label keeps compaction block" ($null -ne (Get-ObjectMember $rawDoc 'compaction'))
    $perms = Get-ObjectMember $rawDoc 'permissions'
    if ($perms -is [System.Array] -and $perms.Length -eq 1 -and $perms[0] -is [System.Array]) { $perms = $perms[0] }
    $perms = @($perms)
    Assert "$label keeps permissions" ($perms.Count -gt 0) ("count=$($perms.Count)")
    $experimental = Get-ObjectMember $rawDoc 'experimental'
    if ($experimental -is [System.Array] -and $experimental.Length -eq 1) { $experimental = $experimental[0] }
    Assert "$label keeps experimental.subagent_depth = 2" ((Get-ObjectMember $experimental 'subagent_depth') -eq 2) ([string](Get-ObjectMember $experimental 'subagent_depth'))
    $plugins = Get-ObjectMember $rawDoc 'plugins'
    if ($plugins -is [System.Array] -and $plugins.Length -eq 1 -and $plugins[0] -is [System.Array]) { $plugins = $plugins[0] }
    $plugins = @($plugins)
    $hasWorktrees = $false
    $hasD224Autoswap = $false
    $d224AutoswapPackage = ''
    foreach ($p in $plugins) {
        $pkg = Get-ObjectMember $p 'package'
        if ($pkg -is [System.Array] -and $pkg.Length -eq 1) { $pkg = $pkg[0] }
        $pkg = [string]$pkg
        if ($pkg -match 'opencode-worktrees') { $hasWorktrees = $true }
        if ($pkg -match 'opencode-d224-autoswap') { $hasD224Autoswap = $true; $d224AutoswapPackage = $pkg }
    }
    Assert "$label keeps portable worktrees plugin" $hasWorktrees
    Assert "$label keeps vendored d224 autoswap plugin" $hasD224Autoswap
    Assert "$label pins vendored d224 autoswap plugin URL" ($d224AutoswapPackage -eq $allowedVendoredPluginUrl) $d224AutoswapPackage

    # Rule 3: no host-identity marker leaks into the raw template text.
    $rawScannable = Remove-AllowedVendoredPluginUrl $raw
    foreach ($pat in $forbiddenPatterns) {
        Assert "$label has no host marker ($pat)" (-not ($rawScannable -match $pat)) $pat
    }

    # Rule 4: template still bootstraps through the legacy renderer with no
    # unresolved placeholders (no machine values required for a neutral template).
    $cfg = Convert-TemplateToConfig -TemplatePath $templatePath -Warn { param($m) }
    $renders[$label] = $cfg
    $text = ConvertTo-CanonicalJson $cfg
    $left = [regex]::Matches($text, '\{\{[A-Za-z_][A-Za-z0-9_]*\}\}')
    Assert "$label renders with no placeholder left" ($left.Count -eq 0) (($left | ForEach-Object { $_.Value }) -join ',')
    $textScannable = Remove-AllowedVendoredPluginUrl $text
    foreach ($pat in $forbiddenPatterns) {
        Assert "$label rendered has no host marker ($pat)" (-not ($textScannable -match $pat)) $pat
    }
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
$modelIdPattern = ($hostModelPrefixes -join '|')
foreach ($entry in $boundaryRoots) {
    $hits = @(Get-ChildItem -LiteralPath $entry.Path -Recurse -File | Select-String -Pattern $modelIdPattern)
    Assert "no model identifier under $($entry.Label)" ($hits.Count -eq 0) (($hits | ForEach-Object { $_.Path }) -join ',')
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
