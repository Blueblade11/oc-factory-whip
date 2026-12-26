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
$selOut = & $selectScript -RegistryDir $regDir -Now $now -WorkerHealthFixturePath (Join-Path $work 'unreach.txt') -RotationStatePath (Join-Path $work 'rot2.json') -CooldownStatePath $cd1 -LeaseStatePath (Join-Path $work 'lease-t02.json') 2>&1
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

# --- T07: next_selection for depth 1 skips cooling models (free rotation -> local worker -> hy4-flash fallback) ---
$cd8 = Join-Path $stateDir 'cooldown8.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd8 -MarkRateLimited 'opencode-go/free-a','opencode-go/free-b','commandcode/z-ai/glm-5.3-flash' -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot8.json') 2>&1
$r8 = $out | ConvertFrom-Json
Assert 'next priority after cooling free+hy4 is the off-peak paid fallback' ($r8.next_selection.selected_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $r8.next_selection.tier -eq 'deepseek-flash')
$cd9 = Join-Path $stateDir 'cooldown9.json'
$out = & $checkScript -Now $now -CooldownStatePath $cd9 -MarkRateLimited 'opencode-go/free-a','opencode-go/free-b','llama-local/qwen3.5-4b' -SkipDetection -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot9.json') 2>&1
$r9 = $out | ConvertFrom-Json
Assert 'next priority after cooling free+local is the off-peak paid fallback' ($r9.next_selection.selected_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $r9.next_selection.tier -eq 'deepseek-flash')

Assert 'next priority after cooling free+local is the off-peak paid fallback (dup)' ($r9.next_selection.selected_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $r9.next_selection.tier -eq 'deepseek-flash')

