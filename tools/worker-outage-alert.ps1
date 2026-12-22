<#
.SYNOPSIS
    Proactive worker-outage alarm and orchestrator wake-up signal (T333, issue #402).

.DESCRIPTION
    Evaluates outage triggers from the periodic worker-health/cooldown check and
    companion read-only state, writes a machine-readable alert to
    orchestration/state/worker-outage-alert.json plus .harness/ evidence, and
    creates/updates a SINGLE deduplicated GitHub issue tagged 'worker-outage' in
    Blueblade11/oc-factory-whip (referencing #398). After 2 consecutive healthy
    checks the alert clears automatically and the issue is closed with a comment.

    Triggers:
      1. >=2 consecutive provider.transport failures across distinct dispatches;
      2. a local worker in the active chain failing its health probe for >=2
         consecutive checks;
      3. selector chain becomes empty (tier=none).

    HTTP 429 / provider.rate-limit is NEVER an outage trigger: rate limits are
    model-level cooldowns handled by worker-rate-limit-check.ps1.

    Safety: never kills processes, never changes model residency, never loads or
    unloads a model, never logs credentials. In -DryRun no `gh` command is run
    and state/evidence are written only to explicitly supplied -StatePath /
    -EvidenceDir paths.

    Dot-source this file to load Get-WorkerOutageAlert (no side effects):
        . tools/worker-outage-alert.ps1
        $alert = Get-WorkerOutageAlert
        if ($alert) { <re-probe providers, re-check selector, re-queue Ready tasks> }
#>
[CmdletBinding()]
param(
    [string]$StatePath = $null,
    [string]$EvidenceDir = $null,
    [string]$CheckSummaryJson = $null,
    [string]$CheckSummaryPath = $null,
    [string]$TransportEventsPath = $null,
    [string]$HealthStatePath = $null,
    [string]$SelectorStatePath = $null,
    [string]$HealthProbeStatus = $null,     # 'healthy' | 'failed' | 'unknown' (test/direct override)
    [switch]$ChainEmpty,                    # explicit tier=none override (tests)
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [int]$LookbackMinutes = 15,
    [switch]$SkipDetection,
    [string]$Now = $null,
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [string]$IssueLabel = 'worker-outage',
    [string]$GhBin = 'gh',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# --- pure helpers (safe to dot-source) ---
function Get-OutageUtcNow {
    param([string]$NowValue)
    if ($NowValue) {
        return [DateTime]::Parse($NowValue, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return [DateTime]::UtcNow
}
function ConvertTo-OutageIso {
    param([DateTime]$Date)
    return $Date.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function ConvertTo-OutageUtcOrNull {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } catch { return $null }
}
function ConvertFrom-OutageEpochMs {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    try {
        $ms = [double]$Value
        if ($ms -le 0) { return $null }
        return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).UtcDateTime
    } catch { return $null }
}
function Get-OutageRepoRoot {
    $root = Split-Path -Parent $PSScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'orchestration'))) {
        # module source layout: <repo>/modules/factory-tools/tools -> <repo>
        $root = Split-Path -Parent (Split-Path -Parent $root)
    }
    return $root
}
function Get-OutageDefaultStatePath {
    return Join-Path (Get-OutageRepoRoot) 'orchestration\state\worker-outage-alert.json'
}
function Get-OutageDefaultEvidenceDir {
    return Join-Path (Get-OutageRepoRoot) '.harness\evidence\worker-outage'
}
function Write-OutageJsonAtomic {
    param([string]$Path, [string]$Json)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $Json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Get-WorkerOutageAlert {
    # Orchestrator-facing surface: dot-source this script and call at the top of
    # the dispatch loop. Returns $null when no alert is active.
    [CmdletBinding()]
    param(
        [string]$StatePath = $null,
        [switch]$AsJson
    )
    if (-not $StatePath) { $StatePath = Get-OutageDefaultStatePath }
    $alert = $null
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $obj = [System.IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
            if ($obj -and $obj.status -eq 'active' -and $obj.alert) {
                $a = $obj.alert
                $issue = $obj.issue
                $alert = [ordered]@{
                    active = $true
                    status = 'active'
                    dedupe_key = [string]$a.dedupe_key
                    raised_at = [string]$a.raised_at
                    updated_at = [string]$a.updated_at
                    trigger_reasons = @($a.trigger_reasons)
                    affected_providers = @($a.affected_providers)
                    last_healthy_probe_at = $a.last_healthy_probe_at
                    evidence_path = $obj.evidence_path
                    issue_number = if ($issue) { $issue.number } else { $null }
                    issue_url = if ($issue) { $issue.url } else { $null }
                    wakeup_directive = 'ACTIVE WORKER OUTAGE: re-probe providers, re-run worker-model-select.ps1, and re-queue stalled Ready tasks via companion retry tooling. Do not wait for owner escalation; never kill processes or change model residency.'
                }
            }
        } catch { return $null }
    }
    if ($AsJson) {
        if ($null -eq $alert) { return '{"active":false,"wakeup_directive":null}' }
        return ($alert | ConvertTo-Json -Depth 10)
    }
    return $alert
}

# Main stage runs only when executed (not dot-sourced).
if ($MyInvocation.InvocationName -eq '.') { return }

$utc = Get-OutageUtcNow $Now
$checkedAt = ConvertTo-OutageIso $utc
$lookbackStart = $utc.AddMinutes(-1 * [Math]::Max(1, $LookbackMinutes))
$stateIsExplicit = ($PSBoundParameters.ContainsKey('StatePath') -and [bool]$StatePath)
$evidenceIsExplicit = ($PSBoundParameters.ContainsKey('EvidenceDir') -and [bool]$EvidenceDir)
if ($DryRun -and (-not $stateIsExplicit -or -not $evidenceIsExplicit)) {
    throw 'DryRun refuses default -StatePath / -EvidenceDir; pass explicit temporary -StatePath and -EvidenceDir'
}
if (-not $StatePath) { $StatePath = Get-OutageDefaultStatePath }
if (-not $EvidenceDir) { $EvidenceDir = Get-OutageDefaultEvidenceDir }
# T333 (#402) corrective fix A: default to the companion health-probe state so
# trigger #2 fires on the unattended 10-minute scheduled check (read-only).
$defaultHealthStatePath = Join-Path (Get-OutageRepoRoot) 'orchestration\state\worker-model-health.json'
if (-not $HealthStatePath) { $HealthStatePath = $defaultHealthStatePath }
$writeState = (-not $DryRun) -or $stateIsExplicit
$writeEvidence = (-not $DryRun) -or $evidenceIsExplicit

$notes = New-Object System.Collections.Generic.List[string]
$plannedGh = New-Object System.Collections.Generic.List[string]

function Get-JsonObject {
    param([string]$Raw, [string]$Label)
    if (-not $Raw -or [string]::IsNullOrWhiteSpace($Raw)) { return $null }
    try { return ($Raw | ConvertFrom-Json) } catch { $notes.Add("$Label unreadable; ignored"); return $null }
}
function Read-JsonFile {
    param([string]$Path, [string]$Label)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) }
    catch { $notes.Add("$Label unreadable; ignored"); return $null }
}
function Add-StringUnique {
    param($List, $Value)
    $v = [string]$Value
    if ($v -and -not ($List -contains $v)) { [void]$List.Add($v) }
}

