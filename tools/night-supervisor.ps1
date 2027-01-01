#Requires -Version 7.0
<#
.SYNOPSIS
    Start a night-supervisor (Nathan) shift with one command (T1151 / #1284).

.DESCRIPTION
    Creates the `supervisor` session on the orchestrator model (agent id
    `supervisor`, host-profile model pin) and registers the three shift
    automations against the running OpenCode background service:

      1. factory-watchdog (zero-token, 10 min)  - shell cron `*/10 * * * *`
         running <project>\tools\factory-watchdog.ps1 (deterministic, 0 tokens);
      2. factory supervisor tick (30 min)       - prompt cron `*/30 * * * *`
         targeting the supervisor session (act only on watchdog alerts);
      3. factory supervisor morning report      - prompt `at` the end time,
         targeting the supervisor session (append the morning report + summary).

    Mechanism: the OpenCode v2.7 CLI's `opencode api` subcommand (the CLI
    handles background-service auth) against the local background service:
      GET  /api/experimental/automation        (idempotency / live-shift check)
      POST /api/session                        (create the supervisor session)
      POST /api/experimental/automation        (register each automation)
    Exact payloads are documented in docs/workflow/night-supervisor.md and can
    be replayed by hand with `opencode api POST <path> --data '<json>'`.

    Window: -Hours (default 8) from start, or -UntilLocal HH:mm (local wall
    clock; a time already passed means the next day). All shift automations
    expire at the end time.

    Idempotent: re-running reports the live shift (matching active automations
    by name) and creates nothing; a partial shift is repaired by creating only
    the missing automations. -DryRun prints the live state and the exact
    planned payloads without calling any mutating endpoint.

    Exit codes: 0 = shift live/no-op/dry-run ok, 1 = runtime failure,
    2 = usage error.
#>
[CmdletBinding()]
param(
    [int]$Hours = 8,
    [string]$UntilLocal = '',
    [switch]$DryRun,
    [string]$Project = '',
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [string]$OpenCodeCommand = 'opencode',
    [string]$OrchestratorSession = '',
    [string]$Model = '',
    [string]$ConfigPath = '',
    [string]$StatePath = '',
    [string]$NowUtc = ''
)

$ErrorActionPreference = 'Stop'

function Fail-Usage {
    param([string]$Message)
    Write-Host "night-supervisor: ERROR: $Message"
    exit 2
}

if (-not [string]::IsNullOrWhiteSpace($UntilLocal) -and $PSBoundParameters.ContainsKey('Hours')) {
    Fail-Usage '-Hours and -UntilLocal are mutually exclusive (pass one end-time selector).'
}
if ($Hours -lt 1 -or $Hours -gt 24) {
    Fail-Usage "-Hours must be between 1 and 24 (got $Hours)."
}

if ([string]::IsNullOrWhiteSpace($Project)) { $Project = Split-Path -Parent $PSScriptRoot }
if (-not (Test-Path -LiteralPath $Project -PathType Container)) { Fail-Usage "project directory not found: $Project" }
$Project = (Resolve-Path -LiteralPath $Project).Path

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path (Join-Path $env:USERPROFILE '.config\opencode') 'opencode.json'
}
if ([string]::IsNullOrWhiteSpace($StatePath)) {
    $StatePath = Join-Path $Project '.harness\night-supervisor.json'
}
if ([string]::IsNullOrWhiteSpace($OrchestratorSession) -and $env:OPENCODE_SESSION_ID) {
    $OrchestratorSession = [string]$env:OPENCODE_SESSION_ID
}

# --- resolve start/end instants (UTC) ---
$now = (Get-Date).ToUniversalTime()
if (-not [string]::IsNullOrWhiteSpace($NowUtc)) {
    try {
        $now = [datetime]::Parse($NowUtc, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)).ToUniversalTime()
    }
    catch { Fail-Usage "invalid -NowUtc '$NowUtc' (expected ISO instant, e.g. 2026-12-31T22:00:00Z)" }
}
if (-not [string]::IsNullOrWhiteSpace($UntilLocal)) {
    $parsedClock = [datetime]::MinValue
    $okClock = [datetime]::TryParseExact($UntilLocal, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsedClock)
    if (-not $okClock) { Fail-Usage "invalid -UntilLocal '$UntilLocal' (expected local wall-clock HH:mm)" }
    $nowLocal = $now.ToLocalTime()
    $localEnd = $nowLocal.Date.Add($parsedClock.TimeOfDay)
    if ($localEnd -le $nowLocal) { $localEnd = $localEnd.AddDays(1) }
    $end = $localEnd.ToUniversalTime()
}
else {
    $end = $now.AddHours($Hours)
}
$inv = [Globalization.CultureInfo]::InvariantCulture
$endIso = $end.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)

