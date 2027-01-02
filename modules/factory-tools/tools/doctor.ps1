#Requires -Version 7.0
# doctor.ps1  -  health check for the opencode execution harness install.
#
# Always runs:
#   * tool presence/version: pwsh (PowerShell 7+, required), opencode (required),
#     git (required), docker (required, Docker Desktop + WSL2 backend), wsl (required,
#     WSL2), gh (optional, info only), node (optional, dashboard builder / JS smoke
#     tests)
#   * ~/.config/opencode/opencode.json parses and carries the required keys:
#       model, plugins (with an opencode-worktrees entry), experimental.subagent_depth
#   * required agent files exist in the live agents/ dir
#   * boundary check (T067 phase 2, always-on): factory-agents/factory-core files
#     carry no inference identity - no `model:` frontmatter key and no provider/
#     model/endpoint/key-path identifier. Static rules live in
#     tools/boundary-check.ps1 (shared with its own test suite); a violation FAILs.
#   * doc/engine claim consistency (repo-internal, read-only; I85F issue #85 batch 5):
#       - harness README engine-version pin vs the engine's $script:EngineVersion (FAIL
#         on drift or a missing pin);
#       - harness README assertion-count pin: presence + uniqueness always; the VALUE
#         is mechanically verified under -SelfTest against the suite-reported count;
#       - stale repo-name claims ('oc-harness-whip'): report-only WARN everywhere
#         (design call  -  the repo-wide name sweep is PR #91's job, and per issue #85
#         this check must not fail on pre-existing old-name lines outside its change
#         areas); hits inside the compared trees (module agents/, factory-core engine/,
#         config/AGENTS.md) are listed first as higher priority. Historical/audit
#         artefacts (logs/, selftest-results/, orchestration/retired/,
#         orchestration/state/, .git/) are excluded: an old name there is a record,
#         not a claim. Local path refs (D:\opencode-harness) are never flagged  -  the
#         checkout dir keeps its name; only the GitHub repo name (superseded by
#         'oc-factory-whip') is a claim.
#
# Optional flags:
#   -SelfTest     run the repo's harness self-tests (modules/factory-core/engine/harness-tests.ps1)
#                 and verify the README assertion-count pin against the suite-reported
#                 count (I85F)
#   -CompareLive  hash-compare deployed agents/ + orchestration/harness against the module sources
#                 copies and list any drift (missing / differing files); also compares
#                 factory-config AGENTS.md against the live AGENTS.md (the mapping
#                 tools/bootstrap.ps1 deploys) for fresh-install config/agent drift (I85F)
#   -EngineUpdate compare repo vs live engine version + hash (C002): report whether the
#                 live deploy is current or an engine update is available (read-only);
#                 also scans registered projects' .harness\engine-pin files against the
#                 live engine version (C004, mission test 8; warn-only)
#   -CheckService probe the Basalt-Ada inference endpoint (read-only GET /v1/models):
#                 distinguishes service unavailability from model unavailability,
#                 reports which model is resident vs the configured default, and
#                 prints actionable hints. Never loads/unloads/swaps models.
#   -CheckCompaction  scan the OpenCode log (read-only) for compaction failure
#                 signatures; correlates with the configured default model's
#                 output limit (FU.1 fix; issue #94: profile resolved dynamically).
#   -LogPath      override the OpenCode log path used by -CheckCompaction.
#   -ServiceUrl   override endpoint (defaults to baseURL from live opencode.json)
#   -ServiceKey   override API key (defaults to the file referenced in opencode.json
#                 {file:...}; never printed)
#   -MaxAgeSec    reuse the engine's cached health probe result if fresher than this
#                 (0 = always probe; default 0 keeps doctor deterministic)
#   -BoundaryRoot override the root scanned by the always-on boundary check
#                 (defaults to RepoRoot; test hook only - never weakens the check)
#
# Exit code: 0 = all checks pass, 1 = at least one failure (failures are listed at the end).
# Compatibility: PowerShell 7+ (pwsh) required; Windows PowerShell 5.1 is not supported
# (#Requires -Version 7.0; the tools check requires pwsh on PATH). No hardcoded current-PC paths.