# --- T08: free-tier no-progress timeout (owner 2026-12-19) ---
# ses_timeout = active subagent on free-a, last activity 12:30 (30 min before now)
# ses_fresh  = active subagent on free-b, last activity 12:58 (2 min before now)
$u1230 = UnixMs '2026-12-17T12:30:00Z'
$sessionsTimeout = Join-Path $work 'sessions-timeout.json'
$activeTimeout = Join-Path $work 'active-timeout.json'
$msgTimeout = Join-Path $work 'messages-timeout'
New-Item -ItemType Directory -Force -Path $msgTimeout | Out-Null
[System.IO.File]::WriteAllText($sessionsTimeout, '{ "data": [
  { "id":"ses_timeout", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1230 + ', "updated":' + $u1230 + ' } },
  { "id":"ses_fresh", "parentID":"ses_parent", "agent":"verifier", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":' + $u1258 + ', "updated":' + $u1258 + ' } },
  { "id":"ses_root2", "parentID":null, "agent":"orchestrator", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":' + $u1000 + ', "updated":' + $u1000 + ' } }
] }')
[System.IO.File]::WriteAllText($activeTimeout, '{ "data": { "ses_timeout":{ "type":"running" }, "ses_fresh":{ "type":"running" }, "ses_root2":{ "type":"running" } } }')
[System.IO.File]::WriteAllText((Join-Path $msgTimeout 'ses_timeout.json'), '{ "data": [ { "id":"m1", "type":"assistant", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1230 + ', "completed":' + $u1230 + ' }, "content":[] } ] }')
[System.IO.File]::WriteAllText((Join-Path $msgTimeout 'ses_fresh.json'), '{ "data": [ { "id":"m2", "type":"assistant", "model":{ "id":"free-b", "providerID":"opencode-go" }, "time":{ "created":' + $u1258 + ', "completed":' + $u1258 + ' }, "content":[] } ] }')
$cdTimeout = Join-Path $stateDir 'cooldown-timeout.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdTimeout -SessionsFixturePath $sessionsTimeout -ActiveFixturePath $activeTimeout -MessagesFixtureDir $msgTimeout -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-timeout.json') -TimeoutMinutes 20 2>&1
Assert 'timeout checker exits 0' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$rt = $out | ConvertFrom-Json
Assert 'timeouts detected = 1' ($rt.timeouts_detected -eq 1) ("got=$($rt.timeouts_detected)")
Assert 'stalled session recorded' ($rt.stalled_sessions[0].session -eq 'ses_timeout')
Assert 'timeout cooled free-a' ((@($rt.cooled_this_check | ForEach-Object { $_.model })) -contains 'opencode-go/free-a')
Assert 'timeout source = timeout:ses_timeout' ((Get-Content -LiteralPath $cdTimeout -Raw | ConvertFrom-Json).models.'opencode-go/free-a'.source -eq 'timeout:ses_timeout')
Assert 'timeout cooldown = 60 min (14:00Z)' ((IsoStr (Get-Content -LiteralPath $cdTimeout -Raw | ConvertFrom-Json).models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T14:00:00Z')
Assert 'fresh free-b not cooled' ($null -eq (Get-Content -LiteralPath $cdTimeout -Raw | ConvertFrom-Json).models.'opencode-go/free-b')
Assert 'root session not timed out' ((@($rt.stalled_sessions | ForEach-Object { $_.session })) -notcontains 'ses_root2')
Assert 'next_selection rotates past stalled free-a' ($rt.next_selection.selected_model -eq 'opencode-go/free-b')
Assert 'timeout note recorded' ((@($rt.notes) -join ' ') -match 'free-tier timeout')
# -TimeoutMinutes 0 disables the monitor
$cdDisabled = Join-Path $stateDir 'cooldown-timeout-off.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdDisabled -SessionsFixturePath $sessionsTimeout -ActiveFixturePath $activeTimeout -MessagesFixtureDir $msgTimeout -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-timeout-off.json') -TimeoutMinutes 0 -NoNextSelection 2>&1
$rd = $out | ConvertFrom-Json
Assert 'TimeoutMinutes 0 disables monitor' ($rd.timeouts_detected -eq 0 -and @($rd.cooled_this_check).Count -eq 0)
# non-free model (hy4-flash) is not timeout-monitored
$sessionsPaid = Join-Path $work 'sessions-paid.json'
$activePaid = Join-Path $work 'active-paid.json'
$msgPaid = Join-Path $work 'messages-paid'
New-Item -ItemType Directory -Force -Path $msgPaid | Out-Null
[System.IO.File]::WriteAllText($sessionsPaid, '{ "data": [ { "id":"ses_paid", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"hy4-flash", "providerID":"opencode-go" }, "time":{ "created":' + $u1230 + ', "updated":' + $u1230 + ' } } ] }')
[System.IO.File]::WriteAllText($activePaid, '{ "data": { "ses_paid":{ "type":"running" } } }')
[System.IO.File]::WriteAllText((Join-Path $msgPaid 'ses_paid.json'), '{ "data": [ { "id":"m3", "model":{ "id":"hy4-flash", "providerID":"opencode-go" }, "time":{ "created":' + $u1230 + ', "completed":' + $u1230 + ' }, "content":[] } ] }')
$cdPaid = Join-Path $stateDir 'cooldown-paid.json'
$out = & $checkScript -Now $now -CooldownStatePath $cdPaid -SessionsFixturePath $sessionsPaid -ActiveFixturePath $activePaid -MessagesFixtureDir $msgPaid -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-paid.json') -TimeoutMinutes 20 -NoNextSelection 2>&1
$rp = $out | ConvertFrom-Json
Assert 'paid model not timeout-monitored' ($rp.timeouts_detected -eq 0 -and @($rp.cooled_this_check).Count -eq 0)
# already-cooling free model is not re-cooled by timeout
$cdAlready = Join-Path $stateDir 'cooldown-already.json'
[System.IO.File]::WriteAllText($cdAlready, '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"2026-12-17T12:45:00Z","cool_off_until":"2026-12-17T13:30:00Z","source":"test" } } }')
$out = & $checkScript -Now $now -CooldownStatePath $cdAlready -SessionsFixturePath $sessionsTimeout -ActiveFixturePath $activeTimeout -MessagesFixtureDir $msgTimeout -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-already.json') -TimeoutMinutes 20 -NoNextSelection 2>&1
$ra = $out | ConvertFrom-Json
Assert 'already-cooling model not re-cooled by timeout' ($ra.timeouts_detected -eq 0)
Assert 'existing later expiry preserved' ((IsoStr (Get-Content -LiteralPath $cdAlready -Raw | ConvertFrom-Json).models.'opencode-go/free-a'.cool_off_until) -eq '2026-12-17T13:30:00Z')

# --- T843 (#941): automated swap for active 429 subagents (fixture + fake opencode binary) ---
$fakeBin = Join-Path $work 'fake-opencode.ps1'
$fakeCode = @'
$cliArgs = @($args)
$logPath = $env:OPENCODE_FAKE_LOG
if ($logPath) { Add-Content -LiteralPath $logPath -Value ($cliArgs -join ' ') }
if ($cliArgs -contains 'interrupt') { Write-Output '{"interrupted":true}'; return }
if ($cliArgs -contains 'model') { return }
if ($cliArgs -contains 'prompt') { Write-Output '{"data":{"id":"msg_autoswap_test"}}'; return }
Write-Output '{}'
'@
[System.IO.File]::WriteAllText($fakeBin, $fakeCode)

$swapSessions = Join-Path $work 'sessions-swap.json'
$swapActive = Join-Path $work 'active-swap.json'
$swapMsgDir = Join-Path $work 'messages-swap'
New-Item -ItemType Directory -Force -Path $swapMsgDir | Out-Null
[System.IO.File]::WriteAllText($swapSessions, '{ "data": [
  { "id":"ses_swap", "parentID":"ses_parent", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } },
  { "id":"ses_short", "parentID":"ses_parent", "agent":"verifier", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } },
  { "id":"ses_idle_429", "parentID":"ses_parent", "agent":"verifier", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $u1255 + ', "updated":' + $u1258 + ' } }
] }')
[System.IO.File]::WriteAllText($swapActive, '{ "data": { "ses_swap":{ "type":"running" }, "ses_short":{ "type":"running" } } }')
function Write-SwapMsg([string]$Sid, [long]$AtMs, [long]$RetryAfterMs) {
    $json = '{ "data": [ ' +
        '{ "id":"m0", "type":"user", "time":{ "created":' + $u1255 + ' }, "text":"TASK-BRIEF-T843 swap test brief" }, ' +
        '{ "id":"m1", "type":"assistant", "agent":"implementer", "model":{ "id":"free-a", "providerID":"opencode-go" }, "time":{ "created":' + $AtMs + ' }, "retry":{ "attempt":9, "at":' + $AtMs + ', "error":{ "type":"provider.rate-limit", "status":429, "message":"Rate limit exceeded. Please try again later.", "retryAfterMs":' + $RetryAfterMs + ' } } } ' +
        '] }'
    [System.IO.File]::WriteAllText((Join-Path $swapMsgDir "$Sid.json"), $json)
}
Write-SwapMsg 'ses_swap' $u1258 10541000      # active subagent, 429 retry ~2.9h -> swap
Write-SwapMsg 'ses_short' $u1258 30000        # active subagent, 429 retry 30s <= 2min threshold -> no swap
Write-SwapMsg 'ses_idle_429' $u1258 9000000    # NOT active, long 429 -> cooled only, no swap
$fakeLog = Join-Path $work 'fake-opencode.log'
$env:OPENCODE_FAKE_LOG = $fakeLog
$swapState = Join-Path $work 'worker-model-swaps.json'
$swapLease = Join-Path $work 'worker-model-lease.json'
$swapRot = Join-Path $work 'worker-model-rotation.json'
$swapCd = Join-Path $work 'worker-model-cooldown.json'
$out = & $checkScript -Now $now -CooldownStatePath $swapCd -SwapStatePath $swapState -LeaseStatePath $swapLease -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath $swapRot -OpenCodeBin $fakeBin -NoNextSelection 2>&1
Assert 'swap checker exits 0' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE")
$rs = $out | ConvertFrom-Json
Assert 'swap: 3 rate limits detected' ($rs.rate_limits_detected -eq 3) ("got=$($rs.rate_limits_detected)")
Assert 'swap: exactly 1 swap action (active long 429 only)' (@($rs.swaps).Count -eq 1) ("got=$(@($rs.swaps).Count)")
$sw = @($rs.swaps)[0]
Assert 'swap: session is ses_swap' ($sw.session -eq 'ses_swap')
Assert 'swap: from free-a to free-b' ($sw.from_model -eq 'opencode-go/free-a' -and $sw.to_model -eq 'opencode-go/free-b')
Assert 'swap: status swapped, interrupted, redispatched' ($sw.status -eq 'swapped' -and $sw.interrupted -eq $true -and $sw.redispatched -eq $true)
Assert 'swap: short-retry active session not interrupted' (-not (@($rs.swaps | ForEach-Object { $_.session }) -contains 'ses_short'))
Assert 'swap: inactive long-429 session not swapped' (-not (@($rs.swaps | ForEach-Object { $_.session }) -contains 'ses_idle_429'))
Assert 'swap: fake log written' (Test-Path -LiteralPath $fakeLog)
$fakeLines = @(Get-Content -LiteralPath $fakeLog)
Assert 'swap: exactly 3 API calls recorded (interrupt, model, prompt)' ($fakeLines.Count -eq 3) ("got=$($fakeLines.Count): $($fakeLines -join ' || ')")
Assert 'swap: interrupt call recorded' ($fakeLines[0] -match '^api post /api/session/ses_swap/interrupt$')
Assert 'swap: model switch recorded with free-b' ($fakeLines[1] -match '^api post /api/session/ses_swap/model --data ' -and $fakeLines[1] -match '"providerID":"opencode-go"' -and $fakeLines[1] -match '"id":"free-b"')
Assert 'swap: prompt resends brief verbatim with msg_ id' ($fakeLines[2] -match '^api post /api/session/ses_swap/prompt --data ' -and $fakeLines[2] -match 'TASK-BRIEF-T843 swap test brief' -and $fakeLines[2] -match '"id":"msg_autoswap_[0-9a-f]{12}"')
Assert 'swap: swap journal state written' (Test-Path -LiteralPath $swapState)
$swState = Get-Content -LiteralPath $swapState -Raw | ConvertFrom-Json
Assert 'swap: journal records ses_swap swapped to free-b' ($swState.sessions.ses_swap.swaps[0].status -eq 'swapped' -and $swState.sessions.ses_swap.swaps[0].to_model -eq 'opencode-go/free-b' -and $swState.sessions.ses_swap.swaps[0].event_key.Length -gt 0)
Assert 'swap: selector leased the handed-out free-b' ((Test-Path -LiteralPath $swapLease) -and ((Get-Content -LiteralPath $swapLease -Raw | ConvertFrom-Json).leases.'opencode-go/free-b'.model -eq 'opencode-go/free-b'))
Assert 'swap: failed model free-a cooled' ((@($rs.cooled_this_check | ForEach-Object { $_.model })) -contains 'opencode-go/free-a')

