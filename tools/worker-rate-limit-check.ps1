<#
.SYNOPSIS
    Periodic (10-minute) subagent rate-limit check + model cool-off (T097, issue #204).

.DESCRIPTION
    Inspects subagent OpenCode sessions (sessions carrying a parentID) for
    provider rate-limit errors (HTTP 429 / provider.rate-limit / "rate limit")
    on messages inside the lookback window. Each affected model
    (providerID/modelID) is cooled off in the durable cooldown state
    (default orchestration/state/worker-model-cooldown.json) for up to 1 hour:

        duration = clamp(retryAfterMs/1000, 60s, CooldownMinutes*60)
        (no retry-after => CooldownMinutes, default 60 min)

    worker-model-select.ps1 omits cooling models from selection/fallback_chain;
    the orchestrator retries the SAME brief with the next model priority from
    the selector chain (depth 1: free opencode-go rotation -> llama-local/qwen3.5-4b
    -> commandcode/z-ai/glm-5.3-flash; depth 2: llama-local/qwen3.5-4b -> commandcode/z-ai/glm-5.3-flash;
    -Escalation: hard-engineering chain starting at opencode-go/deepseek-v4.1-flash).

    Free-tier timeout monitoring (owner 2026-12-19): running subagent sessions on
    eligible+free opencode-go models whose last message/tool activity is older
    than -TimeoutMinutes (default 20) are cooled off for -CooldownMinutes and
    omitted from the next selector chain, so sequential dispatch rotates to the
    next free model. Only free-tier models from the infinite-quota eligibility
    registry are time-monitored; explicit 429 detection still covers all models.
    A stalled free-tier session is not killed or interrupted by the timeout
    monitor itself (only 429 fail-fast swaps use the session interrupt API,
    see Automated swap below).

    -MarkRateLimited <model...> marks models immediately (e.g. on a dispatch
    failure) for the same cool-off cap. -SkipDetection disables the session
    scan (manual marking / tests).

    Automated swap (T843, issue #941): when a 429 is detected on an ACTIVE
    subagent session whose retryAfterMs exceeds -SwapThresholdMs (default
    120000 ms = 2 min; an absent/0 retryAfterMs on an active 429 also
    triggers), the watcher performs the swap in the same tick:
      1. resolve the next model by invoking worker-model-select.ps1 -Depth 1
         with -ExcludeModel <cooling models + failed model> (the selector's
         escalation fallback keeps a usable candidate when the free pool is
         cooling),
      2. POST /api/session/{id}/interrupt  (opencode api post ...),
      3. POST /api/session/{id}/model      body {"model":{"id":..,"providerID":..}},
      4. POST /api/session/{id}/prompt     body {"id":"msg_autoswap_<hash>","text":<brief>}
         re-sending the session's latest user message (brief) verbatim with
         metadata (idempotent message id; no duplicate on retry).
    Swaps are capped per session (-MaxSwapsPerSession default 3 within
    -SwapCapWindowMinutes default 120), deduped per 429 event, and journaled
    in -SwapStatePath (default orchestration/state/worker-model-swaps.json).
    No process is killed; only the session interrupt endpoint is used.
    -NoSwap suppresses all interrupt/switch/prompt calls (dry-run: detected
    candidates are reported in the additive `swaps` output with status
    dry_run). Fixture mode is also read-only unless -OpenCodeBin is passed
    explicitly (tests pass a recording stub). The `swaps` array is additive to
    the JSON output; existing fields are unchanged.

    Outputs a JSON summary (checked_at, sessions_scanned, detected models,
    cooled models, active cooldowns, swaps, and next_selection — a selector
    preview invoked with -NoRotationAdvance -LeaseTtlMinutes 0 -SkipLocalProbe
    showing the next-priority model/chain after cooldown).

    Scheduled every 10 minutes as Windows task "OpenCode Worker Rate-Limit
    Check". Never modifies inference servers or live config; writes the
    cooldown state, optional swap state, and (unless -NoSwap) uses the
    interrupt/model/prompt API calls above; atomic temp+rename state writes.
#>
[CmdletBinding()]
param(
    [string]$CooldownStatePath = $null,
    [int]$CooldownMinutes = 60,
    [int]$LookbackMinutes = 15,
    [int]$TimeoutMinutes = 20,                       # free-tier no-progress timeout (0 disables)
    [string]$Now = $null,
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string[]]$MarkRateLimited = @(),
    [double]$MarkRetryAfterMs = 0,
    [string]$RegistryDir = $null,
    [string]$RotationStatePath = $null,
    [string]$SelectScript = $null,
    [int]$SwapThresholdMs = 120000,                 # fail-fast: active 429 above this retryAfterMs is swapped (0/absent too)
    [int]$MaxSwapsPerSession = 3,                   # cap per session inside the cap window
    [int]$SwapCapWindowMinutes = 120,
    [string]$SwapStatePath = $null,                 # default orchestration/state/worker-model-swaps.json
    [string]$LeaseStatePath = $null,                # default orchestration/state/worker-model-lease.json (selector lease)
    [switch]$SkipDetection,
    [switch]$NoSwap,                                # dry-run: never interrupt/switch/prompt sessions
    [switch]$NoNextSelection,
    [string]$RecordPath = $null
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function ConvertTo-UtcOrNull {
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } catch { return $null }
}
function ConvertFrom-EpochMs {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    try {
        $ms = [double]$Value
        if ($ms -le 0) { return $null }
        return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).UtcDateTime
    } catch { return $null }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$utc = Get-UtcNow
$checkedAt = Iso $utc
if ($CooldownMinutes -lt 1) { $CooldownMinutes = 1 }
if ($CooldownMinutes -gt 60) { $CooldownMinutes = 60 }
$maxCoolSeconds = $CooldownMinutes * 60
if ($LookbackMinutes -lt 1) { $LookbackMinutes = 1 }
if ($TimeoutMinutes -lt 0) { $TimeoutMinutes = 0 }
$lookbackStart = $utc.AddMinutes(-1 * $LookbackMinutes)
$timeoutStart = $utc.AddMinutes(-1 * $TimeoutMinutes)
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
if (-not $SwapStatePath) { $SwapStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-swaps.json' }
if (-not $LeaseStatePath) { $LeaseStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-lease.json' }
if (-not $SelectScript) { $SelectScript = Join-Path $repoRoot 'tools\worker-model-select.ps1' }
if ($SwapThresholdMs -lt 0) { $SwapThresholdMs = 0 }
if ($MaxSwapsPerSession -lt 0) { $MaxSwapsPerSession = 0 }
if ($SwapCapWindowMinutes -lt 1) { $SwapCapWindowMinutes = 1 }
# Default registry path so the scheduled task (which passes no -RegistryDir)
# still discovers the eligible+free tier for timeout monitoring. Tests pass an
# explicit hermetic fixture directory.
if (-not $RegistryDir) { $RegistryDir = Join-Path $repoRoot 'docs\registries\worker-models' }

# --- load existing cooldown state (tolerant; corrupt resets to empty) ---
$models = @{}
$loadWarnings = New-Object System.Collections.Generic.List[string]
if (Test-Path -LiteralPath $CooldownStatePath) {
    try {
        $raw = [System.IO.File]::ReadAllText($CooldownStatePath)
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $obj = $raw | ConvertFrom-Json
            if ($obj.models) {
                foreach ($p in $obj.models.PSObject.Properties) {
                    $name = [string]$p.Name
                    if (-not $name) { continue }
                    $until = ConvertTo-UtcOrNull $p.Value.cool_off_until
                    $at = ConvertTo-UtcOrNull $p.Value.rate_limited_at
                    if ($until -and $at) {
                        $models[$name] = [ordered]@{
                            model = $name
                            rate_limited_at = (Iso $at)
                            cool_off_until = (Iso $until)
                            source = $p.Value.source
                            retry_after_ms = $p.Value.retry_after_ms
                            last_status = $p.Value.last_status
                        }
                    }
                }
            }
        }
    } catch {
        $models = @{}
        $loadWarnings.Add("cooldown state unreadable; reset ($CooldownStatePath)")
    }
}

# --- eligible+free opencode-go models from the registry (tier-derived, never hard-coded) ---
$newCooledKeys = New-Object System.Collections.Generic.List[string]
$notes = New-Object System.Collections.Generic.List[string]
$freeTierModels = @{}
if ($RegistryDir) {
    $regPath = Join-Path $RegistryDir 'infinite-quota-registry.json'
    if (Test-Path -LiteralPath $regPath) {
        $maxRegistryAge = 7
        $cheapAudit = Join-Path $RegistryDir 'cheaper-models-audit.json'
        if (Test-Path -LiteralPath $cheapAudit) {
            try { $maxRegistryAge = [int]([System.IO.File]::ReadAllText($cheapAudit) | ConvertFrom-Json).max_age_days } catch { }
        }
        try {
            $regObj = [System.IO.File]::ReadAllText($regPath) | ConvertFrom-Json
            if ($regObj.max_age_days) { $maxRegistryAge = [int]$regObj.max_age_days }
            foreach ($e in @($regObj.entries)) {
                if ($e.eligibility_status -ne 'eligible') { continue }
                if ($e.provider -and $e.provider -ne 'opencode-go') { continue }
                if ($e.type -and $e.type -ne 'chat') { continue }
                $mid = [string]$e.model_id
                if (-not $mid) { continue }
                $ts = $e.last_verified_at
                if (-not $ts) { $ts = $e.retrieved_at }
                $verified = ConvertTo-UtcOrNull $ts
                if (-not $verified) { continue }
                # eligible+fresh only (same freshness rule as the selector)
                if ($verified -lt $utc.AddDays(-1 * $maxRegistryAge)) { continue }
                $freeTierModels["opencode-go/$mid"] = $true
            }
        } catch {
            $notes.Add("free-tier registry unreadable; timeout monitor disabled ($regPath)")
        }
    }
}

function Get-CoolSeconds {
    param([double]$RetryMs)
    $seconds = $maxCoolSeconds
    if ($RetryMs -gt 0) { $seconds = [Math]::Ceiling($RetryMs / 1000.0) }
    if ($seconds -lt 60) { $seconds = 60 }
    if ($seconds -gt $maxCoolSeconds) { $seconds = $maxCoolSeconds }
    return [int]$seconds
}

function Add-Cooldown {
    param([string]$ModelId, [double]$RetryAfterMs, [string]$Source, [object]$Status = $null)
    if (-not $ModelId) { return }
    $dur = Get-CoolSeconds $RetryAfterMs
    $until = $utc.AddSeconds($dur)
    $rateAt = $utc
    if ($models.ContainsKey($ModelId)) {
        $existingUntil = ConvertTo-UtcOrNull $models[$ModelId].cool_off_until
        if ($existingUntil -and $existingUntil -gt $until) { $until = $existingUntil }
        $existingAt = ConvertTo-UtcOrNull $models[$ModelId].rate_limited_at
        if ($existingAt -and $existingAt -lt $rateAt) { $rateAt = $existingAt }
    }
    $retryVal = $null
    if ($RetryAfterMs -gt 0) { $retryVal = [long][Math]::Round($RetryAfterMs) }
    $models[$ModelId] = [ordered]@{
        model = $ModelId
        rate_limited_at = (Iso $rateAt)
        cool_off_until = (Iso $until)
        source = $Source
        retry_after_ms = $retryVal
        last_status = $Status
    }
    if (-not ($newCooledKeys -contains $ModelId)) { $newCooledKeys.Add($ModelId) }
}

# --- manual rate-limit marks (immediate dispatch-failure path) ---
foreach ($m in $MarkRateLimited) {
    $mid = ([string]$m).Trim()
    if (-not $mid) { continue }
    Add-Cooldown -ModelId $mid -RetryAfterMs $MarkRetryAfterMs -Source 'manual' -Status 429
}

# --- OpenCode API access (or fixtures for hermetic tests) ---
function Resolve-OpenCodeBin {
    if ($OpenCodeBin) { return $OpenCodeBin }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    throw 'opencode CLI not found (pass -OpenCodeBin)'
}
function Get-ApiJson {
    param([string]$Path, [string[]]$ExtraArgs = @())
    $bin = Resolve-OpenCodeBin
    $out = & $bin api get $Path @ExtraArgs 2>&1 | Out-String
    $trim = $out.Trim()
    if (-not ($trim.StartsWith('{') -or $trim.StartsWith('['))) {
        throw "opencode api failed for $Path (exit=$LASTEXITCODE): $($trim.Substring(0, [Math]::Min(200, $trim.Length)))"
    }
    return ($trim | ConvertFrom-Json)
}
function Get-OpenCodeServerBaseUrl {
    if ($script:openCodeBaseUrl) { return $script:openCodeBaseUrl }
    try {
        $info = Get-ApiJson -Path '/api/info'
        $urls = @($info.urls)
        $pick = $urls | Where-Object { $_ -like 'http://127.0.0.1:*' } | Select-Object -First 1
        if (-not $pick) { $pick = $urls | Select-Object -First 1 }
        if ($pick) { $script:openCodeBaseUrl = ([string]$pick).TrimEnd('/') }
    } catch { }
    return $script:openCodeBaseUrl
}
function Get-OpenCodeServerPassword {
    if ($env:OPENCODE_SERVER_PASSWORD) { return [string]$env:OPENCODE_SERVER_PASSWORD }
    try {
        $svcPath = Join-Path (Join-Path $env:USERPROFILE '.config\opencode') 'service.json'
        if (Test-Path -LiteralPath $svcPath) {
            $svc = [System.IO.File]::ReadAllText($svcPath) | ConvertFrom-Json
            if ($svc.password) { return [string]$svc.password }
        }
    } catch { }
    return $null
}
function Invoke-OpenCodeApi {
    # Mutation helper for the automated swap (T843): session interrupt / model switch / prompt.
    # Live mode uses direct HTTP against the local OpenCode server (Basic auth opencode:<service password>),
    # because Windows PowerShell 5.1 mangles embedded JSON double quotes when passing args to native CLI exes.
    # Fixture mode (tests) uses the CLI path against an explicit -OpenCodeBin recording stub.
    param([string]$Method, [string]$Path, [object]$Body = $null)
    $bodyText = $null
    if ($null -ne $Body) {
        $bodyText = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
    }
    if (-not $fixtureMode) {
        $baseUrl = Get-OpenCodeServerBaseUrl
        $password = Get-OpenCodeServerPassword
        if ($baseUrl -and $password) {
            $auth = 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('opencode:' + $password))
            $iwrParams = @{
                Uri = "$baseUrl$Path"
                Method = $Method.ToUpperInvariant()
                Headers = @{ Authorization = $auth }
                UseBasicParsing = $true
                TimeoutSec = 20
            }
            if ($null -ne $bodyText) {
                $iwrParams['Body'] = [System.Text.Encoding]::UTF8.GetBytes($bodyText)
                $iwrParams['ContentType'] = 'application/json'
            }
            try {
                $resp = Invoke-WebRequest @iwrParams
                $content = [string]$resp.Content
                $ctrim = $content.Trim()
                if ($ctrim.StartsWith('{') -or $ctrim.StartsWith('[')) {
                    try { return ($ctrim | ConvertFrom-Json) } catch { return $content }
                }
                return $content
            } catch {
                $detail = $null
                try { if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = [string]$_.ErrorDetails.Message } } catch { }
                if (-not $detail) {
                    try {
                        $respObj = $_.Exception.Response
                        if ($respObj) {
                            try { if ($respObj.StatusCode) { $detail = 'HTTP ' + [int]$respObj.StatusCode } } catch { }
                            try {
                                $stream = $respObj.GetResponseStream()
                                if ($stream) {
                                    $sr = New-Object System.IO.StreamReader($stream)
                                    $detail = (($detail, $sr.ReadToEnd()) | Where-Object { $_ }) -join ' '
                                    $sr.Close()
                                }
                            } catch { }
                        }
                    } catch { }
                }
                if (-not $detail) { $detail = $_.Exception.Message }
                throw "opencode API $Method $Path failed: $($detail.Trim())"
            }
        }
    }
    $bin = Resolve-OpenCodeBin
    $cliArgs = @('api', $Method, $Path)
    if ($null -ne $bodyText) {
        # Windows PowerShell 5.1 native-arg workaround (only for real exes, never for .ps1 fixture stubs)
        if ($PSVersionTable.PSVersion.Major -lt 6 -and -not ($bin -like '*.ps1')) {
            $bodyArg = $bodyText.Replace('"', '\"')
        } else { $bodyArg = $bodyText }
        $cliArgs += @('--data', $bodyArg)
    }
    $global:LASTEXITCODE = 0
    $out = & $bin @cliArgs 2>&1 | Out-String
    $trim = $out.Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "opencode api $Method $Path failed (exit=$LASTEXITCODE): $($trim.Substring(0, [Math]::Min(240, $trim.Length)))"
    }
    if ($trim.StartsWith('{') -or $trim.StartsWith('[')) {
        try { return ($trim | ConvertFrom-Json) } catch { return $trim }
    }
    return $trim
}