[CmdletBinding()]
param(
    # Also run the harness engine self-tests.
    [switch]$SelfTest,

    # Also hash-compare the live deploy against the repo copies.
    [switch]$CompareLive,

    # Compare repo vs live engine version/hash (C002, issue #23): reports whether
    # an engine update is available and the version delta. Read-only.
    [switch]$EngineUpdate,

    # Live opencode config dir (defaults to ~/.config/opencode).
    [string]$LiveDir = (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode'),

    # Repo checkout root (defaults to the parent of tools/).
    [string]$RepoRoot,

    # Probe the inference service (read-only) instead of skipping it.
    [switch]$CheckService,

    # Override the service base URL (defaults to providers.basalt.settings.baseURL).
    [string]$ServiceUrl,

    # Override the API key (defaults to the {file:...} reference in opencode.json).
    [string]$ServiceKey,

    # Reuse a cached health-probe result no older than this many seconds (0 = always probe).
    [int]$MaxAgeSec = 0,

    # Scan the OpenCode log for compaction failure signatures (read-only).
    [switch]$CheckCompaction,

    # Override the OpenCode log path (defaults to ~/.local/share/opencode/log/opencode.log).
    [string]$LogPath,

    # Root scanned by the always-on boundary check (defaults to RepoRoot).
    [string]$BoundaryRoot,

    # Modules root verified by the module-aware check (defaults to <RepoRoot>\modules;
    # test hook only - the expected module set is always enforced when it exists).
    [string]$ModulesRoot
)

# Resolve the RepoRoot default in the body rather than in the param block. In the module
# source tree this script lives at <repo>/modules/factory-tools/tools, so walk up until
# modules/ is found (a deployed live install has no modules/ and resolves to its parent
# as before).
if (-not $RepoRoot) {
    $candidate = Split-Path -Parent $PSScriptRoot
    while ($candidate -and -not (Test-Path -LiteralPath (Join-Path $candidate 'modules'))) {
        $candidate = Split-Path -Parent $candidate
    }
    if ($candidate) { $RepoRoot = $candidate } else { $RepoRoot = Split-Path -Parent $PSScriptRoot }
}

$ErrorActionPreference = 'Stop'
$script:Failures = @()

function Write-Info  { param([string]$m) Write-Host "[doctor] $m" }
function Write-Ok    { param([string]$m) Write-Host "[doctor] OK   $m" }
function Write-Warn2 { param([string]$m) Write-Host "[doctor] WARN $m" -ForegroundColor Yellow }
function Write-Fail  { param([string]$m) Write-Host "[doctor] FAIL $m" -ForegroundColor Red; $script:Failures += $m }

function Get-ToolVersion {
    # Returns the first line of "<tool> --version" output, or $null when unavailable.
    param([string]$Name)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $cmd) { return $null }
    try {
        $out = & $Name --version 2>&1 | Out-String
        return ($out.Trim() -split "`r?`n")[0]
    }
    catch { return 'present (version check failed)' }
}

function Get-EngineVersionOf {
    # Returns the $script:EngineVersion string of a harness.ps1 file, or $null.
    # Top-level since I85F: shared by the always-on doc-claim check and -EngineUpdate.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $m = Select-String -LiteralPath $Path -Pattern "\`$script:EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    if ($m) { $m.Matches[0].Groups[1].Value } else { $null }
}

# --- 1. Tools -------------------------------------------------------------------

Write-Info '=== tools ==='
$pwshVer = Get-ToolVersion 'pwsh'
if ($pwshVer) { Write-Ok "pwsh $pwshVer (PowerShell 7+ required)" }
else { Write-Fail 'pwsh (PowerShell 7+) not found on PATH (the harness requires PowerShell 7; Windows PowerShell 5.1 is not supported).' }
$ocVer = Get-ToolVersion 'opencode'
if ($ocVer) { Write-Ok "opencode $ocVer" } else { Write-Fail 'opencode not found on PATH (install OpenCode; the service auto-starts).' }

$gitVer = Get-ToolVersion 'git'
if ($gitVer) { Write-Ok "git $gitVer" } else { Write-Fail 'git not found on PATH.' }

$ghVer = Get-ToolVersion 'gh'
if ($ghVer) { Write-Ok "gh $ghVer (optional)" } else { Write-Warn2 'gh (GitHub CLI) not found  -  optional, not required by the harness.' }

# Docker Desktop + WSL2 backend: required prerequisites (container-isolation
# tier and factory updates on the laptop; see INSTALLATION.md 1.1).
$dockerVer = Get-ToolVersion 'docker'
if ($dockerVer) { Write-Ok "docker $dockerVer (Docker Desktop + WSL2 backend)" }
else { Write-Fail 'docker (Docker Desktop + WSL2 backend) not found - required for the container-isolation tier and factory updates. Install Docker Desktop with the WSL2 backend: https://docs.docker.com/desktop/install/windows-install/' }

$wslVer = Get-ToolVersion 'wsl'
if ($wslVer) { Write-Ok "wsl $wslVer (WSL2)" }
else { Write-Fail 'wsl (WSL2) not found - required for the Docker Desktop backend. Install: wsl --install (https://learn.microsoft.com/windows/wsl/install)' }

# Node.js: optional - only for the dashboard builder / JS smoke tests.
$nodeVer = Get-ToolVersion 'node'
if ($nodeVer) { Write-Ok "node $nodeVer (optional)" }
else { Write-Warn2 'node (Node.js) not found - optional; needed only for the dashboard builder / JS smoke tests. Install: https://nodejs.org/' }

