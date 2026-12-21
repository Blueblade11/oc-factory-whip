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
$now = '2026-12-17T13:00:00Z'
$stateDir = Join-Path $work 'state'

# --- hermetic registry fixture (free-a, free-b eligible) ---
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$infReg = '{ "schema_version":"1.0","generated_at":"' + $now + '","retrieved_at":"' + $now + '","max_age_days":7,"entries":[ { "model_id":"free-a","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" }, { "model_id":"free-b","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $now + '" } ] }'
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"' + $now + '","max_age_days":7,"top_three":[] }')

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
Write-Msg 'ses_child' 'free-a' 'opencode-go' $u1258 32399000    # 429 on subagent free-a, retry-after ~9h -> capped at 1h
Write-Msg 'ses_root' 'free-b' 'opencode-go' $u1259 600000       # root session (no parentID) -> must be ignored
Write-Msg 'ses_old' 'free-b' 'opencode-go' $u1000 600000        # old inactive subagent -> session skipped
Write-Msg 'ses_stale' 'free-b' 'opencode-go' $u1100 600000      # recent session but message outside lookback -> ignored

# --- T01: detection + cooldown cap 1h + next-priority preview ---
$cd1 = Join-Path $stateDir 'cooldown.json'
$rot1 = Join-Path $work 'rot1.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd1 -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir -RegistryDir $regDir -RotationStatePath $rot1 -LookbackMinutes 15 2>&1
Assert 'checker exits 0' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$r = $out | ConvertFrom-Json
Assert 'sessions scanned = 2 subagents (child + stale)' ($r.sessions_scanned -eq 2) ("got=$($r.sessions_scanned)")
Assert 'rate limits detected = 1' ($r.rate_limits_detected -eq 1) ("got=$($r.rate_limits_detected)")
Assert 'cooled model is opencode-go/free-a' ((@($r.cooled_this_check | ForEach-Object { $_.model }) -join ',') -eq 'opencode-go/free-a')
Assert 'cooldown capped at 1 hour (14:00:00Z)' ((IsoStr (@($r.active_cooldowns | Where-Object { $_.model -eq 'opencode-go/free-a' })[0].cool_off_until)) -eq '2026-12-17T14:00:00Z') ("got=$((IsoStr (@($r.active_cooldowns | Where-Object { $_.model -eq 'opencode-go/free-a' })[0].cool_off_until)))")
Assert 'non-subagent free-b not cooled' (@($r.active_cooldowns | Where-Object { $_.model -eq 'opencode-go/free-b' }).Count -eq 0)
Assert 'state file written' (Test-Path -LiteralPath $cd1)
$st = Get-Content -LiteralPath $cd1 -Raw | ConvertFrom-Json
Assert 'state free-a entries present' ($st.models.'opencode-go/free-a' -ne $null)
Assert 'state free-a cool_off_until = 14:00Z' ((IsoStr $st.models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T14:00:00Z')
Assert 'state free-a retry_after_ms recorded' ([long]$st.models.'opencode-go/free-a'.retry_after_ms -eq 32399000)
Assert 'state source session:ses_child' ($st.models.'opencode-go/free-a'.source -eq 'session:ses_child')
Assert 'state free-b absent' ($null -eq $st.models.'opencode-go/free-b')
Assert 'next_selection skips cooled free-a -> free-b' ($r.next_selection.selected_model -eq 'opencode-go/free-b')
Assert 'next_selection chain excludes free-a' ((@($r.next_selection.fallback_chain) -join ',') -notmatch 'free-a')
Assert 'next_selection preview did not advance rotation' (-not (Test-Path -LiteralPath $rot1))

# --- T02: selector honors the checker-written cooldown state ---
[System.IO.File]::WriteAllText((Join-Path $work 'unreach.txt'), 'UNREACHABLE')
$selOut = & $selectScript -RegistryDir $regDir -Now $now -WorkerHealthFixturePath (Join-Path $work 'unreach.txt') -RotationStatePath (Join-Path $work 'rot2.json') -CooldownStatePath $cd1 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'selector skips cooled free-a -> free-b' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'selector chain excludes cooled free-a' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')
Assert 'selector active cooldown list has free-a' (@($sel.cooldown_state.active) -contains 'opencode-go/free-a')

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

# --- T07: next_selection for depth 1 skips cooling hy4 when free models also cooling ---
$cd8 = Join-Path $stateDir 'cooldown8.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd8 -MarkRateLimited 'opencode-go/free-a','opencode-go/free-b','opencode-go/hy4-flash' -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot8.json') 2>&1
$r8 = $out | ConvertFrom-Json
Assert 'next priority after cooling free+hy4 is basalt/qwen4-local' ($r8.next_selection.selected_model -eq 'basalt/qwen4-local' -and $r8.next_selection.tier -eq 'qwen4-local')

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
$out = & $checkScript -Now $now -CooldownStatePath $cd12 -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot12.json') -ExcludeLocalModels 2>&1
$r12 = $out | ConvertFrom-Json
Assert 'next_selection local-excluded chain has no local model' ($null -ne $r12.next_selection -and (@($r12.next_selection.fallback_chain | Where-Object { $_ -like 'basalt/*' -or $_ -like 'llama-local/*' }).Count -eq 0))
Assert 'next_selection local-excluded still has hy4-flash' (@($r12.next_selection.fallback_chain) -contains 'opencode-go/hy4-flash')

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