# --- swap journal state (T843; tolerant: corrupt resets to empty) ---
$swapState = @{}              # session id -> List of swap entries
$swapStateDirty = $false
if (Test-Path -LiteralPath $SwapStatePath) {
    try {
        $swRaw = [System.IO.File]::ReadAllText($SwapStatePath)
        if (-not [string]::IsNullOrWhiteSpace($swRaw)) {
            $swObj = $swRaw | ConvertFrom-Json
            if ($swObj.sessions) {
                foreach ($p in $swObj.sessions.PSObject.Properties) {
                    $sidKey = [string]$p.Name
                    if (-not $sidKey) { continue }
                    $list = New-Object System.Collections.Generic.List[object]
                    foreach ($e in @($p.Value.swaps)) {
                        if ($e) { $list.Add($e) }
                    }
                    if ($list.Count -gt 0) { $swapState[$sidKey] = $list }
                }
            }
        }
    } catch {
        $swapState = @{}
        $loadWarnings.Add("swap state unreadable; reset ($SwapStatePath)")
    }
}

$sessionsScanned = 0
$rateLimitsDetected = 0
$timeoutsDetected = 0
$stalledSessions = New-Object System.Collections.Generic.List[object]
$scannedIds = New-Object System.Collections.Generic.List[string]
$sessionBriefs = @{}          # session id -> latest user message text
$rlSessionEvents = @{}        # session id -> best long-429 active candidate
$fixtureMode = [bool]($SessionsFixturePath -or $ActiveFixturePath -or $MessagesFixtureDir)

