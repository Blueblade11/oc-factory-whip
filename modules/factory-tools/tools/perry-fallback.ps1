<#
.SYNOPSIS
    Host-adapter-driven model fallback watchdog for a read-only planner agent.

.DESCRIPTION
    OpenCode defines an agent `model` as a single value - there is no per-agent
    fallback field - so an unavailable provider leaves the agent failing with
    "Model unavailable". This tool keeps ONE agent's `model` field aligned with
    provider reachability by rewriting exactly one field of the OpenCode config:

        agents.<AgentId>.model = <primary model>   when the probe is reachable
        agents.<AgentId>.model = <fallback model>  when it is unreachable

    The tool is provider-agnostic: it ships with NO host identity - no provider,
    model, endpoint, port, key path or user path is named here. Host identity is
    supplied at run time and only by explicit opt-in:
      * a host adapter file (-AdapterPath, JSON; schema below), and/or
      * explicit parameters (-ExternalModel, -FallbackModel, -ProbeUrl, ...).
    Adapter values fill parameters that were not passed; explicit parameters
    always win. When neither an adapter nor the required model parameters are
    present the tool does nothing (exit 0) - the fallback feature is opt-in.

    Host adapter file (JSON object; model keys required when the adapter is used):
      {
        "schema": 1,
        "agent": "<agent id>",
        "primaryModel": "<provider>/<model>",
        "fallbackModel": "<provider>/<model>",
        "probeUrl": "<models endpoint URL>",
        "probeKeyFile": "<path to a bearer token file>",
        "timeoutSec": 10
      }
    Every key is optional at parse time; unknown keys, an unsupported schema,
    a wrong value type or a malformed file fail closed (exit 1) - an installed
    adapter is never silently half-applied. A missing adapter file is not an
    error (not installed = feature off).

    The probe is an OPTIONAL, free GET of the configured models endpoint (no
    completion request, no inference). Only an HTTP 2xx counts as reachable;
    4xx/5xx and network errors count as unavailable. When no probe URL is
    configured there is no outage evidence, so the primary model is enforced.
    A key file, when configured, is read at run time only; it is never printed,
    copied or committed.

    OpenCode watches its config files and hot-reloads them (no restart needed).
    Nothing else is touched:
      - no other agent, no top-level `model`, no provider blocks, no plugins;
      - no inference-server process/config interaction beyond the optional GET;
      - formatting is preserved by a targeted in-place edit of the model string
        (brace-aware, string-aware), with a post-edit structural guard that
        fails closed if anything besides that one field would change;
      - every write is preceded by a timestamped backup and performed
        atomically (temp file + Move-Item in the same directory).

    Safety rails:
      - Idempotent: no change needed -> no write, no backup.
      - Operator-change protection: if the field currently holds a value that
        is neither the primary nor the fallback model, the tool REFUSES to
        write (exit 1) unless -Force is given.
      - Fail closed: corrupt config, missing agent block, probe errors or
        structural-guard mismatch => no write, non-zero exit.
      - -HoldFallback: once the fallback is applied, never auto-recover
        (recovery then happens only by removing the switch / manual edit).

.PARAMETER AdapterPath
    Optional host adapter JSON. Default:
    ~/.config/opencode\adapters\plan-fallback.json.
    A missing file is not an error (opt-in); an invalid file fails closed.

.PARAMETER ConfigPath
    OpenCode config file. Default: ~/.config/opencode\opencode.json.
    Point at a temp copy for offline testing.

.PARAMETER AgentId
    Agent whose `model` field is managed. Default: plan (the adapter `agent`
    key overrides it when the parameter is not passed).

.PARAMETER ExternalModel
    Primary model used when the probe is reachable (alias: -PrimaryModel).
    No default - supplied by parameter or adapter.

.PARAMETER FallbackModel
    Model used when the probe is unreachable. No default - supplied by
    parameter or adapter.

.PARAMETER ProbeUrl
    Optional reachability probe URL (models listing; free GET). No default.

.PARAMETER ProbeKeyFile
    Optional bearer-token file for the probe. Read at run time only.

.PARAMETER TimeoutSec
    Probe timeout in seconds. Default: 10.

.PARAMETER ProbeOnly
    Probe and report only - NEVER writes. Exit 0 if reachable (or no probe
    configured), 4 if not.

.PARAMETER HoldFallback
    Do not auto-recover to the primary model once the fallback is applied.

.PARAMETER Force
    Write even if the current model is neither the primary nor the fallback
    value (operator change present).

.PARAMETER BackupDir
    Backup location. Default: <config dir>\backups\perry-fallback\<UTC stamp>\.

.PARAMETER Quiet
    Suppress progress output (suitable for scheduled-task runs).

.EXAMPLE
    # Diagnose (read-only, no writes) with a host adapter installed:
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback.ps1 -ProbeOnly

.EXAMPLE
    # One-shot enforce (what a host scheduled task runs):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback.ps1 -Quiet