# --- 1b. Modules (source layout + manifests) -------------------------------------
# T068 (epic #151): modules/** is the source of truth. Verify manifests with the
# shared verifier (factory-modules.ps1): valid JSON, required fields, DAG sane
# (requires exist and ranges satisfy), src files exist with matching sha256,
# dests safe/expected, no duplicate names/dests, and the canonical 7 modules
# present. A deployed live install has no modules/ -> skipped with a WARN.
Write-Info '=== modules ==='
$factoryModulesHelper = Join-Path $PSScriptRoot 'factory-modules.ps1'
$modulesScanRoot = if ($ModulesRoot) { $ModulesRoot } else { Join-Path $RepoRoot 'modules' }
if (-not (Test-Path -LiteralPath $factoryModulesHelper)) {
    Write-Fail "factory-modules.ps1 not found at $factoryModulesHelper"
}
elseif (-not (Test-Path -LiteralPath $modulesScanRoot -PathType Container)) {
    Write-Warn2 "modules/ not found at $modulesScanRoot (not a module source checkout) - module checks skipped"
}
else {
    . $factoryModulesHelper
    $moduleVerify = Invoke-FactoryModuleVerify -ModulesRoot $modulesScanRoot -ExpectedModules $script:FactoryExpectedModules
    if ($moduleVerify.Ok) {
        $moduleFiles = @($moduleVerify.Modules | ForEach-Object { $_.Files })
        Write-Ok ("modules verified: {0} module(s), {1} file(s) hashed ({2})" -f @($moduleVerify.Modules).Count, $moduleFiles.Count, (@($moduleVerify.Modules | ForEach-Object { $_.Name }) -join ', '))
    }
    else {
        Write-Fail ("module verification failed: {0} problem(s) under {1}" -f @($moduleVerify.Errors).Count, $modulesScanRoot)
        foreach ($me in @($moduleVerify.Errors)) { Write-Host "  $me" }
    }
}

# --- 2. Live config -------------------------------------------------------------

Write-Info '=== live config ==='
$cfgPath = Join-Path $LiveDir 'opencode.json'
if (-not (Test-Path -LiteralPath $cfgPath)) {
    Write-Fail "opencode.json not found at $cfgPath (run tools/bootstrap.ps1 first)."
}
else {
    $cfg = $null
    try { $cfg = (Get-Content -LiteralPath $cfgPath -Raw) | ConvertFrom-Json }
    catch { Write-Fail "opencode.json does not parse as JSON: $($_.Exception.Message)" }

    if ($cfg) {
        if ($cfg.PSObject.Properties['model'] -and $cfg.model) { Write-Ok "model = $($cfg.model)" }
        else { Write-Fail 'opencode.json: required key "model" missing/empty.' }

        $wt = $false
        foreach ($p in @($cfg.plugins)) {
            if ($p -is [string]) { continue }  # disable entries like "-opencode.provider.ollama"
            if ($p.package -and $p.package -like '*opencode-worktrees*') { $wt = $true }
        }
        if ($wt) { Write-Ok 'plugins: opencode-worktrees entry present' }
        else { Write-Fail 'opencode.json: plugins must contain an opencode-worktrees entry.' }

        if ($cfg.PSObject.Properties['experimental'] -and $cfg.experimental.PSObject.Properties['subagent_depth']) {
            Write-Ok "experimental.subagent_depth = $($cfg.experimental.subagent_depth)"
        }
        else { Write-Fail 'opencode.json: required key experimental.subagent_depth missing.' }
    }
}

# --- 3. Agent files -------------------------------------------------------------

Write-Info '=== agent files ==='
$requiredAgents = @('orchestrator', 'implementer', 'verifier', 'documenter', 'supervisor')
foreach ($a in $requiredAgents) {
    $f = Join-Path (Join-Path $LiveDir 'agents') "$a.md"
    if (Test-Path -LiteralPath $f) { Write-Ok "agents/$a.md" }
    else { Write-Fail "agents/$a.md missing in live install." }
}

# --- 3a. Boundary check (factory-agents / factory-core, always-on) ---------------
# T067 phase 2 (epic #151): agent/core files must carry zero inference identity.
# The static rules live in tools/boundary-check.ps1 (shared with
# tools/boundary-check-tests.ps1); doctor reports PASS/FAIL and a failure counts
# toward the exit code. -BoundaryRoot is a test hook only.
Write-Info '=== boundary check (factory-agents / factory-core) ==='
$boundaryHelper = Join-Path $PSScriptRoot 'boundary-check.ps1'
if (-not (Test-Path -LiteralPath $boundaryHelper)) {
    Write-Fail "boundary-check.ps1 not found at $boundaryHelper"
}
else {
    . $boundaryHelper
    $boundaryScanRoot = if ($BoundaryRoot) { $BoundaryRoot } else { $RepoRoot }
    $boundaryResult = Invoke-BoundaryCheck -Root $boundaryScanRoot
    if ($boundaryResult.ExitCode -eq 0) {
        Write-Ok "boundary check passed: no inference identity in factory-agents/factory-core targets ($(@($boundaryResult.ScannedFiles).Count) file(s) scanned)"
    }
    elseif ($boundaryResult.ExitCode -eq 1) {
        Write-Fail "boundary check: $(@($boundaryResult.Findings).Count) inference-identity finding(s) under $boundaryScanRoot"
        foreach ($bf in @($boundaryResult.Findings)) { Write-Host "  $($bf.Path):$($bf.Line): $($bf.Pattern)" }
    }
    else {
        Write-Fail ("boundary check could not run: " + (@($boundaryResult.Errors) -join '; '))
    }
}