if (-not $SkipDetection) {
    # sessions list
    if ($SessionsFixturePath) {
        $sessionsResp = [System.IO.File]::ReadAllText($SessionsFixturePath) | ConvertFrom-Json
    } else {
        $sessionsResp = Get-ApiJson -Path '/api/session' -ExtraArgs @('--param', 'limit=100')
    }
    # active session ids (running)
    if ($ActiveFixturePath) {
        $activeResp = [System.IO.File]::ReadAllText($ActiveFixturePath) | ConvertFrom-Json
    } else {
        $activeResp = Get-ApiJson -Path '/api/session/active'
    }
    $activeIds = @()
    if ($activeResp -and $activeResp.data) {
        foreach ($p in $activeResp.data.PSObject.Properties) { $activeIds += [string]$p.Name }
    }

    $sessionList = New-Object System.Collections.Generic.List[object]
    $byId = @{}
    if ($sessionsResp -and $sessionsResp.data) {
        foreach ($s in @($sessionsResp.data)) {
            if ($s -and $s.id) {
                $sid = [string]$s.id
                if (-not $byId.ContainsKey($sid)) { $byId[$sid] = $s; $sessionList.Add($s) }
            }
        }
    }
    # include active sessions missing from the list (API mode only)
    if (-not $fixtureMode) {
        foreach ($aid in $activeIds) {
            if (-not $byId.ContainsKey($aid)) {
                try {
                    $one = Get-ApiJson -Path "/api/session/$aid"
                    if ($one -and $one.data -and $one.data.id) { $byId[$aid] = $one.data; $sessionList.Add($one.data) }
                } catch { $notes.Add("active session not readable: $aid") }
            }
        }
    }

    foreach ($s in $sessionList) {
        $sid = [string]$s.id
        if (-not $sid) { continue }
        if (-not $s.parentID) { continue }   # subagents only (sessions with a parent)
        $isActive = ($activeIds -contains $sid)
        $updated = $null
        if ($s.time -and $s.time.updated) { $updated = ConvertFrom-EpochMs $s.time.updated }
        $recent = ($updated -and $updated -ge $lookbackStart)
        if (-not ($isActive -or $recent)) { continue }

        # messages
        $msgResp = $null
        if ($fixtureMode) {
            if (-not $MessagesFixtureDir) { continue }
            $mf = Join-Path $MessagesFixtureDir "$sid.json"
            if (-not (Test-Path -LiteralPath $mf)) { continue }
            $msgResp = [System.IO.File]::ReadAllText($mf) | ConvertFrom-Json
        } else {
            try { $msgResp = Get-ApiJson -Path "/api/session/$sid/message" }
            catch { $notes.Add("messages not readable for $sid"); continue }
        }
        $sessionsScanned++
        $scannedIds.Add($sid)
        if (-not $msgResp -or -not $msgResp.data) { continue }

        $briefText = $null
        $briefMs = $null
        foreach ($msg in @($msgResp.data)) {
            if (-not $msg) { continue }
            # latest user message = the brief re-sent after an automated swap
            if ($msg.type -eq 'user' -and $msg.text) {
                $ums = $null
                if ($msg.time -and $msg.time.created) { $ums = [double]$msg.time.created }
                if ($null -eq $briefMs -or ($ums -and $ums -gt $briefMs)) {
                    $briefMs = $ums
                    $briefText = [string]$msg.text
                }
                continue
            }
            $err = $null
            $atMs = $null
            if ($msg.retry -and $msg.retry.error) {
                $err = $msg.retry.error
                if ($msg.retry.at) { $atMs = $msg.retry.at }
            } elseif ($msg.error) {
                $err = $msg.error
                if ($msg.time -and $msg.time.updated) { $atMs = $msg.time.updated }
            }
            if (-not $err) { continue }

            $errType = [string]$err.type
            $errStatus = [string]$err.status
            $errMsg = [string]$err.message
            $isRateLimit = $false
            if ($errType -match 'rate.?limit') { $isRateLimit = $true }
            elseif ($errStatus -eq '429') { $isRateLimit = $true }
            elseif ($errMsg -match 'rate.?limit|too many requests|\b429\b') { $isRateLimit = $true }
            if (-not $isRateLimit) { continue }

            $evtUtc = ConvertFrom-EpochMs $atMs
            if (-not $evtUtc) {
                if ($msg.time -and $msg.time.created) { $evtUtc = ConvertFrom-EpochMs $msg.time.created }
                elseif ($msg.time -and $msg.time.updated) { $evtUtc = ConvertFrom-EpochMs $msg.time.updated }
            }
            if (-not $evtUtc) { $evtUtc = $utc }
            if ($evtUtc -lt $lookbackStart) { continue }   # stale error outside the lookback window

            $mid = $null
            $pid2 = $null
            if ($msg.model) { $mid = [string]$msg.model.id; $pid2 = [string]$msg.model.providerID }
            if (-not $mid -or -not $pid2) { $notes.Add("rate-limit message without model in $sid"); continue }

            $retryMs = 0.0
            if ($err.retryAfterMs) { $retryMs = [double]$err.retryAfterMs }
            elseif ($msg.retry -and $msg.retry.retryAfterMs) { $retryMs = [double]$msg.retry.retryAfterMs }

            $modelKey = "$pid2/$mid"
            Add-Cooldown -ModelId $modelKey -RetryAfterMs $retryMs -Source "session:$sid" -Status 429
            $rateLimitsDetected++

            # T843 swap candidate: active subagent stuck on a 429 whose retry
            # would sleep too long (retryAfterMs above threshold, or 0/absent).
            if ($isActive -and $s.parentID -and ($retryMs -le 0 -or $retryMs -gt $SwapThresholdMs)) {
                if (-not $rlSessionEvents.ContainsKey($sid) -or $retryMs -gt [double]$rlSessionEvents[$sid].retry_after_ms) {
                    $rlSessionEvents[$sid] = [ordered]@{
                        session = $sid
                        agent = [string]$s.agent
                        parent = [string]$s.parentID
                        failed_model = $modelKey
                        retry_after_ms = $retryMs
                        event_at = (Iso $evtUtc)
                        error_type = $errType
                        error_status = $errStatus
                        error_message = $errMsg
                    }
                }
            }
        }
        if ($briefText) { $sessionBriefs[$sid] = $briefText }
    }

    # --- free-tier no-progress timeout: cool a stalled free model so the
    #     selector rotates to the next one; no session is killed or interrupted. ---
    if ($TimeoutMinutes -gt 0 -and $freeTierModels.Count -gt 0) {
        foreach ($s in $sessionList) {
            $sid = [string]$s.id
            if (-not $sid -or -not $s.parentID) { continue }   # subagents only
            if (-not ($activeIds -contains $sid)) { continue }  # running sessions only
            $mid = $null; $pid2 = $null
            if ($s.model) { $mid = [string]$s.model.id; $pid2 = [string]$s.model.providerID }
            $modelKey2 = "$pid2/$mid"
            if (-not $freeTierModels.ContainsKey($modelKey2)) { continue }
            if ($models.ContainsKey($modelKey2)) {
                $existingUntil = ConvertTo-UtcOrNull $models[$modelKey2].cool_off_until
                if ($existingUntil -and $existingUntil -gt $utc) { continue }
            }
            # latest activity = newest message time, else session.time.updated
            $lastActivity = $null
            if ($fixtureMode -and $MessagesFixtureDir) {
                $mf = Join-Path $MessagesFixtureDir "$sid.json"
                if (Test-Path -LiteralPath $mf) {
                    try {
                        $msgObj = [System.IO.File]::ReadAllText($mf) | ConvertFrom-Json
                        foreach ($m2 in @($msgObj.data)) {
                            if ($m2.time) {
                                foreach ($key in @('completed','streamed','firstToken','updated','created')) {
                                    $v = ConvertFrom-EpochMs $m2.time.$key
                                    if ($v -and (-not $lastActivity -or $v -gt $lastActivity)) { $lastActivity = $v }
                                }
                            }
                        }
                    } catch { }
                }
            } else {
                try {
                    $msgObj = Get-ApiJson -Path "/api/session/$sid/message"
                    foreach ($m2 in @($msgObj.data)) {
                        if ($m2.time) {
                            foreach ($key in @('completed','streamed','firstToken','updated','created')) {
                                $v = ConvertFrom-EpochMs $m2.time.$key
                                if ($v -and (-not $lastActivity -or $v -gt $lastActivity)) { $lastActivity = $v }
                            }
                        }
                    }
                } catch { }
            }
            if (-not $lastActivity -and $s.time -and $s.time.updated) { $lastActivity = ConvertFrom-EpochMs $s.time.updated }
            if (-not $lastActivity) { $lastActivity = $utc }
            if ($lastActivity -lt $timeoutStart) {
                Add-Cooldown -ModelId $modelKey2 -RetryAfterMs 0 -Source "timeout:$sid" -Status $null
                $timeoutsDetected++
                $stalledSessions.Add([pscustomobject]@{
                    session = $sid
                    model = $modelKey2
                    last_activity = (Iso $lastActivity)
                    timeout_minutes = $TimeoutMinutes
                })
                $notes.Add("free-tier timeout: $sid on $modelKey2 idle since $(Iso $lastActivity); cooled for rotation (session untouched)")
            }
        }
    }
}