# idempotency: same 429 event on next tick is not swapped again (no duplicate API calls/state entries)
$out = & $checkScript -Now $now -CooldownStatePath $swapCd -SwapStatePath $swapState -LeaseStatePath $swapLease -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath $swapRot -OpenCodeBin $fakeBin -NoNextSelection 2>&1
$rs2 = $out | ConvertFrom-Json
Assert 'swap: repeat tick exits 0' ($LASTEXITCODE -eq 0)
Assert 'swap: repeat tick deduped as already_swapped' (@($rs2.swaps).Count -eq 1 -and @($rs2.swaps)[0].status -eq 'already_swapped' -and @($rs2.swaps)[0].interrupted -eq $false)
Assert 'swap: repeat tick makes no new API calls' (@(Get-Content -LiteralPath $fakeLog).Count -eq 3) ("got=$(@(Get-Content -LiteralPath $fakeLog).Count)")
$swState2 = Get-Content -LiteralPath $swapState -Raw | ConvertFrom-Json
Assert 'swap: journal not duplicated on repeat tick' (@($swState2.sessions.ses_swap.swaps).Count -eq 1)

# -NoSwap dry-run: detection + candidate reported, no interrupt/switch/prompt calls, no journal/lease
$dryLog = Join-Path $work 'fake-opencode-dry.log'
$env:OPENCODE_FAKE_LOG = $dryLog
$dryState = Join-Path $work 'worker-model-swaps-dry.json'
$dryCd = Join-Path $work 'worker-model-cooldown-dry.json'
$out = & $checkScript -Now $now -CooldownStatePath $dryCd -SwapStatePath $dryState -LeaseStatePath (Join-Path $work 'lease-dry.json') -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-dry.json') -OpenCodeBin $fakeBin -NoSwap -NoNextSelection 2>&1
Assert 'NoSwap checker exits 0' ($LASTEXITCODE -eq 0)
$rdry = $out | ConvertFrom-Json
Assert 'NoSwap reports dry_run swap candidate' (@($rdry.swaps).Count -eq 1 -and @($rdry.swaps)[0].status -eq 'dry_run' -and @($rdry.swaps)[0].to_model -eq $null -and $rdry.no_swap -eq $true)
Assert 'NoSwap makes no API calls' (-not (Test-Path -LiteralPath $dryLog))
Assert 'NoSwap writes no swap journal' (-not (Test-Path -LiteralPath $dryState))