# --- 3b. Doc/engine claim consistency (repo-internal, always-on, read-only) -------
# I85F (issue #85 batch 5; issue #85 work order 5, historical refs #27/#28):
# documentation claims that can be MECHANICALLY checked are checked here instead
# of trusted. Design calls (full rationale in the header comment + harness README):
#   * the engine-version pin is compared against the engine source (FAIL on drift);
#   * the assertion-count pin is presence-checked here, its VALUE is only
#     mechanically verifiable by running the suite -> compared under -SelfTest;
#   * stale repo-name claims are report-only (WARN) everywhere  -  detection stays
#     automated but the check never fails on pre-existing old-name lines outside
#     this change's areas (the repo-wide sweep is PR #91's job; promotion to a hard
#     FAIL after it lands is a documented one-line change);
Write-Info '=== doc/engine claim consistency ==='
# T068: the engine source is the factory-core module (modules/factory-core/engine).
$repoHarnessDir = Join-Path $RepoRoot 'modules\factory-core\engine'
$readmePath = Join-Path $repoHarnessDir 'README.md'
$enginePath = Join-Path $repoHarnessDir 'harness.ps1'
if (-not ((Test-Path -LiteralPath $readmePath) -and (Test-Path -LiteralPath $enginePath))) {
    Write-Warn2 "doc-claim checks skipped: repo harness README/engine not found under $RepoRoot"
}
else {
    # (i) engine-version pin: the README's canonical "Engine version:" pin must
    #     equal the engine's $script:EngineVersion.
    $engV = Get-EngineVersionOf $enginePath
    $pinLine = Select-String -LiteralPath $readmePath -Pattern 'Engine version:.*?\((\d+\.\d+(?:\.\d+)?)' | Select-Object -First 1
    if (-not $engV) { Write-Warn2 'engine source carries no $script:EngineVersion  -  version-pin check skipped' }
    elseif (-not $pinLine) { Write-Fail "harness README engine-version pin not found (expected 'Engine version: ... (X.Y.Z ...)'): $readmePath" }
    else {
        $readmeV = $pinLine.Matches[0].Groups[1].Value
        $rvD = $null; $evD = $null
        if ([version]::TryParse($readmeV, [ref]$rvD) -and [version]::TryParse($engV, [ref]$evD) -and ($rvD -eq $evD)) {
            Write-Ok "engine-version pin consistent: README v$readmeV == engine v$engV"
        }
        else { Write-Fail "engine-version pin drift: README claims v$readmeV but harness.ps1 is v$engV (reconcile the README pin)" }
    }

    # (ii) assertion-count pin: exactly one "N assertions" claim must exist.
    #      The value itself is checked under -SelfTest (suite-reported count).
    $countHits = @(Select-String -LiteralPath $readmePath -Pattern '(\d+) assertions' -AllMatches |
        ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value })
    if ($countHits.Count -eq 0) { Write-Fail "harness README assertion-count pin missing (expected exactly one 'N assertions' claim): $readmePath" }
    elseif ($countHits.Count -gt 1) { Write-Fail "harness README assertion-count pin ambiguous ($($countHits.Count) matches: $($countHits -join ', '))  -  keep exactly one 'N assertions' claim" }
    else { Write-Info "assertion-count pin: $($countHits[0]) (value is mechanically verified by -SelfTest: run tools/doctor.ps1 -SelfTest)" }

    # (iii) stale repo-name claims ('oc-harness-whip'; current name 'oc-factory-whip').
    #      DESIGN CALL (I85F, documented): report-only WARN EVERYWHERE, never FAIL.
    #      The repo-wide name sweep is PR #91's job (unmerged), and per issue #85
    #      this check must not fail on pre-existing old-name lines outside the
    #      change areas  -  e.g. orchestration\harness\SKILLS.md carries one from
    #      before the rename. Detection is still fully automated: every hit is
    #      listed with file:line on every doctor run. Hits inside the trees doctor
    #      COMPARES (module agents/, factory-core engine/, factory-config AGENTS.md) are listed
    #      first as higher priority. When the PR #91 sweep lands, promoting this
    #      to a hard FAIL for compared docs is a deliberate one-line change (the
    #      harness README "Automated drift & coverage safeguards" records it).
    #      Historical/audit artefacts (.git/, logs/, selftest-results/,
    #      orchestration\retired/, orchestration\state\) are excluded: an old name
    #      there is a record of the rename, not a current claim.
    $repoFullD = [System.IO.Path]::GetFullPath($RepoRoot)
    $comparedFiles = @()
    foreach ($d in @((Join-Path $RepoRoot 'modules\factory-agents\agents'), $repoHarnessDir)) {
        if (Test-Path -LiteralPath $d) { $comparedFiles += @(Get-ChildItem -LiteralPath $d -Recurse -File) }
    }
    $repoAgentsCfg = Join-Path $RepoRoot 'modules\factory-config\config\AGENTS.md'
    if (Test-Path -LiteralPath $repoAgentsCfg) { $comparedFiles += @(Get-Item -LiteralPath $repoAgentsCfg) }
    $comparedSet = @{}
    foreach ($f in $comparedFiles) { $comparedSet[$f.FullName] = $true }
    $allNameHits = @(Get-ChildItem -LiteralPath $RepoRoot -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($repoFullD.Length).TrimStart('\', '/')
        $segs = $rel.Split('\')
        $hist = ($segs[0] -in @('.git', 'logs', 'selftest-results')) -or
                $rel.StartsWith('orchestration\retired') -or $rel.StartsWith('orchestration\state')
        if (-not $hist) { $_ }
    } | Select-String -Pattern 'oc-harness-whip')
    if ($allNameHits.Count -eq 0) {
        Write-Ok 'no stale repo-name claims (oc-harness-whip) in the scanned tree'
    }
    else {
        $comparedNameHits = @($allNameHits | Where-Object { $comparedSet.ContainsKey($_.Path) })
        $otherNameHits = @($allNameHits | Where-Object { -not $comparedSet.ContainsKey($_.Path) })
        Write-Warn2 "stale repo-name claims (report-only; the repo-wide name sweep  -  PR #91  -  owns these): $($allNameHits.Count) hit(s), $($comparedNameHits.Count) in compared docs"
        foreach ($h in @($comparedNameHits | Select-Object -First 5)) {
            $relC = $h.Path.Substring($repoFullD.Length).TrimStart('\', '/')
            Write-Warn2 "  [compared doc] ${relC}:$($h.LineNumber)"
        }
        $shown = [Math]::Min(10, $otherNameHits.Count)
        foreach ($h in @($otherNameHits | Select-Object -First 10)) {
            $relO = $h.Path.Substring($repoFullD.Length).TrimStart('\', '/')
            Write-Warn2 "  ${relO}:$($h.LineNumber)"
        }
        $remaining = $comparedNameHits.Count + $otherNameHits.Count - $shown - @($comparedNameHits | Select-Object -First 5).Count
        if ($remaining -gt 0) { Write-Warn2 "  ... +$remaining more" }
    }
}

# --- 4. Inference service reachability (optional, read-only) ----------------------

function Resolve-BasaltKey {
    # Resolve the API key from an opencode.json-style value: plain string or {file:path}.
    param($Value)
    if (-not $Value) { return $null }
    if ($Value -is [string] -and $Value -match '^\{file:(.+)\}$') {
        $p = $Matches[1]
        if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw).Trim() }
        return $null
    }
    return [string]$Value
}