# --- resolve the orchestrator model pin (host config -> Model.Ref) ---
$modelString = $Model
$modelVariant = ''
if ([string]::IsNullOrWhiteSpace($modelString)) {
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try {
            $cfgDoc = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
            $orch = $null
            if ($cfgDoc.PSObject.Properties['agents'] -and $cfgDoc.agents -and $cfgDoc.agents.PSObject.Properties['orchestrator']) { $orch = $cfgDoc.agents.orchestrator }
            if ($orch -and $orch.PSObject.Properties['model'] -and $orch.model) {
                $modelString = [string]$orch.model
                if ($orch.PSObject.Properties['variant'] -and $orch.variant) { $modelVariant = [string]$orch.variant }
            }
            elseif ($cfgDoc.PSObject.Properties['model'] -and $cfgDoc.model) {
                $modelString = [string]$cfgDoc.model
            }
        }
        catch { Write-Host "night-supervisor: warning: could not read config '$ConfigPath': $($_.Exception.Message)" }
    }
}
$modelRef = $null
if (-not [string]::IsNullOrWhiteSpace($modelString)) {
    if ($modelString -match '^(.*)#([A-Za-z0-9._-]+)$') {
        $modelString = $Matches[1]
        if ([string]::IsNullOrWhiteSpace($modelVariant)) { $modelVariant = $Matches[2] }
    }
    $slash = $modelString.IndexOf('/')
    if ($slash -lt 1 -or $slash -ge ($modelString.Length - 1)) { Fail-Usage "model '$modelString' must be '<providerID>/<modelID>' (or omit -Model to read agents.orchestrator.model from the host config)." }
    $modelRef = [ordered]@{
        id         = $modelString.Substring($slash + 1)
        providerID = $modelString.Substring(0, $slash)
    }
    if (-not [string]::IsNullOrWhiteSpace($modelVariant)) { $modelRef['variant'] = $modelVariant }
}

# --- automation names / prompts (live-shift convention) ---
$nameWatchdog = 'factory-watchdog (zero-token, 10 min)'
$nameTick = 'factory supervisor tick (30 min)'
$endHm = $end.ToString('HH:mm', $inv) + 'Z'
$nameReport = "factory supervisor morning report ($endHm)"
$reportNamePrefix = 'factory supervisor morning report'

$watchdogPath = Join-Path (Join-Path $Project 'tools') 'factory-watchdog.ps1'
$watchdogCommand = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "{0}" -Project "{1}"' -f $watchdogPath, $Project
$orchPhrase = if (-not [string]::IsNullOrWhiteSpace($OrchestratorSession)) { "Oscar ($OrchestratorSession)" } else { 'the orchestrator' }
$tickPrompt = "Supervisor tick. Read $Project\.harness\WATCHDOG.md and STATUS.md. If no alerts: reply 'clear' and stop (no tool calls, no changes). If alerts: diagnose and fix per your role brief; log any action to .harness\WATCHDOG-LOG.md; prompt $orchPhrase only if the orchestrator needs to act."
$reportPrompt = "Morning report time. Append a 'Morning report' section to $Project\.harness\STATUS.md: what merged (count + list), open PR queue state, in-flight work, blockers, what needs the owner (.harness\NEEDS-OWNER.md, create if missing), anything you decided on the owner's behalf. Also add a short 'overnight summary' line to .harness\WATCHDOG-LOG.md. Then prompt $orchPhrase with a 10-line summary and stop dispatching new work."

