<#
.SYNOPSIS
    Unit tests for tools/worker-dispatch-retry.ps1 (T332 / #400).
    Hermetic fixtures only; PS 7 + Windows PowerShell 5.1.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$retryScript = Join-Path $PSScriptRoot 'worker-dispatch-retry.ps1'
# Host identity fixture values come from tests/fixtures/host-adapter.json (T360 / #441).
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$remoteProvider = [string]$hostAdapter.providers.remote
$localProvider = [string]$hostAdapter.providers.localGpu
$localModelFull = [string]$hostAdapter.models.localGpu
$localModelId = ($localModelFull -split '/')[-1]
$freeModel = [string]$hostAdapter.models.remoteFree
$residentProvider = [string]$hostAdapter.providers.resident
$residentModel = [string]$hostAdapter.models.resident
$pass = 0; $fail = 0
function Assert { param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function IsoStr($V) {
    if ($V -is [datetime]) { return ([datetime]$V).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [string]$V
}
function UnixMs([string]$Iso) { return [DateTimeOffset]::Parse($Iso).ToUnixTimeMilliseconds() }
function Read-Json([string]$Path) { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) }
function Write-Json([string]$Path, $Obj) {
    [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
}
function HashOf([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

$work = Join-Path $env:TEMP ('wdr-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# Hermetic configured-provider fixture (T1116/#1099): dispatch-retry invokes
# worker-model-select, which validates candidates against opencode.json.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
[System.IO.File]::WriteAllText($modelCfgFixture, '{"providers":{"opencode-go":{"models":{"free-a":{},"free-b":{},"hy4-flash":{},"deepseek-v4.1-flash":{}}},"basalt":{"models":{"qwen4-local":{}}},"llama-local":{"models":{"qwen3.5-4b":{}}}}}')
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture
# Hermetic home fixture: keep paid-routing guard budget lookups (opencode sqlite DB)
# away from the real user profile.
$prevUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null
$now0 = '2026-12-22T14:00:00Z'
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$infReg = ('{ "schema_version":"1.0","retrieved_at":"' + $now0 + '","max_age_days":7,"entries":[' +
    '{ "model_id":"free-a","provider":"__REMOTE__","eligibility_status":"eligible","last_verified_at":"' + $now0 + '" },' +
    '{ "model_id":"free-b","provider":"__REMOTE__","eligibility_status":"eligible","last_verified_at":"' + $now0 + '" } ] }').Replace('__REMOTE__', $remoteProvider)
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"' + $now0 + '","max_age_days":7,"top_three":[] }')
# Hermetic dispatch-gate verdict fixture for the always-on D-224 guard's budget acquire (T503/T541 pattern)
[System.IO.File]::WriteAllText((Join-Path $work 'gate-go.json'), '{ "verdict":"GO","reason":"hermetic T578 guard budget fixture" }')

function New-HarnessFixture([string]$Name) {
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $tasks = [ordered]@{
        version = 1
        project = $dir
        maxParallel = 5
        createdAt = $now0
        updatedAt = $now0
        tasks = @(
            [ordered]@{ id = 'T501'; title = 'Ready task'; status = 'Ready'; deps = @(); attempts = 0 },
            [ordered]@{ id = 'T502'; title = 'Awaiting verification'; status = 'AwaitingVerification'; deps = @(); attempts = 0 },
            [ordered]@{ id = 'T503'; title = 'Running task'; status = 'InProgress'; deps = @(); attempts = 1 },
            [ordered]@{ id = 'T504'; title = 'Completed task'; status = 'Completed'; deps = @(); attempts = 1 }
        )
    }
    Write-Json (Join-Path $dir 'tasks.json') $tasks
    [System.IO.File]::WriteAllText((Join-Path $dir 'journal.jsonl'), '{"at":"' + $now0 + '","cmd":"init","task":"","detail":"maxParallel=5"}')
    return $dir
}
function Base-Params([string]$Harness, [string]$Now, [string]$Prefix) {
    return @{
        HarnessDir        = $Harness
        Now               = $Now
        RetryStatePath    = (Join-Path $Harness 'dispatch-retry-queue.json')
        HealthStatePath   = (Join-Path $Harness 'worker-model-health.json')
        EvidenceDir       = (Join-Path $Harness 'evidence\dispatch-retry')
        RegistryDir       = $regDir
        CooldownStatePath = (Join-Path $Harness 'worker-model-cooldown.json')
        RotationStatePath = (Join-Path $Harness 'worker-model-rotation.json')
        DuplicateGuardStatePath = (Join-Path $Harness "guard-$Prefix" 'dispatch-inflight.json')
        DuplicateGuardGateVerdictFixture = (Join-Path $work 'gate-go.json')
    }
}

Write-Host 'T332 tests:'

# --- 1. Classification (structured + text) ---
$h1 = New-HarnessFixture 'h1'
$p1 = Base-Params $h1 $now0 'c'
$errObj = '{ "status": 502, "type": "provider.transport", "message": "Bad Gateway from upstream", "providerID": "__LOCAL__" }'.Replace('__LOCAL__', $localProvider)
$r = & $retryScript @p1 -ErrorJson $errObj -Task 'T501' -DryRun 2>&1 | ConvertFrom-Json
Assert 'structured 5xx classified provider.transport' ($r.classifications.'provider.transport' -eq 1) ($r | ConvertTo-Json -Depth 5)
$cases = @(
    @('connect ECONNREFUSED 127.0.0.1:8090', 'provider.transport'),
    @('getaddrinfo ENOTFOUND opencode.ai', 'provider.transport'),
    @('getaddrinfo EAI_AGAIN opencode.ai', 'provider.transport'),
    @('fetch failed: socket hang up', 'provider.transport'),
    @('HTTP 503 Service Unavailable', 'provider.transport'),
    @('Rate limit exceeded (429)', 'provider.rate-limit'),
    @('provider.rate-limit: quota exhausted', 'provider.rate-limit'),
    @('AbortError: The operation was canceled', 'client.abort'),
    @('Request cancelled by client', 'client.abort'),
    @('something unexpected happened', 'unknown')
)
foreach ($case in $cases) {
    $rc = & $retryScript @p1 -FailureText $case[0] -DryRun 2>&1 | ConvertFrom-Json
    Assert ("classify '$($case[0])' -> $($case[1])") ($rc.classifications.($case[1]) -eq 1) ("got=$($rc.classifications | ConvertTo-Json -Compress)")
}

# --- 2. Backoff schedule constants (30s / 2m / 5m / 10m / 15m, cap 15m) ---
$h2 = New-HarnessFixture 'h2'
$p2 = Base-Params $h2 $now0 'b'
$expectedBackoff = @(30, 120, 300, 600, 900)
$clock = [DateTimeOffset]::Parse($now0)
for ($attempt = 1; $attempt -le 5; $attempt++) {
    $nowIso = $clock.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $p2['Now'] = $nowIso
    $null = & $retryScript @p2 -FailureText "T501: connect ECONNREFUSED 127.0.0.1:8090 attempt=$attempt" -DryRun
    $qFile = $p2['RetryStatePath']
    # Inject planned entry into queue (dry run performs no writes), then simulate orchestrator dispatch
    $dry = & $retryScript @p2 -FailureText "T501: connect ECONNREFUSED 127.0.0.1:8090 attempt=$attempt" -DryRun 2>&1 | ConvertFrom-Json
    Assert "dry-run backoff attempt $attempt = $($expectedBackoff[$attempt-1])s" ([int]$dry.actions[0].backoff_seconds -eq $expectedBackoff[$attempt-1]) ("got=$($dry.actions[0].backoff_seconds)")
    $qObj = if (Test-Path -LiteralPath $qFile) { Read-Json $qFile } else { [ordered]@{ schema_version = '1.0'; entries = @() } }
    $entries = New-Object System.Collections.Generic.List[object]
    if ($qObj.entries) { foreach ($e in @($qObj.entries)) { if ($e.task -ne 'T501') { $entries.Add($e) } } }
    $entries.Add([ordered]@{ task = 'T501'; retry_key = "T501|$attempt"; state = 'dispatched'; attempts = $attempt; failures = $attempt; next_retry_at = $nowIso; backoff_seconds = $expectedBackoff[$attempt-1]; failed_provider = $localProvider; classification = 'provider.transport' })
    Write-Json $qFile ([ordered]@{ schema_version = '1.0'; updated_at = $nowIso; max_retries = 5; entries = @($entries.ToArray()) })
    $clock = $clock.AddMinutes(20)
}
$p2['Now'] = $clock.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
$r6 = & $retryScript @p2 -FailureText 'T501: connect ECONNREFUSED 127.0.0.1:8090 attempt=6' -DryRun 2>&1 | ConvertFrom-Json
Assert '6th transport attempt exceeds max retries (exhausted)' ($r6.actions[0].action -eq 'exhausted') ($r6.actions[0] | ConvertTo-Json -Compress)

# --- 3. Failed-provider exclusion + bounded re-queue + audit/evidence + idempotency ---
$h3 = New-HarnessFixture 'h3'
$p3 = Base-Params $h3 $now0 'e'
$econn = 'T501: connect ECONNREFUSED 127.0.0.1:8090'
$r3 = & $retryScript @p3 -FailureText $econn -FailedModel $localModelFull -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
$a3 = @($r3.actions)[0]
Assert 'ECONNREFUSED re-queues Ready task' ($a3.action -eq 'requeued' -and $a3.task -eq 'T501') ($a3 | ConvertTo-Json -Compress)
Assert 'bounded backoff = 30s -> 14:00:30Z' ([int]$a3.backoff_seconds -eq 30 -and (IsoStr $a3.next_retry_at) -eq '2026-12-22T14:00:30Z') ("got=$($a3.backoff_seconds) $($a3.next_retry_at)")
Assert 're-select excludes failed local provider' ($a3.selected_model -notmatch ('^' + [regex]::Escape($localProvider) + '/') -and (@($a3.fallback_chain) -join ',') -notmatch [regex]::Escape($localProvider)) ($a3 | ConvertTo-Json -Compress)
Assert 're-select chose a healthy model' ($a3.selected_model -match ('^' + [regex]::Escape($remoteProvider) + '/|^' + [regex]::Escape($residentProvider) + '/')) ("got=$($a3.selected_model)")
Assert 'circuit state recorded transport failure' ($a3.circuit.consecutive_transport_failures -eq 1 -and $a3.circuit.circuit_open -eq $false) ($a3.circuit | ConvertTo-Json -Compress)
$queue3 = Read-Json $p3['RetryStatePath']
Assert 'queue holds exactly one entry' (@($queue3.entries).Count -eq 1)
$journal3 = @(Get-Content -LiteralPath (Join-Path $h3 'journal.jsonl') -Encoding UTF8)
$jObj3 = $journal3[1] | ConvertFrom-Json
Assert 'journal has one dispatch-retry event line' ($journal3.Count -eq 2 -and $jObj3.cmd -eq 'event' -and $jObj3.detail -match 'type=dispatch-retry')
Assert 'evidence file written' (Test-Path -LiteralPath $a3.evidence)
$evObj = Read-Json $a3.evidence
Assert 'evidence contains classification + selection' ($evObj.decision.classification -eq 'provider.transport' -and $evObj.decision.selected_model -eq $a3.selected_model)

# idempotent repeat of the exact same failure (same in-flight dispatch -> guard refuses duplicate)
$r3b = & $retryScript @p3 -FailureText $econn -FailedModel $localModelFull -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
$queue3b = Read-Json $p3['RetryStatePath']
$journal3b = @(Get-Content -LiteralPath (Join-Path $h3 'journal.jsonl') -Encoding UTF8)
Assert 'repeat failure is idempotent (guard duplicate-refused or already-queued)' (@($r3b.actions)[0].action -in @('duplicate-refused','already-queued'))
Assert 'no duplicate queue entry' (@($queue3b.entries).Count -eq 1)
Assert 'no duplicate journal audit line' ($journal3b.Count -eq 2)

# second distinct failure opens provider circuit (2 consecutive within 5 min)
$p3b = Base-Params $h3 '2026-12-22T14:02:00Z' 'e2'
$r3c = & $retryScript @p3b -FailureText 'T502: connect ECONNREFUSED 127.0.0.1:8090 second' -FailedModel $localModelFull -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
Assert 'AwaitingVerification task re-queued on distinct failure' (@($r3c.actions | Where-Object { $_.task -eq 'T502' -and $_.action -eq 'requeued' }).Count -eq 1)
Assert '2 consecutive transport failures open provider circuit' (@($r3c.actions | Where-Object { $_.circuit -and $_.circuit.circuit_open -eq $true }).Count -eq 1) ($r3c.actions | ConvertTo-Json -Depth 6)
$health3 = Read-Json $p3b['HealthStatePath']
Assert 'health state has local provider circuit_open=true' ($health3.providers.$localProvider.circuit_open -eq $true)
Assert 'health state preserves additive source marker' ($health3.providers.$localProvider.source -eq 'worker-dispatch-retry')

# --- 4. 429 does NOT trigger provider circuit or retry queue ---
$h4 = New-HarnessFixture 'h4'
$p4 = Base-Params $h4 $now0 'rl'
$r4 = & $retryScript @p4 -FailureText 'T501: HTTP 429 rate limit exceeded' -FailedModel ($remoteProvider + '/free-a') -FailedProvider $remoteProvider 2>&1 | ConvertFrom-Json
Assert '429 classified provider.rate-limit' ($r4.classifications.'provider.rate-limit' -eq 1)
Assert '429 creates no transport actions' (@($r4.actions).Count -eq 0)
Assert '429 does NOT create health/circuit state' (-not (Test-Path -LiteralPath $p4['HealthStatePath']))
Assert '429 does NOT create retry queue' (-not (Test-Path -LiteralPath $p4['RetryStatePath']))
Assert '429 leaves journal untouched' ((@(Get-Content -LiteralPath (Join-Path $h4 'journal.jsonl'))).Count -eq 1)
$preCd = (IsoStr $now0)
Assert '429 does not double-cool via this tool' (-not (Test-Path -LiteralPath $p4['CooldownStatePath']))

# --- 5. No duplicate dispatch: InProgress / Completed / active session ---
$h5 = New-HarnessFixture 'h5'
$p5 = Base-Params $h5 $now0 'g'
$r5 = & $retryScript @p5 -FailureText 'T503: ECONNREFUSED', 'T504: ENOTFOUND' -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
Assert 'InProgress task not re-queued' (@($r5.actions | Where-Object { $_.task -eq 'T503' -and $_.reason -eq 'task-not-retryable:InProgress' }).Count -eq 1)
Assert 'Completed task not re-queued' (@($r5.actions | Where-Object { $_.task -eq 'T504' -and $_.reason -eq 'task-not-retryable:Completed' }).Count -eq 1)
Assert 'no queue written for non-retryable tasks' (-not (Test-Path -LiteralPath $p5['RetryStatePath']))

# --- 6. OpenCode session_message fixtures + active session suppression ---
$h6 = New-HarnessFixture 'h6'
$p6 = Base-Params $h6 $now0 's'
$msgDir = Join-Path $work 'messages'
New-Item -ItemType Directory -Force -Path $msgDir | Out-Null
$t0 = UnixMs $now0
$sessionsFixture = Join-Path $work 'sessions.json'
$activeFixture = Join-Path $work 'active.json'
[System.IO.File]::WriteAllText($sessionsFixture, '{"data":[' +
    '{"id":"ses_transport","parentID":"ses_root","agent":"implementer","title":"T501 work","time":{"updated":' + $t0 + '}},' +
    '{"id":"ses_active","parentID":"ses_root","agent":"implementer","title":"T502 work","time":{"updated":' + $t0 + '}},' +
    '{"id":"ses_429","parentID":"ses_root","agent":"verifier","title":"T501 verify","time":{"updated":' + $t0 + '}} ] }')
[System.IO.File]::WriteAllText($activeFixture, '{ "data": { "ses_active": { "type": "running" } } }')
[System.IO.File]::WriteAllText((Join-Path $msgDir 'ses_transport.json'),
    ('{ "data": [ { "id":"m1","role":"user","parts":[{"type":"text","text":"Implement T501"}] }, { "id":"m2","role":"assistant","model":{"id":"__LOCALID__","providerID":"__LOCAL__"},"retry":{"at":' + $t0 + ',"error":{"type":"provider.transport","message":"connect ECONNREFUSED 127.0.0.1:8090"}} } ] }').Replace('__LOCALID__', $localModelId).Replace('__LOCAL__', $localProvider))
[System.IO.File]::WriteAllText((Join-Path $msgDir 'ses_active.json'),
    ('{ "data": [ { "id":"m3","role":"user","parts":[{"type":"text","text":"Verify T502"}] }, { "id":"m4","role":"assistant","model":{"id":"__LOCALID__","providerID":"__LOCAL__"},"retry":{"at":' + $t0 + ',"error":{"type":"provider.transport","message":"connect ECONNREFUSED 127.0.0.1:8090"}} } ] }').Replace('__LOCALID__', $localModelId).Replace('__LOCAL__', $localProvider))
[System.IO.File]::WriteAllText((Join-Path $msgDir 'ses_429.json'),
    ('{ "data": [ { "id":"m5","role":"user","parts":[{"type":"text","text":"Verify T501"}] }, { "id":"m6","role":"assistant","model":{"id":"free-a","providerID":"__REMOTE__"},"retry":{"at":' + $t0 + ',"error":{"type":"provider.rate-limit","status":429,"message":"Rate limit exceeded"}} } ] }').Replace('__REMOTE__', $remoteProvider))
$r6 = & $retryScript @p6 -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir 2>&1 | ConvertFrom-Json
Assert 'session_message ECONNREFUSED re-queues T501' (@($r6.actions | Where-Object { $_.task -eq 'T501' -and $_.action -eq 'requeued' }).Count -eq 1) ($r6.actions | ConvertTo-Json -Depth 6)
Assert 'active session suppresses T502 duplicate dispatch' (@($r6.actions | Where-Object { $_.reason -eq 'session-running' }).Count -eq 1)
Assert 'session 429 stays on existing cooldown path' ($r6.classifications.'provider.rate-limit' -eq 1 -and -not (Test-Path -LiteralPath $p6['CooldownStatePath']))
Assert 'health circuit recorded only for transport provider' ((Read-Json $p6['HealthStatePath']).providers.$localProvider.consecutive_transport_failures -eq 1)

# --- 7. DryRun / Diagnose read-only (zero writes) ---
$h7 = New-HarnessFixture 'h7'
$p7 = Base-Params $h7 $now0 'd'
$secrets = 'T501: connect ECONNREFUSED 127.0.0.1:8090 Authorization=Bearer super-secret-value'
$dr = & $retryScript @p7 -FailureText $secrets -FailedProvider $localProvider -Diagnose 2>&1 | ConvertFrom-Json
Assert 'Diagnose enables dry_run' ($dr.dry_run -eq $true -and $dr.diagnostics -eq $true)
Assert 'Diagnose reports planned re-queue' (@($dr.actions)[0].action -eq 'requeued' -and @($dr.actions)[0].planned -eq $true)
$journalBefore7 = HashOf (Join-Path $h7 'journal.jsonl')
$tasksBefore7 = HashOf (Join-Path $h7 'tasks.json')
$files7 = @($p7['RetryStatePath'], $p7['HealthStatePath'], $p7['EvidenceDir'], $p7['RotationStatePath'], $p7['CooldownStatePath'])
$absent7 = $true
foreach ($f in $files7) { if (Test-Path -LiteralPath $f) { $absent7 = $false } }
Assert 'Diagnose wrote nothing to disk' ($absent7 -and (HashOf (Join-Path $h7 'journal.jsonl')) -eq $journalBefore7 -and (HashOf (Join-Path $h7 'tasks.json')) -eq $tasksBefore7)
Assert 'dry-run output redacts credentials' (($dr | ConvertTo-Json -Depth 10) -notmatch 'super-secret-value')

# --- 8. Secrets never persisted in evidence / health state ---
$h8 = New-HarnessFixture 'h8'
$p8 = Base-Params $h8 $now0 'sec'
$r8 = & $retryScript @p8 -FailureText $secrets -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
$all8 = (Get-Content -LiteralPath $p8['RetryStatePath'] -Raw) + (Get-Content -LiteralPath $p8['HealthStatePath'] -Raw) + (Get-Content -LiteralPath $r8.actions[0].evidence -Raw)
Assert 'no credentials in retry/health/evidence files' ($all8 -notmatch 'super-secret-value')

# --- 9. N3: URL userinfo credential redaction ---
$h9 = New-HarnessFixture 'h9'
$p9 = Base-Params $h9 $now0 'n3'
$urlSecret = 'T501: connect ECONNREFUSED https://alice:topsecret42@127.0.0.1:8090/v1'
$r9 = & $retryScript @p9 -FailureText $urlSecret -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
$persisted9 = (Get-Content -LiteralPath $p9['RetryStatePath'] -Raw) + (Get-Content -LiteralPath $p9['HealthStatePath'] -Raw) + (Get-Content -LiteralPath $r9.actions[0].evidence -Raw)
Assert 'URL userinfo credentials redacted in persisted state/evidence' (($persisted9 -notmatch 'topsecret42') -and ($persisted9 -match '\[REDACTED\]@'))

# --- 10. N4: -ScanJournal with unparseable at falls back to checked_at ---
$h10 = New-HarnessFixture 'h10'
$p10 = Base-Params $h10 $now0 'n4'
[System.IO.File]::WriteAllText((Join-Path $h10 'journal.jsonl'),
    '{"at":"not-a-timestamp","cmd":"event","task":"T501","detail":"type=dispatch-failure error=connect ECONNREFUSED 127.0.0.1:8090"}')
$r10 = & $retryScript @p10 -ScanJournal -DryRun 2>&1 | ConvertFrom-Json
Assert 'ScanJournal bad timestamp falls back to checked_at' (@($r10.actions).Count -eq 1 -and (IsoStr $r10.actions[0].at) -eq $now0) ($r10.actions | ConvertTo-Json -Compress)

# --- 11. N2: empty selector chain is explicitly flagged for escalation ---
$regEmpty = Join-Path $work 'reg-empty'
New-Item -ItemType Directory -Force -Path $regEmpty | Out-Null
[System.IO.File]::WriteAllText((Join-Path $regEmpty 'infinite-quota-registry.json'), '{ "schema_version":"1.0","retrieved_at":"' + $now0 + '","max_age_days":7,"entries":[] }')
[System.IO.File]::WriteAllText((Join-Path $regEmpty 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"' + $now0 + '","max_age_days":7,"top_three":[] }')
$h11 = New-HarnessFixture 'h11'
$p11 = Base-Params $h11 $now0 'n2'
$p11['RegistryDir'] = $regEmpty
$cd11 = Join-Path $work 'cooldown-all.json'
[System.IO.File]::WriteAllText($cd11, ('{ "schema_version":"1.0","models":{' +
    '"__FREE__":{"rate_limited_at":"' + $now0 + '","cool_off_until":"2026-12-22T15:00:00Z","source":"test"},' +
    '"__RESIDENT__":{"rate_limited_at":"' + $now0 + '","cool_off_until":"2026-12-22T15:00:00Z","source":"test"} } }').Replace('__FREE__', $freeModel).Replace('__RESIDENT__', $residentModel))
$p11['CooldownStatePath'] = $cd11
$r11 = & $retryScript @p11 -FailureText 'T501: connect ECONNREFUSED 127.0.0.1:8090' -FailedProvider $localProvider 2>&1 | ConvertFrom-Json
$q11 = Read-Json $p11['RetryStatePath']
Assert 'empty selector chain flagged escalated in decision + queue' ($r11.actions[0].escalated -eq $true -and $r11.actions[0].escalation_reason -eq 'no-healthy-candidate' -and $q11.entries[0].escalated -eq $true) ($r11.actions[0] | ConvertTo-Json -Compress)
Assert 'escalation recorded in journal audit line' ((Get-Content -LiteralPath (Join-Path $h11 'journal.jsonl') -Tail 1) -match 'escalated=True')

# --- 12. D1 concurrency regression: lock covers tasks.json + queue read-modify-write ---
$shellExe = Join-Path $PSHOME $(if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh.exe' } else { 'powershell.exe' })
$invoker = Join-Path $work 'concurrent-invoker.ps1'
$invokerBody = @'
param([string]$ParamPath, [string]$GoPath)
$ErrorActionPreference = 'Stop'
while (-not (Test-Path -LiteralPath $GoPath)) { Start-Sleep -Milliseconds 5 }
$pr = Get-Content -LiteralPath $ParamPath -Raw | ConvertFrom-Json
$ht = @{}
foreach ($x in $pr.PSObject.Properties) { $ht[$x.Name] = $x.Value }
& '__RETRY_SCRIPT__' @ht | Out-Null
'@
[System.IO.File]::WriteAllText($invoker, ($invokerBody -replace '__RETRY_SCRIPT__', $retryScript))

function New-ConcurrencyHarness([string]$Name) {
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $tasks = [ordered]@{ version = 1; project = $dir; maxParallel = 5; createdAt = $now0; updatedAt = $now0; tasks = @(
        [ordered]@{ id = 'T801'; title = 'Ready'; status = 'Ready'; deps = @(); attempts = 0 },
        [ordered]@{ id = 'T802'; title = 'Ready'; status = 'Ready'; deps = @(); attempts = 0 }
    ) }
    Write-Json (Join-Path $dir 'tasks.json') $tasks
    [System.IO.File]::WriteAllText((Join-Path $dir 'journal.jsonl'), '')
    return $dir
}
function Invoke-ConcurrentPair([string]$Round, [string]$TextA, [string]$TextB) {
    $h = New-ConcurrencyHarness $Round
    $pA = Base-Params $h $now0 $Round
    $pB = Base-Params $h $now0 $Round
    $pA['SelectScript'] = $retryScript.Replace('worker-dispatch-retry.ps1', 'worker-model-select.ps1')
    $pB['SelectScript'] = $pA['SelectScript']
    $pA['FailureText'] = @($TextA)
    $pB['FailureText'] = @($TextB)
    $pA['FailedProvider'] = $localProvider
    $pB['FailedProvider'] = $localProvider
    Write-Json (Join-Path $h 'a.json') $pA
    Write-Json (Join-Path $h 'b.json') $pB
    $go = Join-Path $h 'go.flag'
    function Start-RetryChild([string]$ParamFile) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $shellExe
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $invoker + '" "' + $ParamFile + '" "' + $go + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        return [System.Diagnostics.Process]::Start($psi)
    }
    $procA = Start-RetryChild (Join-Path $h 'a.json')
    $procB = Start-RetryChild (Join-Path $h 'b.json')
    [System.IO.File]::WriteAllText($go, 'go')
    $outA = $procA.StandardOutput.ReadToEnd(); $errA = $procA.StandardError.ReadToEnd()
    $outB = $procB.StandardOutput.ReadToEnd(); $errB = $procB.StandardError.ReadToEnd()
    $procA.WaitForExit(); $procB.WaitForExit()
    $q = Read-Json (Join-Path $h 'dispatch-retry-queue.json')
    $ids = @($q.entries | ForEach-Object { [string]$_.task })
    $journal = @(Get-Content -LiteralPath (Join-Path $h 'journal.jsonl') -Encoding UTF8)
    return [pscustomobject]@{
        exitA = $procA.ExitCode; exitB = $procB.ExitCode; errA = $errA; errB = $errB
        ids = $ids; keys = @($q.entries | ForEach-Object { [string]$_.retry_key })
        journal_lines = $journal.Count
        journal_tasks = @($journal | ForEach-Object { ($_ | ConvertFrom-Json).task })
    }
}

$distinctOk = $true
$distinctDetail = ''
for ($round = 1; $round -le 3; $round++) {
    $cr = Invoke-ConcurrentPair "conc-distinct-$round" 'T801: connect ECONNREFUSED 127.0.0.1:8090' 'T802: connect ECONNREFUSED 127.0.0.1:8090'
    $ok = ($cr.exitA -eq 0 -and $cr.exitB -eq 0 -and -not $cr.errA -and -not $cr.errB -and
           $cr.ids.Count -eq 2 -and ($cr.ids -contains 'T801') -and ($cr.ids -contains 'T802') -and
           ($cr.keys | Select-Object -Unique).Count -eq 2 -and $cr.journal_lines -eq 2 -and
           ($cr.journal_tasks -contains 'T801') -and ($cr.journal_tasks -contains 'T802'))
    if (-not $ok) {
        $distinctOk = $false
        $distinctDetail = "round=$round exitA=$($cr.exitA) exitB=$($cr.exitB) queue_entries=$($cr.ids.Count) tasks=$($cr.ids -join ',') journal_lines=$($cr.journal_lines) errA=$($cr.errA) errB=$($cr.errB)"
        break
    }
}
Assert 'D1: concurrent writers enqueue BOTH distinct tasks with consistent journal (3 rounds)' $distinctOk $distinctDetail

$same = Invoke-ConcurrentPair 'conc-same' 'T801: connect ECONNREFUSED 127.0.0.1:8090' 'T801: connect ECONNREFUSED 127.0.0.1:8090'
Assert 'D1: concurrent duplicate failure enqueues exactly one entry' ($same.exitA -eq 0 -and $same.exitB -eq 0 -and $same.ids.Count -eq 1 -and $same.ids[0] -eq 'T801' -and $same.journal_lines -eq 1) ("queue_entries=$($same.ids.Count) journal_lines=$($same.journal_lines)")
Assert 'D1: dry-run still writes nothing under concurrent state' (& $retryScript @p7 -FailureText $urlSecret -FailedProvider $localProvider -DryRun | ConvertFrom-Json | ForEach-Object { $_.dry_run -eq $true }) -and ((HashOf (Join-Path $h7 'journal.jsonl')) -eq $journalBefore7)

$env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
$env:USERPROFILE = $prevUserProfile
Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