# --- automated swap for active rate-limited subagents (T843, issue #941) ---
$swapsOut = New-Object System.Collections.Generic.List[object]
$swapCandidates = @()
$candidateSessions = @{}
foreach ($evCandidate in $rlSessionEvents.Values) {
    $swapCandidates += $evCandidate
    $candidateSessions[[string]$evCandidate.session] = $true
}
# Recover failed swaps from the journal (e.g. interrupt succeeded but a later
# API call failed in an earlier tick, or the session was interrupted and its
# 429 message no longer carries retry info -> not detected as active 429).
foreach ($sidKey in $swapState.Keys) {
    if ($candidateSessions.ContainsKey([string]$sidKey)) { continue }
    $latestAny = $null
    $latestAnyAt = $null
    foreach ($se in $swapState[$sidKey]) {
        $seAt = ConvertTo-UtcOrNull $se.at
        if (-not $seAt) { continue }
        if (-not $latestAny -or $seAt -ge $latestAnyAt) {
            $latestAny = $se
            $latestAnyAt = $seAt
        }
    }
    $errCutoff = $utc.AddMinutes(-1 * $SwapCapWindowMinutes)
    if ($latestAny -and [string]$latestAny.status -eq 'error' -and -not $latestAny.redispatched -and $latestAnyAt -ge $errCutoff) {
        $swapCandidates += [ordered]@{
            session = [string]$sidKey
            agent = ''
            parent = ''
            failed_model = [string]$latestAny.from_model
            retry_after_ms = 0
            event_at = ''
            error_type = 'swap-retry'
            error_status = $null
            error_message = 'retrying failed swap from journal'
            recovered = $true
        }
        $notes.Add("retrying failed swap for $sidKey (journal status=error, previous: $($latestAny.error))")
    }
}
if ($swapCandidates.Count -gt 0) {
    $explicitBin = ($PSBoundParameters.ContainsKey('OpenCodeBin') -and -not [string]::IsNullOrWhiteSpace($OpenCodeBin))
    # Safety: fixture mode is read-only unless a test explicitly passes -OpenCodeBin (recording stub).
    $mutationsAllowed = (-not $NoSwap) -and ((-not $fixtureMode) -or $explicitBin)
    foreach ($ev in $swapCandidates) {
        $sid = [string]$ev.session
        $eventKey = "$sid|$($ev.failed_model)|$($ev.event_at)|$([long][Math]::Round([double]$ev.retry_after_ms))"
        # already completed for this exact 429 event?
        $already = $false
        if ($swapState.ContainsKey($sid)) {
            foreach ($e in $swapState[$sid]) {
                if ($e.event_key -eq $eventKey -and (@('swapped','interrupted_no_brief','interrupted_no_model') -contains [string]$e.status)) { $already = $true }
            }
        }
        if ($already) {
            $swapsOut.Add([ordered]@{
                session = $sid
                agent = $ev.agent
                from_model = $ev.failed_model
                to_model = $null
                retry_after_ms = $ev.retry_after_ms
                event_at = $ev.event_at
                event_key = $eventKey
                status = 'already_swapped'
                interrupted = $false
                redispatched = $false
                error = $null
            })
            continue
        }
        # per-session cap within the cap window
        $recentSwaps = 0
        if ($swapState.ContainsKey($sid)) {
            $windowStart = $utc.AddMinutes(-1 * $SwapCapWindowMinutes)
            foreach ($e in $swapState[$sid]) {
                $atUtc = ConvertTo-UtcOrNull $e.at
                if ($atUtc -and $atUtc -ge $windowStart) { $recentSwaps++ }
            }
        }
        if ($recentSwaps -ge $MaxSwapsPerSession) {
            $swapsOut.Add([ordered]@{
                session = $sid
                agent = $ev.agent
                from_model = $ev.failed_model
                to_model = $null
                retry_after_ms = $ev.retry_after_ms
                event_at = $ev.event_at
                event_key = $eventKey
                status = 'capped'
                interrupted = $false
                redispatched = $false
                error = "swap cap reached ($recentSwaps/$MaxSwapsPerSession within ${SwapCapWindowMinutes}m)"
            })
            $notes.Add("swap capped for $sid ($recentSwaps/$MaxSwapsPerSession within ${SwapCapWindowMinutes}m); left for orchestrator")
            continue
        }
        if (-not $mutationsAllowed) {
            $why = if ($NoSwap) { 'swap suppressed (-NoSwap)' } else { 'swap suppressed (fixture mode without explicit -OpenCodeBin)' }
            $swapsOut.Add([ordered]@{
                session = $sid
                agent = $ev.agent
                from_model = $ev.failed_model
                to_model = $null
                retry_after_ms = $ev.retry_after_ms
                event_at = $ev.event_at
                event_key = $eventKey
                status = 'dry_run'
                interrupted = $false
                redispatched = $false
                error = $why
            })
            $notes.Add("$why for $sid on $($ev.failed_model) (retryAfterMs=$($ev.retry_after_ms))")
            continue
        }

        # 1. pick next model: selector Depth 1 excluding all cooling models + failed model
        $exclude = New-Object System.Collections.Generic.List[string]
        foreach ($mk in $models.Keys) {
            $untilUtc = ConvertTo-UtcOrNull $models[$mk].cool_off_until
            if ($untilUtc -and $untilUtc -gt $utc -and -not ($exclude -contains $mk)) { $exclude.Add($mk) }
        }
        if (-not ($exclude -contains $ev.failed_model)) { $exclude.Add([string]$ev.failed_model) }
        $toModel = $null
        $selectorError = $null
        if (Test-Path -LiteralPath $SelectScript) {
            try {
                $selParams = @{
                    Depth = 1
                    CooldownStatePath = $CooldownStatePath
                    LeaseStatePath = $LeaseStatePath
                    ExcludeModel = $exclude.ToArray()
                }
                if ($Now) { $selParams['Now'] = $Now }
                if ($RegistryDir) { $selParams['RegistryDir'] = $RegistryDir }
                if ($RotationStatePath) { $selParams['RotationStatePath'] = $RotationStatePath }
                $selRaw = & $SelectScript @selParams 2>&1 | Out-String
                $selObj = $selRaw | ConvertFrom-Json
                if ($selObj -and $selObj.selected_model) { $toModel = [string]$selObj.selected_model }
                else { $selectorError = 'selector returned no model (tier ' + [string]$selObj.tier + ')' }
            } catch {
                $selectorError = $_.Exception.Message
            }
        } else {
            $selectorError = "selector not found: $SelectScript"
        }

        # brief to re-send (latest user message; live fallback query if page missed it)
        $brief = $null
        if ($sessionBriefs.ContainsKey($sid)) { $brief = [string]$sessionBriefs[$sid] }
        if (-not $brief -and -not $fixtureMode) {
            try {
                $uResp = Get-ApiJson -Path "/api/session/$sid/message" -ExtraArgs @('--param', 'type=user', '--param', 'order=desc', '--param', 'limit=1')
                foreach ($um in @($uResp.data)) {
                    if ($um -and $um.type -eq 'user' -and $um.text) { $brief = [string]$um.text; break }
                }
            } catch {
                $notes.Add("brief lookup failed for ${sid}: $($_.Exception.Message)")
            }
        }

        $entry = [ordered]@{
            session = $sid
            agent = $ev.agent
            from_model = $ev.failed_model
            to_model = $toModel
            retry_after_ms = $ev.retry_after_ms
            event_at = $ev.event_at
            event_key = $eventKey
            recovered = [bool]$ev.recovered
            status = $null
            interrupted = $false
            redispatched = $false
            error = $null
        }
        try {
            # 2. interrupt the stuck session
            $null = Invoke-OpenCodeApi -Method 'post' -Path "/api/session/$sid/interrupt"
            $entry.interrupted = $true
            if ($toModel) {
                # 3. switch model for the next model call
                $mParts = @($toModel -split '/', 2)
                if ($mParts.Count -eq 2) {
                    $provId = $mParts[0]
                    $modelId = $mParts[1]
                    $variant = $null
                    if ($modelId -match '#(.+)$') {
                        $variant = $Matches[1]
                        $modelId = $modelId.Substring(0, $modelId.Length - $variant.Length - 1)
                    }
                    $modelRef = [ordered]@{ id = $modelId; providerID = $provId }
                    if ($variant) { $modelRef['variant'] = $variant }
                    $null = Invoke-OpenCodeApi -Method 'post' -Path "/api/session/$sid/model" -Body ([ordered]@{ model = $modelRef })
                }
                if ($brief) {
                    # 4. re-send the brief verbatim; deterministic msg_ id makes retries idempotent
                    $sha = [System.Security.Cryptography.SHA1]::Create()
                    try {
                        $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($eventKey))
                    } finally { $sha.Dispose() }
                    $hex = -join ($hashBytes[0..5] | ForEach-Object { $_.ToString('x2') })
                    $promptBody = [ordered]@{
                        id = "msg_autoswap_$hex"
                        text = $brief
                        metadata = [ordered]@{
                            auto_swap = $true
                            from_model = [string]$ev.failed_model
                            to_model = $toModel
                            event_key = $eventKey
                        }
                    }
                    $null = Invoke-OpenCodeApi -Method 'post' -Path "/api/session/$sid/prompt" -Body $promptBody
                    $entry.redispatched = $true
                    $entry.status = 'swapped'
                } else {
                    $entry.status = 'interrupted_no_brief'
                    $notes.Add("no user brief found for $sid; interrupted and switched to $toModel without resending")
                }
            } else {
                $entry.status = 'interrupted_no_model'
                if ($selectorError) { $entry.error = "selector: $selectorError" } else { $entry.error = 'no available fallback model' }
                $notes.Add("no fallback model for $sid on $($ev.failed_model); interrupted only ($($entry.error))")
            }
        } catch {
            $entry.status = 'error'
            $entry.error = $_.Exception.Message
            $notes.Add("swap action failed for ${sid}: $($_.Exception.Message)")
        }

        # journal every attempted swap (including errors so the cap stops retry loops)
        if (-not $swapState.ContainsKey($sid)) { $swapState[$sid] = New-Object System.Collections.Generic.List[object] }
        $swapState[$sid].Add([ordered]@{
            at = $checkedAt
            event_key = $eventKey
            from_model = [string]$ev.failed_model
            to_model = $toModel
            status = $entry.status
            interrupted = $entry.interrupted
            redispatched = $entry.redispatched
            error = $entry.error
        })
        $swapStateDirty = $true
        $swapsOut.Add($entry)
    }
}

