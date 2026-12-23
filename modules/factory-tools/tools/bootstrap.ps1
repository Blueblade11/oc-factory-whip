# bootstrap.ps1 — deploy the portable opencode-harness source onto a NEW Windows machine.
#
# What it does (idempotent; safe to re-run):
#   1. Checks dependencies on PATH: git, a PowerShell host (pwsh/powershell), opencode.
#      The Basalt-Ada inference server is EXTERNAL and is NOT installed by this script;
#      if it is unreachable the script warns (non-fatal) and tells you what to do.
#   2. Deploys the Factory modules (modules/<name>/manifest.json) into
#      ~/.config/opencode/ (default live dir): factory-core -> orchestration/harness,
#      factory-agents -> agents/, factory-tools -> tools/, factory-config ->
#      AGENTS.md + orchestration/factory/, factory-skills -> skills/,
#      factory-commands -> commands/. Optional adapters (factory-adapters) are
#      opt-in via -IncludeOptional. Existing identical files are skipped;
#      existing DIFFERING files are only overwritten with -Force (a *.pre-bootstrap.bak
#      copy of the first-seen original is kept).
#   3. Renders the OpenCode config into ~/.config/opencode/opencode.json:
#        legacy mode (default): config/opencode.json.template with the 4 machine placeholders
#        profile mode (-Profile): a Factory profile (config/profile.schema.json), MERGED into
#          any existing opencode.json - profile-owned keys override, unknown keys (extra
#          providers, MCP servers, user additions) are preserved. See tools/profile-render.ps1.
#          {{VAR}} tokens resolve from the profile's vars, then -ProfileVar values, then the
#          legacy parameter aliases below; an unresolved token FAILS CLOSED (a profile with
#          machine placeholders, e.g. -DryRun -Profile config/profiles/<host-profile>.json,
#          needs those machine vars supplied). Host profiles are opt-in (not shipped as
#          factory-config defaults); see docs/host-profiles/README.md.
#      Legacy placeholders:
#        {{INFERENCE_BASE_URL}}  <- -InferenceBaseUrl (default http://127.0.0.1:8080/v1)
#        {{API_KEY_FILE}}        <- -ApiKeyFile / $env:OPENCODE_API_KEY_FILE (omitted if absent)
#        {{PYTHONW_PATH}}/{{UVX_PATH}} <- -PythonwPath/-UvxPath; when either is missing the
#                                         whole godot-ai "mcp" section is omitted.
#      An existing opencode.json is NEVER clobbered without -Force; a diff summary is
#      printed instead.
#   4. -DryRun prints the planned file actions only (dependency checks still run — they
#      are read-only).
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7 (no ternary, no ??, no pwsh-only cmdlets).
# No current-PC paths are hardcoded: everything derives from $PSScriptRoot / $env:USERPROFILE / parameters.