function New-SessionPayload {
    $p = [ordered]@{
        title    = 'Night supervisor shift (Nathan)'
        agent    = 'supervisor'
    }
    if ($null -ne $modelRef) { $p['model'] = $modelRef }
    $p['location'] = [ordered]@{ directory = $Project }
    return $p
}
function New-WatchdogPayload {
    return [ordered]@{
        name      = $nameWatchdog
        directory = $Project
        trigger   = [ordered]@{ type = 'cron'; cron = '*/10 * * * *'; tz = 'UTC' }
        action    = [ordered]@{ type = 'shell'; command = $watchdogCommand }
        timeout   = '5 minutes'
        expires   = $endIso
    }
}
function New-TickPayload {
    param([string]$SessionID)
    return [ordered]@{
        name    = $nameTick
        trigger = [ordered]@{ type = 'cron'; cron = '*/30 * * * *'; tz = 'UTC' }
        action  = [ordered]@{
            type   = 'prompt'
            prompt = $tickPrompt
            to     = [ordered]@{ session = $SessionID }
        }
        expires = $endIso
    }
}
function New-ReportPayload {
    param([string]$SessionID)
    return [ordered]@{
        name    = $nameReport
        trigger = [ordered]@{ type = 'at'; at = $endIso; tz = 'UTC' }
        action  = [ordered]@{
            type   = 'prompt'
            prompt = $reportPrompt
            to     = [ordered]@{ session = $SessionID }
        }
    }
}

# --- OpenCode API helpers ---
function Invoke-OpenCodeApi {
    param([string]$Method, [string]$Path, [string]$JsonBody = '')
    $apiArgs = @('api', $Method.ToUpperInvariant(), $Path)
    if (-not [string]::IsNullOrWhiteSpace($JsonBody)) { $apiArgs += @('--data', $JsonBody) }
    $global:LASTEXITCODE = 0
    $rawOut = @(& $OpenCodeCommand @apiArgs 2>&1)
    $code = $global:LASTEXITCODE
    $text = ((@($rawOut | ForEach-Object { "$_" })) -join "`n").Trim()
    if ($code -ne 0) { throw "opencode api $Method $Path failed (exit $code): $text" }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return ($text | ConvertFrom-Json) }
    catch { throw "opencode api $Method $Path returned non-JSON output: $($text.Substring(0, [Math]::Min(200, $text.Length)))" }
}
function Get-ResponseData {
    param($Response)
    if ($null -eq $Response) { return $null }
    if ($Response.PSObject.Properties['data']) { return $Response.data }
    return $Response
}
function Test-AutomationActive {
    param($Automation, [int64]$NowMs)
    if ($null -eq $Automation) { return $false }
    $status = ''
    if ($Automation.PSObject.Properties['status'] -and $Automation.status) { $status = [string]$Automation.status }
    if ($status -and $status -ne 'active') { return $false }
    if ($Automation.PSObject.Properties['expires'] -and $null -ne $Automation.expires) {
        $exp = $Automation.expires
        if ($exp -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($exp)) {
                try {
                    $expDt = [datetime]::Parse($exp, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)).ToUniversalTime()
                    if ($expDt -le [DateTimeOffset]::FromUnixTimeMilliseconds($NowMs).UtcDateTime) { return $false }
                }
                catch { }
            }
        }
        else {
            try { if ([int64]$exp -le $NowMs) { return $false } } catch { }
        }
    }
    return $true
}
function Get-AutomationId {
    param($Automation)
    if ($null -eq $Automation) { return '' }
    if ($Automation.PSObject.Properties['id'] -and $Automation.id) { return [string]$Automation.id }
    return ''
}

# --- read live state ---
$state = $null
if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
    try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch { $state = $null }
}

$existing = @()
$listError = ''
try {
    $listResp = Invoke-OpenCodeApi -Method 'get' -Path '/api/experimental/automation'
    $listData = Get-ResponseData $listResp
    if ($null -ne $listData) { $existing = @($listData | Where-Object { $null -ne $_ }) }
}
catch { $listError = $_.Exception.Message }

if (-not [string]::IsNullOrWhiteSpace($listError)) {
    if ($DryRun) {
        Write-Host "night-supervisor: warning: live automation list unavailable ($listError); dry-run continues treating it as empty."
    }
    else {
        Write-Host "night-supervisor: ERROR: cannot read live automations (idempotency check failed): $listError"
        exit 1
    }
}