.EXAMPLE
    # Explicit host values, no adapter file:
    pwsh tools\perry-fallback.ps1 -ExternalModel 'provider/model-a' `
        -FallbackModel 'provider/model-b' -ProbeUrl 'https://example.invalid/v1/models'

.OUTPUTS
    Exit codes: 0 = ok/no-op; 1 = error (no write); 2 = fallback applied this
    run; 3 = recovery (primary) applied this run; 4 = -ProbeOnly found the
    provider unreachable (diagnostic).

.NOTES
    T058 (issue #115) / T351 (issue #432) - design records D-019 and the
    provider-agnostic harness directive. The host adapter contract is
    documented in docs/workflow/model-fallback-adapter.md.
    Never logs API keys or config contents containing secrets; this tool reads
    opencode.json, an optional adapter and an optional key file, and performs
    at most one GET.
    Cooldown gate (T1147 / #1274): the desired pin is checked against the
    worker cooldown registry before writing (gateway reachability is not quota
    state). A cooling/exhausted target is skipped (WARN + exit 0, deliberate
    no-op for cron callers); an unreadable registry or missing helper refuses
    the write (exit 1, fail closed).
#>
[CmdletBinding()]
param(
    [string]$AdapterPath = (Join-Path $HOME '.config\opencode\adapters\plan-fallback.json'),
    [string]$ConfigPath = (Join-Path $HOME '.config\opencode\opencode.json'),
    [string]$AgentId,
    [Alias('PrimaryModel')]
    [string]$ExternalModel,
    [string]$FallbackModel,
    [string]$ProbeUrl,
    [string]$ProbeKeyFile,
    [int]$TimeoutSec = 10,
    [string]$BackupDir,
    [string]$CooldownRegistryPath = '',
    [switch]$ProbeOnly,
    [switch]$HoldFallback,
    [switch]$Force,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# --- cooldown gate (T1147 / #1274) ------------------------------------------
# Dot-source the shared cooldown helper; a missing helper fails closed (the
# writer cannot prove its write target is cooldown-safe).
$script:CooldownGateLoadError = ''
try {
    $cooldownHelperPath = Join-Path $PSScriptRoot 'model-pin-cooldown.ps1'
    if (-not (Test-Path -LiteralPath $cooldownHelperPath -PathType Leaf)) { throw "cooldown helper not found: $cooldownHelperPath" }
    . $cooldownHelperPath
}
catch { $script:CooldownGateLoadError = $_.Exception.Message }

$script:AdapterKeys = @('schema', 'agent', 'primaryModel', 'fallbackModel', 'probeUrl', 'probeKeyFile', 'timeoutSec')

function Write-Info {
    param([string]$Message)
    if (-not $Quiet) { Write-Host "[perry-fallback] $Message" }
}

function Import-HostAdapter {
    # Reads and validates a host adapter JSON file. Returns a hashtable or
    # $null when the file is absent. Throws (caller fails closed) when the file
    # exists but is malformed, has unknown keys or wrong value types.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "adapter file is empty: $Path" }
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw "adapter is not valid JSON ($Path): $($_.Exception.Message)" }
    if ($null -eq $doc -or $doc -isnot [pscustomobject]) { throw "adapter must be a JSON object: $Path" }
    $map = @{}
    foreach ($p in $doc.PSObject.Properties) {
        if ($script:AdapterKeys -notcontains $p.Name) {
            throw "adapter has unknown key '$($p.Name)' (allowed: $($script:AdapterKeys -join ', '))"
        }
        $map[$p.Name] = $p.Value
    }
    if ($map.ContainsKey('schema')) {
        $schema = [string]$map['schema']
        if ($schema -ne '1') { throw "adapter schema '$schema' is not supported (expected 1)" }
    }
    foreach ($k in @('agent', 'primaryModel', 'fallbackModel', 'probeUrl', 'probeKeyFile')) {
        if ($map.ContainsKey($k)) {
            $v = $map[$k]
            if ($null -eq $v -or $v -isnot [string] -or [string]::IsNullOrWhiteSpace($v)) {
                throw "adapter key '$k' must be a non-empty string"
            }
        }
    }
    if ($map.ContainsKey('timeoutSec')) {
        $t = 0
        if (-not [int]::TryParse([string]$map['timeoutSec'], [ref]$t) -or $t -le 0) {
            throw "adapter key 'timeoutSec' must be a positive integer"
        }
    }
    return $map
}

function Get-AdapterValue {
    param($Adapter, [string]$Key)
    if ($null -eq $Adapter) { return $null }
    if ($Adapter.ContainsKey($Key)) { return [string]$Adapter[$Key] }
    return $null
}

# ------------------------------------------------- host adapter resolution ----

$adapter = $null
try { $adapter = Import-HostAdapter -Path $AdapterPath }
catch {
    Write-Host "[perry-fallback] ERROR: $($_.Exception.Message) - refusing to run."
    exit 1
}

if ([string]::IsNullOrWhiteSpace($AgentId)) {
    $AgentId = Get-AdapterValue $adapter 'agent'
    if ([string]::IsNullOrWhiteSpace($AgentId)) { $AgentId = 'plan' }
}
if ([string]::IsNullOrWhiteSpace($ExternalModel)) { $ExternalModel = Get-AdapterValue $adapter 'primaryModel' }
if ([string]::IsNullOrWhiteSpace($FallbackModel)) { $FallbackModel = Get-AdapterValue $adapter 'fallbackModel' }
if ([string]::IsNullOrWhiteSpace($ProbeUrl)) { $ProbeUrl = Get-AdapterValue $adapter 'probeUrl' }
if ([string]::IsNullOrWhiteSpace($ProbeKeyFile)) { $ProbeKeyFile = Get-AdapterValue $adapter 'probeKeyFile' }
if (-not $PSBoundParameters.ContainsKey('TimeoutSec')) {
    $adapterTimeout = Get-AdapterValue $adapter 'timeoutSec'
    if (-not [string]::IsNullOrWhiteSpace($adapterTimeout)) { $TimeoutSec = [int]$adapterTimeout }
}

$missing = @()
if ([string]::IsNullOrWhiteSpace($ExternalModel)) { $missing += 'primary model (-ExternalModel / adapter primaryModel)' }
if ([string]::IsNullOrWhiteSpace($FallbackModel)) { $missing += 'fallback model (-FallbackModel / adapter fallbackModel)' }
if ($missing.Count -gt 0) {
    if ($null -eq $adapter) {
        Write-Info "no host adapter installed at '$AdapterPath' and no model parameters supplied - fallback is opt-in; nothing to do."
        exit 0
    }
    Write-Host "[perry-fallback] ERROR: adapter '$AdapterPath' is missing required value(s): $($missing -join '; ')."
    exit 1
}

function Read-ProbeKey {
    # Returns the trimmed bearer token, or $null when no key file is
    # configured/missing/unreadable. Never prints or logs the key.
    param([string]$KeyFile)
    try {
        if ([string]::IsNullOrWhiteSpace($KeyFile) -or -not (Test-Path -LiteralPath $KeyFile -PathType Leaf)) { return $null }
        $raw = [System.IO.File]::ReadAllText($KeyFile)
        if ($null -eq $raw) { return $null }
        $k = $raw.Trim()
        if ([string]::IsNullOrWhiteSpace($k)) { return $null }
        return $k
    }
    catch {
        return $null
    }
}

function Test-ProviderReachable {
    # Returns @{ Reachable = bool; Detail = string }. Any HTTP response is
    # consumed (never a completion request); only 2xx counts as reachable -
    # 4xx/5xx (e.g. revoked key, gateway error) fail closed to "unavailable".
    # With no probe URL configured the probe is skipped and the primary model
    # is assumed (no outage evidence).
    param([string]$Url, [string]$KeyFile, [int]$Timeout)
    $result = [ordered]@{ Reachable = $false; Detail = '' }
    if ([string]::IsNullOrWhiteSpace($Url)) {
        $result.Reachable = $true
        $result.Detail = 'no probe configured (primary assumed)'
        return $result
    }
    $headers = @{}
    $key = Read-ProbeKey $KeyFile
    if ($null -ne $key) { $headers['Authorization'] = "Bearer $key" }
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method Get -UseBasicParsing `
                    -Headers $headers -TimeoutSec $Timeout -ErrorAction Stop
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

