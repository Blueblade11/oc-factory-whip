<#
.SYNOPSIS
    Automatic Basalt-Ada fallback for the read-only `plan` (Perry) agent when the
    external OpenCode Go provider is unreachable (board task T058, issue #115,
    design record D-019).

.DESCRIPTION
    OpenCode v2 defines an agent `model` as a single value - there is no per-agent
    fallback field, and an unavailable model fails with "Model unavailable".
    The Vercel AI Gateway (`vercel`) is the one owner-approved external exception
    for Perry (`vercel/deepseek/deepseek-v4.1-flash-1214`, owner directive
    2026-12-26, T903/#812, superseding the 2026-12-26 `commandcode/z-ai/glm-5.3-flash`
    default and the earlier `opencode-go/deepseek-v4.1-flash` (2026-12-18) /
    `opencode-go/kimi-k3.1-pro` (2026-12-17) pins); every other agent and the
    top-level default stay on the local/default models.

    This script probes the external provider reachability with a FREE,
    no-inference GET of the provider's public models endpoint - no completions,
    no auth, no keys touched; nothing else is touched:

        agents.plan.model = <external model>   when the gateway is reachable
        agents.plan.model = <fallback model>   when the gateway is unavailable

    OpenCode watches its config files and hot-reloads them (no restart needed;
    same mechanism as the D-015 deepseek gate). Nothing else is touched:
      - no other agent, no top-level `model`, no provider blocks, no plugins;
      - no Basalt-Ada process/config/endpoint interaction whatsoever - the
        fallback points Perry AT the existing local default, so single-resident
        Basalt rules are unaffected (qwen4-local is already the global default);
      - formatting of the config is preserved by a targeted in-place edit of
        the `agents.plan.model` string (brace-aware, string-aware), with a
        post-edit structural guard that fails closed if anything besides that
        one field would change;
      - every write is preceded by a timestamped backup and performed
        atomically (temp file + Move-Item in the same directory).

    Safety rails:
      - Idempotent: no change needed -> no write, no backup.
      - Operator-change protection: if `agents.plan.model` currently holds a
        value that is neither the external nor the fallback model (someone
        pinned something else deliberately), the script REFUSES to write
        (exit 1) unless -Force is given.
      - Fail closed: corrupt config, missing agents/plan block, probe errors or
        structural-guard mismatch => no write, non-zero exit.
      - -HoldFallback: once the fallback is applied, never auto-recover (owner
        override; recovery then happens only by removing the switch / manual
        edit). Default behaviour auto-recovers when the provider returns.

.PARAMETER ConfigPath
    OpenCode config file. Default: %USERPROFILE%\.config\opencode\opencode.json.
    Point at a temp copy for offline testing (see perry-fallback-tests.ps1).

.PARAMETER AgentId
    Agent whose `model` field is managed. Default: plan.