# fixture mode without explicit -OpenCodeBin is also read-only (safety)
$noBinLog = Join-Path $work 'fake-opencode-nobin.log'
$env:OPENCODE_FAKE_LOG = $noBinLog
$out = & $checkScript -Now $now -CooldownStatePath (Join-Path $work 'cooldown-nobin.json') -SwapStatePath (Join-Path $work 'swaps-nobin.json') -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-nobin.json') -NoNextSelection 2>&1
$rnb = $out | ConvertFrom-Json
Assert 'fixture mode without -OpenCodeBin suppresses swap (dry_run)' ($LASTEXITCODE -eq 0 -and @($rnb.swaps).Count -eq 1 -and @($rnb.swaps)[0].status -eq 'dry_run')
Assert 'fixture mode without -OpenCodeBin writes no journal/log' (-not (Test-Path -LiteralPath (Join-Path $work 'swaps-nobin.json')) -and -not (Test-Path -LiteralPath $noBinLog))

# swap cap enforced: pre-seeded swap count at cap blocks further swaps
$capState = Join-Path $work 'worker-model-swaps-cap.json'
$capJson = '{ "schema_version":"1.0","updated_at":"' + $now + '","sessions":{ "ses_swap":{ "swaps":[ { "at":"' + $now + '","event_key":"older-event","from_model":"opencode-go/free-a","to_model":"opencode-go/free-b","status":"swapped","interrupted":true,"redispatched":true } ] } } }'
[System.IO.File]::WriteAllText($capState, $capJson)
$capLog = Join-Path $work 'fake-opencode-cap.log'
$env:OPENCODE_FAKE_LOG = $capLog
$out = & $checkScript -Now $now -CooldownStatePath (Join-Path $work 'cooldown-cap.json') -SwapStatePath $capState -LeaseStatePath (Join-Path $work 'lease-cap.json') -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-cap.json') -OpenCodeBin $fakeBin -MaxSwapsPerSession 1 -NoNextSelection 2>&1
$rcap = $out | ConvertFrom-Json
Assert 'swap cap: checker exits 0' ($LASTEXITCODE -eq 0)
Assert 'swap cap: candidate capped, not swapped' (@($rcap.swaps).Count -eq 1 -and @($rcap.swaps)[0].status -eq 'capped' -and @($rcap.swaps)[0].to_model -eq $null)
Assert 'swap cap: no API calls when capped' (-not (Test-Path -LiteralPath $capLog))
Assert 'swap cap: journal unchanged when capped' ((Get-Content -LiteralPath $capState -Raw) -eq $capJson)
Assert 'swap cap: note recorded' ((@($rcap.notes) -join ' ') -match 'swap capped')

# default threshold 120000ms: retryAfterMs below threshold does not swap (explicit setting honored)
$thrLog = Join-Path $work 'fake-opencode-thr.log'
$env:OPENCODE_FAKE_LOG = $thrLog
$out = & $checkScript -Now $now -CooldownStatePath (Join-Path $work 'cooldown-thr.json') -SwapStatePath (Join-Path $work 'swaps-thr.json') -LeaseStatePath (Join-Path $work 'lease-thr.json') -SessionsFixturePath $swapSessions -ActiveFixturePath $swapActive -MessagesFixtureDir $swapMsgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'rot-thr.json') -OpenCodeBin $fakeBin -SwapThresholdMs 999999999 -NoNextSelection 2>&1
$rthr = $out | ConvertFrom-Json
Assert 'threshold: raising threshold suppresses swap candidate' ($LASTEXITCODE -eq 0 -and @($rthr.swaps).Count -eq 0 -and -not (Test-Path -LiteralPath $thrLog))

Remove-Item Env:\OPENCODE_FAKE_LOG -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
