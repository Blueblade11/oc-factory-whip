#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, zero-token drift detector for the root README.md.

.DESCRIPTION
    Compares README.md against live repository facts: relative markdown links,
    canonical layout (modules/*/manifest.json), agent roster and model pins,
    harness engine version and verb list, and tools/ inventory. No inference,
    no network, no state mutation. Designed for daily scheduled automation:
    clean runs cost 0 model tokens; only drift wakes a documenter.

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER Json
    Emit compact machine-readable JSON (default when -Quiet not set).

.PARAMETER Quiet
    Emit only the verdict line.

.PARAMETER ReportPath
    Optional path to write the JSON report (for automation handoff).

.OUTPUTS
    Exit 0 = clean, 1 = drift detected, 2 = error/unreadable inputs.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [switch]$Json,
    [switch]$Quiet,
    [string]$ReportPath
)
$ErrorActionPreference = 'Stop'

# Model IDs must start and end with an alphanumeric character so trailing
# sentence punctuation ('.') or trailing dashes are never swallowed into the ID
# (D2, #636). Shared by the catalog and README extraction passes.
$modelIdPattern = '\b(?:basalt|opencode-go|llama-local)/[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?'

function New-Finding {
    param([string]$Kind, [string]$Severity, [string]$Message, [string]$Evidence)
    [ordered]@{ kind = $Kind; severity = $Severity; message = $Message; evidence = $Evidence }
}

$findings = [System.Collections.Generic.List[object]]::new()
$readmePath = Join-Path $Root 'README.md'

if (-not (Test-Path -LiteralPath $readmePath -PathType Leaf)) {
    Write-Output "ERROR: missing $readmePath"
    exit 2
}
$readme = Get-Content -LiteralPath $readmePath -Raw
$readmeLines = @(Get-Content -LiteralPath $readmePath)
$lower = $readme.ToLowerInvariant()

# 1. Broken relative markdown links + anchors
$linkPattern = '\[[^\]]*\]\(([^)]+)\)'
foreach ($m in [regex]::Matches($readme, $linkPattern)) {
    $target = $m.Groups[1].Value.Trim()
    if ($target -match '^(https?:|mailto:|#)') { continue }
    $pathPart = ($target -split '#')[0]
    if ([string]::IsNullOrWhiteSpace($pathPart)) { continue }
    $resolved = Join-Path $Root ($pathPart -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $resolved)) {
        $lineNo = ($readme.Substring(0, $m.Index) -split "`n").Count
        $findings.Add((New-Finding 'broken-link' 'high' "Broken relative link '$target'" "README.md:$lineNo"))
    }
}

# 2. Layout drift: README must reference current canonical paths, not retired ones
$manifestFiles = @(Get-ChildItem -Path (Join-Path $Root 'modules') -Filter 'manifest.json' -Recurse -ErrorAction SilentlyContinue)
$canonicalRel = @()
foreach ($mf in $manifestFiles) {
    $rel = $mf.FullName.Substring($Root.Length + 1)
    $canonicalRel += ($rel -replace '\\', '/')
}
# Discover canonical engine / agents / config roots from manifest locations
$engineRoot = $manifestFiles | Where-Object { $_.FullName -match 'factory-core' } | Select-Object -First 1
$agentsRoot = $manifestFiles | Where-Object { $_.FullName -match 'factory-agents' } | Select-Object -First 1

if ($engineRoot -and $lower -notmatch 'modules/factory-core/engine') {
    $findings.Add((New-Finding 'layout-drift' 'high' 'README does not reference canonical modules/factory-core/engine' 'modules/factory-core/manifest.json'))
}
if ($agentsRoot -and $lower -notmatch 'modules/factory-agents') {
    $findings.Add((New-Finding 'layout-drift' 'medium' 'README does not reference modules/factory-agents' 'modules/factory-agents/manifest.json'))
}
# Detect retired root-level paths still referenced as active
foreach ($retired in @('orchestration/harness/harness.ps1', 'orchestration/harness/README.md', 'agents/orchestrator.md', 'tools/perry-fallback.ps1')) {
    $retiredPath = Join-Path $Root ($retired -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $retiredPath) -and $readme.Contains($retired)) {
        $findings.Add((New-Finding 'retired-path' 'high' "README still references removed path '$retired'" 'README.md'))
    }
}

# 3. Agent roster / model pins from module manifests + config
$agentFiles = @()
if ($agentsRoot) {
    $agentFiles = @(Get-ChildItem -Path (Join-Path $agentsRoot.Directory.FullName 'agents') -Filter '*.md' -File -ErrorAction SilentlyContinue)
}
$liveModelIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$liveAgentNames = [System.Collections.Generic.List[string]]::new()
foreach ($af in $agentFiles) {
    $liveAgentNames.Add([IO.Path]::GetFileNameWithoutExtension($af.Name))
    foreach ($ml in (Get-Content -LiteralPath $af.FullName | Select-String -Pattern '^\s*model:\s*(\S+)' -AllMatches)) {
        [void]$liveModelIds.Add($ml.Matches[0].Groups[1].Value.Trim('"', "'"))
    }
}
# Config template + profile model pins (live catalog, not just one file)
$configFiles = @()
$template = Join-Path $Root 'modules/factory-config/template/opencode.json.template'
if (-not (Test-Path -LiteralPath $template)) { $template = Join-Path $Root 'config/opencode.json.template' }
if (Test-Path -LiteralPath $template) { $configFiles += $template }
# Host profiles are opt-in (never shipped in the factory-config module manifest,
# T345/#426): read them from the host opt-in dir config/profiles when the module
# ships no profiles dir.
$profilesDir = Join-Path $Root 'modules/factory-config/profiles'
if (-not (Test-Path -LiteralPath $profilesDir)) { $profilesDir = Join-Path $Root 'config/profiles' }
if (Test-Path -LiteralPath $profilesDir) { $configFiles += @(Get-ChildItem -Path $profilesDir -Filter '*.json' -File) }
foreach ($cf in $configFiles) {
    foreach ($ml in (Get-Content -LiteralPath $cf -Raw | Select-String -Pattern '"model"\s*:\s*"([^"]+)"' -AllMatches).Matches) {
        [void]$liveModelIds.Add($ml.Groups[1].Value)
    }
}
# Dispatch-time rotation registry (worker-model-select.ps1) - optional live catalog
$selector = Join-Path $Root 'modules/factory-tools/tools/worker-model-select.ps1'
if (-not (Test-Path -LiteralPath $selector)) { $selector = Join-Path $Root 'tools/worker-model-select.ps1' }
if (Test-Path -LiteralPath $selector) {
    foreach ($ml in (Get-Content -LiteralPath $selector -Raw | Select-String -Pattern $modelIdPattern -AllMatches).Matches) {
        [void]$liveModelIds.Add($ml.Value)
    }
}
foreach ($agent in $liveAgentNames) {
    if (-not $lower.Contains($agent.ToLowerInvariant())) {
        $findings.Add((New-Finding 'roster-drift' 'medium' "Live agent '$agent' not mentioned in README" 'modules/factory-agents/agents'))
    }
}
# Model IDs named in README that are absent from the live catalog (medium: may be historical mention)
$readmeModels = [regex]::Matches($readme, $modelIdPattern) | ForEach-Object { $_.Value } | Sort-Object -Unique
foreach ($rm in $readmeModels) {
    if (-not $liveModelIds.Contains($rm)) {
        $findings.Add((New-Finding 'model-pin-drift' 'medium' "README mentions model '$rm' absent from live config/rotation catalog" 'README.md / modules/factory-config / worker-model-select.ps1'))
    }
}

# 4. Engine version + verb list
$engineScript = $null
if ($engineRoot) { $engineScript = Join-Path $engineRoot.Directory.FullName 'engine/harness.ps1' }
if (-not $engineScript -or -not (Test-Path -LiteralPath $engineScript)) { $engineScript = Join-Path $Root 'orchestration/harness/harness.ps1' }
if (Test-Path -LiteralPath $engineScript) {
    $helpOut = (& pwsh -NoProfile -File $engineScript help 2>&1) -join "`n"
    $verMatch = [regex]::Match($helpOut, 'engine v([0-9]+\.[0-9]+\.[0-9]+)')
    if ($verMatch.Success -and -not $readme.Contains($verMatch.Groups[1].Value)) {
        $findings.Add((New-Finding 'engine-version' 'low' "README omits current engine version v$($verMatch.Groups[1].Value)" $engineScript))
    }
    $verbs = [regex]::Matches($helpOut, '(?m)^  ([a-z][a-z0-9-]+)\s+-') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    # Require a non-word, non-hyphen boundary: \b alone treats '-' as a boundary
    # and would match e.g. 'report' inside 'docs-drift-report.json' (D3, #636).
    $missingVerbs = @($verbs | Where-Object { -not [regex]::IsMatch($readme, "(?<![\w-])$([regex]::Escape($_))(?![\w-])") })
    if ($missingVerbs.Count -gt 0) {
        $findings.Add((New-Finding 'verb-list' 'low' ("README omits $($missingVerbs.Count) engine verb(s): " + ($missingVerbs -join ', ')) $engineScript))
    }
} else {
    $findings.Add((New-Finding 'engine-missing' 'high' 'Could not locate harness.ps1' $Root))
}

# 5. Known stale claims denylist (curated; update when resolved)
$stalePhrases = @(
    'opencode-go/kimi-k3.1-pro',
    'all pinned `basalt/qwen4-local`',
    'lightweight-model swap architecture pending testing'
)
foreach ($phrase in $stalePhrases) {
    if ($lower.Contains($phrase.ToLowerInvariant())) {
        $line = ($readmeLines | Select-String -Pattern ([regex]::Escape($phrase)) -SimpleMatch:$false | Select-Object -First 1)
        $findings.Add((New-Finding 'stale-claim' 'high' "Known-superseded phrase '$phrase'" $(if ($line) { "README.md:$($line.LineNumber)" } else { 'README.md' })))
    }
}

$high = @($findings | Where-Object { $_.severity -eq 'high' }).Count
$medium = @($findings | Where-Object { $_.severity -eq 'medium' }).Count
$low = @($findings | Where-Object { $_.severity -eq 'low' }).Count
$verdict = if ($high -gt 0 -or $medium -gt 0) { 'DRIFT' } elseif ($low -gt 0) { 'MINOR' } else { 'CLEAN' }

$report = [ordered]@{
    at = (Get-Date).ToUniversalTime().ToString('o')
    root = $Root
    verdict = $verdict
    counts = [ordered]@{ high = $high; medium = $medium; low = $low; total = $findings.Count }
    findings = @($findings)
}
$jsonText = $report | ConvertTo-Json -Depth 6

if ($ReportPath) {
    $dir = Split-Path -Parent $ReportPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -LiteralPath $ReportPath -Value $jsonText -Encoding UTF8
}
if (-not $Quiet) {
    if ($Json -or $ReportPath) { Write-Output $jsonText }
    else {
        "[$verdict] README drift: high=$high medium=$medium low=$low"
        foreach ($f in $findings) { "  $($f.severity.ToUpper()) [$($f.kind)] $($f.message) ($($f.evidence))" }
    }
} else {
    "[$verdict] high=$high medium=$medium low=$low"
}

# Only actionable drift (high/medium) wakes a model; MINOR is informational and exits 0.
if ($verdict -eq 'DRIFT') { exit 1 }
exit 0