.PARAMETER ExternalModel
    Model used when the gateway is reachable. Default: vercel/deepseek/deepseek-v4.1-flash-1214
    (Perry pin, owner directive 2026-12-26, T903/#812).

.PARAMETER FallbackModel
    Model used when the gateway is unreachable. Default: basalt/qwen4-local.

.PARAMETER ProbeUrl
    Reachability probe URL. Default: https://ai-gateway.vercel.sh/v1/models
    (free, unauthenticated GET; any 2xx = reachable).
    (public models listing; free; no inference). Override for offline tests
    (e.g. a local mock) or if the endpoint moves.

.PARAMETER TimeoutSec
    Probe timeout in seconds. Default: 10.

.PARAMETER ProbeOnly
    Probe and report only - NEVER writes. Exit 0 if reachable, 4 if not.

.PARAMETER HoldFallback
    Do not auto-recover to the external model once the fallback is applied.

.PARAMETER Force
    Write even if the current agents.<id>.model is neither the external nor the
    fallback value (operator change present).

.PARAMETER BackupDir
    Backup location. Default: <config dir>\backups\perry-fallback\<UTC stamp>\.

.PARAMETER Quiet
    Suppress progress output (suitable for scheduled-task runs).

.EXAMPLE
    # Diagnose (read-only, no writes):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback.ps1 -ProbeOnly

.EXAMPLE
    # One-shot enforce (what the scheduled task runs):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback.ps1 -Quiet

.EXAMPLE
    # Deployment as a scheduled task (every 5 minutes; created by the
    # orchestrator/owner AFTER verification - never by this script):
    schtasks /Create /F /TN "Perry Model Fallback" /SC MINUTE /MO 5 ^
      /TR "powershell -NoProfile -ExecutionPolicy Bypass -File \"D:\opencode-harness\tools\perry-fallback.ps1\" -Quiet"

.OUTPUTS
    Exit codes: 0 = ok/no-op; 1 = error (no write); 2 = fallback applied this
    run; 3 = recovery applied this run; 4 = -ProbeOnly found provider
    unreachable (diagnostic).

.NOTES
    T058 (issue #115) - design record D-019 in .harness\DECISIONS.md.
    Related: D-018 (Perry external-model exception), D-015 (live-config rewrite
    precedent: backup + JSON validation + OpenCode hot reload).
    Never logs API keys or config contents containing secrets; this script
    reads/writes opencode.json only and performs one unauthenticated GET.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\opencode\opencode.json'),
    [string]$AgentId = 'plan',
    [string]$ExternalModel = 'vercel/deepseek/deepseek-v4.1-flash-1214',
    [string]$FallbackModel = 'basalt/qwen4-local',
    [string]$ProbeUrl = 'https://ai-gateway.vercel.sh/v1/models',
    [int]$TimeoutSec = 10,
    [string]$BackupDir,
    [switch]$ProbeOnly,
    [switch]$HoldFallback,
    [switch]$Force,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Write-Info {
    param([string]$Message)
    if (-not $Quiet) { Write-Host "[perry-fallback] $Message" }
}

function Test-ProviderReachable {
    # Returns @{ Reachable = bool; Detail = string }. Any HTTP response is
    # consumed (never a completion request); only 2xx counts as reachable -
    # 4xx/5xx (e.g. revoked key, gateway error) fail closed to "unavailable".
    $result = [ordered]@{ Reachable = $false; Detail = '' }
    try {
        $resp = Invoke-WebRequest -Uri $ProbeUrl -Method Get -UseBasicParsing `
                    -TimeoutSec $TimeoutSec -ErrorAction Stop
        $code = [int]$resp.StatusCode
        $result.Reachable = ($code -ge 200 -and $code -lt 300)
        $result.Detail = "HTTP $code"
    }
    catch {
        $ex = $_.Exception
        $resp = $null
        if ($ex -is [System.Net.WebException]) { $resp = $ex.Response }
        else {
            $prop = $ex.PSObject.Properties['Response']
            if ($prop) { $resp = $prop.Value }
        }
        if ($resp) {
            try { $code = [int]$resp.StatusCode } catch { $code = 0 }
            $result.Detail = "HTTP $code (non-2xx => unavailable)"
        }
        else {
            $result.Detail = "network error: $($ex.Message)"
        }
    }
    return $result
}

function Find-MatchingBrace {
    # $Text[$OpenIndex] must be '{'. String/escape aware. Returns index of the
    # matching '}' or -1.
    param([string]$Text, [int]$OpenIndex)
    $depth = 0; $inStr = $false; $esc = $false
    for ($i = $OpenIndex; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq '\') { $esc = $true }
            elseif ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') { $inStr = $true; continue }
        if ($c -eq '{') { $depth++ }
        elseif ($c -eq '}') {
            $depth--
            if ($depth -eq 0) { return $i }
        }
    }
    return -1
}

function Find-AgentBlock {
    # Locates the brace-delimited object of agents.<AgentId>. Returns
    # @{ Open = <index of '{'>; Close = <index of matching '}'> } or $null.
    param([string]$Text, [string]$AgentId)
    $am = [regex]::Match($Text, '"agents"\s*:\s*\{')
    if (-not $am.Success) { return $null }
    $agentsOpen = $Text.IndexOf('{', $am.Index + $am.Length - 1)
    $agentsClose = Find-MatchingBrace $Text $agentsOpen
    if ($agentsClose -lt 0) { return $null }
    $inner = $Text.Substring($agentsOpen + 1, $agentsClose - $agentsOpen - 1)
    $km = [regex]::Match($inner, ('"' + [regex]::Escape($AgentId) + '"\s*:\s*\{'))
    if (-not $km.Success) { return $null }
    $open = $agentsOpen + 1 + $km.Index + $km.Length - 1
    $close = Find-MatchingBrace $Text $open
    if ($close -lt 0) { return $null }
    return @{ Open = $open; Close = $close }
}

# ---------------------------------------------------------------- main ----

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Write-Host "[perry-fallback] ERROR: config not found: $ConfigPath"
    exit 1
}

$probe = Test-ProviderReachable
Write-Info ("probe {0} => {1} ({2})" -f $ProbeUrl, $(if ($probe.Reachable) { 'REACHABLE' } else { 'UNAVAILABLE' }), $probe.Detail)

if ($ProbeOnly) {
    exit $(if ($probe.Reachable) { 0 } else { 4 })
}

$desired = $(if ($probe.Reachable) { $ExternalModel } else { $FallbackModel })

# Read + parse (fail closed on corrupt JSON; never write a corrupt file).
$bytes = [System.IO.File]::ReadAllBytes($ConfigPath)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$originalText = [System.Text.Encoding]::UTF8.GetString($bytes)
if ($hasBom) { $originalText = $originalText.Substring(1) }
try { $parsed = $originalText | ConvertFrom-Json }
catch {
    Write-Host "[perry-fallback] ERROR: config is not valid JSON - refusing to write: $($_.Exception.Message)"
    exit 1
}

# Current value of agents.<AgentId>.model ($null when absent).
$current = $null
$agentsProp = $parsed.PSObject.Properties['agents']
if ($agentsProp) {
    $agentProp = $agentsProp.Value.PSObject.Properties[$AgentId]
    if ($agentProp) {
        $modelProp = $agentProp.Value.PSObject.Properties['model']
        if ($modelProp) { $current = [string]$modelProp.Value }
    }
}

if ($current -eq $desired) {
    Write-Info ("no change needed (agents.{0}.model = {1}); desired = {2}" -f $AgentId, $current, $desired)
    exit 0
}

if ($HoldFallback -and $probe.Reachable -and $current -eq $FallbackModel) {
    Write-Info "HoldFallback set: keeping agents.$AgentId.model = $FallbackModel (no auto-recovery). Owner action required to restore $ExternalModel."
    exit 0
}

if ($null -ne $current -and $current -ne $ExternalModel -and $current -ne $FallbackModel) {
    if (-not $Force) {
        Write-Host "[perry-fallback] ERROR: agents.$AgentId.model is currently '$current' - neither the external ('$ExternalModel') nor the fallback ('$FallbackModel') value. Refusing to overwrite an apparent operator pin. Re-run with -Force to override."
        exit 1
    }
    Write-Info "FORCE: overwriting operator value '$current' with '$desired'."
}

# Locate the agent block; targeted edit of the model string only.
$block = Find-AgentBlock $originalText $AgentId
if (-not $block) {
    Write-Host "[perry-fallback] ERROR: could not locate agents.$AgentId object in $ConfigPath - refusing to write (add the agent block first)."
    exit 1
}
$blockText = $originalText.Substring($block.Open, $block.Close - $block.Open + 1)
$modelRx = '"model"\s*:\s*"(?:[^"\\]|\\.)*"'
$mm = [regex]::Match($blockText, $modelRx)
$newValue = $desired.Replace('\', '\\').Replace('"', '\"')
if ($mm.Success) {
    $newBlock = $blockText.Substring(0, $mm.Index) + '"model": "' + $newValue + '"' + $blockText.Substring($mm.Index + $mm.Length)
}
else {
    # No model key yet: insert one right after the block's opening brace.
    $newBlock = '{ "model": "' + $newValue + '",' + $blockText.Substring(1)
}
$newText = $originalText.Substring(0, $block.Open) + $newBlock + $originalText.Substring($block.Close + 1)

# Post-edit validation + structural guard: parse, remove agents.<id>.model from
# BOTH versions, require byte-identical JSON. Fails closed on any mismatch.
try { $newParsed = $newText | ConvertFrom-Json }
catch {
    Write-Host "[perry-fallback] ERROR: edited config failed JSON validation - refusing to write."
    exit 1
}
try {
    $guardA = $originalText | ConvertFrom-Json
    $guardB = $newParsed
    $ap = $guardA.PSObject.Properties['agents']
    if ($ap -and $ap.Value.PSObject.Properties[$AgentId]) {
        $ap.Value.PSObject.Properties[$AgentId].Value.PSObject.Properties.Remove('model')
    }
    $bp = $guardB.PSObject.Properties['agents']
    if ($bp -and $bp.Value.PSObject.Properties[$AgentId]) {
        $bp.Value.PSObject.Properties[$AgentId].Value.PSObject.Properties.Remove('model')
    }
    $jsonA = $guardA | ConvertTo-Json -Depth 100
    $jsonB = $guardB | ConvertTo-Json -Depth 100
    if ($jsonA -cne $jsonB) {
        Write-Host "[perry-fallback] ERROR: structural guard mismatch - something besides agents.$AgentId.model would change. Refusing to write."
        exit 1
    }
}
catch {
    Write-Host "[perry-fallback] ERROR: structural guard could not run ($($_.Exception.Message)). Refusing to write."
    exit 1
}

# Backup (only when a write is actually about to happen).
if (-not $BackupDir) {
    $BackupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\perry-fallback'
}
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss-fff')
$backupPath = Join-Path $BackupDir $stamp
New-Item -ItemType Directory -Force -Path $backupPath | Out-Null
$backupFile = Join-Path $backupPath 'opencode.json'
Copy-Item -LiteralPath $ConfigPath -Destination $backupFile

# Atomic write (temp file in the same directory, then move over the target).
$tmp = "$ConfigPath.perry-fallback-$pid.tmp"
$enc = New-Object System.Text.UTF8Encoding($hasBom)
try {
    [System.IO.File]::WriteAllText($tmp, $newText, $enc)
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
}
catch {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    Write-Host "[perry-fallback] ERROR: atomic write failed: $($_.Exception.Message)"
    exit 1
}

$action = $(if ($desired -eq $FallbackModel) { 'FALLBACK-APPLIED' } else { 'RECOVERY-APPLIED' })
Write-Info "$action agents.$AgentId.model: '$current' -> '$desired' (backup: $backupFile)"
exit $(if ($desired -eq $FallbackModel) { 2 } else { 3 })
