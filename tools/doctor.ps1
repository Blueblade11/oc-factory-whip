# doctor.ps1 — health check for the opencode execution harness install.
#
# Always runs:
#   * tool presence/version: opencode (required), git (required), gh (optional, info only)
#   * ~/.config/opencode/opencode.json parses and carries the required keys:
#       model, plugins (with an opencode-worktrees entry), experimental.subagent_depth
#   * required agent files exist in the live agents/ dir
#
# Optional flags:
#   -SelfTest     run the repo's harness self-tests (orchestration/harness/harness-tests.ps1)
#   -CompareLive  hash-compare deployed agents/ + orchestration/harness against the repo
#                 copies and list any drift (missing / differing files)
#   -EngineUpdate compare repo vs live engine version + hash (C002): report whether the
#                 live deploy is current or an engine update is available (read-only);
#                 also scans registered projects' .harness\engine-pin files against the
#                 live engine version (C004, mission test 8; warn-only)
#   -CheckService probe the Basalt-Ada inference endpoint (read-only GET /v1/models):
#                 distinguishes service unavailability from model unavailability,
#                 reports which model is resident vs the configured default, and
#                 prints actionable hints. Never loads/unloads/swaps models.
#   -CheckCompaction  scan the OpenCode log (read-only) for compaction failure
#                 signatures; correlates with the config output limit (FU.1 fix).
#   -LogPath      override the OpenCode log path used by -CheckCompaction.
#   -ServiceUrl   override endpoint (defaults to baseURL from live opencode.json)
#   -ServiceKey   override API key (defaults to the file referenced in opencode.json
#                 {file:...}; never printed)
#   -MaxAgeSec    reuse the engine's cached health probe result if fresher than this
#                 (0 = always probe; default 0 keeps doctor deterministic)
#
# Exit code: 0 = all checks pass, 1 = at least one failure (failures are listed at the end).
# Compatibility: Windows PowerShell 5.1 and PowerShell 7. No hardcoded current-PC paths.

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
    [string]$LogPath
)

# NOTE: $PSScriptRoot is not reliably available in param defaults on Windows PowerShell
# 5.1, so the RepoRoot default is resolved here instead.
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }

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

# --- 1. Tools -------------------------------------------------------------------

Write-Info '=== tools ==='
$ocVer = Get-ToolVersion 'opencode'
if ($ocVer) { Write-Ok "opencode $ocVer" } else { Write-Fail 'opencode not found on PATH (install OpenCode; the service auto-starts).' }

$gitVer = Get-ToolVersion 'git'
if ($gitVer) { Write-Ok "git $gitVer" } else { Write-Fail 'git not found on PATH.' }

$ghVer = Get-ToolVersion 'gh'
if ($ghVer) { Write-Ok "gh $ghVer (optional)" } else { Write-Warn2 'gh (GitHub CLI) not found — optional, not required by the harness.' }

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
$requiredAgents = @('orchestrator', 'implementer', 'verifier', 'documenter')
foreach ($a in $requiredAgents) {
    $f = Join-Path (Join-Path $LiveDir 'agents') "$a.md"
    if (Test-Path -LiteralPath $f) { Write-Ok "agents/$a.md" }
    else { Write-Fail "agents/$a.md missing in live install." }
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
        # cache; here we only reuse via a probe we just made — MaxAgeSec>0 with a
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
                Write-Fail "service UNREACHABLE at $baseUrl — $msg. Hint: check the Basalt-Ada process (do not kill it; use POST /v1/load for swaps) and the URL/port in opencode.json."
            }
            elseif ($msg -match '401|Unauthorized|Forbidden') {
                Write-Fail "service reachable but auth REJECTED (401/403) — API key invalid or missing. Hint: refresh $env:LOCALAPPDATA\Basalt-Ada\api-key.txt."
            }
            else { Write-Fail "service probe failed: $msg" }
        }

        if ($resp) {
            $ids = @($resp.data | ForEach-Object { $_.id })
            Write-Ok "service reachable at $baseUrl; resident model(s): $($ids -join ', ')"

            # Expected model = top-level default in opencode.json (e.g. basalt/swift-qwen4).
            $expected = $null
            if ($cfg -and $cfg.model -is [string] -and $cfg.model -match '^basalt/(.+)$') { $expected = $Matches[1] }
            if ($expected) {
                if ($ids -contains $expected) {
                    Write-Ok "expected model '$expected' is resident."
                }
                else {
                    Write-Warn2 "expected model '$expected' NOT resident (router holds: $($ids -join ', ')). This is informational — the router swaps on request; doctor never triggers a swap."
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
            if ($cfg) {
                try {
                    $lim = $cfg.providers.basalt.models.'swift-qwen4'.limit.output
                    if ($null -eq $lim) {
                        Write-Warn2 'limit.output not set in config for swift-qwen4 - cannot correlate; inspect manually'
                    }
                    elseif ($lim -lt 65536) {
                        Write-Fail "compaction failures present AND limit.output still $lim (< 65536) - apply the audit FU.1 output-limit fix."
                    }
                    else {
                        Write-Info "limit.output = $lim (FU.1 fix applied); failures listed are historical - re-scan after the next long session to confirm no new occurrences."
                    }
                }
                catch { Write-Warn2 'could not read limit.output from config for correlation' }
            }
        }
    }
}