if ($CheckService) {
    Write-Info '=== inference service (read-only) ==='

    # Endpoint resolution: explicit flag > live config baseURL.
    $baseUrl = $ServiceUrl
    if (-not $baseUrl -and $cfg) {
        try { $baseUrl = $cfg.providers.basalt.settings.baseURL } catch { $baseUrl = $null }
    }
    if (-not $baseUrl) {
        Write-Warn2 'no service URL: pass -ServiceUrl or ensure providers.basalt.settings.baseURL in opencode.json'
    }
    else {
        $key = if ($ServiceKey) { $ServiceKey } elseif ($cfg) { Resolve-BasaltKey $cfg.providers.basalt.settings.apiKey } else { $null }

        # Honour a fresh cached engine probe when requested (engine writes its own
        # cache; here we only reuse via a probe we just made  -  MaxAgeSec>0 with a
        # cached state file is engine-internal, so we document and always probe).
        $modelsUrl = $baseUrl.TrimEnd('/') + '/models'
        $headers = @{}
        if ($key) { $headers['Authorization'] = "Bearer $key" }

        $resp = $null
        try {
            $resp = Invoke-RestMethod -Uri $modelsUrl -Headers $headers -TimeoutSec 10 -Method Get
        }
        catch {
            $msg = $_.Exception.Message
            if ($msg -match 'Unable to connect|No such host|actively refused|timed out') {
                Write-Fail "service UNREACHABLE at $baseUrl  -  $msg. Hint: check the Basalt-Ada process (do not kill it; use POST /v1/load for swaps) and the URL/port in opencode.json."
            }
            elseif ($msg -match '401|Unauthorized|Forbidden') {
                Write-Fail "service reachable but auth REJECTED (401/403)  -  API key invalid or missing. Hint: refresh $env:LOCALAPPDATA\Basalt-Ada\api-key.txt."
            }
            else { Write-Fail "service probe failed: $msg" }
        }

        if ($resp) {
            $ids = @($resp.data | ForEach-Object { $_.id })
            Write-Ok "service reachable at $baseUrl; resident model(s): $($ids -join ', ')"

            # Expected model = top-level default in opencode.json (profile-agnostic,
            # read from $cfg.model; e.g. basalt/qwen4-local).
            $expected = $null
            if ($cfg -and $cfg.model -is [string] -and $cfg.model -match '^basalt/(.+)$') { $expected = $Matches[1] }
            if ($expected) {
                if ($ids -contains $expected) {
                    Write-Ok "expected model '$expected' is resident."
                }
                else {
                    Write-Warn2 "expected model '$expected' NOT resident (router holds: $($ids -join ', ')). This is informational  -  the router swaps on request; doctor never triggers a swap."
                }
            }
        }
    }
}