# --- load persisted state (tolerant; corrupt resets to clean state) ---
$defaultState = [ordered]@{
    schema_version = '1.0'
    updated_at = $checkedAt
    status = 'idle'
    dedupe_key = "worker-outage|$Repo"
    alert = $null
    issue = $null
    evidence_path = $null
    counters = [ordered]@{
        consecutive_transport_failures = 0
        transport_dispatch_ids = @()
        consecutive_failed_health_checks = 0
        consecutive_healthy_checks = 0
        rate_limits_seen = 0
        last_healthy_probe_at = $null
        last_check_at = $null
        last_issue_comment_at = $null
        last_issue_signature = $null
    }
    history = @()
}
$state = $null
if (Test-Path -LiteralPath $StatePath) {
    try {
        $parsed = [System.IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
        if ($parsed -and $parsed.counters) { $state = $parsed }
        else { $notes.Add('outage state missing counters; reset') }
    } catch { $notes.Add('outage state unreadable; reset') }
}
if (-not $state) {
    $state = [pscustomobject]$defaultState
} else {
    # Backfill any missing counter fields using an explicit KEY NAME list.
    # Never enumerate PSObject.Properties on an [ordered] dictionary: under
    # Windows PowerShell 5.1 that yields CLR dictionary properties (Count,
    # Keys, Values, SyncRoot, ...) which pollute persisted state.
    $expectedCounterKeys = @(
        'consecutive_transport_failures',
        'transport_dispatch_ids',
        'consecutive_failed_health_checks',
        'consecutive_healthy_checks',
        'rate_limits_seen',
        'last_healthy_probe_at',
        'last_check_at',
        'last_issue_comment_at',
        'last_issue_signature'
    )
    foreach ($key in $expectedCounterKeys) {
        if (-not ($state.counters.PSObject.Properties[$key])) {
            $state.counters | Add-Member -NotePropertyName $key -NotePropertyValue $defaultState.counters[$key]
        }
    }
    if (-not ($state.PSObject.Properties['history'])) { $state | Add-Member -NotePropertyName 'history' -NotePropertyValue @() }
}

# --- collect check summary / selector tier ---
$summaryObj = $null
if ($CheckSummaryJson) { $summaryObj = Get-JsonObject -Raw $CheckSummaryJson -Label 'check summary' }
elseif ($CheckSummaryPath) { $summaryObj = Read-JsonFile -Path $CheckSummaryPath -Label 'check summary' }
$selectorObj = $null
if ($SelectorStatePath) { $selectorObj = Read-JsonFile -Path $SelectorStatePath -Label 'selector state' }

$chainEmpty = [bool]$ChainEmpty
$tier = $null
if ($summaryObj -and $summaryObj.next_selection) { $tier = [string]$summaryObj.next_selection.tier }
if ($selectorObj -and -not $tier) { $tier = [string]$selectorObj.tier }
if ($tier -eq 'none') { $chainEmpty = $true }

# --- classify events (transport outage vs 429 rate limit) ---
function Test-TransportError {
    param($Err)
    if (-not $Err) { return $false }
    $t = [string]$Err.type
    $s = [string]$Err.status
    $m = [string]$Err.message
    if ($t -match 'rate.?limit' -or $s -eq '429' -or $m -match 'rate.?limit|too many requests|\b429\b') { return $false }
    if ($t -eq 'provider.transport' -or $t -match '^provider\.transport$|ECONNREFUSED|ENOTFOUND|EAI_AGAIN|ECONNRESET|ETIMEDOUT') { return $true }
    if ($s -match '^5\d\d$' -and ($m -match 'ECONNREFUSED|ENOTFOUND|EAI_AGAIN|connect|socket|gateway|unavailable')) { return $true }
    return $false
}
function Test-RateLimitError {
    param($Err)
    if (-not $Err) { return $false }
    $t = [string]$Err.type
    $s = [string]$Err.status
    $m = [string]$Err.message
    return ($t -match 'rate.?limit' -or $s -eq '429' -or $m -match 'rate.?limit|too many requests|\b429\b')
}
function Add-ClassifiedEvent {
    param($List, [string]$Dispatch, [string]$Provider, [string]$At, [string]$Kind)
    if (-not $Dispatch) { $Dispatch = 'unknown-dispatch' }
    if (-not $Provider) { $Provider = 'unknown-provider' }
    [void]$List.Add([ordered]@{
        dispatch_id = $Dispatch
        provider = $Provider
        at = $At
        kind = $Kind
    })
}
function Get-MessageField {
    param($Msg, [string]$Name)
    if ($null -eq $Msg) { return $null }
    $v = $Msg.$Name
    if ($null -ne $v) { return $v }
    if ($Msg.info) { return $Msg.info.$Name }
    return $null
}

$events = New-Object System.Collections.ArrayList
$rateLimitCount = 0

# (a) structured transport event file: {"events":[...]} or [...]
if ($TransportEventsPath) {
    $evObj = Read-JsonFile -Path $TransportEventsPath -Label 'transport events'
    $evList = @()
    if ($evObj -is [array]) { $evList = $evObj }
    elseif ($evObj -and $evObj.events) { $evList = @($evObj.events) }
    elseif ($evObj -and $evObj.failures) { $evList = @($evObj.failures) }
    foreach ($ev in $evList) {
        if (-not $ev) { continue }
        $et = [string]$ev.error_type
        if (-not $et) { $et = [string]$ev.type }
        $errObj = $ev.error
        if (-not $errObj) { $errObj = [pscustomobject]@{ type = $et; status = $ev.status; message = $ev.message } }
        $kind = 'none'
        if (Test-TransportError $errObj) { $kind = 'transport' }
        elseif (Test-RateLimitError $errObj) { $kind = 'rate-limit' }
        if ($kind -eq 'none') { continue }
        if ($kind -eq 'rate-limit') { $rateLimitCount++; continue }
        $at = ConvertTo-OutageUtcOrNull $ev.at
        if (-not $at) { $at = ConvertTo-OutageUtcOrNull $ev.timestamp }
        if (-not $at) { $at = $utc }
        $disp = [string]$ev.dispatch_id
        if (-not $disp) { $disp = [string]$ev.session }
        $prov = [string]$ev.provider
        if (-not $prov -and $ev.model -and $ev.model.providerID) { $prov = [string]$ev.model.providerID }
        Add-ClassifiedEvent -List $events -Dispatch $disp -Provider $prov -At (ConvertTo-OutageIso $at) -Kind 'transport'
    }
}

# (b) session message scan (live OpenCode API or hermetic fixtures), same shape as
#     worker-rate-limit-check.ps1 but classifying provider.transport instead of 429.
if (-not $SkipDetection -and -not $TransportEventsPath) {
    $fixtureMode = [bool]($SessionsFixturePath -or $ActiveFixturePath -or $MessagesFixtureDir)
    try {
        $sessionsResp = $null
        $activeResp = $null
        if ($fixtureMode) {
            $sessionsResp = Read-JsonFile -Path $SessionsFixturePath -Label 'sessions fixture'
            $activeResp = Read-JsonFile -Path $ActiveFixturePath -Label 'active fixture'
        } else {
            $bin = $OpenCodeBin
            if (-not $bin) {
                $cmd = Get-Command opencode -ErrorAction SilentlyContinue
                $bin = if ($cmd) { $cmd.Source } else { Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe' }
            }
            if ($bin -and (Test-Path -LiteralPath $bin)) {
                $sRaw = & $bin api get '/api/session' --param 'limit=100' 2>&1 | Out-String
                $aRaw = & $bin api get '/api/session/active' 2>&1 | Out-String
                if ($sRaw.Trim().StartsWith('{')) { $sessionsResp = $sRaw | ConvertFrom-Json }
                if ($aRaw.Trim().StartsWith('{')) { $activeResp = $aRaw | ConvertFrom-Json }
            }
        }
        $activeIds = @()
        if ($activeResp -and $activeResp.data) {
            foreach ($p in $activeResp.data.PSObject.Properties) { $activeIds += [string]$p.Name }
        }
        if ($sessionsResp -and $sessionsResp.data) {
            foreach ($s in @($sessionsResp.data)) {
                if (-not $s -or -not $s.id -or -not $s.parentID) { continue }
                $sid = [string]$s.id
                $updated = $null
                if ($s.time -and $s.time.updated) { $updated = ConvertFrom-OutageEpochMs $s.time.updated }
                if (-not (($activeIds -contains $sid) -or ($updated -and $updated -ge $lookbackStart))) { continue }
                $msgResp = $null
                if ($fixtureMode) {
                    if (-not $MessagesFixtureDir) { continue }
                    $mf = Join-Path $MessagesFixtureDir "$sid.json"
                    if (-not (Test-Path -LiteralPath $mf)) { continue }
                    $msgResp = [System.IO.File]::ReadAllText($mf) | ConvertFrom-Json
                } else {
                    $mRaw = & $bin api get "/api/session/$sid/message" 2>&1 | Out-String
                    if ($mRaw.Trim().StartsWith('{')) { $msgResp = $mRaw | ConvertFrom-Json }
                }
                if (-not $msgResp -or -not $msgResp.data) { continue }
                foreach ($msg in @($msgResp.data)) {
                    if (-not $msg) { continue }
                    $err = $null; $atMs = $null
                    if ($msg.retry -and $msg.retry.error) { $err = $msg.retry.error; $atMs = $msg.retry.at }
                    elseif ($msg.error) { $err = $msg.error; if ($msg.time -and $msg.time.updated) { $atMs = $msg.time.updated } }
                    if (-not $err) { continue }
                    $isRateLimit = Test-RateLimitError $err
                    $isTransport = Test-TransportError $err
                    if (-not ($isRateLimit -or $isTransport)) { continue }
                    $evtUtc = ConvertFrom-OutageEpochMs $atMs
                    if (-not $evtUtc) { $evtUtc = $utc }
                    if ($evtUtc -lt $lookbackStart) { continue }
                    if ($isRateLimit) { $rateLimitCount++; continue }
                    $prov = 'unknown-provider'
                    if ($msg.model -and $msg.model.providerID) { $prov = [string]$msg.model.providerID }
                    Add-ClassifiedEvent -List $events -Dispatch $sid -Provider $prov -At (ConvertTo-OutageIso $evtUtc) -Kind 'transport'
                }
            }
        }
    } catch {
        $notes.Add("transport session scan failed; ignored: $($_.Exception.Message)")
    }
}

# Rate-limit events from the check summary never trigger an outage.
if ($summaryObj -and $summaryObj.rate_limits_detected) {
    $rateLimitCount += [int]$summaryObj.rate_limits_detected
}

# --- local health probe state (#399 companion read-only input) ---
$healthObj = $null
if ($HealthStatePath) { $healthObj = Read-JsonFile -Path $HealthStatePath -Label 'health state' }
$localFailed = New-Object System.Collections.Generic.List[string]
$healthyProviders = New-Object System.Collections.Generic.List[string]
$lastHealthyProbe = ConvertTo-OutageUtcOrNull $state.counters.last_healthy_probe_at
$healthChecked = $false

if ($HealthProbeStatus -eq 'healthy') {
    $healthChecked = $true
    Add-StringUnique $healthyProviders 'local-health-override'
} elseif ($HealthProbeStatus -eq 'failed') {
    $healthChecked = $true
    Add-StringUnique $localFailed 'local-health-override'
} elseif ($healthObj) {
    $healthChecked = $true
    $entries = @()
    if ($healthObj.providers -is [array]) { $entries = @($healthObj.providers) }
    elseif ($healthObj.providers) {
        foreach ($p in $healthObj.providers.PSObject.Properties) {
            $e = $p.Value
            if (-not $e -or -not $e.PSObject.Properties['provider']) {
                if ($e -is [psobject]) { $e | Add-Member -NotePropertyName 'provider' -NotePropertyValue $p.Name -Force }
            }
            $entries += $e
        }
    } elseif ($healthObj.checks) { $entries = @($healthObj.checks) }

    foreach ($e in $entries) {
        if (-not $e) { continue }
        $prov = [string]$e.provider
        if (-not $prov) { $prov = [string]$e.name }
        $isLocal = ($e.is_local -eq $true) -or ($prov -match '^(llama-local|basalt|local)[/:]')
        $hAt = ConvertTo-OutageUtcOrNull $e.last_healthy_at
        if (-not $hAt) { $hAt = ConvertTo-OutageUtcOrNull $e.last_healthy_probe_at }
        if (-not $hAt) { $hAt = ConvertTo-OutageUtcOrNull $e.last_success_at }
        if ($hAt -and ((-not $lastHealthyProbe) -or $hAt -gt $lastHealthyProbe)) { $lastHealthyProbe = $hAt }

        $ok = $null
        if ($e.PSObject.Properties['healthy']) { $ok = [bool]$e.healthy }
        elseif ($e.PSObject.Properties['ok']) { $ok = [bool]$e.ok }
        elseif ($e.status) {
            $st = [string]$e.status
            if (@('up', 'healthy', 'ok', 'reachable') -contains $st) { $ok = $true }
            elseif (@('down', 'unreachable', 'failed', 'unhealthy', 'error') -contains $st) { $ok = $false }
        }
        $fails = 0
        if ($e.consecutive_failures) { $fails = [int]$e.consecutive_failures }
        if ($null -eq $ok -and $fails -gt 0) { $ok = $false }
        if ($null -eq $ok) { continue }

        if ($ok) { Add-StringUnique $healthyProviders $prov }
        elseif ($isLocal) { Add-StringUnique $localFailed $prov }
    }
}

# --- evaluate triggers ---
$triggers = New-Object System.Collections.Generic.List[string]
$affected = New-Object System.Collections.Generic.List[string]

# (1) consecutive transport failures across distinct dispatches
$distinctDispatches = New-Object System.Collections.Generic.List[string]
foreach ($ev in ($events | Sort-Object { $_.at })) {
    if (-not ($distinctDispatches -contains $ev.dispatch_id)) { [void]$distinctDispatches.Add($ev.dispatch_id) }
    Add-StringUnique $affected $ev.provider
}
$priorTransport = @($state.counters.transport_dispatch_ids)
if ($distinctDispatches.Count -gt 0) {
    $run = New-Object System.Collections.Generic.List[string]
    foreach ($d in $priorTransport) { if ($distinctDispatches -contains $d) { [void]$run.Add($d) } }
    foreach ($d in $distinctDispatches) { if (-not ($run -contains $d)) { [void]$run.Add($d) } }
    $state.counters.consecutive_transport_failures = [int]$run.Count
    $state.counters.transport_dispatch_ids = @($run)
    if ($run.Count -ge 2) { [void]$triggers.Add('transport-failures') }
} else {
    $state.counters.consecutive_transport_failures = 0
    $state.counters.transport_dispatch_ids = @()
}

# (2) local health probe failed >=2 consecutive checks
if ($localFailed.Count -gt 0) {
    $state.counters.consecutive_failed_health_checks = [int]$state.counters.consecutive_failed_health_checks + 1
    foreach ($p in $localFailed) { Add-StringUnique $affected $p }
    if ($state.counters.consecutive_failed_health_checks -ge 2) { [void]$triggers.Add('local-health-probe') }
} else {
    $state.counters.consecutive_failed_health_checks = 0
    if ($healthyProviders.Count -gt 0) {
        # prefer the probe's own last_healthy_at; only fall back to checked time
        # when the health input gives no probe timestamp (e.g. test override)
        if (-not $lastHealthyProbe) { $lastHealthyProbe = $utc }
        foreach ($p in $healthyProviders) { Add-StringUnique $affected $p }
    }
}

# (3) empty selector chain
if ($chainEmpty) {
    [void]$triggers.Add('empty-selector-chain')
    Add-StringUnique $affected 'selector(tier=none)'
}

$state.counters.rate_limits_seen = [int]$state.counters.rate_limits_seen + $rateLimitCount
$state.counters.last_check_at = $checkedAt
if ($lastHealthyProbe) { $state.counters.last_healthy_probe_at = ConvertTo-OutageIso $lastHealthyProbe }

$checkHealthy = ($triggers.Count -eq 0 -and $distinctDispatches.Count -eq 0 -and $localFailed.Count -eq 0)
if ($checkHealthy) {
    $state.counters.consecutive_healthy_checks = [int]$state.counters.consecutive_healthy_checks + 1
} else {
    $state.counters.consecutive_healthy_checks = 0
}

$activeBefore = ($state.status -eq 'active')
$shouldTrigger = ($triggers.Count -gt 0)
$shouldClear = ($activeBefore -and -not $shouldTrigger -and $state.counters.consecutive_healthy_checks -ge 2)

# --- GitHub issue helpers (dry-run never invokes gh) ---
function Invoke-OutageGh {
    param([string[]]$GhArgs, [string]$Action)
    if ($DryRun) {
        [void]$plannedGh.Add("$Action : $Repo")
        return $null
    }
    $out = & $GhBin @GhArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $notes.Add("gh $Action failed (exit=$LASTEXITCODE): $($out.Trim().Substring(0, [Math]::Min(160, $out.Trim().Length)))")
        return $null
    }
    return $out.Trim()
}
function Get-OutageIssueNumber {
    param([string]$Text)
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '/issues/(\d+)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    $m = [regex]::Match($Text, '^\s*(\d+)\s*$')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

function New-OutageIssueBody {
    param($TriggerList, $ProviderList, $LastHealthy, [string]$Evidence, [string]$At, [string]$IssueNumber)
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('## Proactive worker-outage alert (T333 / #402)')
    [void]$lines.Add('')
    [void]$lines.Add('Automated alert from `tools/worker-outage-alert.ps1` (periodic worker-health/cooldown check).')
    [void]$lines.Add('Investigation context: #398 (https://github.com/Blueblade11/oc-factory-whip/issues/398).')
    [void]$lines.Add('')
    [void]$lines.Add("- Raised at (UTC): $At")
    [void]$lines.Add("- Trigger reasons: $($TriggerList -join ', ')")
    [void]$lines.Add("- Affected providers: $(if ($ProviderList.Count -gt 0) { $ProviderList -join ', ' } else { 'unknown' })")
    [void]$lines.Add("- Last healthy probe (UTC): $(if ($LastHealthy) { $LastHealthy } else { 'none recorded' })")
    [void]$lines.Add("- Evidence path: $Evidence")
    [void]$lines.Add("- Deduplicated issue number: $IssueNumber")
    [void]$lines.Add('')
    [void]$lines.Add('**Orchestrator wake-up:** re-probe providers, re-run `tools/worker-model-select.ps1`, and re-queue stalled Ready tasks through companion retry tooling; do not wait for owner escalation. This alert never kills processes, never changes model residency, and never logs credentials.')
    [void]$lines.Add('')
    [void]$lines.Add('Auto-resolves after 2 consecutive healthy checks.')
    return ($lines -join "`n")
}

$dedupeAction = 'none'
$writeEvidenceFile = $null

if ($shouldTrigger) {
    $dedupeKey = "worker-outage|$Repo"
    $existingNumber = $null
    if ($state.issue -and $state.issue.number) { $existingNumber = [int]$state.issue.number }
    if (-not $DryRun -and -not $existingNumber) {
        # dedupe against any pre-existing open worker-outage issue on the repo
        $listOut = Invoke-OutageGh -GhArgs @('issue', 'list', '-R', $Repo, '--label', $IssueLabel, '--state', 'open', '--json', 'number,title', '--limit', '5') -Action 'issue.list'
        if ($listOut) {
            try {
                $listObj = $listOut | ConvertFrom-Json
                foreach ($it in @($listObj)) {
                    if ($it -and $it.number -and ([string]$it.title -match 'worker-outage')) { $existingNumber = [int]$it.number; break }
                }
            } catch { }
        }
    }
    $affectedSorted = @($affected | Sort-Object -Unique)
    $triggersSorted = @($triggers | Sort-Object -Unique)
    $lastHealthyIso = if ($lastHealthyProbe) { ConvertTo-OutageIso $lastHealthyProbe } else { $null }
    $signature = (($triggersSorted -join ',') + '|' + ($affectedSorted -join ','))

    # evidence file (only when triggered or signature changed: no per-check spam)
    $writeEvidenceNow = ($writeEvidence -and (-not $activeBefore -or ($state.counters.last_issue_signature -ne $signature)))
    if ($writeEvidenceNow) {
        $stamp = $utc.ToString('yyyyMMddTHHmmssZ')
        $suffix = if ($activeBefore) { 'update' } else { 'trigger' }
        $writeEvidenceFile = Join-Path $EvidenceDir "$stamp-$suffix.json"
        $state.evidence_path = $writeEvidenceFile
    }
    $evidenceRef = if ($writeEvidenceFile) { $writeEvidenceFile } else { if ($state.evidence_path) { [string]$state.evidence_path } else { 'none' } }
    $raisedAt = if ($activeBefore -and $state.alert) { [string]$state.alert.raised_at } else { $checkedAt }

    if ($existingNumber) {
        $state.issue = [ordered]@{
            number = $existingNumber
            url = "https://github.com/$Repo/issues/$existingNumber"
            state = 'OPEN'
            labels = @($IssueLabel)
        }
        $dedupeAction = 'reused'
        # comment only when trigger/provider signature changes (no spam)
        if ($state.counters.last_issue_signature -ne $signature) {
            $body = New-OutageIssueBody -TriggerList $triggersSorted -ProviderList $affectedSorted -LastHealthy $lastHealthyIso -Evidence $evidenceRef -At $raisedAt -IssueNumber $existingNumber
            [void](Invoke-OutageGh -GhArgs @('issue', 'comment', [string]$existingNumber, '-R', $Repo, '-b', $body) -Action 'issue.comment')
            $state.counters.last_issue_comment_at = $checkedAt
            $state.counters.last_issue_signature = $signature
            $dedupeAction = 'updated-comment'
        }
    } else {
        $body = New-OutageIssueBody -TriggerList $triggersSorted -ProviderList $affectedSorted -LastHealthy $lastHealthyIso -Evidence $evidenceRef -At $raisedAt -IssueNumber 'new'
        $created = Invoke-OutageGh -GhArgs @('issue', 'create', '-R', $Repo, '--title', "[worker-outage] Worker pool outage detected ($($triggersSorted -join ', '))", '--body', $body, '--label', $IssueLabel) -Action 'issue.create'
        $num = Get-OutageIssueNumber $created
        if (-not $num -and $DryRun) { $num = 999001 }
        if ($num) {
            $state.issue = [ordered]@{
                number = $num
                url = "https://github.com/$Repo/issues/$num"
                state = 'OPEN'
                labels = @($IssueLabel)
            }
            $dedupeAction = 'created'
            $state.counters.last_issue_comment_at = $checkedAt
            $state.counters.last_issue_signature = $signature
        } else {
            $notes.Add('outage issue could not be created; alert recorded in state/evidence only')
        }
    }

    $alertObj = [ordered]@{
        dedupe_key = $dedupeKey
        raised_at = $raisedAt
        updated_at = $checkedAt
        trigger_reasons = $triggersSorted
        affected_providers = $affectedSorted
        last_healthy_probe_at = $lastHealthyIso
        consecutive_transport_failures = [int]$state.counters.consecutive_transport_failures
        consecutive_failed_health_checks = [int]$state.counters.consecutive_failed_health_checks
        rate_limits_seen = [int]$state.counters.rate_limits_seen
        issue_number = if ($state.issue) { $state.issue.number } else { $null }
        issue_url = if ($state.issue) { $state.issue.url } else { $null }
        link_to_investigation = 'https://github.com/Blueblade11/oc-factory-whip/issues/398'
        wakeup_directive = 'Re-probe providers, re-run worker-model-select.ps1, and re-queue stalled Ready tasks; do not wait for owner escalation.'
    }
    $state.alert = $alertObj
    $state.status = 'active'
    $state.updated_at = $checkedAt

    if ($writeEvidenceNow) {
        $evidenceObj = [ordered]@{
            event = $suffix
            checked_at = $checkedAt
            dedupe_key = $dedupeKey
            trigger_reasons = $triggersSorted
            affected_providers = $affectedSorted
            last_healthy_probe_at = $lastHealthyIso
            transport_events = @($events)
            rate_limits_seen = [int]$state.counters.rate_limits_seen
            issue = $state.issue
            link_to_investigation = 'https://github.com/Blueblade11/oc-factory-whip/issues/398'
            dry_run = [bool]$DryRun
        }
        Write-OutageJsonAtomic -Path $writeEvidenceFile -Json ($evidenceObj | ConvertTo-Json -Depth 15)
    }
} elseif ($shouldClear) {
    $clearedAlert = $state.alert
    $dedupeAction = 'clear'
    if ($state.issue -and $state.issue.number) {
        $closeBody = "Auto-resolved after 2 consecutive healthy checks (checked_at=$checkedAt, last_healthy_probe_at=$($state.counters.last_healthy_probe_at)). Provider health restored; rate limits remain handled by cooldown state. Evidence: $($state.evidence_path)"
        [void](Invoke-OutageGh -GhArgs @('issue', 'close', [string]$state.issue.number, '-R', $Repo, '-c', $closeBody) -Action 'issue.close')
        $state.issue.state = 'CLOSED'
    }
    $state.status = 'clear'
    $state.updated_at = $checkedAt
    $state.alert = $null
    $state.counters.consecutive_healthy_checks = 0
    $state.counters.consecutive_transport_failures = 0
    $state.counters.transport_dispatch_ids = @()
    $state.counters.consecutive_failed_health_checks = 0
    $state.counters.last_issue_signature = $null

    if ($writeEvidence) {
        $stamp = $utc.ToString('yyyyMMddTHHmmssZ')
        $writeEvidenceFile = Join-Path $EvidenceDir "$stamp-clear.json"
        $evidenceObj = [ordered]@{
            event = 'clear'
            checked_at = $checkedAt
            dedupe_key = "worker-outage|$Repo"
            consecutive_healthy_checks = 2
            last_healthy_probe_at = $state.counters.last_healthy_probe_at
            resolved_alert = $clearedAlert
            issue = $state.issue
            link_to_investigation = 'https://github.com/Blueblade11/oc-factory-whip/issues/398'
            dry_run = [bool]$DryRun
        }
        Write-OutageJsonAtomic -Path $writeEvidenceFile -Json ($evidenceObj | ConvertTo-Json -Depth 15)
        $state.evidence_path = $writeEvidenceFile
    }
} else {
    $state.updated_at = $checkedAt
    $dedupeAction = if ($activeBefore) { 'active-no-change' } else { 'none' }
}

# --- persist state ---
if ($writeState) {
    try { Write-OutageJsonAtomic -Path $StatePath -Json ($state | ConvertTo-Json -Depth 20) }
    catch { $notes.Add("could not persist outage state: $($_.Exception.Message)") }
}

$result = [ordered]@{
    checked_at = $checkedAt
    status = [string]$state.status
    triggered = [bool]$shouldTrigger
    cleared = [bool]$shouldClear
    check_healthy = [bool]$checkHealthy
    triggers = @($triggers)
    affected_providers = @($affected | Sort-Object -Unique)
    transport_failures = @($events)
    rate_limits_seen = $rateLimitCount
    local_health_failed = @($localFailed)
    chain_empty = [bool]$chainEmpty
    consecutive_healthy_checks = [int]$state.counters.consecutive_healthy_checks
    dedupe_action = $dedupeAction
    issue = $state.issue
    evidence_path = $state.evidence_path
    state_path = $StatePath
    health_state_path = $HealthStatePath
    dry_run = [bool]$DryRun
    github_actions_planned = @($plannedGh)
    notes = @($notes)
}
Write-Output ($result | ConvertTo-Json -Depth 20)
exit 0
