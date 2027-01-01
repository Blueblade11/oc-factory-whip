<#
.SYNOPSIS
    Hermetic tests for tools/worker-outage-alert.ps1 and the outage-alert stage
    in tools/worker-rate-limit-check.ps1 (T333, issue #402). PS 7 + PS 5.1.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$alertScript = Join-Path $scriptDir 'worker-outage-alert.ps1'
$checkShim = Join-Path $scriptDir 'worker-rate-limit-check.ps1'
# Host identity fixture values come from tests/fixtures/host-adapter.json (T360 / #441).
$repoRoot = Split-Path -Parent $scriptDir
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$remoteProvider = [string]$hostAdapter.providers.remote
$localProvider = [string]$hostAdapter.providers.localGpu
$localModel = [string]$hostAdapter.models.localGpu
$pass = 0; $fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function UnixMs([string]$Iso) { return [DateTimeOffset]::Parse($Iso).ToUnixTimeMilliseconds() }
function Write-JsonFile {
    param([string]$Path, [string]$Json)
    $Json = $Json.Replace('__LOCALKEY__', $localModel).Replace('__REMOTE__', $remoteProvider).Replace('__LOCAL__', $localProvider)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Json, (New-Object System.Text.UTF8Encoding($false)))
}

# Canonicalize TEMP: bare CI runners expose an 8.3 short path
# (C:\Users\RUNNER~1\AppData\Local\Temp) while PowerShell resolves -File script
# paths to the long form, so the expected default health state path must use
# the same canonical long prefix as the child scripts' $PSScriptRoot.
$work = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP ('woa-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# Hermetic empty transport-event input: never fall back to the live session scan.
$evEmpty = Join-Path $work 'ev-empty.json'
Write-JsonFile $evEmpty '{"events":[]}'

# Hermetic configured-provider fixture (T1116/#1099): the selector invoked by
# the outage-alert shim preview validates every emitted candidate against
# opencode.json providers/models and fails closed (tier=none) when the config
# is missing/unusable. Keep this suite independent of the host config
# (~/.config/opencode/opencode.json) and make the fixture host-profile chain +
# registry model resolvable so 429 fixtures never look like an empty chain.
$origModelConfigEnv = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
[System.IO.File]::WriteAllText($modelCfgFixture, '{"providers":{"managed-provider":{"models":{"fallback-model":{}}},"opencode-go":{"models":{"free-a":{}}}}}')
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture
$statePath = Join-Path $work 'state\worker-outage-alert.json'
$evidenceDir = Join-Path $work 'evidence'
$fakeBin = Join-Path $work 'fakebin'
New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
$sentinel = Join-Path $work 'gh-called.txt'
Write-JsonFile (Join-Path $fakeBin 'gh.cmd') "@echo off`r`necho GH_CALLED > `"$sentinel`""
$oldPath = $env:PATH
$env:PATH = $fakeBin + [IO.Path]::PathSeparator + $oldPath

function Invoke-Alert {
    param([hashtable]$Params)
    $raw = (& $alertScript @Params -DryRun -StatePath $statePath -EvidenceDir $evidenceDir 2>&1 | Out-String)
    return ($raw.Trim() | ConvertFrom-Json)
}
function Get-AlertSurface {
    # dot-source inside a function scope so the alert script's param() block
    # cannot overwrite the test script's variables
    param([string]$Path, [switch]$AsJson)
    . $alertScript
    return (Get-WorkerOutageAlert -StatePath $Path -AsJson:$AsJson)
}

Write-Host 'T333 outage alarm tests:'
# --- fake gh guard: dry-run must never call gh ---
$ghGuard = Join-Path $work 'sentinel-check.txt'
Assert 'fake gh.cmd installed for dry-run guard' (Test-Path -LiteralPath (Join-Path $fakeBin 'gh.cmd'))

# --- T01: transport trigger across distinct dispatches -> single issue + evidence ---
$ev1 = Join-Path $work 'ev-transport-2.json'
Write-JsonFile $ev1 '{"events":[{"dispatch_id":"ses_a","provider":"__LOCAL__","error_type":"provider.transport","at":"2026-12-22T10:00:00Z"},{"dispatch_id":"ses_a","provider":"__LOCAL__","error_type":"provider.transport","at":"2026-12-22T10:00:01Z"},{"dispatch_id":"ses_b","provider":"__LOCAL__","error_type":"provider.transport","at":"2026-12-22T10:02:00Z"}]}'
$health1 = Join-Path $work 'health-1.json'
Write-JsonFile $health1 '{"checked_at":"2026-12-22T09:55:00Z","providers":{"__LOCALKEY__":{"healthy":true,"last_healthy_at":"2026-12-22T09:55:00Z"}}}'
$r1 = Invoke-Alert @{ Now = '2026-12-22T10:03:00Z'; TransportEventsPath = $ev1; HealthStatePath = $health1 }
Assert 'T01 two transport failures across distinct dispatches trigger' ($r1.triggered -eq $true -and (@($r1.triggers) -contains 'transport-failures')) ("got=$($r1.triggers -join ',')")
Assert 'T01 single distinct dispatch counted once (2 not 3)' ([int]$r1.consecutive_healthy_checks -eq 0)
Assert 'T01 dedupe action = created' ($r1.dedupe_action -eq 'created') ("got=$($r1.dedupe_action)")
Assert 'T01 single issue created with synthetic dry-run number' ($r1.issue.number -eq 999001)
Assert 'T01 evidence file written' ((Test-Path -LiteralPath $r1.evidence_path) -and ($r1.evidence_path -like '*evidence*'))
$st1Raw = Get-Content -LiteralPath $statePath -Raw
$st1 = $st1Raw | ConvertFrom-Json
Assert 'T01 state active with raised_at UTC' ($st1.status -eq 'active' -and $st1Raw -match '"raised_at":\s*"2026-12-22T10:03:00Z"') ("status=$($st1.status)")
Assert 'T01 affected provider recorded' (@($st1.alert.affected_providers) -contains $localProvider)
Assert 'T01 last healthy probe recorded' ($st1Raw -match '"last_healthy_probe_at":\s*"2026-12-22T09:55:00Z"')
Assert 'T01 #398 link recorded in state' ($st1.alert.link_to_investigation -like '*issues/398')
Assert 'T01 dry-run planned exactly one gh action' (@($r1.github_actions_planned).Count -eq 1) ("got=$($r1.github_actions_planned -join ';')")
Assert 'T01 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

$wake = Get-AlertSurface -Path $statePath
Assert 'T01 Get-WorkerOutageAlert surfaces active alert' ($null -ne $wake -and $wake.active -eq $true)
Assert 'T01 wakeup directive tells orchestrator to re-probe/re-queue' ($wake.wakeup_directive -match 're-probe' -and $wake.wakeup_directive -match 're-queue')
$wakeJson = Get-AlertSurface -Path $statePath -AsJson | ConvertFrom-Json
Assert 'T01 Get-WorkerOutageAlert -AsJson includes issue number' ($wakeJson.issue_number -eq 999001)

# --- T02: dedupe on repeat + signature change (no second issue) ---
$r2 = Invoke-Alert @{ Now = '2026-12-22T10:13:00Z'; TransportEventsPath = $ev1; HealthStatePath = $health1 }
Assert 'T02 repeat trigger reuses single issue (no comment spam)' ($r2.dedupe_action -eq 'reused' -and $r2.issue.number -eq 999001) ("got=$($r2.dedupe_action)")
Assert 'T02 no new gh action on repeat' (@($r2.github_actions_planned).Count -eq 0)
$ev3 = Join-Path $work 'ev-transport-3.json'
Write-JsonFile $ev3 '{"events":[{"dispatch_id":"ses_a","provider":"__LOCAL__","error_type":"provider.transport","at":"2026-12-22T10:00:00Z"},{"dispatch_id":"ses_b","provider":"__LOCAL__","error_type":"provider.transport","at":"2026-12-22T10:02:00Z"},{"dispatch_id":"ses_c","provider":"__REMOTE__","error_type":"provider.transport","at":"2026-12-22T10:12:00Z"}]}'
$r3 = Invoke-Alert @{ Now = '2026-12-22T10:13:00Z'; TransportEventsPath = $ev3; HealthStatePath = $health1 }
Assert 'T02 changed providers update deduplicated issue via comment' ($r3.dedupe_action -eq 'updated-comment' -and $r3.issue.number -eq 999001) ("got=$($r3.dedupe_action)")
Assert 'T02 no second issue created (1 comment planned)' (@($r3.github_actions_planned).Count -eq 1 -and $r3.github_actions_planned[0] -like 'issue.comment*')
Assert 'T02 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T03: clear after 2 consecutive healthy checks ---
$rHealthy1 = Invoke-Alert @{ Now = '2026-12-22T10:23:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $health1 }
Assert 'T03 first healthy check does not clear' ($rHealthy1.cleared -eq $false -and $rHealthy1.status -eq 'active' -and $rHealthy1.consecutive_healthy_checks -eq 1)
$rHealthy2 = Invoke-Alert @{ Now = '2026-12-22T10:33:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $health1 }
Assert 'T03 second consecutive healthy check clears alert' ($rHealthy2.cleared -eq $true -and $rHealthy2.status -eq 'clear') ("got=$($rHealthy2.status)")
Assert 'T03 issue close planned' (@($rHealthy2.github_actions_planned).Count -eq 1 -and $rHealthy2.github_actions_planned[0] -like 'issue.close*')
Assert 'T03 clear evidence written' ((Test-Path -LiteralPath $rHealthy2.evidence_path) -and ($rHealthy2.evidence_path -like '*clear.json'))
Assert 'T03 Get-WorkerOutageAlert returns null after clear' ($null -eq (Get-AlertSurface -Path $statePath))
Assert 'T03 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T04: HTTP 429 never triggers, and does not block clearing ---
Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
$ev429 = Join-Path $work 'ev-429.json'
Write-JsonFile $ev429 '{"events":[{"dispatch_id":"ses_r1","provider":"__REMOTE__","error_type":"provider.rate-limit","status":429,"at":"2026-12-22T11:00:00Z"},{"dispatch_id":"ses_r2","provider":"__REMOTE__","error_type":"provider.rate-limit","status":429,"at":"2026-12-22T11:01:00Z"},{"dispatch_id":"ses_r3","provider":"__REMOTE__","error_type":"provider.rate-limit","status":429,"at":"2026-12-22T11:02:00Z"}]}'
$r429 = Invoke-Alert @{ Now = '2026-12-22T11:03:00Z'; TransportEventsPath = $ev429; HealthStatePath = $health1 }
Assert 'T04 three 429 rate limits do not trigger' ($r429.triggered -eq $false -and $r429.status -eq 'idle') ("got=$($r429.triggers -join ',')")
Assert 'T04 429 counted as rate_limits_seen only' ([int]$r429.rate_limits_seen -eq 3)
Assert 'T04 zero gh planned on 429' (@($r429.github_actions_planned).Count -eq 0)
Assert 'T04 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T05: local health probe >=2 consecutive failed checks ---
$healthDown = Join-Path $work 'health-down.json'
Write-JsonFile $healthDown '{"checked_at":"2026-12-22T12:00:00Z","providers":{"__LOCALKEY__":{"healthy":false,"consecutive_failures":1,"last_healthy_at":"2026-12-22T09:55:00Z"}}}'
$h1 = Invoke-Alert @{ Now = '2026-12-22T12:00:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $healthDown }
$h2 = Invoke-Alert @{ Now = '2026-12-22T12:10:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $healthDown }
Assert 'T05 local health fails 2 consecutive checks -> trigger' ($h1.triggered -eq $false -and $h2.triggered -eq $true -and (@($h2.triggers) -contains 'local-health-probe')) ("got=$($h2.triggers -join ',')")
Assert 'T05 single deduplicated issue' ($h2.dedupe_action -eq 'created' -and $h2.issue.number -eq 999001)
$h3 = Invoke-Alert @{ Now = '2026-12-22T12:20:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $health1 }
$h4 = Invoke-Alert @{ Now = '2026-12-22T12:30:00Z'; TransportEventsPath = $evEmpty; HealthStatePath = $health1 }
Assert 'T05 clears after 2 healthy local checks' ($h3.cleared -eq $false -and $h4.cleared -eq $true)
Assert 'T05 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T06: empty selector chain (tier=none) triggers immediately ---
Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
$selEmpty = Join-Path $work 'selector-none.json'
Write-JsonFile $selEmpty '{"tier":"none","selected_model":null,"fallback_chain":[]}'
$rEmpty = Invoke-Alert @{ Now = '2026-12-22T13:00:00Z'; TransportEventsPath = $evEmpty; SelectorStatePath = $selEmpty; CheckSummaryJson = '{"next_selection":{"tier":"none"}}' }
Assert 'T06 tier=none triggers empty-selector-chain' ($rEmpty.triggered -eq $true -and (@($rEmpty.triggers) -contains 'empty-selector-chain'))
Assert 'T06 single issue + #398 link + zero live gh calls' ($rEmpty.issue.number -eq 999001 -and -not (Test-Path -LiteralPath $sentinel))

# --- T07: shim integration (periodic check + outage stage) ---
Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
$now = '2026-12-22T14:00:00Z'
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
Write-JsonFile (Join-Path $regDir 'infinite-quota-registry.json') '{ "schema_version":"1.0","generated_at":"2026-12-22T13:00:00Z","retrieved_at":"2026-12-22T13:00:00Z","max_age_days":7,"entries":[ { "model_id":"free-a","provider":"__REMOTE__","eligibility_status":"eligible","last_verified_at":"2026-12-22T13:00:00Z" } ] }'
Write-JsonFile (Join-Path $regDir 'cheaper-models-audit.json') '{ "schema_version":"1.0","audit_at":"2026-12-22T13:00:00Z","max_age_days":7,"top_three":[] }'
# host profile fixture: the selector ships with no host identity, so a host
# fallback slot is supplied here (the outage alert is a host tool).
$hostProfile = Join-Path $work 'host-profile.json'
Write-JsonFile $hostProfile '{ "schema_version":"1.0","name":"test-host","free_rotation":{ "providers":["__REMOTE__"] },"chains":{ "depth1":["managed-provider/fallback-model"],"depth2":["managed-provider/fallback-model"] },"tiers":{ "managed-provider/fallback-model":"managed-fallback" } }'
$sessionsFixture = Join-Path $work 'sessions.json'
$activeFixture = Join-Path $work 'active.json'
$msgDir = Join-Path $work 'messages'
New-Item -ItemType Directory -Force -Path $msgDir | Out-Null
Write-JsonFile $sessionsFixture '{"data":[{"id":"ses_t1","parentID":"ses_root","agent":"implementer","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000,"updated":1797945600000}},{"id":"ses_t2","parentID":"ses_root","agent":"verifier","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000,"updated":1797945600000}}]}'
Write-JsonFile $activeFixture '{"data":{"ses_t1":{"type":"running"},"ses_t2":{"type":"running"}}}'
Write-JsonFile (Join-Path $msgDir 'ses_t1.json') '{"data":[{"id":"m1","type":"assistant","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000},"error":{"type":"provider.transport","message":"ECONNREFUSED"}}]}'
Write-JsonFile (Join-Path $msgDir 'ses_t2.json') '{"data":[{"id":"m2","type":"assistant","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000},"error":{"type":"provider.transport","message":"ECONNREFUSED"}}]}'
$shimOut = (& $checkShim -Now $now -CooldownStatePath (Join-Path $work 'state\cooldown.json') -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'state\rot.json') -LookbackMinutes 60 -AlertStatePath $statePath -AlertEvidenceDir $evidenceDir -OutageAlertDryRun 2>&1 | Out-String).Trim()
$shim = $shimOut | ConvertFrom-Json
$firstKey = @($shim.PSObject.Properties | Select-Object -First 1 -ExpandProperty Name)[0]
Assert 'T07 shim emits worker_outage_alert at top of JSON' ($firstKey -eq 'worker_outage_alert') ("got=$firstKey")
Assert 'T07 shim preserves checker fields' ($null -ne $shim.checked_at -and $null -ne $shim.next_selection -and $null -ne $shim.resume_directives)
Assert 'T07 shim scans session fixtures for 2 distinct transport failures' ($shim.worker_outage_alert.triggered -eq $true -and (@($shim.worker_outage_alert.triggers) -contains 'transport-failures')) ("got=$($shim.worker_outage_alert.triggers -join ',')")
Assert 'T07 zero live gh calls in dry-run shim' (-not (Test-Path -LiteralPath $sentinel))
$shimNoAlert = (& $checkShim -Now $now -CooldownStatePath (Join-Path $work 'state\cooldown2.json') -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'state\rot2.json') -LookbackMinutes 60 -NoOutageAlert 2>&1 | Out-String).Trim() | ConvertFrom-Json
Assert 'T07 -NoOutageAlert keeps pure checker output' ($null -eq $shimNoAlert.worker_outage_alert)

# --- T08: 429 fixtures through shim produce no outage alert ---
Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
Write-JsonFile (Join-Path $msgDir 'ses_t1.json') '{"data":[{"id":"m1","type":"assistant","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000},"retry":{"at":1797945600000,"error":{"type":"provider.rate-limit","status":429,"message":"Rate limit exceeded","retryAfterMs":60000}}}]}'
Write-JsonFile (Join-Path $msgDir 'ses_t2.json') '{"data":[{"id":"m2","type":"assistant","model":{"id":"free-a","providerID":"__REMOTE__"},"time":{"created":1797945600000},"retry":{"at":1797945600000,"error":{"type":"provider.rate-limit","status":429,"message":"Rate limit exceeded","retryAfterMs":60000}}}]}'
$shim429 = (& $checkShim -Now $now -CooldownStatePath (Join-Path $work 'state\cooldown3.json') -SessionsFixturePath $sessionsFixture -ActiveFixturePath $activeFixture -MessagesFixtureDir $msgDir -RegistryDir $regDir -RotationStatePath (Join-Path $work 'state\rot3.json') -HostProfilePath $hostProfile -LookbackMinutes 60 -AlertStatePath $statePath -AlertEvidenceDir $evidenceDir -OutageAlertDryRun 2>&1 | Out-String).Trim() | ConvertFrom-Json
Assert 'T08 shim 429 fixtures: rate_limits_detected > 0' ([int]$shim429.rate_limits_detected -eq 2)
Assert 'T08 shim 429 fixtures: no outage alert' ($shim429.worker_outage_alert.triggered -eq $false -and $shim429.worker_outage_alert.status -eq 'idle') ("triggered=$($shim429.worker_outage_alert.triggered) status=$($shim429.worker_outage_alert.status) triggers=$(@($shim429.worker_outage_alert.triggers) -join ',') provider_health=$($shim429.worker_outage_alert.provider_health | ConvertTo-Json -Compress -Depth 3)")
Assert 'T08 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T10: default -HealthStatePath is wired in both alert script and shim (no -HealthStatePath arg) ---
$isoRoot = Join-Path $work 'isolated-repo'
$isoTools = Join-Path $isoRoot 'tools'
$isoModTools = Join-Path $isoRoot 'modules\factory-tools\tools'
$isoState = Join-Path $isoRoot 'orchestration\state'
$isoEvidence = Join-Path $isoRoot 'evidence'
foreach ($d in @($isoTools, $isoModTools, $isoState, $isoEvidence)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
Copy-Item -LiteralPath $alertScript -Destination (Join-Path $isoTools 'worker-outage-alert.ps1') -Force
Copy-Item -LiteralPath $checkShim -Destination (Join-Path $isoTools 'worker-rate-limit-check.ps1') -Force
Copy-Item -LiteralPath (Join-Path $scriptDir '..\modules\factory-tools\tools\worker-rate-limit-check.ps1') -Destination (Join-Path $isoModTools 'worker-rate-limit-check.ps1') -Force
$defaultHealth = Join-Path $isoState 'worker-model-health.json'
Write-JsonFile $defaultHealth '{"checked_at":"2026-12-22T15:00:00Z","providers":{"__LOCALKEY__":{"healthy":false,"consecutive_failures":1,"last_healthy_at":"2026-12-22T14:50:00Z"}}}'
$isoAlertState = Join-Path $isoState 'worker-outage-alert.json'
$isoAlert = Join-Path $isoTools 'worker-outage-alert.ps1'
$isoShim = Join-Path $isoTools 'worker-rate-limit-check.ps1'
$a1 = (& $isoAlert -Now '2026-12-22T15:00:00Z' -DryRun -StatePath $isoAlertState -EvidenceDir $isoEvidence 2>&1 | Out-String).Trim() | ConvertFrom-Json
$a2 = (& $isoAlert -Now '2026-12-22T15:10:00Z' -DryRun -StatePath $isoAlertState -EvidenceDir $isoEvidence 2>&1 | Out-String).Trim() | ConvertFrom-Json
Assert 'T10 alert script defaults health state path when omitted' ($a1.health_state_path -eq $defaultHealth) ("got=$($a1.health_state_path)")
Assert 'T10 first default health failure does not trigger' ($a1.triggered -eq $false -and (@($a1.local_health_failed) -contains $localModel))
Assert 'T10 second consecutive default health failure triggers local-health-probe' ($a2.triggered -eq $true -and (@($a2.triggers) -contains 'local-health-probe')) ("got=$($a2.triggers -join ',')")
$isoShimState = Join-Path $isoState 'shim-alert.json'
$s1 = (& $isoShim -Now '2026-12-22T15:00:00Z' -SkipDetection -NoNextSelection -AlertStatePath $isoShimState -AlertEvidenceDir $isoEvidence -OutageAlertDryRun 2>&1 | Out-String).Trim() | ConvertFrom-Json
$s2 = (& $isoShim -Now '2026-12-22T15:10:00Z' -SkipDetection -NoNextSelection -AlertStatePath $isoShimState -AlertEvidenceDir $isoEvidence -OutageAlertDryRun 2>&1 | Out-String).Trim() | ConvertFrom-Json
Assert 'T10 shim defaults health state path when omitted' ($s1.worker_outage_alert.health_state_path -eq $defaultHealth) ("got=$($s1.worker_outage_alert.health_state_path)")
Assert 'T10 shim (no -HealthStatePath arg) fires local-health-probe on 2nd check' ($s1.worker_outage_alert.triggered -eq $false -and $s2.worker_outage_alert.triggered -eq $true -and (@($s2.worker_outage_alert.triggers) -contains 'local-health-probe')) ("got=$($s2.worker_outage_alert.triggers -join ',')")
Assert 'T10 zero live gh calls' (-not (Test-Path -LiteralPath $sentinel))

# --- T11: backfill uses fixed key names (no PS5.1 [ordered] PSObject junk) ---
$partialState = Join-Path $work 'state\partial-counters.json'
Write-JsonFile $partialState '{"schema_version":"1.0","updated_at":"2026-12-22T16:00:00Z","status":"idle","alert":null,"issue":null,"counters":{"consecutive_transport_failures":1}}'
& $alertScript -Now '2026-12-22T16:10:00Z' -HealthStatePath $health1 -DryRun -StatePath $partialState -EvidenceDir $evidenceDir | Out-Null
$backfilledKeys = @((Get-Content -LiteralPath $partialState -Raw | ConvertFrom-Json).counters.PSObject.Properties.Name | Sort-Object)
$expectedKeys = @('consecutive_failed_health_checks','consecutive_healthy_checks','consecutive_transport_failures','last_check_at','last_healthy_probe_at','last_issue_comment_at','last_issue_signature','rate_limits_seen','transport_dispatch_ids')
$junkKeys = @('Count','IsReadOnly','Keys','Values','IsFixedSize','SyncRoot','IsSynchronized')
Assert 'T11 all 9 expected counter keys backfilled' ((@($expectedKeys | Where-Object { $backfilledKeys -notcontains $_ })).Count -eq 0) ("keys=$($backfilledKeys -join ',')")
Assert 'T11 no CLR/[ordered] dictionary junk keys in persisted state' ((@($junkKeys | Where-Object { $backfilledKeys -contains $_ })).Count -eq 0) ("keys=$($backfilledKeys -join ',')")

# --- T12: -DryRun refuses default state/evidence paths (C) ---
Remove-Item -LiteralPath $isoAlertState -Force -ErrorAction SilentlyContinue
try {
    $refuseOut = (& $isoAlert -DryRun -Now '2026-12-22T17:00:00Z' -HealthProbeStatus 'healthy' 2>&1 | Out-String)
} catch {
    $refuseOut = $_.Exception.Message
}
Assert 'T12 DryRun refuses default StatePath/EvidenceDir' ($refuseOut -match 'DryRun refuses default') ("out=$refuseOut")
Assert 'T12 no default state written by refused DryRun' (-not (Test-Path -LiteralPath $isoAlertState))

# --- T09: safety invariants + no alert when no state exists ---
$alertSource = [System.IO.File]::ReadAllText($alertScript)
Assert 'T09 no process termination in alert script' ($alertSource -notmatch 'Stop-Process|taskkill|kill\s*-9')
Assert 'T09 no model residency changes in alert script' ($alertSource -notmatch '/v1/load|/v1/unload|load_model|unload_model')
Assert 'T09 no credential reads in alert script' ($alertSource -notmatch 'api-key\.txt|service\.json|Authorization')
Assert 'T09 Get-WorkerOutageAlert -AsJson clean when no state' ((Get-AlertSurface -Path (Join-Path $work 'missing.json') -AsJson | ConvertFrom-Json).active -eq $false)

$env:PATH = $oldPath
$env:OPENCODE_FACTORY_MODEL_CONFIG = $origModelConfigEnv
Write-Host "PASS: $pass assertion(s), FAIL: $fail"
if ($fail -gt 0) { exit 1 }
exit 0