[CmdletBinding()]
param(
    # Overwrite existing files that differ (a .pre-bootstrap.bak of the original is kept).
    [switch]$Force,

    # Print planned actions only; change nothing.
    [switch]$DryRun,

    # Also deploy optional adapter modules (factory-adapters). Off by default:
    # adapters are opt-in per device.
    [switch]$IncludeOptional,

    # Base URL of the inference server (Basalt-Ada).
    [string]$InferenceBaseUrl = 'http://127.0.0.1:8080/v1',

    # Path to the inference API-key file. Falls back to $env:OPENCODE_API_KEY_FILE;
    # when absent the apiKey setting is omitted from the rendered config.
    [string]$ApiKeyFile = $env:OPENCODE_API_KEY_FILE,

    # Optional: path to pythonw.exe (godot-ai MCP). Both this and -UvxPath must be
    # given, otherwise the godot-ai MCP section is omitted entirely.
    [string]$PythonwPath,

    # Optional: path to uvx.exe (godot-ai MCP).
    [string]$UvxPath,

    # Optional: render opencode.json from a Factory profile (config/profile.schema.json)
    # instead of the legacy template. Relative paths resolve against the current
    # directory first, then the repo root. An existing opencode.json is MERGED, never
    # blind-replaced (profile-owned keys override; unknown keys are preserved).
    [string]$Profile,

    # Extra {{VAR}} values for -Profile rendering (name -> value). Resolution order:
    # profile vars -> these values -> the legacy aliases ({{INFERENCE_BASE_URL}},
    # {{API_KEY_FILE}}, {{PYTHONW_PATH}}, {{UVX_PATH}}).
    [hashtable]$ProfileVar = @{},

    # Repo checkout root (defaults to the parent of tools/).
    [string]$RepoRoot,

    # Live opencode config dir (defaults to ~/.config/opencode).
    [string]$LiveDir = (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode')
)

# NOTE: $PSScriptRoot is not reliably available in param defaults on Windows PowerShell
# 5.1, so the RepoRoot default is resolved here instead. The module layout puts this
# script at <repo>/modules/factory-tools/tools, so walk up until modules/ is found.
if (-not $RepoRoot) {
    $candidate = Split-Path -Parent $PSScriptRoot
    while ($candidate -and -not (Test-Path -LiteralPath (Join-Path $candidate 'modules'))) {
        $candidate = Split-Path -Parent $candidate
    }
    if ($candidate) { $RepoRoot = $candidate } else { $RepoRoot = Split-Path -Parent $PSScriptRoot }
}

$ErrorActionPreference = 'Stop'
$script:Failures = @()

function Write-Info  { param([string]$m) Write-Host "[bootstrap] $m" }
function Write-Warn2 { param([string]$m) Write-Host "[bootstrap][WARN] $m" -ForegroundColor Yellow }
function Write-Fail  { param([string]$m) Write-Host "[bootstrap][FAIL] $m" -ForegroundColor Red; $script:Failures += $m }

# Pure render helpers (profile validation, {{VAR}} resolution, merge, canonical
# JSON) shared with tests/profiles/profile-render-tests.ps1.
$renderHelper = Join-Path $PSScriptRoot 'profile-render.ps1'
if (-not (Test-Path -LiteralPath $renderHelper)) { throw "render helper not found: $renderHelper" }
. $renderHelper

# Module manifest loader/verifier (shared with doctor.ps1 and the module tests).
$modulesHelper = Join-Path $PSScriptRoot 'factory-modules.ps1'
if (-not (Test-Path -LiteralPath $modulesHelper)) { throw "module helper not found: $modulesHelper" }
. $modulesHelper

# Show a path relative to the repo root when possible (for tidy logs).
function Get-Rel {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    if ($full.StartsWith($root, 'OrdinalIgnoreCase')) {
        return $full.Substring($root.Length).TrimStart('\', '/')
    }
    return $full
}

# Invoke-Action: run the block, or just print what it would do under -DryRun.
function Invoke-Action {
    param([string]$Description, [scriptblock]$Block)
    if ($DryRun) { Write-Info "DRYRUN  $Description"; return }
    & $Block
}

# --- 1. Dependency checks -----------------------------------------------------

function Test-Dependency {
    # Returns $true when the command exists; records a failure when it is required and missing.
    param([string]$Name, [string]$InstallHint)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { Write-Info ("dep OK: {0} -> {1}" -f $Name, $cmd.Source); return $true }
    Write-Fail ("{0} not found on PATH. {1}" -f $Name, $InstallHint)
    return $false
}

Write-Info "=== dependency checks ==="
$okGit = Test-Dependency 'git' 'Install Git for Windows (https://git-scm.com/download/win) and re-run.'
$psHost = Get-Command pwsh -ErrorAction SilentlyContinue
if (-not $psHost) { $psHost = Get-Command powershell -ErrorAction SilentlyContinue }
if ($psHost) { Write-Info ("dep OK: PowerShell host -> {0}" -f $psHost.Source) }
else { Write-Fail 'No PowerShell host (pwsh/powershell) found — this should be impossible; aborting.' }
$okOc = Test-Dependency 'opencode' 'Install OpenCode (standalone; the service auto-starts and config hot-reloads), then re-run.'

# Inference server: external dependency — warn only, never fatal here.
# Auth-aware probe (audit L9): an auth-required-but-healthy server previously
# reported "NOT reachable"; send the key when the key file exists.
$serverOk = $false
try {
    $probeHeaders = @{}
    $keyFile = if ($env:OPENCODE_API_KEY_FILE) { $env:OPENCODE_API_KEY_FILE } else { Join-Path $env:LOCALAPPDATA 'Basalt-Ada\api-key.txt' }
    if (Test-Path -LiteralPath $keyFile) {
        $probeHeaders['Authorization'] = "Bearer $((Get-Content -LiteralPath $keyFile -Raw).Trim())"
    }
    $null = Invoke-RestMethod -Uri ($InferenceBaseUrl.TrimEnd('/') + '/models') -Headers $probeHeaders -TimeoutSec 5 -ErrorAction Stop
    $serverOk = $true
    Write-Info "inference server reachable at $InferenceBaseUrl"
}
catch {
    Write-Warn2 ("inference server NOT reachable at {0}. Basalt-Ada is an external install and is NOT provided by this script: install/start it (start-basalt.ps1), then re-run doctor.ps1." -f $InferenceBaseUrl)
}

if (-not ($okGit -and $okOc -and $psHost)) {
    Write-Host ''
    Write-Fail 'dependency check failed; aborting before any file changes.'
    exit 1
}

# --- 2. File deployment --------------------------------------------------------

Write-Info "=== deploying files (repo -> $LiveDir) ==="

function Sync-File {
    # Deploy one file: skip when identical, overwrite only with -Force (backup first).
    param([string]$Source, [string]$Dest)
    $label = Get-Rel $Source
    if (-not (Test-Path -LiteralPath $Dest)) {
        Invoke-Action ("deploy {0} -> {1}" -f $label, $Dest) {
            $parent = Split-Path -Parent $Dest
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -LiteralPath $Source -Destination $Dest -Force
        }
        return
    }
    $srcHash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash -LiteralPath $Dest -Algorithm SHA256).Hash
    if ($srcHash -eq $dstHash) { Write-Info ("skip (identical): {0}" -f $Dest); return }
    if (-not $Force) {
        Write-Warn2 ("exists and DIFFERS: {0} — re-run with -Force to overwrite (the first-seen original is kept as *.pre-bootstrap.bak)." -f $Dest)
        return
    }
    Invoke-Action ("overwrite {0} (keeping *.pre-bootstrap.bak backup)" -f $Dest) {
        $bak = "$Dest.pre-bootstrap.bak"
        if (-not (Test-Path -LiteralPath $bak)) { Copy-Item -LiteralPath $Dest -Destination $bak }
        Copy-Item -LiteralPath $Source -Destination $Dest -Force
    }
}

# Module deployment: modules/<name>/manifest.json is the source of truth for the
# file set and every installed destination (A3 repo layout map). The engine's
# installed layout is unchanged: factory-core -> orchestration/harness,
# factory-agents -> agents/, factory-tools -> tools/, factory-config ->
# AGENTS.md + orchestration/factory/, factory-skills -> skills/,
# factory-commands -> commands/, factory-adapters (optional) -> factory/adapters/.
$modulesRoot = Join-Path $RepoRoot 'modules'
if (-not (Test-Path -LiteralPath $modulesRoot -PathType Container)) {
    Write-Fail "repo modules/ not found at $modulesRoot"
}
else {
    $moduleVerify = Invoke-FactoryModuleVerify -ModulesRoot $modulesRoot
    if (-not $moduleVerify.Ok) {
        foreach ($e in @($moduleVerify.Errors)) { Write-Fail "module verify: $e" }
    }
    else {
        $moduleOrder = Resolve-FactoryModuleOrder -Modules $moduleVerify.Modules
        foreach ($e in @($moduleOrder.Errors)) { Write-Fail "module order: $e" }
        $modsByName = @{}
        foreach ($m in $moduleVerify.Modules) { $modsByName[$m.Name] = $m }
        foreach ($modName in @($moduleOrder.Order)) {
            $mod = $modsByName[$modName]
            $isOptional = ($mod.Install -and $mod.Install.PSObject.Properties['optional'] -and $mod.Install.optional)
            if ($isOptional -and -not $IncludeOptional) {
                Write-Info ("skip (optional, opt-in via -IncludeOptional): {0} v{1}" -f $mod.Name, $mod.Version)
                continue
            }
            Write-Info ("module {0} v{1} ({2}): {3} file(s)" -f $mod.Name, $mod.Version, $mod.Kind, @($mod.Files).Count)
            foreach ($entry in @($mod.Files)) {
                $srcFile = Join-Path $mod.Root ([string]$entry.src)
                $dstFile = Join-Path $LiveDir ([string]$entry.dest)
                Sync-File -Source $srcFile -Dest $dstFile
            }
        }
    }
}

# --- 3. Render opencode.json ---------------------------------------------------

Write-Info '=== rendering opencode.json ==='

function Render-Config {
    # Legacy mode: template + the 4 machine placeholders (unchanged contract).
    # The template is a factory-config module source; the old config/ path is kept
    # as a compatibility copy and used only when the module tree is absent.
    $templatePath = Join-Path $RepoRoot 'modules\factory-config\template\opencode.json.template'
    if (-not (Test-Path -LiteralPath $templatePath)) { $templatePath = Join-Path $RepoRoot 'config\opencode.json.template' }
    $cfg = Convert-TemplateToConfig -TemplatePath $templatePath -InferenceBaseUrl $InferenceBaseUrl `
        -ApiKeyFile $ApiKeyFile -PythonwPath $PythonwPath -UvxPath $UvxPath `
        -Warn { param($m) Write-Warn2 $m }
    if (-not ($PythonwPath -and $UvxPath)) {
        Write-Info 'godot-ai MCP section omitted (no -PythonwPath/-UvxPath provided).'
    }
    return ($cfg | ConvertTo-Json -Depth 100)
}

function Render-ProfileConfig {
    # Profile mode: portable base + profile sections, MERGED onto an existing
    # opencode.json when one is present (never a blind replace).
    $profilePath = $Profile
    if (-not (Test-Path -LiteralPath $profilePath)) {
        $candidate = Join-Path $RepoRoot $Profile
        if (Test-Path -LiteralPath $candidate) { $profilePath = $candidate }
        else { throw "profile not found: $Profile" }
    }
    $destPath = Join-Path $LiveDir 'opencode.json'
    $existingCfg = $null
    if (Test-Path -LiteralPath $destPath) {
        try { $existingCfg = Read-JsonDocument -Path $destPath }
        catch { throw "existing opencode.json cannot be parsed - refusing to merge into it: $destPath ($($_.Exception.Message))" }
    }
    $legacyAliases = @{}
    if ($InferenceBaseUrl) { $legacyAliases['INFERENCE_BASE_URL'] = $InferenceBaseUrl }
    if ($ApiKeyFile) { $legacyAliases['API_KEY_FILE'] = $ApiKeyFile }
    if ($PythonwPath) { $legacyAliases['PYTHONW_PATH'] = $PythonwPath }
    if ($UvxPath) { $legacyAliases['UVX_PATH'] = $UvxPath }
    $cfg = New-ConfigFromProfile -ProfilePath $profilePath -BaseConfig $existingCfg -Overrides $ProfileVar -LegacyAliases $legacyAliases
    return (ConvertTo-CanonicalJson -InputObject $cfg)
}

function Show-DiffSummary {
    # Tiny line-level diff summary between two strings (for the "never clobber" report).
    param([string]$Existing, [string]$Rendered)
    $a = $Existing -split "`r?`n"
    $b = $Rendered -split "`r?`n"
    $diff = Compare-Object -ReferenceObject $a -DifferenceObject $b
    $onlyExisting = @($diff | Where-Object { $_.SideIndicator -eq '<=' }).Count
    $onlyRendered = @($diff | Where-Object { $_.SideIndicator -eq '=>' }).Count
    Write-Info ("diff summary: {0} line(s) only in existing file, {1} line(s) only in rendered file." -f $onlyExisting, $onlyRendered)
    $diff | Select-Object -First 12 | ForEach-Object {
        Write-Host ("  {0} {1}" -f $_.SideIndicator, $_.InputObject.Trim())
    }
}

$destCfg = Join-Path $LiveDir 'opencode.json'
if ($Profile) {
    Write-Info ("=== rendering opencode.json from profile: {0} ===" -f $Profile)
    $rendered = Render-ProfileConfig
}
else {
    $rendered = Render-Config
}
if (-not (Test-Path -LiteralPath $destCfg)) {
    Invoke-Action ("write rendered opencode.json -> {0}" -f $destCfg) {
        $parent = Split-Path -Parent $destCfg
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Set-Content -LiteralPath $destCfg -Value $rendered -Encoding UTF8
    }
}
else {
    $existing = Get-Content -LiteralPath $destCfg -Raw
    if ($existing -eq $rendered) {
        Write-Info ("skip (identical): {0}" -f $destCfg)
    }
    else {
        Show-DiffSummary -Existing $existing -Rendered $rendered
        if (-not $Force) {
            Write-Warn2 ("existing opencode.json differs and will NOT be clobbered — re-run with -Force to overwrite (backup kept as opencode.json.pre-bootstrap.bak).")
        }
        else {
            Invoke-Action ("overwrite {0} (keeping opencode.json.pre-bootstrap.bak backup)" -f $destCfg) {
                $bak = "$destCfg.pre-bootstrap.bak"
                if (-not (Test-Path -LiteralPath $bak)) { Copy-Item -LiteralPath $destCfg -Destination $bak }
                Set-Content -LiteralPath $destCfg -Value $rendered -Encoding UTF8
            }
        }
    }
}

# --- 4. Summary -----------------------------------------------------------------

Write-Host ''
if ($script:Failures.Count -gt 0) {
    Write-Host "[bootstrap] DONE WITH FAILURES ($($script:Failures.Count)):" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
if ($DryRun) { Write-Info 'DRY RUN complete — no files were changed.' }
else { Write-Info 'bootstrap complete. Run doctor.ps1 to verify the install.' }
exit 0