# --- 4b. Compaction health (optional, read-only log scan) -------------------------

if ($CheckCompaction) {
    Write-Info '=== compaction health (log scan) ==='
    $logFile = if ($LogPath) { $LogPath } else { Join-Path $env:USERPROFILE '.local\share\opencode\log\opencode.log' }
    if (-not (Test-Path -LiteralPath $logFile)) {
        Write-Warn2 "OpenCode log not found at $logFile - compaction health unknown (pass -LogPath)."
    }
    else {
        # Issue #94 (F010): resolve the DEFAULT MODEL's profile dynamically. This
        # used to hardcode models.'swift-qwen4'.limit.output - stale after the
        # 2026-12-16 restoration (benign while both profiles shared output=65536,
        # wrong in principle). Config source follows doctor's existing convention:
        # the live opencode.json already parsed into $cfg (the same source
        # -CheckService reads for the expected model), so the check works in the
        # default repo-tree run and against any -LiveDir. Top-level "model"
        # (e.g. "basalt/qwen4-local") -> provider + profile key under
        # providers.<provider>.models.<profile>.limit.output.
        # Graceful degradation: unresolvable model or missing limit.output -> WARN
        # only; correlation is best-effort and never FAILs on a missing key.
        $defProvider = $null; $defProfile = $null; $lim = $null
        if (-not $cfg) {
            Write-Warn2 'live config unavailable (see "live config" section) - cannot resolve default profile for output-limit correlation'
        }
        elseif ($cfg.model -is [string] -and $cfg.model -match '^([^/]+)/(.+)$') {
            $defProvider = $Matches[1]
            $defProfile = $Matches[2]
            try { $lim = $cfg.providers.($defProvider).models.($defProfile).limit.output }
            catch { $lim = $null }
            if ($null -eq $lim) {
                Write-Warn2 "limit.output not set in config for default model '$($cfg.model)' (provider '$defProvider', profile '$defProfile') - cannot correlate; inspect manually"
            }
            else {
                Write-Info "default model = $($cfg.model); limit.output = $lim"
            }
        }
        else {
            Write-Warn2 'top-level "model" missing/unparseable in live config - cannot resolve default profile for output-limit correlation; inspect manually'
        }

        # Failure signatures only: success-event signatures are not yet confirmed in
        # this environment's logs, so no success count is claimed (honesty rule).
        $fails = @(Select-String -LiteralPath $logFile -Pattern 'Compaction summary reached the output token limit|compaction\.failed' -ErrorAction SilentlyContinue)
        if ($fails.Count -eq 0) {
            Write-Ok 'no compaction failure signatures in log'
        }
        else {
            $lastLine = $fails[-1].Line
            $ts = if ($lastLine -match 'timestamp=(\S+)') { $Matches[1] } else { '?' }
            Write-Warn2 "$($fails.Count) compaction failure signature(s) in log; most recent: $ts"
            if ($null -ne $lim -and $lim -lt 65536) {
                Write-Fail "compaction failures present AND limit.output still $lim (< 65536) for default model $($cfg.model) - apply the audit FU.1 output-limit fix."
            }
            elseif ($null -ne $lim) {
                Write-Info "limit.output = $lim for $($cfg.model) (FU.1 fix applied); failures listed are historical - re-scan after the next long session to confirm no new occurrences."
            }
            # $lim still $null -> the resolution block above already warned.
        }
    }
}

# --- 5. Harness self-tests (optional) -------------------------------------------