$nowMs = [DateTimeOffset]::new($now).ToUnixTimeMilliseconds()
$wdMatch = @($existing | Where-Object { (Test-AutomationActive -Automation $_ -NowMs $nowMs) -and [string]$_.name -eq $nameWatchdog })
$tickMatch = @($existing | Where-Object { (Test-AutomationActive -Automation $_ -NowMs $nowMs) -and [string]$_.name -eq $nameTick })
$reportMatch = @($existing | Where-Object { (Test-AutomationActive -Automation $_ -NowMs $nowMs) -and ([string]$_.name -like "$reportNamePrefix*") })

# existing supervisor session: live automation target first, then state file
$sessionID = ''
foreach ($a in @($tickMatch + $reportMatch)) {
    if ($a.action -and $a.action.PSObject.Properties['to'] -and $a.action.to -and $a.action.to.PSObject.Properties['session'] -and $a.action.to.session) {
        $sessionID = [string]$a.action.to.session
        break
    }
}
if ([string]::IsNullOrWhiteSpace($sessionID) -and $state -and $state.PSObject.Properties['sessionID'] -and $state.sessionID) {
    # Fall back to the recorded session only while that shift has not ended.
    $stateShiftActive = $true
    if ($state.PSObject.Properties['endAt'] -and $state.endAt) {
        $ea = $state.endAt
        if ($ea -is [datetime]) {
            if ($ea.ToUniversalTime() -le $now) { $stateShiftActive = $false }
        }
        else {
            try {
                $eaDt = [datetime]::Parse([string]$ea, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)).ToUniversalTime()
                if ($eaDt -le $now) { $stateShiftActive = $false }
            }
            catch { }
        }
    }
    if ($stateShiftActive) { $sessionID = [string]$state.sessionID }
}

function Write-LiveShift {
    param([string]$Prefix = '')
    Write-Host ("{0}Night supervisor shift live." -f $Prefix)
    Write-Host ("{0}  session    : {1}" -f $Prefix, $sessionID)
    Write-Host ("{0}  window end : {1}" -f $Prefix, $endIso)
    Write-Host ("{0}  watchdog   : {1} ({2})" -f $Prefix, $nameWatchdog, (Get-AutomationId $wdMatch[0]))
    Write-Host ("{0}  tick       : {1} ({2})" -f $Prefix, $nameTick, (Get-AutomationId $tickMatch[0]))
    Write-Host ("{0}  report     : {1} ({2})" -f $Prefix, $reportMatch[0].name, (Get-AutomationId $reportMatch[0]))
}

$haveAll = ($wdMatch.Count -gt 0 -and $tickMatch.Count -gt 0 -and $reportMatch.Count -gt 0)
if ($haveAll) {
    Write-LiveShift -Prefix ''
    Write-Host 'No new shift created (existing live shift detected - idempotent no-op).'
    exit 0
}

$needWatchdog = ($wdMatch.Count -eq 0)
$needTick = ($tickMatch.Count -eq 0)
$needReport = ($reportMatch.Count -eq 0)
$needSession = ([string]::IsNullOrWhiteSpace($sessionID) -and ($needTick -or $needReport))

# --- Dry run: print plan only, no mutating calls ---
if ($DryRun) {
    Write-Host 'DRY RUN - no changes will be made.'
    if ($wdMatch.Count -gt 0 -or $tickMatch.Count -gt 0 -or $reportMatch.Count -gt 0) {
        Write-Host ("Existing partial shift detected: session={0} watchdog={1} tick={2} report={3}" -f $(if ($sessionID) { $sessionID } else { '(none)' }), $wdMatch.Count, $tickMatch.Count, $reportMatch.Count)
    }
    $plannedSession = if ($needSession -or [string]::IsNullOrWhiteSpace($sessionID)) { '(new session created by POST /api/session)' } else { $sessionID }
    Write-Host ("Shift window (UTC): start={0} end={1}" -f $now.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv), $endIso)
    if ($needSession) {
        Write-Host '--- session create payload (POST /api/session) ---'
        Write-Host ((New-SessionPayload) | ConvertTo-Json -Depth 10)
    }
    else {
        Write-Host ("--- session reused: {0} ---" -f $sessionID)
    }
    if ($needWatchdog) {
        Write-Host '--- automation payload: watchdog (POST /api/experimental/automation) ---'
        Write-Host ((New-WatchdogPayload) | ConvertTo-Json -Depth 10)
    }
    if ($needTick) {
        Write-Host '--- automation payload: tick (POST /api/experimental/automation) ---'
        Write-Host ((New-TickPayload -SessionID $plannedSession) | ConvertTo-Json -Depth 10)
    }
    if ($needReport) {
        Write-Host '--- automation payload: morning report (POST /api/experimental/automation) ---'
        Write-Host ((New-ReportPayload -SessionID $plannedSession) | ConvertTo-Json -Depth 10)
    }
    Write-Host 'Dry-run complete (nothing created).'
    exit 0
}

