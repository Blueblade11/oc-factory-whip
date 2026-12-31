# bootstrap.ps1 - deploy the portable opencode-harness source onto a NEW machine.
#
# Shipped defaults are provider-neutral: NO provider, model, endpoint, port, key
# path or user path is baked into this script or the portable config template
# (T340/#417 FU-02, #424). Host inference identity enters only via:
#   (a) a host profile (-Profile, config/profile.schema.json) - host profiles are
#       OPT-IN artifacts, never shipped as factory-config module defaults; the
#       factory-config manifest installs only generic, provider-agnostic config
#       (see docs/host-profiles/README.md),
#   (b) an existing live opencode.json with provider/model (live user config), or
#   (c) explicitly installed adapters / explicit caller parameters.
# Without any of those, bootstrap FAILS CLOSED with a "no host profile" message
# rather than emitting host-specific defaults.
#
# What it does (idempotent; safe to re-run):
#   0. Host identity gate: resolve identity from -Profile, an existing live config,
#      or explicit inference parameters; fail closed when none is available.
#   1. Checks dependencies on PATH: git, a PowerShell host (pwsh/powershell),
#      opencode, and the Docker Desktop + WSL2 backend (docker + wsl, required;
#      FAIL when absent). Node.js is optional (dashboard builder / JS smoke
#      tests) and only warned about. The inference server is EXTERNAL and is NOT
#      installed by this script; it is probed only when an explicit
#      -InferenceBaseUrl is provided.
#   2. Deploys the Factory modules (modules/<name>/manifest.json) into
#      ~/.config/opencode/ (default live dir): factory-core -> orchestration/harness,
#      factory-agents -> agents/, factory-tools -> tools/, factory-config ->
#      AGENTS.md + orchestration/factory/, factory-skills -> skills/,
#      factory-commands -> commands/. Optional adapters (factory-adapters) are
#      opt-in via -IncludeOptional. Existing identical files are skipped;
#      existing DIFFERING files are only overwritten with -Force (a *.pre-bootstrap.bak
#      copy of the first-seen original is kept).
#   3. Renders the OpenCode config into ~/.config/opencode/opencode.json:
#        profile-first mode (-Profile): a host profile (config/profile.schema.json),
#          MERGED into any existing opencode.json - profile-owned keys override,
#          unknown keys (extra providers, MCP servers, user additions) are preserved.
#          See tools/profile-render.ps1. {{VAR}} tokens resolve from the profile's
#          vars, then -ProfileVar values, then the explicit parameter aliases below;
#          an unresolved token FAILS CLOSED.
#        explicit-params mode: the provider-neutral template with caller-supplied
#          values only (no defaults); the template has no provider/mcp placeholders.
#        live-config mode: inference identity stays unmanaged when an existing
#          opencode.json already declares model/providers and no -Profile is given.
#      An existing opencode.json is NEVER clobbered without -Force; a diff summary is
#      printed instead.
#   4. -DryRun prints the planned file actions only (dependency checks still run - they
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

    # Optional explicit inference base URL (caller-supplied host identity only;
    # there is NO shipped default endpoint or port).
    [string]$InferenceBaseUrl = '',

    # Optional path to the inference API-key file. Falls back to
    # $env:OPENCODE_API_KEY_FILE (live user config); when absent the apiKey setting
    # is omitted from the rendered config. No key path is shipped.
    [string]$ApiKeyFile = $env:OPENCODE_API_KEY_FILE,

    # Optional: path to pythonw.exe (legacy MCP template parameter). Both this and
    # -UvxPath must be given, otherwise the legacy MCP section is omitted entirely.
    [string]$PythonwPath,

    # Optional: path to uvx.exe (legacy MCP template parameter).
    [string]$UvxPath,

    # Optional: render opencode.json from a Factory profile (config/profile.schema.json)
    # instead of the legacy template. Relative paths resolve against the current
    # directory first, then the repo root. An existing opencode.json is MERGED, never
    # blind-replaced (profile-owned keys override; unknown keys are preserved).
    [string]$Profile,

    # Extra {{VAR}} values for -Profile rendering (name -> value). Resolution order:
    # profile vars -> these values -> explicit parameter aliases for legacy variable names.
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