if ($SelfTest) {
    Write-Info '=== harness self-tests ==='
    $test = Join-Path $RepoRoot 'modules\factory-core\engine\harness-tests.ps1'
    if (-not (Test-Path -LiteralPath $test)) {
        Write-Fail "harness-tests.ps1 not found at $test"
    }
    else {
        $code = 0
        $out = ''
        # I85F: merge the INFORMATION stream (6) as well as stderr  -  the suite's
        # summary (and every PASS/FAIL line) goes to the console via Write-Host,
        # which is stream 6; plain 2>&1 does NOT capture it (verified on PowerShell
        # 7.6), which would leave the count-pin check below nothing to parse.
        try { $out = & $test 6>&1 2>&1 | Out-String } catch { $out = $_.Exception.Message; $code = 1 }
        if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }
        $tail = @(($out -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 6)
        $tail | ForEach-Object { Write-Host "  | $_" }
        if ($code -eq 0) { Write-Ok 'harness self-tests passed' }
        else { Write-Fail "harness self-tests failed (exit $code)." }

        # I85F: mechanically verify the README assertion-count pin against the
        # suite's reported count (passed + failed == every assertion that ran).
        # The always-on section checked pin presence/uniqueness; this checks the VALUE.
        $mRes = [regex]::Match($out, 'Results:\s*(\d+) passed,\s*(\d+) failed')
        if (-not $mRes.Success) { Write-Warn2 'could not parse the suite result counts  -  README assertion-count pin left unverified' }
        else {
            $totalAssertions = [int]$mRes.Groups[1].Value + [int]$mRes.Groups[2].Value
            $pinHits = @(Select-String -LiteralPath (Join-Path $RepoRoot 'modules\factory-core\engine\README.md') -Pattern '(\d+) assertions' -AllMatches -ErrorAction SilentlyContinue |
                ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value })
            if ($pinHits.Count -ne 1) { Write-Warn2 "README assertion-count pin missing/ambiguous ($($pinHits.Count) match(es))  -  cannot compare against suite count $totalAssertions" }
            elseif ([int]$pinHits[0] -ne $totalAssertions) {
                Write-Fail "README assertion-count pin drift: README claims $($pinHits[0]) assertions but the suite ran $totalAssertions (reconcile the README pin)"
            }
            else { Write-Ok "README assertion-count pin verified: $($pinHits[0]) == suite-reported $totalAssertions" }
        }
    }
}

# --- 6. Drift comparison (optional) ----------------------------------------------