# --- 5. Harness self-tests (optional) -------------------------------------------

if ($SelfTest) {
    Write-Info '=== harness self-tests ==='
    $test = Join-Path $RepoRoot 'orchestration\harness\harness-tests.ps1'
    if (-not (Test-Path -LiteralPath $test)) {
        Write-Fail "harness-tests.ps1 not found at $test"
    }
    else {
        $code = 0
        $out = ''
        try { $out = & $test 2>&1 | Out-String } catch { $out = $_.Exception.Message; $code = 1 }
        if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }
        $tail = @(($out -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 6)
        $tail | ForEach-Object { Write-Host "  | $_" }
        if ($code -eq 0) { Write-Ok 'harness self-tests passed' }
        else { Write-Fail "harness self-tests failed (exit $code)." }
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

if ($CompareLive) {
    Write-Info '=== live vs repo drift ==='
    Compare-Tree -RepoTree (Join-Path $RepoRoot 'agents') -LiveTree (Join-Path $LiveDir 'agents') -Label 'agents'
    Compare-Tree -RepoTree (Join-Path $RepoRoot 'orchestration\harness') -LiveTree (Join-Path $LiveDir 'orchestration\harness') -Label 'harness'
}

if ($EngineUpdate) {
    # C002 (issue #23): repo-vs-live engine version/hash check. Read-only; reports
    # whether the live deploy is current or an update is available.
    Write-Info '=== engine update check (repo vs live) ==='
    $repoEng = Join-Path $RepoRoot 'orchestration\harness\harness.ps1'
    $liveEng = Join-Path $LiveDir 'orchestration\harness\harness.ps1'
    function Get-EngineVersionOf { param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $m = Select-String -LiteralPath $Path -Pattern "\`$script:EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
        if ($m) { $m.Matches[0].Groups[1].Value } else { $null }
    }
    $repoV = Get-EngineVersionOf $repoEng
    $liveV = Get-EngineVersionOf $liveEng
    if (-not $repoV) { Write-Warn2 "repo engine version not found ($repoEng)" }
    if (-not (Test-Path -LiteralPath $liveEng)) {
        Write-Warn2 "live engine not deployed at $liveEng (run tools/bootstrap.ps1)."
    }
    elseif (-not $liveV) {
        Write-Warn2 "live engine has no EngineVersion field ($liveEng) — pre-C001 engine; update required."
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
            Write-Warn2 "live engine v$liveV is NEWER than repo v$rv — unexpected; reconcile (repo may be behind)."
        }
        elseif ($filesIdentical) { Write-Ok "engine current: v$liveV (repo == live, hash-identical)." }
        else { Write-Ok "engine version current (v$liveV) but files differ — run tools/bootstrap.ps1 -Force to sync." }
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
                if ($why) { $pinViolations++; Write-Warn2 "engine-pin violation: $($pj.path) — $why (next/claim will refuse dispatch)" }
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