# --- apply ---
try {
    if ($needSession) {
        $sessionPayload = New-SessionPayload
        $sessionResp = Invoke-OpenCodeApi -Method 'post' -Path '/api/session' -JsonBody ($sessionPayload | ConvertTo-Json -Depth 10 -Compress)
        $sessionData = Get-ResponseData $sessionResp
        if ($null -eq $sessionData -or -not ($sessionData.PSObject.Properties['id'] -and $sessionData.id)) {
            throw 'POST /api/session returned no session id'
        }
        $sessionID = [string]$sessionData.id
    }
    if ([string]::IsNullOrWhiteSpace($sessionID)) { throw 'no supervisor session id available for prompt automations' }

    $wdId = Get-AutomationId $wdMatch[0]
    $tickId = Get-AutomationId $tickMatch[0]
    $reportId = Get-AutomationId $reportMatch[0]

    if ($needWatchdog) {
        $resp = Invoke-OpenCodeApi -Method 'post' -Path '/api/experimental/automation' -JsonBody ((New-WatchdogPayload) | ConvertTo-Json -Depth 10 -Compress)
        $wdId = [string](Get-ResponseData $resp).id
        if ([string]::IsNullOrWhiteSpace($wdId)) { throw 'watchdog automation create returned no id' }
    }
    if ($needTick) {
        $resp = Invoke-OpenCodeApi -Method 'post' -Path '/api/experimental/automation' -JsonBody ((New-TickPayload -SessionID $sessionID) | ConvertTo-Json -Depth 10 -Compress)
        $tickId = [string](Get-ResponseData $resp).id
        if ([string]::IsNullOrWhiteSpace($tickId)) { throw 'tick automation create returned no id' }
    }
    if ($needReport) {
        $resp = Invoke-OpenCodeApi -Method 'post' -Path '/api/experimental/automation' -JsonBody ((New-ReportPayload -SessionID $sessionID) | ConvertTo-Json -Depth 10 -Compress)
        $reportId = [string](Get-ResponseData $resp).id
        if ([string]::IsNullOrWhiteSpace($reportId)) { throw 'morning-report automation create returned no id' }
    }

    $stateDir = Split-Path -Parent $StatePath
    if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
    $stateDoc = [ordered]@{
        startedAt    = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
        endAt        = $endIso
        project      = $Project
        repo         = $Repo
        sessionID    = $sessionID
        model        = $modelString
        automations  = [ordered]@{
            watchdog      = [ordered]@{ name = $nameWatchdog; id = $wdId }
            tick          = [ordered]@{ name = $nameTick; id = $tickId }
            morningReport = [ordered]@{ name = $nameReport; id = $reportId }
        }
    }
    $stateText = ($stateDoc | ConvertTo-Json -Depth 10) + "`n"
    [System.IO.File]::WriteAllText($StatePath, $stateText, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host 'Night supervisor shift started.'
    Write-Host ("  session    : {0}" -f $sessionID)
    Write-Host ("  window end : {0}" -f $endIso)
    Write-Host ("  watchdog   : {0} ({1})" -f $nameWatchdog, $wdId)
    Write-Host ("  tick       : {0} ({1})" -f $nameTick, $tickId)
    Write-Host ("  report     : {0} ({1})" -f $nameReport, $reportId)
    Write-Host ("  state file : {0}" -f $StatePath)
    exit 0
}
catch {
    Write-Host "night-supervisor: ERROR: $($_.Exception.Message)"
    exit 1
}