# --- 0. Host identity gate -----------------------------------------------------
# Shipped defaults never name a provider, model, endpoint, port, key path or user
# path. Resolve identity from a host profile, live user config, or explicit caller
# parameters; otherwise fail closed before any file changes.
$destCfg = Join-Path $LiveDir 'opencode.json'
$existingCfg = $null
$existingInferenceIdentity = $false
if (Test-Path -LiteralPath $destCfg) {
    try { $existingCfg = Read-JsonDocument -Path $destCfg }
    catch {
        Write-Fail "existing opencode.json cannot be parsed - refusing to guess inference identity: $destCfg ($($_.Exception.Message))"
        exit 1
    }
    if ((Get-ValueKind $existingCfg) -eq 'object') {
        $existingModel = Get-ObjectMember $existingCfg 'model'
        $existingProviders = Get-ObjectMember $existingCfg 'providers'
        if (($existingModel -and ($existingModel -ne '@none')) -or
            ($existingProviders -and ((Get-ObjectMemberNames $existingProviders).Count -gt 0))) {
            $existingInferenceIdentity = $true
        }
    }
}
$explicitInference = (-not [string]::IsNullOrWhiteSpace($InferenceBaseUrl)) -or
                     (-not [string]::IsNullOrWhiteSpace($ApiKeyFile))
if (-not $Profile -and -not $existingInferenceIdentity -and -not $explicitInference) {
    Write-Host '[bootstrap][FAIL] no host profile: shipped defaults are provider-neutral (no provider, model, endpoint, port, key path or user path).' -ForegroundColor Red
    Write-Host '  Supply -Profile <host-profile.json>, an existing opencode.json with model/providers (live user config), or explicit -InferenceBaseUrl/-ApiKeyFile.' -ForegroundColor Red
    exit 1
}
if ($Profile) { Write-Info "host identity source: profile $Profile" }
elseif ($existingInferenceIdentity) { Write-Info 'host identity source: existing live opencode.json' }
else { Write-Info 'host identity source: explicit caller parameters' }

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
else { Write-Fail 'No PowerShell host (pwsh/powershell) found - this should be impossible; aborting.' }
$okOc = Test-Dependency 'opencode' 'Install OpenCode (standalone; the service auto-starts and config hot-reloads), then re-run.'

# Docker Desktop + WSL2 backend: required factory prerequisites (container-
# isolation tier and factory updates on the laptop; see INSTALLATION.md 1.1).
# FAIL with an install link when either is absent from PATH.
$okDocker = Test-Dependency 'docker' 'Docker Desktop + WSL2 backend not found on PATH. Install Docker Desktop with the WSL2 backend (https://docs.docker.com/desktop/install/windows-install/), then re-run.'
$okWsl = Test-Dependency 'wsl' 'WSL2 not found on PATH - required for the Docker Desktop backend. Install: wsl --install (https://learn.microsoft.com/windows/wsl/install), then re-run.'

# Node.js: optional - only for the dashboard builder / JS smoke tests.
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($nodeCmd) { Write-Info ("dep OK: node (optional) -> {0}" -f $nodeCmd.Source) }
else { Write-Warn2 'node (Node.js) not found - optional; needed only for the dashboard builder / JS smoke tests. Install: https://nodejs.org/' }

# Inference server: external dependency - probed only when an endpoint was
# explicitly supplied (no shipped endpoint/port is assumed). Warn only, never fatal.
# Auth-aware probe: send the caller-supplied key when the key file exists.
$serverOk = $false
if (-not [string]::IsNullOrWhiteSpace($InferenceBaseUrl)) {
    try {
        $probeHeaders = @{}
        if ($ApiKeyFile -and (Test-Path -LiteralPath $ApiKeyFile)) {
            $probeHeaders['Authorization'] = "Bearer $((Get-Content -LiteralPath $ApiKeyFile -Raw).Trim())"
        }
        $null = Invoke-RestMethod -Uri ($InferenceBaseUrl.TrimEnd('/') + '/models') -Headers $probeHeaders -TimeoutSec 5 -ErrorAction Stop
        $serverOk = $true
        Write-Info "inference server reachable at $InferenceBaseUrl"
    }
    catch {
        Write-Warn2 ("inference server NOT reachable at {0}. The inference server is external to the harness and is NOT provided by this script: install/start your provider, then re-run doctor.ps1." -f $InferenceBaseUrl)
    }
}
else {
    Write-Info 'no explicit inference endpoint supplied; skipping reachability probe.'
}