# --- persist swap journal (atomic; entries pruned after 24h) ---
if ($swapStateDirty) {
    try {
        $swapOutObj = [ordered]@{
            schema_version = '1.0'
            updated_at = $checkedAt
            sessions = [ordered]@{}
        }
        $cutoff = $utc.AddHours(-24)
        foreach ($sidKey in ($swapState.Keys | Sort-Object)) {
            $kept = @()
            foreach ($se in $swapState[$sidKey]) {
                $seAt = ConvertTo-UtcOrNull $se.at
                if (-not $seAt -or $seAt -ge $cutoff) { $kept += $se }
            }
            if ($kept.Count -gt 0) {
                $swapOutObj.sessions[$sidKey] = [ordered]@{ swaps = @($kept) }
            }
        }
        $swapDir = Split-Path -Parent $SwapStatePath
        if ($swapDir -and -not (Test-Path -LiteralPath $swapDir)) { New-Item -ItemType Directory -Force -Path $swapDir | Out-Null }
        $swapTmp = "$SwapStatePath.tmp-$PID"
        [System.IO.File]::WriteAllText($swapTmp, ($swapOutObj | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $swapTmp -Destination $SwapStatePath -Force
    } catch {
        $notes.Add("could not persist swap state: $($_.Exception.Message)")
    }
}

# --- persist state (atomic temp+rename; only active entries retained) ---
$activeNow = @{}
$modelsOut = [ordered]@{}
foreach ($k in ($models.Keys | Sort-Object)) {
    $u = ConvertTo-UtcOrNull $models[$k].cool_off_until
    if ($u -and $u -gt $utc) {
        $activeNow[$k] = $u
        $modelsOut[$k] = $models[$k]
    }
}

$cooledThis = @()
foreach ($k in ($newCooledKeys | Select-Object -Unique | Sort-Object)) {
    if ($modelsOut.Contains($k)) {
        $cooledThis += [ordered]@{
            model = $k
            cool_off_until = $modelsOut[$k].cool_off_until
            source = $modelsOut[$k].source
            retry_after_ms = $modelsOut[$k].retry_after_ms
        }
    }
}

$stalledSessionsOut = $stalledSessions.ToArray()

$stateObj = [ordered]@{
    schema_version = '1.0'
    updated_at = $checkedAt
    last_check = [ordered]@{
        checked_at = $checkedAt
        lookback_minutes = $LookbackMinutes
        timeout_minutes = $TimeoutMinutes
        sessions_scanned = $sessionsScanned
        rate_limits_detected = $rateLimitsDetected
        timeouts_detected = $timeoutsDetected
        stalled_sessions = $stalledSessionsOut
        cooled_this_check = $cooledThis
        swaps = $swapsOut.ToArray()
    }
    models = $modelsOut
}
try {
    $stateDir = Split-Path -Parent $CooldownStatePath
    if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
    $stateJson = $stateObj | ConvertTo-Json -Depth 20
    $tmp = "$CooldownStatePath.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $stateJson, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $CooldownStatePath -Force
} catch {
    $notes.Add("could not persist cooldown state: $($_.Exception.Message)")
}

# --- next-priority preview (selector, read-only: no rotation advance, no probe) ---
$nextSelection = $null
if (-not $NoNextSelection) {
    if (Test-Path -LiteralPath $SelectScript) {
        $selParams = @{ Depth = 1; CooldownStatePath = $CooldownStatePath; LeaseStatePath = $LeaseStatePath; LeaseTtlMinutes = 0; NoRotationAdvance = $true; SkipLocalProbe = $true }
        if ($Now) { $selParams['Now'] = $Now }
        if ($RegistryDir) { $selParams['RegistryDir'] = $RegistryDir }
        if ($RotationStatePath) { $selParams['RotationStatePath'] = $RotationStatePath }
        try {
            $selRaw = & $SelectScript @selParams 2>&1 | Out-String
            $selObj = $selRaw | ConvertFrom-Json
            $nextSelection = [ordered]@{
                depth = $selObj.depth
                selected_model = $selObj.selected_model
                fallback_chain = @($selObj.fallback_chain)
                tier = $selObj.tier
            }
        } catch {
            $nextSelection = [ordered]@{ error = "$($_.Exception.Message)" }
        }
    } else {
        $nextSelection = [ordered]@{ error = "selector not found: $SelectScript" }
    }
}

$activeList = @()
foreach ($k in ($activeNow.Keys | Sort-Object)) {
    $activeList += [ordered]@{
        model = $k
        rate_limited_at = $modelsOut[$k].rate_limited_at
        cool_off_until = $modelsOut[$k].cool_off_until
        source = $modelsOut[$k].source
    }
}

$swapsOutArr = $swapsOut.ToArray()
$result = [ordered]@{
    checked_at = $checkedAt
    cooldown_minutes = $CooldownMinutes
    lookback_minutes = $LookbackMinutes
    timeout_minutes = $TimeoutMinutes
    sessions_scanned = $sessionsScanned
    scanned_sessions = @($scannedIds)
    rate_limits_detected = $rateLimitsDetected
    timeouts_detected = $timeoutsDetected
    stalled_sessions = $stalledSessionsOut
    cooled_this_check = $cooledThis
    active_cooldowns = $activeList
    swaps = $swapsOutArr
    swap_threshold_ms = $SwapThresholdMs
    max_swaps_per_session = $MaxSwapsPerSession
    swap_cap_window_minutes = $SwapCapWindowMinutes
    no_swap = [bool]$NoSwap
    next_selection = $nextSelection
    notes = @($loadWarnings) + @($notes)
}
$json = $result | ConvertTo-Json -Depth 20
Write-Output $json
if ($RecordPath) {
    try {
        $rdir = Split-Path -Parent $RecordPath
        if ($rdir -and -not (Test-Path -LiteralPath $rdir)) { New-Item -ItemType Directory -Force -Path $rdir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value ($json -replace "`r?`n", ' ')
    } catch { }
}
exit 0
