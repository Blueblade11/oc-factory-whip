[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$checkScript = Join-Path $PSScriptRoot 'worker-rate-limit-check.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function UnixMs([string]$Iso) { return [DateTimeOffset]::Parse($Iso).ToUnixTimeMilliseconds() }
function IsoStr($V) {
    if ($V -is [datetime]) { return ([datetime]$V).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [string]$V
}

$work = Join-Path $env:TEMP ('wrl-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# Hermetic home: isolate USERPROFILE for the run so the host's live OpenCode
# spend DB cannot trip the paid-routing budget guard and alter selector chains
# (same pattern as worker-model-allocation-tests.ps1).
$origUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null
$now = '2026-12-17T13:00:00Z'
$stateDir = Join-Path $work 'state'

# --- hermetic registry fixture (free-a, free-b eligible) ---
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$infReg = '{ "schema_version":"1.0","generated_at":"' + $now + '","retrieved_at":"' + $now + '","max_age_days":7,"entries":[ { "model_id":"free-a","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" }, { "model_id":"free-b","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" } ] }'
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"' + $now + '","max_age_days":7,"top_three":[] }')

# --- host profile fixture (the selector ships with no host identity) ---
$hostProfile = Join-Path $work 'host-profile.json'
[System.IO.File]::WriteAllText($hostProfile, @'
{
  "schema_version": "1.0",
  "name": "test-host",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": {
    "depth1": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "depth2": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "escalation": ["opencode-go/deepseek-v4.1-flash", "opencode-go/hy4-flash", "basalt/qwen4-local"]
  },
  "tiers": {
    "basalt/qwen4-local": "qwen4-local",
    "opencode-go/hy4-flash": "hy4-flash",
    "opencode-go/deepseek-v4.1-flash": "deepseek-escalation"
  },
  "local": { "providers": ["basalt", "llama-local"] }
}
'@)

# --- session / message fixtures ---
$sessionsFixture = Join-Path $work 'sessions.json'
$activeFixture = Join-Path $work 'active.json'
$msgDir = Join-Path $work 'messages'
New-Item -ItemType Directory -Force -Path $msgDir | Out-Null

$u1255 = UnixMs '2026-12-17T12:55:00Z'
$u1258 = UnixMs '2026-12-17T12:58:00Z'
$u1259 = UnixMs '2026-12-17T12:59:00Z'
$u1000 = UnixMs '2026-12-17T10:00:00Z'
$u1100 = UnixMs '2026-12-17T11:00:00Z'

$sessionsJson = @"
{ "data": [
  { "id":"ses_child", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":$u1255, "updated":$u1258 } },
  { "id":"ses_root", "parentID":null, "agent":"orchestrator", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":$u1255, "updated":$u1259 } },
  { "id":"ses_old", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":$u1000, "updated":$u1000 } },
  { "id":"ses_stale", "parentID":"ses_parent", "agent":"verifier", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":$u1255, "updated":$u1259 } }
] }
"@
[System.IO.File]::WriteAllText($sessionsFixture, $sessionsJson)
[System.IO.File]::WriteAllText($activeFixture, '{ "data": { "ses_child": { "type":"running" }, "ses_root": { "type":"running" } } }')

function Write-Msg([string]$Sid, [string]$ModelId, [string]$ProviderId, [long]$AtMs, [long]$RetryAfterMs) {
    $json = '{ "data": [ { "id":"m1", "type":"assistant", "agent":"implementer", "model":{ "id":"' + $ModelId + '", "providerID":"' + $ProviderId + '" }, "time":{ "created":' + $AtMs + ' }, "retry":{ "attempt":9, "at":' + $AtMs + ', "error":{ "type":"provider.rate-limit", "status":429, "message":"Rate limit exceeded. Please try again later.", "retryAfterMs":' + $RetryAfterMs + ' } } } ] }'
    [System.IO.File]::WriteAllText((Join-Path $msgDir "$Sid.json"), $json)
}
Write-Msg 'ses_child' 'free-a' 'opencode-go' $u1258 32399000    # 429 on subagent free-a, retry-after ~9h -> T1104 clamp ceiling 15m + soft backoff (single session)
Write-Msg 'ses_root' 'free-b' 'opencode-go' $u1259 600000       # root session (no parentID) -> must be ignored
Write-Msg 'ses_old' 'free-b' 'opencode-go' $u1000 600000        # old inactive subagent -> session skipped
Write-Msg 'ses_stale' 'free-b' 'opencode-go' $u1100 600000      # recent session but message outside lookback -> ignored

# --- T01: detection + T1104 clamp + single-session soft backoff + next-priority preview ---
$cd1 = Join-Path $stateDir 'cooldown.json'
$rot1 = Join-Path $work 'rot1.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd1 -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir -RegistryDir $regDir -RotationStatePath $rot1 -LookbackMinutes 15 2>&1
Assert 'checker exits 0' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$r = $out | ConvertFrom-Json
Assert 'sessions scanned = 2 subagents (child + stale)' ($r.sessions_scanned -eq 2) ("got=$($r.sessions_scanned)")
Assert 'rate limits detected = 1' ($r.rate_limits_detected -eq 1) ("got=$($r.rate_limits_detected)")
Assert 'T1104 single-session 429 does not hard-cool model' (@($r.cooled_this_check).Count -eq 0 -and @($r.active_cooldowns).Count -eq 0) ("cooled=$(@($r.cooled_this_check).Count)")
Assert 'T1104 single-session 429 records soft backoff until 13:05Z' (@($r.soft_backoffs_this_check).Count -eq 1 -and @($r.soft_backoffs_this_check)[0].model -eq 'opencode-go/free-a' -and (IsoStr @($r.soft_backoffs_this_check)[0].soft_backoff_until) -eq '2026-12-17T13:05:00Z') ("soft=$(IsoStr @($r.soft_backoffs_this_check)[0].soft_backoff_until)")
Assert 'T1104 provider retry_after clamped to 15m ceiling' ([long]$r.active_soft_backoffs[0].session_count -eq 1 -and @($r.soft_backoffs_this_check)[0].retry_after_ms -eq 900000 -and @($r.soft_backoffs_this_check)[0].retry_after_clamped -eq $true) ("retry=$( @($r.soft_backoffs_this_check)[0].retry_after_ms ) clamped=$(@($r.soft_backoffs_this_check)[0].retry_after_clamped)")
Assert 'T1104 clamp warning logged in notes' ((@($r.notes) -join ' ') -match 'retry_after clamped.*opencode-go/free-a.*900000')
Assert 'non-subagent free-b not cooled' (@($r.active_cooldowns | Where-Object { $_.model -eq 'opencode-go/free-b' }).Count -eq 0 -and @($r.active_soft_backoffs | Where-Object { $_.model -eq 'opencode-go/free-b' }).Count -eq 0)
Assert 'state file written' (Test-Path -LiteralPath $cd1)
$st = Get-Content -LiteralPath $cd1 -Raw | ConvertFrom-Json
Assert 'state free-a hard cooldown absent (T1104)' ($null -eq $st.models.'opencode-go/free-a')
Assert 'state free-a soft backoff until = 13:05Z' ($null -ne $st.soft_backoffs.'opencode-go/free-a' -and (IsoStr $st.soft_backoffs.'opencode-go/free-a'.soft_backoff_until) -eq '2026-12-17T13:05:00Z')
Assert 'state soft retry_after_ms clamped = 900000' ([long]$st.soft_backoffs.'opencode-go/free-a'.retry_after_ms -eq 900000 -and $st.soft_backoffs.'opencode-go/free-a'.retry_after_clamped -eq $true)
Assert 'state soft source session:ses_child' ($st.soft_backoffs.'opencode-go/free-a'.source -eq 'session:ses_child')
Assert 'state soft sessions = ses_child' (@($st.soft_backoffs.'opencode-go/free-a'.sessions) -join ',' -eq 'ses_child')
Assert 'state free-b absent' ($null -eq $st.models.'opencode-go/free-b')
Assert 'next_selection skips soft-backed free-a -> free-b' ($r.next_selection.selected_model -eq 'opencode-go/free-b') ("got=$($r.next_selection.selected_model)")
Assert 'next_selection chain excludes free-a' ((@($r.next_selection.fallback_chain) -join ',') -notmatch 'free-a')
Assert 'next_selection preview did not advance rotation' (-not (Test-Path -LiteralPath $rot1))

# --- T02: selector honors the checker-written cooldown state ---
[System.IO.File]::WriteAllText((Join-Path $work 'unreach.txt'), 'UNREACHABLE')
$selOut = & $selectScript -RegistryDir $regDir -Now $now -LocalModelsFixturePath (Join-Path $work 'unreach.txt') -RotationStatePath (Join-Path $work 'rot2.json') -CooldownStatePath $cd1 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'T02 selector skips soft-backed free-a -> free-b' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'T02 selector chain excludes free-a' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')
Assert 'T02 selector cooldown_state reports soft-active free-a' (@($sel.cooldown_state.soft_active) -contains 'opencode-go/free-a' -and @($sel.reasons) -join ' ' -match 'soft backoff')

# --- T03: manual marking with retry-after 2 min, no retry-after => 60 min, existing later expiry preserved ---
$cd3 = Join-Path $stateDir 'cooldown3.json'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
[System.IO.File]::WriteAllText($cd3, '{ "schema_version":"1.0","models": { "opencode-go/free-b": { "rate_limited_at":"2026-12-17T12:45:00Z","cool_off_until":"2026-12-17T13:30:00Z","source":"test","retry_after_ms":0 } } }')
$out = & $checkScript -Now $now -CooldownStatePath $cd3 -MarkRateLimited 'opencode-go/free-a','opencode-go/hy4-flash' -MarkRetryAfterMs 120000 -SkipDetection -NoNextSelection 2>&1
$r3 = $out | ConvertFrom-Json
$st3 = Get-Content -LiteralPath $cd3 -Raw | ConvertFrom-Json
Assert 'manual mark 2-min retry-after cool_off 13:02Z' ((IsoStr $st3.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T13:02:00Z')
Assert 'manual mark preserves existing later expiry (13:30Z)' ((IsoStr $st3.models.'opencode-go/free-b'.cool_off_until) -eq '2026-12-17T13:30:00Z')
Assert 'manual mark hy4 2-min' ((IsoStr $st3.models.'opencode-go/hy4-flash'.cool_off_until) -eq '2026-12-17T13:02:00Z')
Assert 'skipDetection scanned 0' ($r3.sessions_scanned -eq 0)
Assert 'active cooldowns count 3' (@($r3.active_cooldowns).Count -eq 3)

$cd4 = Join-Path $stateDir 'cooldown4.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd4 -MarkRateLimited 'opencode-go/free-b' -SkipDetection -NoNextSelection 2>&1
$r4 = $out | ConvertFrom-Json
$st4 = Get-Content -LiteralPath $cd4 -Raw | ConvertFrom-Json
Assert 'no retry-after => 60 min cooldown (14:00Z)' ((IsoStr $st4.models.'opencode-go/free-b'.cool_off_until) -eq '2026-12-17T14:00:00Z')
Assert 'no retry-after retry_after_ms null' ($null -eq $st4.models.'opencode-go/free-b'.retry_after_ms)

$cd5 = Join-Path $stateDir 'cooldown5.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd5 -MarkRateLimited 'opencode-go/free-a' -MarkRetryAfterMs 99999999 -SkipDetection -NoNextSelection 2>&1
$st5 = Get-Content -LiteralPath $cd5 -Raw | ConvertFrom-Json
Assert 'huge retry-after clamped to 1 hour (14:00Z)' ((IsoStr $st5.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T14:00:00Z')

# --- T04: short retry-after below 1 min floors at 60s ---
$cd6 = Join-Path $stateDir 'cooldown6.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd6 -MarkRateLimited 'opencode-go/free-a' -MarkRetryAfterMs 5000 -SkipDetection -NoNextSelection 2>&1
$st6 = Get-Content -LiteralPath $cd6 -Raw | ConvertFrom-Json
Assert 'tiny retry-after floors at 60s (13:01Z)' ((IsoStr $st6.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T13:01:00Z')

# --- T05: corrupt cooldown state is reset tolerantly ---
$cdBad = Join-Path $stateDir 'cooldown-bad.json'
[System.IO.File]::WriteAllText($cdBad, 'not-json')
$out = & $checkScript -Now $now -CooldownStatePath $cdBad -MarkRateLimited 'opencode-go/free-a' -SkipDetection -NoNextSelection 2>&1
Assert 'corrupt state checker exits 0' ($LASTEXITCODE -eq 0)
$rBad = $out | ConvertFrom-Json
$stBad = Get-Content -LiteralPath $cdBad -Raw | ConvertFrom-Json
Assert 'corrupt state reset and new cooldown written' ((IsoStr $stBad.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T14:00:00Z')
Assert 'corrupt state warning noted' ((@($rBad.notes) -join ' ') -match 'unreadable')

# --- T06: expired cooldown entries are pruned on write ---
$cd7 = Join-Path $stateDir 'cooldown7.json'
[System.IO.File]::WriteAllText($cd7, '{ "schema_version":"1.0","models": { "opencode-go/old-model": { "rate_limited_at":"2026-12-17T10:00:00Z","cool_off_until":"2026-12-17T11:00:00Z","source":"test" } } }')
$out = & $checkScript -Now $now -CooldownStatePath $cd7 -MarkRateLimited 'opencode-go/free-a' -SkipDetection -NoNextSelection 2>&1
$st7 = Get-Content -LiteralPath $cd7 -Raw | ConvertFrom-Json
Assert 'expired entry pruned on write' ($null -eq $st7.models.'opencode-go/old-model')
Assert 'new entry kept' ($st7.models.'opencode-go/free-a' -ne $null)

# --- T07: next_selection for depth 1 keeps last free model selectable (T1104 guard); soft-backed free falls to local ---
$cd8 = Join-Path $stateDir 'cooldown8.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd8 -MarkRateLimited 'opencode-go/free-a','opencode-go/free-b','opencode-go/hy4-flash' -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot8.json') -HostProfilePath $hostProfile 2>&1
$r8 = $out | ConvertFrom-Json
Assert 'T1104 last-routable guard keeps last free model (free-b) selectable' ($r8.next_selection.selected_model -eq 'opencode-go/free-b' -and $r8.next_selection.tier -eq 'free-rotation' -and (@($r8.notes) -join ' ') -match 'last-routable guard.*free-b.*category .free') ("selected=$($r8.next_selection.selected_model) tier=$($r8.next_selection.tier) notes=$(@($r8.notes) -join ' | ')")
Assert 'T1104 last-routable guard records soft backoff with blocks_selection=false' ($null -ne $r8.active_soft_backoffs -and @($r8.active_soft_backoffs | Where-Object { $_.model -eq 'opencode-go/free-b' }).Count -ge 1 -and @($r8.active_soft_backoffs | Where-Object { $_.model -eq 'opencode-go/free-b' })[0].blocks_selection -eq $false)
$cd8b = Join-Path $stateDir 'cooldown8b.json'
[System.IO.File]::WriteAllText($cd8b, '{ "schema_version":"1.0","soft_backoffs": { "opencode-go/free-a": { "soft_backoff_until":"2026-12-17T13:05:00Z","source":"test","blocks_selection":true }, "opencode-go/free-b": { "soft_backoff_until":"2026-12-17T13:05:00Z","source":"test","blocks_selection":true } } }')
$out = & $checkScript -Now $now -CooldownStatePath $cd8b -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot8b.json') -HostProfilePath $hostProfile 2>&1
$r8b = $out | ConvertFrom-Json
Assert 'T1104 soft-backed free models fall through to basalt/qwen4-local' ($r8b.next_selection.selected_model -eq 'basalt/qwen4-local' -and $r8b.next_selection.tier -eq 'qwen4-local') ("selected=$($r8b.next_selection.selected_model) tier=$($r8b.next_selection.tier)")

# --- T08 (#299): timeout marks follow the same cool-off/rotation contract ---
$cd9 = Join-Path $stateDir 'cooldown9.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd9 -MarkTimeout 'opencode-go/free-a' -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot9.json') 2>&1
Assert 'timeout mark checker exits 0' ($LASTEXITCODE -eq 0)
$r9 = $out | ConvertFrom-Json
$st9 = Get-Content -LiteralPath $cd9 -Raw | ConvertFrom-Json
Assert 'timeout mark source timeout' ($st9.models.'opencode-go/free-a'.source -eq 'timeout')
Assert 'timeout mark status timeout' ($st9.models.'opencode-go/free-a'.last_status -eq 'timeout')
Assert 'timeout mark default 5 min (13:05Z)' ((IsoStr $st9.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T13:05:00Z')
Assert 'timeout mark has no retry_after_ms' ($null -eq $st9.models.'opencode-go/free-a'.retry_after_ms)
Assert 'timeout mark listed as cooled this check' (@($r9.cooled_this_check | ForEach-Object { $_.model }) -contains 'opencode-go/free-a')
Assert 'next_selection rotates off timed-out model' ($r9.next_selection.selected_model -eq 'opencode-go/free-b')
Assert 'next_selection chain excludes timed-out model' ((@($r9.next_selection.fallback_chain) -join ',') -notmatch 'free-a')

# timeout cool-off never exceeds the cooldown cap
$cd10 = Join-Path $stateDir 'cooldown10.json'
$null = & $checkScript -Now $now -CooldownStatePath $cd10 -MarkTimeout 'opencode-go/free-b' -MarkTimeoutMinutes 999 -SkipDetection -NoNextSelection 2>&1
$st10 = Get-Content -LiteralPath $cd10 -Raw | ConvertFrom-Json
Assert 'timeout minutes clamped to 1h cap (14:00Z)' ((IsoStr $st10.models.'opencode-go/free-b'.cool_off_until) -eq '2026-12-17T14:00:00Z')

# a timeout mark preserves an existing later rate-limit expiry
$cd11 = Join-Path $stateDir 'cooldown11.json'
[System.IO.File]::WriteAllText($cd11, '{ "schema_version":"1.0","models": { "opencode-go/free-b": { "rate_limited_at":"2026-12-17T12:45:00Z","cool_off_until":"2026-12-17T13:30:00Z","source":"test","retry_after_ms":0 } } }')
$null = & $checkScript -Now $now -CooldownStatePath $cd11 -MarkTimeout 'opencode-go/free-b' -SkipDetection -NoNextSelection 2>&1
$st11 = Get-Content -LiteralPath $cd11 -Raw | ConvertFrom-Json
Assert 'timeout mark preserves existing later expiry (13:30Z)' ((IsoStr $st11.models.'opencode-go/free-b'.cool_off_until) -eq '2026-12-17T13:30:00Z')

# maintenance preview: -ExcludeLocalModels propagates to next_selection
$cd12 = Join-Path $stateDir 'cooldown12.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd12 -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot12.json') -ExcludeLocalModels -HostProfilePath $hostProfile 2>&1
$r12 = $out | ConvertFrom-Json
Assert 'next_selection local-excluded chain has no local model' ($null -ne $r12.next_selection -and (@($r12.next_selection.fallback_chain | Where-Object { $_ -like 'basalt/*' -or $_ -like 'llama-local/*' }).Count -eq 0))
Assert 'next_selection local-excluded still has hy4-flash' (@($r12.next_selection.fallback_chain) -contains 'opencode-go/hy4-flash')

# ============================================================================
# T09-T13 (#342, D-224): resume directives for rate-limited subagent sessions
# The checker only EMITS the directive; the orchestrator performs the in-session
# resume (subagent tool, sessionID + next_model). Everything below is hermetic:
# session/message/ledger fixtures, no real session or inference server touched.
# ============================================================================
$dirWork = Join-Path $work 'directive'
$dirMsg = Join-Path $dirWork 'messages'
New-Item -ItemType Directory -Force -Path $dirMsg | Out-Null
$dirSessions = Join-Path $dirWork 'sessions.json'
$dirActiveEmpty = Join-Path $dirWork 'active-empty.json'
$dirActiveRunning = Join-Path $dirWork 'active-running.json'

$dirSessionsJson = @"
{ "data": [
  { "id":"ses_dir", "parentID":"ses_parent", "agent":"implementer", "title":"T309 resume directive", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":$u1255, "updated":$u1258 } }
] }
"@
[System.IO.File]::WriteAllText($dirSessions, $dirSessionsJson)
[System.IO.File]::WriteAllText($dirActiveEmpty, '{ "data": {} }')
[System.IO.File]::WriteAllText($dirActiveRunning, '{ "data": { "ses_dir": { "type":"running" } } }')

$dirMsgJson = @"
{ "data": [
  { "id":"m0", "role":"user", "time":{ "created":$u1255 }, "parts":[ { "type":"text", "text":"Task T309: emit the resume directive." } ] },
  { "id":"m1", "type":"assistant", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":$u1258 }, "retry":{ "attempt":9, "at":$u1258, "error":{ "type":"provider.rate-limit", "status":429, "message":"Rate limit exceeded. Please try again later.", "retryAfterMs":32399000 } } }
] }
"@
[System.IO.File]::WriteAllText((Join-Path $dirMsg 'ses_dir.json'), $dirMsgJson)

function Invoke-Checker([string]$CooldownPath, [string]$RotationPath, [string]$ActivePath = $dirActiveEmpty, [string]$LedgerPath = $null, [string]$SessionsPath = $dirSessions, [string]$MessagesPath = $dirMsg) {
    $p = @{ Now = $now; CooldownStatePath = $CooldownPath; SessionsFixturePath = $SessionsPath; ActiveFixturePath = $ActivePath; MessagesFixtureDir = $MessagesPath; RegistryDir = $regDir; RotationStatePath = $RotationPath; LookbackMinutes = 15 }
    if ($LedgerPath) { $p['DispatchLedgerPath'] = $LedgerPath }
    $raw = & $checkScript @p 2>&1
    return ($raw | ConvertFrom-Json)
}
function Write-Ledger([string]$Path, [string]$Status, [string]$ChainJson, [string]$AttemptedJson, [string]$RetryKeysJson, [string]$ExtraJson = '') {
    $json = '{ "schema_version":"1.0", "sessions": { "ses_dir": { "task":"T310", "brief":".harness/evidence/T310/BRIEF.md", "fallback_chain":' + $ChainJson + ', "attempted_models":' + $AttemptedJson + ', "retry_keys":' + $RetryKeysJson + ', "status":"' + $Status + '"' + $ExtraJson + ' } } }'
    [System.IO.File]::WriteAllText($Path, $json)
}

# --- T09: directive per detected 429 session, selector chain, brief + task ---
$cdD1 = Join-Path $stateDir 'cooldown-d1.json'
$rD1 = Invoke-Checker $cdD1 (Join-Path $work 'rotD1.json')
Assert 'directive: one per detected 429 session' (@($rD1.resume_directives).Count -eq 1) ("got=$(@($rD1.resume_directives).Count)")
$d1 = @($rD1.resume_directives)[0]
Assert 'directive: sessionID' ($d1.sessionID -eq 'ses_dir')
Assert 'directive: mode resume-in-session (D-224)' ($d1.mode -eq 'resume-in-session')
Assert 'directive: failed_model recorded' ($d1.failed_model -eq 'opencode-go/free-a')
Assert 'directive: next_model from selector chain' ($d1.next_model -eq 'opencode-go/free-b')
Assert 'directive: never repeats cooled model' ($d1.next_model -ne 'opencode-go/free-a' -and (@($d1.chain_remaining) -notcontains 'opencode-go/free-a'))
Assert 'directive: retry_key = sessionID|next_model' ($d1.retry_key -eq 'ses_dir|opencode-go/free-b')
Assert 'directive: not exhausted, no escalation' ($d1.chain_exhausted -eq $false -and $d1.escalate -eq $false)
Assert 'directive: chain source selector' ($d1.chain_source -eq 'selector')
Assert 'directive: task identified from brief text' ($d1.task -eq 'T309')
Assert 'directive: brief preserved from session user message' ($d1.brief.source -eq 'session-message' -and $d1.brief.message_id -eq 'm0' -and $d1.brief.text -match 'resume directive')
$stD1 = Get-Content -LiteralPath $cdD1 -Raw | ConvertFrom-Json
Assert 'T1104 directive soft backoff recorded, no hard cooldown' ($null -eq $stD1.models.'opencode-go/free-a' -and $null -ne $stD1.soft_backoffs.'opencode-go/free-a' -and (IsoStr $stD1.soft_backoffs.'opencode-go/free-a'.soft_backoff_until) -eq '2026-12-17T13:05:00Z')

# --- T10: dispatch ledger supplies recorded chain/task/brief ---
$ledgerReady = Join-Path $dirWork 'ledger-ready.json'
Write-Ledger $ledgerReady 'stalled' '[ "opencode-go/free-a", "opencode-go/free-b", "basalt/qwen4-local", "opencode-go/hy4-flash" ]' '[ "opencode-go/free-a" ]' '[]'
$cdD2 = Join-Path $stateDir 'cooldown-d2.json'
$rD2 = Invoke-Checker $cdD2 (Join-Path $work 'rotD2.json') $dirActiveEmpty $ledgerReady
$d2 = @($rD2.resume_directives)[0]
Assert 'directive: ledger task wins over brief heuristic' ($d2.task -eq 'T310')
Assert 'directive: ledger brief path preserved' ($d2.brief.source -eq 'dispatch-ledger' -and $d2.brief.path -eq '.harness/evidence/T310/BRIEF.md')
Assert 'directive: ledger chain source' ($d2.chain_source -eq 'dispatch-ledger')
Assert 'directive: next_model = next recorded chain entry' ($d2.next_model -eq 'opencode-go/free-b')
Assert 'directive: next chain excludes attempted + cooled' ((@($d2.next_selection.fallback_chain) -join ',') -eq 'opencode-go/free-b,basalt/qwen4-local,opencode-go/hy4-flash')

# --- T11: chain exhausted -> escalate, directive still emitted (no drop) ---
$ledgerExhausted = Join-Path $dirWork 'ledger-exhausted.json'
Write-Ledger $ledgerExhausted 'failed' '[ "opencode-go/free-a", "opencode-go/free-b" ]' '[ "opencode-go/free-a", "opencode-go/free-b" ]' '[]'
$cdD3 = Join-Path $stateDir 'cooldown-d3.json'
$rD3 = Invoke-Checker $cdD3 (Join-Path $work 'rotD3.json') $dirActiveEmpty $ledgerExhausted
Assert 'exhausted: directive still emitted (never silently dropped)' (@($rD3.resume_directives).Count -eq 1) ("got=$(@($rD3.resume_directives).Count)")
$d3 = @($rD3.resume_directives)[0]
Assert 'exhausted: chain_exhausted flag true' ($d3.chain_exhausted -eq $true)
Assert 'exhausted: escalate flag true' ($d3.escalate -eq $true)
Assert 'exhausted: no next model' ($null -eq $d3.next_model)
Assert 'exhausted: retry_key marked exhausted' ($d3.retry_key -eq 'ses_dir|exhausted')

# --- T12: idempotency - running / completed / already-retried are suppressed ---
# D-224 (#1064): a running child whose LATEST message still carries a
# swap-eligible provider error is STUCK and emits its directive instead of
# being suppressed as session-running.
$cdD4 = Join-Path $stateDir 'cooldown-d4.json'
$rD4 = Invoke-Checker $cdD4 (Join-Path $work 'rotD4.json') $dirActiveRunning $ledgerReady
Assert 'stuck: running child with latest 429 emits directive (not suppressed)' (@($rD4.resume_directives).Count -eq 1 -and @($rD4.suppressed_resume_directives).Count -eq 0 -and @($rD4.resume_directives)[0].stuck -eq $true) "emitted=$(@($rD4.resume_directives).Count) suppressed=$(@($rD4.suppressed_resume_directives).Count)"

# non-stuck running child: newer non-error activity after the 429 -> suppressed
$runOkWork = Join-Path $dirWork 'runok'
New-Item -ItemType Directory -Force -Path $runOkWork | Out-Null
$runOkSessions = Join-Path $runOkWork 'sessions.json'
$runOkActive = Join-Path $runOkWork 'active.json'
$runOkMsgs = Join-Path $runOkWork 'messages'
New-Item -ItemType Directory -Force -Path $runOkMsgs | Out-Null
$runOkSessionsJson = '{ "data": [ { "id":"ses_runok", "parentID":"ses_parent", "agent":"implementer", "title":"T309 resume directive", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1259 + ' } } ] }'
[System.IO.File]::WriteAllText($runOkSessions, $runOkSessionsJson)
[System.IO.File]::WriteAllText($runOkActive, '{ "data": { "ses_runok": { "type":"running" } } }')
$runOkMsgsJson = '{ "data": [ { "id":"m0", "role":"user", "time":{ "created":' + $u1255 + ' }, "parts":[ { "type":"text", "text":"Task T309: emit the resume directive." } ] }, { "id":"m1", "type":"assistant", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1258 + ' }, "retry":{ "attempt":9, "at":' + $u1258 + ', "error":{ "type":"provider.rate-limit", "status":429, "message":"Rate limit exceeded. Please try again later.", "retryAfterMs":32399000 } } }, { "id":"m2", "type":"assistant", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1259 + ' }, "parts":[ { "type":"text", "text":"Working on the brief." } ] } ] }'
[System.IO.File]::WriteAllText((Join-Path $runOkMsgs 'ses_runok.json'), $runOkMsgsJson)
$cdD4b = Join-Path $stateDir 'cooldown-d4b.json'
$rD4b = Invoke-Checker $cdD4b (Join-Path $work 'rotD4b.json') $runOkActive $null $runOkSessions $runOkMsgs
Assert 'non-stuck running child suppressed (session-running)' (@($rD4b.resume_directives).Count -eq 0 -and @($rD4b.suppressed_resume_directives).Count -eq 1 -and @($rD4b.suppressed_resume_directives)[0].suppression_reason -eq 'session-running' -and @($rD4b.suppressed_resume_directives)[0].stuck -eq $false) "emitted=$(@($rD4b.resume_directives).Count) suppressed=$(@($rD4b.suppressed_resume_directives).Count)"

$ledgerDone = Join-Path $dirWork 'ledger-done.json'
Write-Ledger $ledgerDone 'completed' '[ "opencode-go/free-a", "opencode-go/free-b" ]' '[ "opencode-go/free-a" ]' '[]'
$cdD5 = Join-Path $stateDir 'cooldown-d5.json'
$rD5 = Invoke-Checker $cdD5 (Join-Path $work 'rotD5.json') $dirActiveEmpty $ledgerDone
Assert 'idempotency: completed session not emitted again' (@($rD5.resume_directives).Count -eq 0 -and @($rD5.suppressed_resume_directives)[0].suppression_reason -eq 'session-completed')

$ledgerRetried = Join-Path $dirWork 'ledger-retried.json'
Write-Ledger $ledgerRetried 'failed' '[ "opencode-go/free-a", "opencode-go/free-b" ]' '[ "opencode-go/free-a" ]' '[ "ses_dir|opencode-go/free-b" ]'
$cdD6 = Join-Path $stateDir 'cooldown-d6.json'
$rD6 = Invoke-Checker $cdD6 (Join-Path $work 'rotD6.json') $dirActiveEmpty $ledgerRetried
Assert 'idempotency: retry_key already recorded not emitted again' (@($rD6.resume_directives).Count -eq 0 -and @($rD6.suppressed_resume_directives)[0].suppression_reason -eq 'retry-recorded')

$ledgerGone = Join-Path $dirWork 'ledger-gone.json'
Write-Ledger $ledgerGone 'gone' '[ "opencode-go/free-a", "opencode-go/free-b" ]' '[ "opencode-go/free-a" ]' '[]'
$cdD7 = Join-Path $stateDir 'cooldown-d7.json'
$rD7 = Invoke-Checker $cdD7 (Join-Path $work 'rotD7.json') $dirActiveEmpty $ledgerGone
Assert 'spawn-fallback only when resume impossible' (@($rD7.resume_directives).Count -eq 1 -and @($rD7.resume_directives)[0].mode -eq 'spawn-fallback')

# --- T13: read-only - no session/message/ledger writes ---
$roInputs = @($dirSessions, $dirActiveEmpty, (Join-Path $dirMsg 'ses_dir.json'), $ledgerReady)
$roBefore = @{}
foreach ($f in $roInputs) { $roBefore[$f] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
$roFilesBefore = @(Get-ChildItem -LiteralPath $dirWork -Recurse -File | ForEach-Object { $_.FullName } | Sort-Object)
$cdD8 = Join-Path $stateDir 'cooldown-d8.json'
$null = Invoke-Checker $cdD8 (Join-Path $work 'rotD8.json') $dirActiveEmpty $ledgerReady
$roAfter = @{}
foreach ($f in $roInputs) { $roAfter[$f] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
$roSame = $true
foreach ($f in $roInputs) { if ($roBefore[$f] -ne $roAfter[$f]) { $roSame = $false } }
Assert 'read-only: session/message/ledger inputs unchanged' $roSame
$roFilesAfter = @(Get-ChildItem -LiteralPath $dirWork -Recurse -File | ForEach-Object { $_.FullName } | Sort-Object)
Assert 'read-only: no new files next to fixtures (only cooldown state written)' ((Compare-Object $roFilesBefore $roFilesAfter).Count -eq 0)

# --- D-224 (#1064): swap-eligible provider error classes + per-swap audit ---
# Besides HTTP 429, four provider error classes cool the model and yield a
# directive with error_class/reason; unknown errors are ignored. Each emitted
# directive yields a swap_audit entry (model, reason, timestamp).
$errDir = Join-Path $work 'errclasses'
$errMsgs = Join-Path $errDir 'messages'
New-Item -ItemType Directory -Force -Path $errMsgs | Out-Null
$errSessions = Join-Path $errDir 'sessions.json'
$errActive = Join-Path $errDir 'active.json'
[System.IO.File]::WriteAllText($errActive, '{ "data": {} }')
$errSessionRows = @(
  ('{ "id":"ses_e_go", "parentID":"ses_parent", "agent":"implementer", "title":"T309 go-active", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_e_rej", "parentID":"ses_parent", "agent":"implementer", "title":"T309 rejected", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_e_unavail", "parentID":"ses_parent", "agent":"implementer", "title":"T309 unavailable", "model":{ "id":"paid-u", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_e_probe", "parentID":"ses_parent", "agent":"implementer", "title":"T309 probe-skip", "model":{ "id":"paid-p", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_e_other", "parentID":"ses_parent", "agent":"implementer", "title":"T309 other", "model":{ "id":"paid-o", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }')
)
[System.IO.File]::WriteAllText($errSessions, '{ "data": [ ' + ($errSessionRows -join ', ') + ' ] }')
$errCases = @(
  @{ sid='ses_e_go'; mid='free-a'; pid='opencode-go'; cls='provider.go-active'; type='provider.go-active'; msg='OpenCode Go is active. Switch to an OpenCode Go model to keep going.' },
  @{ sid='ses_e_rej'; mid='free-b'; pid='opencode-go'; cls='provider.rejected'; type='provider.error'; msg='Provider rejected this request' },
  @{ sid='ses_e_unavail'; mid='paid-u'; pid='opencode-go'; cls='provider.unavailable'; type='provider.error'; msg='Upstream model provider is temporarily unavailable' },
  @{ sid='ses_e_probe'; mid='paid-p'; pid='opencode-go'; cls='provider.health-probe-skipped'; type='provider.error'; msg='provider health probe skipped; cached provider_health used' },
  @{ sid='ses_e_other'; mid='paid-o'; pid='opencode-go'; cls=''; type='provider.error'; msg='internal server error' }
)
foreach ($ec in $errCases) {
    $m = '{ "data": [ { "id":"m0", "role":"user", "time":{ "created":' + $u1255 + ' }, "parts":[ { "type":"text", "text":"Task T309: emit the resume directive." } ] }, { "id":"m1", "type":"assistant", "model":{ "id":"' + $ec.mid + '", "providerID":"' + $ec.pid + '" }, "time":{ "created":' + $u1258 + ', "updated":' + $u1258 + ' }, "error":{ "type":"' + $ec.type + '", "message":"' + $ec.msg + '" } } ] }'
    [System.IO.File]::WriteAllText((Join-Path $errMsgs ($ec.sid + '.json')), $m)
}
$cdErr = Join-Path $stateDir 'cooldown-errclasses.json'
$rErr = Invoke-Checker $cdErr (Join-Path $work 'rot-errclasses.json') $errActive $null $errSessions $errMsgs
$errDirectives = @($rErr.resume_directives)
Assert 'error classes: only the 4 swap-eligible classes emit directives' ($errDirectives.Count -eq 4 -and $rErr.rate_limits_detected -eq 4) "directives=$($errDirectives.Count) detected=$($rErr.rate_limits_detected)"
foreach ($ec in @($errCases | Where-Object { $_.cls })) {
    $d = @($errDirectives | Where-Object { $_.sessionID -eq $ec.sid })
    Assert "error class: $($ec.cls) emits directive with classified error_class + reason" ($d.Count -eq 1 -and $d[0].error_class -eq $ec.cls -and -not [string]::IsNullOrWhiteSpace([string]$d[0].reason)) "got=$($d | ConvertTo-Json -Compress)"
}
Assert 'error classes: non-swap error ignored' (@($errDirectives | Where-Object { $_.sessionID -eq 'ses_e_other' }).Count -eq 0)
$errAudit = @($rErr.swap_audit)
Assert 'swap audit: one entry per emitted directive with model, reason, timestamp' ($errAudit.Count -eq 4 -and @($errAudit | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.timestamp) -or [string]::IsNullOrWhiteSpace([string]$_.failed_model) -or [string]::IsNullOrWhiteSpace([string]$_.reason) -or [string]::IsNullOrWhiteSpace([string]$_.error_class) }).Count -eq 0) "audit=$($errAudit.Count)"

# --- T510 (#669): hy4-flash cooldown fallback via checker next_selection -----
$regT510 = Join-Path $work 'reg-t510'
New-Item -ItemType Directory -Force -Path $regT510 | Out-Null
$infT510 = '{ "schema_version":"1.0","generated_at":"' + $now + '","retrieved_at":"' + $now + '","max_age_days":7,"entries":[ { "model_id":"free-a","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" }, { "model_id":"free-b","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" }, { "model_id":"hy4-flash","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" } ] }'
[System.IO.File]::WriteAllText((Join-Path $regT510 'infinite-quota-registry.json'), $infT510)
Copy-Item (Join-Path $regDir 'cheaper-models-audit.json') (Join-Path $regT510 'cheaper-models-audit.json')
$cdT510 = Join-Path $stateDir 'cooldown-t510.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdT510 -MarkRateLimited 'opencode-go/free-a','opencode-go/free-b' -SkipDetection -RegistryDir $regT510 -RotationStatePath (Join-Path $work 'rot-t510.json') -HostProfilePath $hostProfile 2>&1
$rT510 = $out | ConvertFrom-Json
Assert 'T510 checker next_selection falls back to opencode-go/hy4-flash' ($rT510.next_selection.selected_model -eq 'opencode-go/hy4-flash' -and $rT510.next_selection.tier -eq 'free-rotation') "got=$($rT510.next_selection.selected_model)"
Assert 'T510 checker chain excludes cooled earlier rotation entries' ((@($rT510.next_selection.fallback_chain) -join ',') -eq 'opencode-go/hy4-flash,basalt/qwen4-local')

# --- T08b (owner 2026-12-19): free-tier no-progress timeout monitoring ------
# Running subagent sessions on eligible+free opencode-go models whose last
# message/tool activity is older than -TimeoutMinutes (default 20) are cooled
# off for -CooldownMinutes and omitted from the selector chain; only running
# free-tier sessions are monitored and no session is killed or interrupted.
$toDir = Join-Path $work 'timeout-scan'
$toMsg = Join-Path $toDir 'messages'
New-Item -ItemType Directory -Force -Path $toMsg | Out-Null
$toSessions = Join-Path $toDir 'sessions.json'
$toActive = Join-Path $toDir 'active.json'
$toSessionsJson = @"
{ "data": [
  { "id":"ses_stall", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":$u1000, "updated":$u1000 } },
  { "id":"ses_fresh", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":$u1255, "updated":$u1259 } },
  { "id":"ses_paid", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"paid-x", "providerID":"opencode-go" }, "time":{ "created":$u1000, "updated":$u1000 } }
] }
"@
[System.IO.File]::WriteAllText($toSessions, $toSessionsJson)
[System.IO.File]::WriteAllText($toActive, '{ "data": { "ses_stall": { "type":"running" }, "ses_fresh": { "type":"running" }, "ses_paid": { "type":"running" } } }')
[System.IO.File]::WriteAllText((Join-Path $toMsg 'ses_stall.json'), '{ "data": [ { "id":"m1", "type":"assistant", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1000 + ', "completed":' + $u1000 + ' } } ] }')
[System.IO.File]::WriteAllText((Join-Path $toMsg 'ses_fresh.json'), '{ "data": [ { "id":"m2", "type":"assistant", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":' + $u1259 + ', "completed":' + $u1259 + ' } } ] }')
[System.IO.File]::WriteAllText((Join-Path $toMsg 'ses_paid.json'), '{ "data": [ { "id":"m3", "type":"assistant", "model":{ "id":"paid-x", "providerID":"opencode-go" }, "time":{ "created":' + $u1000 + ', "completed":' + $u1000 + ' } } ] }')
$cdTo = Join-Path $stateDir 'cooldown-timeout.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdTo -SessionsFixturePath $toSessions -ActiveFixturePath $toActive -MessagesFixtureDir $toMsg -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-timeout.json') -HostProfilePath $hostProfile 2>&1
$rTo = $out | ConvertFrom-Json
$stTo = Get-Content -LiteralPath $cdTo -Raw | ConvertFrom-Json
Assert 'T08b timeout monitor cools stalled free-tier session for cooldown window (14:00Z)' ($rTo.timeouts_detected -eq 1 -and $stTo.models.'opencode-go/free-a' -ne $null -and $stTo.models.'opencode-go/free-a'.source -eq 'timeout:ses_stall' -and (IsoStr $stTo.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T14:00:00Z') "detected=$($rTo.timeouts_detected)"
Assert 'T08b stalled_sessions reports idle session, last_activity and timeout_minutes' (@($rTo.stalled_sessions).Count -eq 1 -and @($rTo.stalled_sessions)[0].session -eq 'ses_stall' -and (IsoStr @($rTo.stalled_sessions)[0].last_activity) -eq '2026-12-17T10:00:00Z' -and @($rTo.stalled_sessions)[0].timeout_minutes -eq 20 -and $rTo.timeout_minutes -eq 20) "stalled=$(@($rTo.stalled_sessions) | ConvertTo-Json -Compress)"
Assert 'T08b fresh active free-tier session not cooled' ($null -eq $stTo.models.'opencode-go/free-b' -and @($rTo.stalled_sessions | Where-Object { $_.session -eq 'ses_fresh' }).Count -eq 0)
Assert 'T08b paid/non-free model session not timeout-monitored' ($null -eq $stTo.models.'opencode-go/paid-x' -and @($rTo.stalled_sessions | Where-Object { $_.session -eq 'ses_paid' }).Count -eq 0)
Assert 'T08b next_selection rotates off timed-out free model to next free' ($rTo.next_selection.selected_model -eq 'opencode-go/free-b' -and (@($rTo.next_selection.fallback_chain) -join ',') -notmatch 'free-a') "got=$($rTo.next_selection.selected_model)"
$cdTo0 = Join-Path $stateDir 'cooldown-timeout-off.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdTo0 -SessionsFixturePath $toSessions -ActiveFixturePath $toActive -MessagesFixtureDir $toMsg -RegistryDir $regDir -TimeoutMinutes 0 -NoNextSelection 2>&1
$rTo0 = $out | ConvertFrom-Json
$stTo0 = Get-Content -LiteralPath $cdTo0 -Raw | ConvertFrom-Json
Assert 'T08b -TimeoutMinutes 0 disables timeout monitoring' ($rTo0.timeout_minutes -eq 0 -and $rTo0.timeouts_detected -eq 0 -and @($stTo0.models.PSObject.Properties).Count -eq 0) "timeout_minutes=$($rTo0.timeout_minutes) detected=$($rTo0.timeouts_detected)"

# --- T1089 (#1065): explicit -CooldownStatePath off canonical cooldown root guard ---
# Canonical cooldown root mirrors the module layout: <repo>/orchestration/state
$repoRootTest = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$canonicalRootTest = Join-Path $repoRootTest 'orchestration\state'
$canonicalCooldownTest = Join-Path $canonicalRootTest 'worker-model-cooldown.json'

# T1089a: off-canonical explicit override without strict/allow -> warning + structured guard, exit 0
$cdOffWarn = Join-Path $work 'off-root-warn-cooldown.json'
$gWarnOut = & $checkScript -Now $now -CooldownStatePath $cdOffWarn -SkipDetection -NoNextSelection 2>&1
$gWarnExit = $LASTEXITCODE
$gWarn = $gWarnOut | ConvertFrom-Json
Assert 'T1089a off-canonical override exits 0 (warning only)' ($gWarnExit -eq 0) ("exit=$gWarnExit")
Assert 'T1089a off-canonical override guard status warning' ($gWarn.cooldown_state_path_guard.status -eq 'off-canonical-root-warning' -and $gWarn.cooldown_state_path_guard.explicit_override -eq $true) ("got=$($gWarn.cooldown_state_path_guard | ConvertTo-Json -Compress)")
Assert 'T1089a off-canonical override guard reports canonical root' ($gWarn.cooldown_state_path_guard.canonical_state_root -eq $canonicalRootTest) ("got=$($gWarn.cooldown_state_path_guard.canonical_state_root)")
Assert 'T1089a off-canonical override logged in notes' ((@($gWarn.notes) -join ' ') -match 'off-canonical|outside the canonical cooldown root') "notes=$(@($gWarn.notes) -join ' | ')"

# T1089b: -StrictCooldownStatePath fails closed (exit 2) on off-canonical override
$cdOffStrict = Join-Path $work 'off-root-strict-cooldown.json'
$gStrictOut = & $checkScript -Now $now -CooldownStatePath $cdOffStrict -SkipDetection -NoNextSelection -StrictCooldownStatePath 2>&1
$gStrictExit = $LASTEXITCODE
$gStrict = $gStrictOut | ConvertFrom-Json
Assert 'T1089b strict off-canonical override fails closed (exit 2)' ($gStrictExit -eq 2) ("exit=$gStrictExit")
Assert 'T1089b strict off-canonical guard status rejected' ($gStrict.cooldown_state_path_guard.status -eq 'off-canonical-root-rejected' -and $gStrict.error -eq 'cooldown_state_path_off_canonical_root') ("got=$($gStrict.cooldown_state_path_guard.status) error=$($gStrict.error)")
Assert 'T1089b strict off-canonical override wrote no cooldown file' (-not (Test-Path -LiteralPath $cdOffStrict)) ("exists=$(Test-Path -LiteralPath $cdOffStrict)")

# T1089c: -AllowOffCanonicalCooldownPath silences the warning and proceeds (exit 0)
$cdOffAllow = Join-Path $work 'off-root-allow-cooldown.json'
$gAllowOut = & $checkScript -Now $now -CooldownStatePath $cdOffAllow -SkipDetection -NoNextSelection -AllowOffCanonicalCooldownPath 2>&1
$gAllowExit = $LASTEXITCODE
$gAllow = $gAllowOut | ConvertFrom-Json
Assert 'T1089c allow switch proceeds with exit 0' ($gAllowExit -eq 0) ("exit=$gAllowExit")
Assert 'T1089c allow switch guard status allowed' ($gAllow.cooldown_state_path_guard.status -eq 'off-canonical-root-allowed') ("got=$($gAllow.cooldown_state_path_guard.status)")
Assert 'T1089c allow switch writes the cooldown file' (Test-Path -LiteralPath $cdOffAllow) ("exists=$(Test-Path -LiteralPath $cdOffAllow)")

# T1089d: canonical explicit path is NOT flagged (status canonical, explicit_override true)
$canonicalStateDirExistedBefore = Test-Path -LiteralPath $canonicalRootTest
$canonicalCooldownExistedBefore = Test-Path -LiteralPath $canonicalCooldownTest
$cdOnCanonical = Join-Path $canonicalRootTest 'worker-model-cooldown-t1089-test.json'
$gOnOut = & $checkScript -Now $now -CooldownStatePath $cdOnCanonical -SkipDetection -NoNextSelection 2>&1
$gOnExit = $LASTEXITCODE
$gOn = $gOnOut | ConvertFrom-Json
Assert 'T1089d canonical explicit override exits 0' ($gOnExit -eq 0) ("exit=$gOnExit")
Assert 'T1089d canonical explicit override guard status canonical' ($gOn.cooldown_state_path_guard.status -eq 'canonical' -and $gOn.cooldown_state_path_guard.explicit_override -eq $true) ("got=$($gOn.cooldown_state_path_guard | ConvertTo-Json -Compress)")
if (Test-Path -LiteralPath $cdOnCanonical) { Remove-Item -LiteralPath $cdOnCanonical -Force }

# T1089e: default (no -CooldownStatePath) resolves to canonical root and guard reports canonical
$gDefaultOut = & $checkScript -Now $now -SkipDetection -NoNextSelection -StrictCooldownStatePath 2>&1
$gDefaultExit = $LASTEXITCODE
$gDefault = $gDefaultOut | ConvertFrom-Json
Assert 'T1089e default path passes strict guard (canonical, not explicit)' ($gDefaultExit -eq 0 -and $gDefault.cooldown_state_path_guard.status -eq 'canonical' -and $gDefault.cooldown_state_path_guard.explicit_override -eq $false) ("exit=$gDefaultExit guard=$($gDefault.cooldown_state_path_guard | ConvertTo-Json -Compress)")
Assert 'T1089e default cooldown path is the canonical root file' ($gDefault.cooldown_state_path_guard.cooldown_state_path -eq $canonicalCooldownTest) ("got=$($gDefault.cooldown_state_path_guard.cooldown_state_path)")
# T1089e leaves no residue in the canonical state dir: remove only the file this
# test created (a cooldown file that did NOT pre-exist). Never touch a live one.
if (-not $canonicalCooldownExistedBefore -and (Test-Path -LiteralPath $canonicalCooldownTest)) {
    Remove-Item -LiteralPath $canonicalCooldownTest -Force
}
if (-not $canonicalStateDirExistedBefore -and (Test-Path -LiteralPath $canonicalRootTest)) {
    $remaining = @(Get-ChildItem -LiteralPath $canonicalRootTest -Force -ErrorAction SilentlyContinue)
    if ($remaining.Count -eq 0) { Remove-Item -LiteralPath $canonicalRootTest -Force -ErrorAction SilentlyContinue }
}

# ============================================================================
# T1148 (#1248): weekly/plan-cap detection + "resets at <ISO>" parsing
# Weekly caps hard-cool until the stated reset (no MaxRetryAfterMinutes
# shortening, no corroboration gate); unparseable/past resets fail closed with
# a conservative fallback + warning; minute-scale 429s keep the T1104 clamp;
# unrelated errors still produce nothing.
# ============================================================================
$wcDir = Join-Path $work 'weeklycap'
$wcMsgs = Join-Path $wcDir 'messages'
New-Item -ItemType Directory -Force -Path $wcMsgs | Out-Null
$wcActive = Join-Path $wcDir 'active.json'
$wcSessions = Join-Path $wcDir 'sessions.json'
[System.IO.File]::WriteAllText($wcActive, '{ "data": {} }')

$wcSessionRows = @(
  ('{ "id":"ses_wc_ms", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 weekly cap", "model":{ "id":"qwen4-local", "providerID":"basalt" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_wc_nooat", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 weekly cap", "model":{ "id":"qwen4-workers", "providerID":"basalt" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_wc_past", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 weekly cap", "model":{ "id":"paid-past", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_wc_unparse", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 weekly cap", "model":{ "id":"paid-unparse", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_429_a", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 429 clamp", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'),
  ('{ "id":"ses_429_b", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 429 clamp", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1259 + ' } }'),
  ('{ "id":"ses_unrel", "parentID":"ses_parent", "agent":"implementer", "title":"T1148 unrelated", "model":{ "id":"paid-unrel", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }')
)
[System.IO.File]::WriteAllText($wcSessions, '{ "data": [ ' + ($wcSessionRows -join ', ') + ' ] }')

function Write-WcErr([string]$Sid, [string]$Mid, [string]$ProviderId, [long]$AtMs, [string]$ErrType, [string]$ErrMsg, [long]$RetryAfterMs = -1, [int]$Status = 0) {
    $err = [ordered]@{ type = $ErrType; message = $ErrMsg }
    if ($Status -gt 0) { $err['status'] = $Status }
    if ($RetryAfterMs -ge 0) { $err['retryAfterMs'] = $RetryAfterMs }
    $errJson = $err | ConvertTo-Json -Depth 5 -Compress
    $json = '{ "data": [ { "id":"m0", "role":"user", "time":{ "created":' + $u1255 + ' }, "parts":[ { "type":"text", "text":"Task T1148: weekly cap fixture." } ] }, { "id":"m1", "type":"assistant", "model":{ "id":"' + $Mid + '", "providerID":"' + $ProviderId + '" }, "time":{ "created":' + $AtMs + ', "updated":' + $AtMs + ' }, "error":' + $errJson + ' } ] }'
    [System.IO.File]::WriteAllText((Join-Path $wcMsgs "$Sid.json"), $json)
}
# observed 2026-12-31 variants: "resets at <ISO>" with fractional seconds, and
# "resets <ISO>" without "at" (no fractional seconds)
Write-WcErr 'ses_wc_ms' 'qwen4-local' 'basalt' $u1258 'provider.error' "You've reached your weekly usage limit for your plan. Your limit resets at 2027-01-02T02:22:06.601Z."
Write-WcErr 'ses_wc_nooat' 'qwen4-workers' 'basalt' $u1258 'provider.error' "You have reached your weekly usage limit for your plan. The limit resets 2027-01-02T02:22:06Z."
Write-WcErr 'ses_wc_past' 'paid-past' 'opencode-go' $u1258 'provider.error' "You've reached your weekly usage limit for your plan. It resets at 2026-12-17T12:00:00Z."
Write-WcErr 'ses_wc_unparse' 'paid-unparse' 'opencode-go' $u1258 'provider.error' "You've reached your weekly usage limit for your plan. Please contact support for assistance."
Write-WcErr 'ses_429_a' 'free-a' 'opencode-go' $u1258 'provider.rate-limit' 'Rate limit exceeded. Please try again later.' 600000 429
Write-WcErr 'ses_429_b' 'free-a' 'opencode-go' $u1259 'provider.rate-limit' 'Rate limit exceeded. Please try again later.' 32399000 429
Write-WcErr 'ses_unrel' 'paid-unrel' 'opencode-go' $u1258 'provider.error' 'internal server error'

$cdWc = Join-Path $stateDir 'cooldown-weeklycap.json'
$rawWc = & $checkScript -Now $now -CooldownStatePath $cdWc -SessionsFixturePath $wcSessions -ActiveFixturePath $wcActive -MessagesFixtureDir $wcMsgs -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-weeklycap.json') -HostProfilePath $hostProfile -LookbackMinutes 15 -NoNextSelection 2>&1
Assert 'T1148 checker exits 0' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$rWc = $rawWc | ConvertFrom-Json
$stWc = Get-Content -LiteralPath $cdWc -Raw | ConvertFrom-Json
$wcNotes = @($rWc.notes) -join ' | '

# weekly-cap parse: reset-in-future cool-off equals the stated reset (ms truncated),
# never shortened by MaxRetryAfterMinutes, hard-cooled from a single session
$wcLocal = $stWc.models.'basalt/qwen4-local'
Assert 'T1148 weekly cap parsed: cooldown = stated reset (ms truncated, beyond 60m clamp)' ($null -ne $wcLocal -and (IsoStr $wcLocal.cool_off_until) -eq '2027-01-02T02:22:06Z') ("got=$($wcLocal | ConvertTo-Json -Compress)")
Assert 'T1148 weekly cap status quota.weekly-cap + weekly_cap_reset_at recorded' ($wcLocal.last_status -eq 'quota.weekly-cap' -and (IsoStr $wcLocal.weekly_cap_reset_at) -eq '2027-01-02T02:22:06Z') ("status=$($wcLocal.last_status) reset=$($wcLocal.weekly_cap_reset_at)")
Assert 'T1148 weekly cap cooldown note (not clamped, not soft-backed)' (($wcNotes -match 'weekly-cap detected for basalt/qwen4-local; cooled off until stated reset 2027-01-02T02:22:06Z') -and -not ($wcNotes -match 'retry_after clamped for basalt/qwen4-local') -and ($null -eq $stWc.soft_backoffs.'basalt/qwen4-local'))
Assert 'T1148 weekly cap hard-cools from a single session (no corroboration gate)' (@($wcLocal.sessions).Count -ge 1 -and $null -ne $wcLocal.cool_off_until)

# "resets <ISO>" variant without "at" parses identically
$wcWorkers = $stWc.models.'basalt/qwen4-workers'
Assert 'T1148 weekly cap "resets <ISO>" (no "at") parses to the same reset' ($null -ne $wcWorkers -and (IsoStr $wcWorkers.cool_off_until) -eq '2027-01-02T02:22:06Z' -and (IsoStr $wcWorkers.weekly_cap_reset_at) -eq '2027-01-02T02:22:06Z') ("got=$($wcWorkers | ConvertTo-Json -Compress)")

# reset in the past: fail closed with the conservative fallback + warning
$wcPast = $stWc.models.'opencode-go/paid-past'
Assert 'T1148 past reset fails closed: conservative 72h fallback (2026-12-20T13:00:00Z)' ($null -ne $wcPast -and (IsoStr $wcPast.cool_off_until) -eq '2026-12-20T13:00:00Z' -and (IsoStr $wcPast.weekly_cap_reset_at) -eq '2026-12-17T12:00:00Z') ("got=$($wcPast | ConvertTo-Json -Compress)")
Assert 'T1148 past reset warning noted' ($wcNotes -match 'weekly-cap reset in the past for opencode-go/paid-past')

# unparseable reset: fail closed with the conservative fallback + warning
$wcUnparse = $stWc.models.'opencode-go/paid-unparse'
Assert 'T1148 unparseable reset fails closed: conservative 72h fallback, no reset recorded' ($null -ne $wcUnparse -and (IsoStr $wcUnparse.cool_off_until) -eq '2026-12-20T13:00:00Z' -and [string]::IsNullOrEmpty([string]$wcUnparse.weekly_cap_reset_at)) ("got=$($wcUnparse | ConvertTo-Json -Compress)")
Assert 'T1148 unparseable reset warning noted' ($wcNotes -match 'weekly-cap reset unparseable for opencode-go/paid-unparse')

# counters + directives
Assert 'T1148 weekly_caps_detected = 4' ($rWc.weekly_caps_detected -eq 4) ("got=$($rWc.weekly_caps_detected)")
Assert 'T1148 rate_limits_detected counts weekly + 429 events (6)' ($rWc.rate_limits_detected -eq 6) ("got=$($rWc.rate_limits_detected)")
$wcDirectiveCount = @($rWc.resume_directives | Where-Object { $_.error_class -eq 'quota.weekly-cap' }).Count
Assert 'T1148 weekly-cap directives carry error_class quota.weekly-cap' ($wcDirectiveCount -eq 4) ("got=$wcDirectiveCount")

# minute-scale 429 still clamped (corroborated hard cooldown at the MaxRetryAfterMinutes ceiling)
$wc429 = $stWc.models.'opencode-go/free-a'
Assert 'T1148 minute-scale 429 hard cooldown clamped to MaxRetryAfterMinutes ceiling (13:15Z)' ($null -ne $wc429 -and (IsoStr $wc429.cool_off_until) -eq '2026-12-17T13:15:00Z' -and $wc429.retry_after_clamped -eq $true -and $wc429.last_status -eq 429) ("got=$($wc429 | ConvertTo-Json -Compress)")
Assert 'T1148 minute-scale 429 clamp warning noted' ($wcNotes -match 'retry_after clamped for opencode-go/free-a')

# unrelated error: nothing recorded, no directive
Assert 'T1148 unrelated error: no cooldown, no soft backoff, no directive' ($null -eq $stWc.models.'opencode-go/paid-unrel' -and $null -eq $stWc.soft_backoffs.'opencode-go/paid-unrel' -and (@($rWc.resume_directives | Where-Object { $_.sessionID -eq 'ses_unrel' }).Count -eq 0))

# -WeeklyCapFallbackMinutes is honored (hermetic override)
$cdWc2 = Join-Path $stateDir 'cooldown-weeklycap-fallback.json'
$rawWc2 = & $checkScript -Now $now -CooldownStatePath $cdWc2 -SessionsFixturePath $wcSessions -ActiveFixturePath $wcActive -MessagesFixtureDir $wcMsgs -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-weeklycap2.json') -HostProfilePath $hostProfile -LookbackMinutes 15 -WeeklyCapFallbackMinutes 1440 -NoNextSelection 2>&1
$stWc2 = Get-Content -LiteralPath $cdWc2 -Raw | ConvertFrom-Json
Assert 'T1148 -WeeklyCapFallbackMinutes honored (1440 -> 2026-12-18T13:00:00Z)' ((IsoStr $stWc2.models.'opencode-go/paid-unparse'.cool_off_until) -eq '2026-12-18T13:00:00Z') ("got=$($stWc2.models.'opencode-go/paid-unparse'.cool_off_until)")

# ============================================================================
# T1200 (#1129): daily free-quota exhaustion wording detected and recorded in
# the SAME cooldown state via worker-model-record-exhaustion (surfaced as a
# counter in the JSON output; not counted as a generic 429 rate limit).
# ============================================================================
$qwDir = Join-Path $work 'quotaexhaust'
$qwMsgs = Join-Path $qwDir 'messages'
New-Item -ItemType Directory -Force -Path $qwMsgs | Out-Null
$qwActive = Join-Path $qwDir 'active.json'
$qwSessions = Join-Path $qwDir 'sessions.json'
[System.IO.File]::WriteAllText($qwActive, '{ "data": {} }')
$qwSessionRow = '{ "id":"ses_qw", "parentID":"ses_parent", "agent":"implementer", "title":"T1200 quota exhaustion", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }'
[System.IO.File]::WriteAllText($qwSessions, '{ "data": [ ' + $qwSessionRow + ' ] }')
$qwMsg = '{ "data": [ { "id":"m0", "role":"user", "time":{ "created":' + $u1255 + ' }, "parts":[ { "type":"text", "text":"Task T1200: quota exhaustion fixture." } ] }, { "id":"m1", "type":"assistant", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1258 + ', "updated":' + $u1258 + ' }, "error":{ "type":"provider.error", "message":"used all 50 free opencode-go requests for today; quota resets at 2027-01-03T00:00:00Z" } } ] }'
[System.IO.File]::WriteAllText((Join-Path $qwMsgs 'ses_qw.json'), $qwMsg)
$cdQw = Join-Path $stateDir 'cooldown-quota-exhaustion.json'
$rawQw = & $checkScript -Now $now -CooldownStatePath $cdQw -SessionsFixturePath $qwSessions -ActiveFixturePath $qwActive -MessagesFixtureDir $qwMsgs -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-quotaexhaust.json') -HostProfilePath $hostProfile -LookbackMinutes 15 -NoNextSelection 2>&1
Assert 'T1200 checker exits 0 on daily quota exhaustion fixture' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$rQw = $rawQw | ConvertFrom-Json
$stQw = Get-Content -LiteralPath $cdQw -Raw | ConvertFrom-Json
$qwNotes = @($rQw.notes) -join ' | '
Assert 'T1200 quota_exhaustions_detected counter = 1' ($rQw.quota_exhaustions_detected -eq 1) ("got=$($rQw.quota_exhaustions_detected)")
Assert 'T1200 quota exhaustion not counted as a generic rate limit' ($rQw.rate_limits_detected -eq 0 -and $rQw.weekly_caps_detected -eq 0) ("rate_limits=$($rQw.rate_limits_detected) weekly=$($rQw.weekly_caps_detected)")
$qwRecCount = @($rQw.quota_exhaustion_records).Count
$qwRecOk = ($qwRecCount -ge 1 -and [bool]@($rQw.quota_exhaustion_records)[0].recorded)
Assert 'T1200 quota exhaustion recorded via helper (recorded=true)' ($qwRecOk) ("records=$($rQw.quota_exhaustion_records | ConvertTo-Json -Compress)")
$qwEntry = $stQw.models.'opencode-go/free-a'
Assert 'T1200 state entry: quota-exhaustion source, blocks_selection, reset 2027-01-03T00:00:00Z' ($null -ne $qwEntry -and [string]$qwEntry.source -eq 'quota-exhaustion' -and [string]$qwEntry.last_status -eq 'quota-exhausted' -and $qwEntry.blocks_selection -eq $true -and (IsoStr $qwEntry.quota_reset_at) -eq '2027-01-03T00:00:00Z' -and [int]$qwEntry.quota_used -eq 50) ("got=$($qwEntry | ConvertTo-Json -Compress)")
Assert 'T1200 note logs daily free-quota exhaustion' ($qwNotes -match 'daily free-quota exhaustion detected for opencode-go/free-a')

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
$env:USERPROFILE = $origUserProfile
if ($fail -gt 0) { exit 1 } else { exit 0 }
