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
    the selector chain (depth 1: free opencode-go rotation -> basalt/qwen4-local
    -> opencode-go/hy4-flash; depth 2: basalt/qwen4-local -> opencode-go/hy4-flash;
    escalation: deepseek-v4.1-flash -> hy4-flash -> basalt/qwen4-local). A model
    that was rate-limited or timed out is NEVER retried in the same rotation: it
    stays cooled off here and is skipped by the selector until expiry.

    -MarkRateLimited <model...> marks models immediately (e.g. on a dispatch
    failure) for the same cool-off cap. -MarkTimeout <model...> marks dispatch
    timeouts (source 'timeout', default 5 minutes, -MarkTimeoutMinutes, clamped
    to [1, CooldownMinutes]). -SkipDetection disables the session scan (manual
    marking / tests).

    Outputs a JSON summary (checked_at, sessions_scanned, detected models,
    cooled models, active cooldowns, and next_selection — a selector preview
    invoked with -NoRotationAdvance -SkipLocalProbe showing the next-priority
    model/chain after cooldown; pass -ExcludeLocalModels to preview the
    local-maintenance chain).

    Scheduled every 10 minutes as Windows task "OpenCode Worker Rate-Limit
    Check". Never modifies OpenCode sessions, inference servers or live config;
    writes only the cooldown state (atomic temp+rename) and optional
    -RecordPath log line.
#>
[CmdletBinding()]
param(
    [string]$CooldownStatePath = $null,
    [int]$CooldownMinutes = 60,
    [int]$LookbackMinutes = 15,
    [string]$Now = $null,
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string[]]$MarkRateLimited = @(),
    [double]$MarkRetryAfterMs = 0,
    [string[]]$MarkTimeout = @(),
    [int]$MarkTimeoutMinutes = 5,
    [string]$RegistryDir = $null,
    [string]$RotationStatePath = $null,
    [string]$SelectScript = $null,
    [switch]$ExcludeLocalModels,
    [switch]$SkipDetection,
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
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$utc = Get-UtcNow
$checkedAt = Iso $utc
if ($CooldownMinutes -lt 1) { $CooldownMinutes = 1 }
if ($CooldownMinutes -gt 60) { $CooldownMinutes = 60 }
$maxCoolSeconds = $CooldownMinutes * 60
if ($MarkTimeoutMinutes -lt 1) { $MarkTimeoutMinutes = 1 }
if ($MarkTimeoutMinutes -gt $CooldownMinutes) { $MarkTimeoutMinutes = $CooldownMinutes }
if ($LookbackMinutes -lt 1) { $LookbackMinutes = 1 }
$lookbackStart = $utc.AddMinutes(-1 * $LookbackMinutes)
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
if (-not $SelectScript) { $SelectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1' }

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

$newCooledKeys = New-Object System.Collections.Generic.List[string]
$notes = New-Object System.Collections.Generic.List[string]

function Get-CoolSeconds {
    param([double]$RetryMs)
    $seconds = $maxCoolSeconds
    if ($RetryMs -gt 0) { $seconds = [Math]::Ceiling($RetryMs / 1000.0) }
    if ($seconds -lt 60) { $seconds = 60 }
    if ($seconds -gt $maxCoolSeconds) { $seconds = $maxCoolSeconds }
    return [int]$seconds
}

function Add-Cooldown {
    param([string]$ModelId, [double]$RetryAfterMs, [string]$Source, [object]$Status = $null, [int]$DurationSeconds = 0)
    if (-not $ModelId) { return }
    $dur = Get-CoolSeconds $RetryAfterMs
    if ($DurationSeconds -gt 0) { $dur = [Math]::Min($DurationSeconds, $maxCoolSeconds) }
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

# --- manual timeout marks (dispatch timeout: rotate, never retry the same model) ---
foreach ($m in $MarkTimeout) {
    $mid = ([string]$m).Trim()
    if (-not $mid) { continue }
    Add-Cooldown -ModelId $mid -RetryAfterMs 0 -Source 'timeout' -Status 'timeout' -DurationSeconds ($MarkTimeoutMinutes * 60)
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

$sessionsScanned = 0
$rateLimitsDetected = 0
$scannedIds = New-Object System.Collections.Generic.List[string]

if (-not $SkipDetection) {
    $fixtureMode = [bool]($SessionsFixturePath -or $ActiveFixturePath -or $MessagesFixtureDir)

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

        foreach ($msg in @($msgResp.data)) {
            if (-not $msg) { continue }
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
        }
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

$stateObj = [ordered]@{
    schema_version = '1.0'
    updated_at = $checkedAt
    last_check = [ordered]@{
        checked_at = $checkedAt
        lookback_minutes = $LookbackMinutes
        sessions_scanned = $sessionsScanned
        rate_limits_detected = $rateLimitsDetected
        cooled_this_check = $cooledThis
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
        $selParams = @{ Depth = 1; CooldownStatePath = $CooldownStatePath; NoRotationAdvance = $true; SkipLocalProbe = $true }
        if ($Now) { $selParams['Now'] = $Now }
        if ($RegistryDir) { $selParams['RegistryDir'] = $RegistryDir }
        if ($RotationStatePath) { $selParams['RotationStatePath'] = $RotationStatePath }
        if ($ExcludeLocalModels) { $selParams['ExcludeLocalModels'] = $true }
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

$result = [ordered]@{
    checked_at = $checkedAt
    cooldown_minutes = $CooldownMinutes
    lookback_minutes = $LookbackMinutes
    sessions_scanned = $sessionsScanned
    scanned_sessions = @($scannedIds)
    rate_limits_detected = $rateLimitsDetected
    cooled_this_check = $cooledThis
    active_cooldowns = $activeList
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