if (-not ($okGit -and $okOc -and $psHost -and $okDocker -and $okWsl)) {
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
        Write-Warn2 ("exists and DIFFERS: {0} - re-run with -Force to overwrite (the first-seen original is kept as *.pre-bootstrap.bak)." -f $Dest)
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

# --- 2b. Git hooks -------------------------------------------------------------
# Tracked .githooks/pre-push enforces the secret + PII diff scan (T986 / #953).
# Install it via repo-local core.hooksPath so fresh clones inherit the hook.
# Only a primary checkout is configured: linked worktrees share the repo config
# and inherit the value, and they carry a .git file instead of a directory.
$hooksDir = Join-Path $RepoRoot '.githooks'
$gitMarker = Join-Path $RepoRoot '.git'
if ((Test-Path -LiteralPath $hooksDir -PathType Container) -and
    (Test-Path -LiteralPath (Join-Path $hooksDir 'pre-push') -PathType Leaf) -and
    (Test-Path -LiteralPath $gitMarker -PathType Container)) {
    Write-Info '=== installing git hooks (core.hooksPath=.githooks) ==='
    Invoke-Action 'set git config core.hooksPath .githooks' {
        & git -C $RepoRoot config core.hooksPath .githooks
        if ($LASTEXITCODE -ne 0) { Write-Fail 'git config core.hooksPath .githooks failed' }
    }
}

# --- 3. Render opencode.json ---------------------------------------------------

Write-Info '=== rendering opencode.json ==='

function Render-Config {
    # Explicit-params mode: provider-neutral template + caller-supplied values only
    # (no shipped defaults). The template is a factory-config module source; the
    # old config/ path is kept as a compatibility copy when the module tree is absent.
    $templatePath = Join-Path $RepoRoot 'modules\factory-config\template\opencode.json.template'
    if (-not (Test-Path -LiteralPath $templatePath)) { $templatePath = Join-Path $RepoRoot 'config\opencode.json.template' }
    $cfg = Convert-TemplateToConfig -TemplatePath $templatePath -InferenceBaseUrl $InferenceBaseUrl `
        -ApiKeyFile $ApiKeyFile -PythonwPath $PythonwPath -UvxPath $UvxPath `
        -Warn { param($m) Write-Warn2 $m }
    if (-not ($PythonwPath -and $UvxPath)) {
        Write-Info 'optional MCP section omitted (no -PythonwPath/-UvxPath provided).'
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
    $cfg = New-ProfileFirstConfig -ProfilePath $profilePath -BaseConfig $existingCfg -Overrides $ProfileVar -LegacyAliases $legacyAliases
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

if ($Profile) {
    Write-Info ("=== rendering opencode.json from profile: {0} ===" -f $Profile)
    $rendered = Render-ProfileConfig
}
elseif ($existingInferenceIdentity -and -not $explicitInference) {
    Write-Info 'existing opencode.json supplies inference identity; leaving inference config unmanaged (pass -Profile to apply a host profile).'
    $rendered = $null
}
else {
    $rendered = Render-Config
}
if ($null -ne $rendered) {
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
                Write-Warn2 ("existing opencode.json differs and will NOT be clobbered - re-run with -Force to overwrite (backup kept as opencode.json.pre-bootstrap.bak).")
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
}

# --- 4. Summary -----------------------------------------------------------------

Write-Host ''
if ($script:Failures.Count -gt 0) {
    Write-Host "[bootstrap] DONE WITH FAILURES ($($script:Failures.Count)):" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
if ($DryRun) { Write-Info 'DRY RUN complete - no files were changed.' }
else { Write-Info 'bootstrap complete. Run doctor.ps1 to verify the install.' }
exit 0