$probe = Test-ProviderReachable -Url $ProbeUrl -KeyFile $ProbeKeyFile -Timeout $TimeoutSec
Write-Info ("probe {0} => {1} ({2})" -f $(if ([string]::IsNullOrWhiteSpace($ProbeUrl)) { '<none>' } else { $ProbeUrl }), $(if ($probe.Reachable) { 'REACHABLE' } else { 'UNAVAILABLE' }), $probe.Detail)

if ($ProbeOnly) {
    exit $(if ($probe.Reachable) { 0 } else { 4 })
}

$desired = $(if ($probe.Reachable) { $ExternalModel } else { $FallbackModel })

# Cooldown gate (T1147 / #1274): never re-pin a cooling/exhausted target
# (reachability != quota; the #1274 429-loop came from re-pinning here).
if ($script:CooldownGateLoadError) {
    Write-Host "[perry-fallback] ERROR: cooldown gate unavailable - refusing to write: $($script:CooldownGateLoadError)"
    exit 1
}
$cooldownGate = Invoke-PinCooldownGate -Model $desired -RegistryPath $CooldownRegistryPath -ToolName 'perry-fallback'
if ($cooldownGate.Action -eq 'refuse') {
    Write-Host "[perry-fallback] ERROR: $($cooldownGate.Message)"
    exit 1
}
if ($cooldownGate.Action -eq 'skip') {
    Write-Host "[perry-fallback] WARN: $($cooldownGate.Message)"
    exit 0
}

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
        Write-Host "[perry-fallback] ERROR: agents.$AgentId.model is currently '$current' - neither the primary ('$ExternalModel') nor the fallback ('$FallbackModel') value. Refusing to overwrite an apparent operator pin. Re-run with -Force to override."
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