function Compare-Tree {
    # Hash-compare every file under $RepoTree against $LiveTree; report drift.
    param([string]$RepoTree, [string]$LiveTree, [string]$Label)
    if (-not (Test-Path -LiteralPath $RepoTree)) { Write-Fail "$Label : repo tree not found at $RepoTree"; return }
    $repoFull = [System.IO.Path]::GetFullPath($RepoTree)
    $ok = 0; $missing = 0; $drift = 0
    Get-ChildItem -LiteralPath $RepoTree -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($repoFull.Length).TrimStart('\', '/')
        $liveFile = Join-Path $LiveTree $rel
        if (-not (Test-Path -LiteralPath $liveFile)) {
            Write-Warn2 "$Label DRIFT (missing in live): $rel"
            $missing++
        }
        elseif ((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash -ne
                (Get-FileHash -LiteralPath $liveFile -Algorithm SHA256).Hash) {
            Write-Warn2 "$Label DRIFT (differs): $rel"
            $drift++
        }
        else { $ok++ }
    }
    Write-Info "$Label : $ok identical, $drift differing, $missing missing."
    if (($missing + $drift) -gt 0) {
        $script:Failures += "$Label drift: $drift differing + $missing missing file(s) (re-run tools/bootstrap.ps1 -Force)."
    }
}

function Compare-File {
    # Hash-compare ONE deployed file (repo copy vs live copy) with the same drift
    # reporting conventions as Compare-Tree (missing/differing -> WARN + failure).
    # Added by I85F (issue #85 batch 5) for single-file deploy mappings.
    param([string]$RepoFile, [string]$LiveFile, [string]$Label)
    if (-not (Test-Path -LiteralPath $RepoFile)) { Write-Fail "$Label : repo file not found at $RepoFile"; return }
    if (-not (Test-Path -LiteralPath $LiveFile)) {
        Write-Warn2 "$Label DRIFT (missing in live): $LiveFile"
        $script:Failures += "$Label drift: missing file (re-run tools/bootstrap.ps1 -Force)."
    }
    elseif ((Get-FileHash -LiteralPath $RepoFile -Algorithm SHA256).Hash -ne
             (Get-FileHash -LiteralPath $LiveFile -Algorithm SHA256).Hash) {
        Write-Warn2 "$Label DRIFT (differs): $LiveFile"
        $script:Failures += "$Label drift: differing file (re-run tools/bootstrap.ps1 -Force)."
    }
    else { Write-Ok "$Label : identical." }
}

if ($CompareLive) {
    Write-Info '=== live vs repo drift ==='
    Compare-Tree -RepoTree (Join-Path $RepoRoot 'modules\factory-agents\agents') -LiveTree (Join-Path $LiveDir 'agents') -Label 'agents'
    Compare-Tree -RepoTree (Join-Path $RepoRoot 'modules\factory-core\engine') -LiveTree (Join-Path $LiveDir 'orchestration\harness') -Label 'harness'
    # I85F (issue #85 batch 5): config/AGENTS.md -> live AGENTS.md is the mapping
    # tools/bootstrap.ps1 deploys (factory-config module -> LiveDir/AGENTS.md);
    # comparing it gives fresh installs the same drift detection for the global
    # agent instructions that agents/ and the harness tree already have.
    Compare-File -RepoFile (Join-Path $RepoRoot 'modules\factory-config\config\AGENTS.md') -LiveFile (Join-Path $LiveDir 'AGENTS.md') -Label 'factory-config/AGENTS.md'
}

if ($EngineUpdate) {
    # C002 (issue #23): repo-vs-live engine version/hash check. Read-only; reports
    # whether the live deploy is current or an update is available.
    Write-Info '=== engine update check (repo vs live) ==='
    $repoEng = Join-Path $RepoRoot 'modules\factory-core\engine\harness.ps1'
    $liveEng = Join-Path $LiveDir 'orchestration\harness\harness.ps1'
    # Get-EngineVersionOf is top-level since I85F (shared with the doc-claim check).
    $repoV = Get-EngineVersionOf $repoEng
    $liveV = Get-EngineVersionOf $liveEng
    if (-not $repoV) { Write-Warn2 "repo engine version not found ($repoEng)" }
    if (-not (Test-Path -LiteralPath $liveEng)) {
        Write-Warn2 "live engine not deployed at $liveEng (run tools/bootstrap.ps1)."
    }
    elseif (-not $liveV) {
        Write-Warn2 "live engine has no EngineVersion field ($liveEng)  -  pre-C001 engine; update required."
    }
    else {
        $rv = $null; $lv = $null
        $okR = [version]::TryParse($repoV, [ref]$rv)
        $okL = [version]::TryParse($liveV, [ref]$lv)
        if (-not ($okR -and $okL)) {
            Write-Warn2 "engine version not semver-parseable (repo '$repoV' live '$liveV'); comparing files only."
        }
        $repoHash = (Get-FileHash -LiteralPath $repoEng -Algorithm SHA256).Hash
        $liveHash = (Get-FileHash -LiteralPath $liveEng -Algorithm SHA256).Hash
        $filesIdentical = ($repoHash -eq $liveHash)
        if ($okR -and $okL -and $lv -lt $rv) {
            Write-Warn2 "engine update available: live v$liveV -> repo v$rv. Run tools/bootstrap.ps1 -Force to apply."
        }
        elseif ($okR -and $okL -and $lv -gt $rv) {
            Write-Warn2 "live engine v$liveV is NEWER than repo v$rv  -  unexpected; reconcile (repo may be behind)."
        }
        elseif ($filesIdentical) { Write-Ok "engine current: v$liveV (repo == live, hash-identical)." }
        else { Write-Ok "engine version current (v$liveV) but files differ  -  run tools/bootstrap.ps1 -Force to sync." }
    }

    # C004 (issue #25, mission test 8): engine-pin violations across registered projects,
    # evaluated against the LIVE engine version (the engine that will dispatch them).
    # Advisory (warn-only), mirroring this check's read-only design; the hard enforcement
    # lives in the engine's next/claim gates.
    $regPath = Join-Path $LiveDir 'orchestration\state\projects.json'
    if (-not (Test-Path -LiteralPath $regPath)) {
        Write-Info 'engine-pin scan: no central registry at the live path (skipped).'
    }
    else {
        $lvForPin = $null
        $lvParsed = [version]::TryParse([string]$liveV, [ref]$lvForPin)
        $rj = $null
        $regReadable = $true
        try { $rj = Get-Content -LiteralPath $regPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { $regReadable = $false; Write-Warn2 "engine-pin scan: registry unreadable ($regPath): $($_.Exception.Message)" }
        $pinViolations = 0
        if ($rj) {
            foreach ($pj in @($rj.projects)) {
                if (-not $pj -or -not $pj.path) { continue }
                $pinPath = Join-Path $pj.path '.harness\engine-pin'
                if (-not (Test-Path -LiteralPath $pinPath)) { continue }
                $pin = (Get-Content -LiteralPath $pinPath -Raw).Trim()
                $why = $null
                if (-not $pin) { $why = 'empty pin file (engine refuses dispatch fail-safe)' }
                elseif ($pin -match '^>=(\d+(?:\.\d+){0,2})$') {
                    $req = [version]$Matches[1]
                    if (-not $lvParsed) { $why = "pin '>=$($Matches[1])' cannot be evaluated (live engine version unknown)" }
                    elseif ($lvForPin -lt $req) { $why = "pin '>=$req' unmet by live engine v$liveV" }
                }
                elseif ($pin -match '^(\d+(?:\.\d+){0,2})$') {
                    $parts = $Matches[1].Split('.')
                    while ($parts.Length -lt 3) { $parts += '0' }
                    $req = [version]($parts -join '.')
                    if (-not $lvParsed) { $why = "pin '$pin' cannot be evaluated (live engine version unknown)" }
                    elseif ($lvForPin -ne $req) { $why = "exact pin '$pin' != live engine v$liveV" }
                }
                else { $why = "malformed pin '$pin'" }
                if ($why) { $pinViolations++; Write-Warn2 "engine-pin violation: $($pj.path)  -  $why (next/claim will refuse dispatch)" }
            }
        }
        if ($regReadable -and $pinViolations -eq 0) { Write-Ok 'engine-pin scan: no violations across registered projects.' }
    }
}

# --- Summary ---------------------------------------------------------------------

Write-Host ''
if ($script:Failures.Count -gt 0) {
    Write-Host "[doctor] FAIL ($($script:Failures.Count)):" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
Write-Info 'all checks passed.'
exit 0
