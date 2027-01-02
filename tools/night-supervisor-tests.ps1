#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/night-supervisor.ps1 (T1151 / #1284).

.DESCRIPTION
    Runs the launcher in a child shell against a fake `opencode` script that
    emulates the three API calls the launcher uses:

      GET  /api/experimental/automation   -> {"data":[...]} from a JSON state file
      POST /api/session                   -> {"id":"ses_fakeN"}
      POST /api/experimental/automation   -> {"id":"aut_fakeN"}

    Every call is appended to a log file. Nothing touches the real OpenCode
    service, the real host config or the network.

    Covers: dry-run (prints payloads, no POST), shift start (session + three
    automations + state file + exact payload shape), idempotent re-run, partial
    shift repair, expired-shift restart, -UntilLocal same-day and next-day,
    -Model variant parsing, usage errors (-Hours + -UntilLocal, bad -Hours, bad
    -UntilLocal), API failure handling.

    Run: pwsh -NoProfile -File tools/night-supervisor-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $repoRoot 'tools\night-supervisor.ps1'
$hostExe = (Get-Process -Id $PID).Path
$work = Join-Path $env:TEMP ('opencode\night-supervisor-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
$inv = [Globalization.CultureInfo]::InvariantCulture

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Write-Text {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Invoke-Launcher {
    param([string[]]$LauncherArgs)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $launcher @LauncherArgs 2>&1 | Out-String
    return [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
}

# --- fake opencode CLI (api subcommand only) ---
$fakeOpenCode = Join-Path $work 'fake-opencode.ps1'
Write-Text $fakeOpenCode @'
if ($env:FAKE_OC_MODE -eq 'list-fail' -and $args[1] -eq 'GET') { Write-Output 'server unreachable'; exit 1 }
if ($env:FAKE_OC_MODE -eq 'session-fail' -and $args[2] -eq '/api/session') { Write-Output 'boom'; exit 1 }
$log = $env:FAKE_OC_LOG
$statePath = $env:FAKE_OC_STATE
if ($log) { Add-Content -LiteralPath $log -Value (($args | ForEach-Object { "$_" }) -join ' ') -Encoding UTF8 }
$state = @{ automations = @(); seq = 0 }
if ($statePath -and (Test-Path -LiteralPath $statePath)) {
    $loaded = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    $state.seq = [int]$loaded.seq
    if ($loaded.automations) { $state.automations = @($loaded.automations) }
}
function Save-State {
    if ($statePath) {
        $obj = @{ seq = $state.seq; automations = @($state.automations) }
        Set-Content -LiteralPath $statePath -Value ($obj | ConvertTo-Json -Depth 12) -Encoding UTF8
    }
}
$method = ''
$path = ''
$body = $null
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq 'api') { $method = [string]$args[$i + 1]; $path = [string]$args[$i + 2] }
    elseif ($args[$i] -eq '--data') { $body = [string]$args[$i + 1] }
}
if ($method -eq 'GET' -and $path -eq '/api/experimental/automation') {
    $doc = @{ data = @($state.automations) }
    Write-Output ($doc | ConvertTo-Json -Depth 12 -Compress)
    exit 0
}
if ($method -eq 'POST' -and $path -eq '/api/session') {
    $state.seq = $state.seq + 1
    $id = "ses_fake$($state.seq)"
    Save-State
    Write-Output (@{ id = $id; title = $body } | ConvertTo-Json -Compress)
    exit 0
}
if ($method -eq 'POST' -and $path -eq '/api/experimental/automation') {
    $state.seq = $state.seq + 1
    $id = "aut_fake$($state.seq)"
    $rec = $body | ConvertFrom-Json
    $rec | Add-Member -NotePropertyName id -NotePropertyValue $id -Force
    $rec | Add-Member -NotePropertyName status -NotePropertyValue 'active' -Force
    $state.automations = @($state.automations) + @($rec)
    Save-State
    Write-Output (@{ id = $id } | ConvertTo-Json -Compress)
    exit 0
}
Write-Output "fake-opencode: unsupported $method $path"
exit 1
'@

$project = Join-Path $work 'proj'
New-Item -ItemType Directory -Force -Path $project | Out-Null
$configPath = Join-Path $work 'opencode.json'
Write-Text $configPath (@{ model = 'basalt/qwen4-local'; agents = @{ orchestrator = @{ model = 'opencode-go/iceman-contributor-free' } } } | ConvertTo-Json -Depth 8)

$logPath = Join-Path $work 'calls.log'
$statePath = Join-Path $work 'fake-oc-state.json'
$shiftState = Join-Path $work 'shift-state.json'
$env:FAKE_OC_LOG = $logPath
$env:FAKE_OC_STATE = $statePath
$env:OPENCODE_SESSION_ID = 'ses_oscar_fake'
function Reset-Fake {
    param([switch]$KeepCalls)
    if (-not $KeepCalls) {
        if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
    }
    if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
    if (Test-Path -LiteralPath $shiftState) { Remove-Item -LiteralPath $shiftState -Force }
    $env:FAKE_OC_MODE = ''
}
function Get-Calls {
    if (-not (Test-Path -LiteralPath $logPath)) { return @() }
    return @(Get-Content -LiteralPath $logPath | ForEach-Object { "$_" })
}
function Get-ShiftState {
    if (-not (Test-Path -LiteralPath $shiftState)) { return $null }
    return (Get-Content -LiteralPath $shiftState -Raw | ConvertFrom-Json)
}
function Get-UtcIso {
    # ConvertFrom-Json turns ISO strings into [datetime] on pwsh 7; normalize back.
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $inv) }
    return [string]$Value
}
function Base-Args {
    param([string[]]$Extra = @())
    return @('-Project', $project, '-ConfigPath', $configPath, '-OpenCodeCommand', $fakeOpenCode, '-StatePath', $shiftState, '-Repo', 'test-owner/test-repo') + $Extra
}

try {
    $nowUtc = '2026-12-31T22:00:00Z'
    $expectedEnd = '2027-01-01T06:00:00Z'

    Write-Host '=== A. dry-run on empty live list ==='
    Reset-Fake
    $rA = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-DryRun', '-NowUtc', $nowUtc))
    Assert 'A1 dry-run exits 0' ($rA.ExitCode -eq 0) "exit=$($rA.ExitCode) out=$($rA.Output)"
    Assert 'A2 dry-run says DRY RUN' ($rA.Output -match 'DRY RUN - no changes') $rA.Output
    Assert 'A3 dry-run prints session payload with agent supervisor' ($rA.Output -match '"agent":\s*"supervisor"') $rA.Output
    Assert 'A4 dry-run session payload carries orchestrator model ref' (($rA.Output -match '"providerID":\s*"opencode-go"') -and ($rA.Output -match '"id":\s*"iceman-contributor-free"')) $rA.Output
    Assert 'A5 dry-run prints watchdog payload' (($rA.Output -match 'factory-watchdog \(zero-token, 10 min\)') -and ($rA.Output -match '"\*\/10 \* \* \* \*"') -and ($rA.Output -match 'factory-watchdog\.ps1')) $rA.Output
    Assert 'A6 dry-run prints tick payload' (($rA.Output -match 'factory supervisor tick \(30 min\)') -and ($rA.Output -match '"\*\/30 \* \* \* \*"')) $rA.Output
    Assert 'A7 dry-run prints morning report payload at end instant' (($rA.Output -match 'factory supervisor morning report \(06:00Z\)') -and ($rA.Output -match '"type":\s*"at"') -and ($rA.Output -match '2027-01-01T06:00:00Z')) $rA.Output
    $callsA = Get-Calls
    Assert 'A8 dry-run made only a GET (no session/automation create)' (@($callsA | Where-Object { $_ -match '^api POST' }).Count -eq 0) ($callsA -join ' || ')

    Write-Host '=== B. start a shift (-Hours 8) ==='
    Reset-Fake
    $rB = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'B1 start exits 0' ($rB.ExitCode -eq 0) "exit=$($rB.ExitCode) out=$($rB.Output)"
    $callsB = Get-Calls
    $postCalls = @($callsB | Where-Object { $_ -match '^api POST' })
    Assert 'B2 one session POST + three automation POSTs' ($postCalls.Count -eq 4) ($callsB -join ' || ')
    $sessionCall = @($postCalls | Where-Object { $_ -match '/api/session' })
    Assert 'B3 session POST goes to /api/session' ($sessionCall.Count -eq 1)
    if ($sessionCall.Count -eq 1) {
        $sJson = ($sessionCall[0] -replace '^api POST /api/session --data ', '') | ConvertFrom-Json
        Assert 'B4 session body agent=supervisor' ($sJson.agent -eq 'supervisor') ($sessionCall[0])
        Assert 'B5 session body model split providerID/id' (($sJson.model.providerID -eq 'opencode-go') -and ($sJson.model.id -eq 'iceman-contributor-free')) ($sessionCall[0])
        Assert 'B6 session body location.directory = project' ($sJson.location.directory -eq $project) ($sessionCall[0])
        Assert 'B7 session body has no variant (config pin has none)' (-not ($sJson.model.PSObject.Properties['variant'])) ($sessionCall[0])
    }
    $autoCalls = @($postCalls | Where-Object { $_ -match '/api/experimental/automation' } | ForEach-Object { ($_ -replace '^api POST /api/experimental/automation --data ', '') | ConvertFrom-Json })
    Assert 'B8 three automation payloads' ($autoCalls.Count -eq 3)
    $wd = @($autoCalls | Where-Object { $_.name -like 'factory-watchdog*' })
    $tick = @($autoCalls | Where-Object { $_.name -like 'factory supervisor tick*' })
    $rep = @($autoCalls | Where-Object { $_.name -like 'factory supervisor morning report*' })
    Assert 'B9 watchdog payload shape' (($wd.Count -eq 1) -and ($wd[0].trigger.type -eq 'cron') -and ($wd[0].trigger.cron -eq '*/10 * * * *') -and ($wd[0].action.type -eq 'shell') -and ($wd[0].action.command -match 'tools\\factory-watchdog\.ps1') -and ((Get-UtcIso $wd[0].expires) -eq $expectedEnd) -and ($wd[0].timeout -eq '5 minutes')) ($autoCalls | ConvertTo-Json -Depth 8)
    Assert 'B10 tick payload targets created session' (($tick.Count -eq 1) -and ($tick[0].trigger.cron -eq '*/30 * * * *') -and ($tick[0].action.type -eq 'prompt') -and ($tick[0].action.to.session -eq 'ses_fake1') -and ((Get-UtcIso $tick[0].expires) -eq $expectedEnd) -and ($tick[0].action.prompt -match "prompt Oscar \(ses_oscar_fake\)")) ($autoCalls | ConvertTo-Json -Depth 8)
    Assert 'B11 tick prompt is a clear no-op when no alerts' ($tick.Count -eq 1 -and $tick[0].action.prompt -match "If no alerts: reply 'clear' and stop") 
    Assert 'B12 report payload is at-trigger targeting created session' (($rep.Count -eq 1) -and ($rep[0].trigger.type -eq 'at') -and ((Get-UtcIso $rep[0].trigger.at) -eq $expectedEnd) -and ($rep[0].action.to.session -eq 'ses_fake1') -and ($rep[0].action.prompt -match "Morning report") -and ($rep[0].action.prompt -match 'NEEDS-OWNER\.md')) ($autoCalls | ConvertTo-Json -Depth 8)
    $stB = Get-ShiftState
    Assert 'B13 state file written with session + 3 automation ids' ($null -ne $stB -and $stB.sessionID -eq 'ses_fake1' -and ((Get-UtcIso $stB.endAt) -eq $expectedEnd) -and $stB.automations.watchdog.id -eq 'aut_fake2' -and $stB.automations.tick.id -eq 'aut_fake3' -and $stB.automations.morningReport.id -eq 'aut_fake4') ($stB | ConvertTo-Json -Depth 8)
    Assert 'B14 output lists all ids' (($rB.Output -match 'Night supervisor shift started') -and ($rB.Output -match 'ses_fake1') -and ($rB.Output -match 'aut_fake2') -and ($rB.Output -match 'aut_fake3') -and ($rB.Output -match 'aut_fake4')) $rB.Output

    Write-Host '=== C. idempotent re-run ==='
    Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    $rC = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'C1 re-run exits 0' ($rC.ExitCode -eq 0) "exit=$($rC.ExitCode) out=$($rC.Output)"
    Assert 'C2 re-run reports live shift' (($rC.Output -match 'Night supervisor shift live') -and ($rC.Output -match 'idempotent no-op')) $rC.Output
    Assert 'C3 re-run reports the live session + ids' (($rC.Output -match 'ses_fake1') -and ($rC.Output -match 'aut_fake2') -and ($rC.Output -match 'aut_fake4')) $rC.Output
    $callsC = Get-Calls
    Assert 'C4 re-run made no POST' (@($callsC | Where-Object { $_ -match '^api POST' }).Count -eq 0) ($callsC -join ' || ')
    Assert 'C5 re-run made no mutating call at all' (@($callsC | Where-Object { $_ -notmatch '^api GET /api/experimental/automation' }).Count -eq 0) ($callsC -join ' || ')

    Write-Host '=== D. partial shift repair (tick + report missing, watchdog live) ==='
    $seedState = @{
        seq = 10
        automations = @(
            @{ id = 'aut_livewd'; name = 'factory-watchdog (zero-token, 10 min)'; status = 'active'; expires = 1893456000000; trigger = @{ type = 'cron'; cron = '*/10 * * * *'; tz = 'UTC' }; action = @{ type = 'shell'; command = 'pwsh -File x' } }
        )
    }
    Write-Text $statePath ($seedState | ConvertTo-Json -Depth 12)
    Write-Text $shiftState (@{ sessionID = 'ses_prev'; endAt = $expectedEnd } | ConvertTo-Json -Depth 6)
    Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    $rD = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'D1 repair exits 0' ($rD.ExitCode -eq 0) "exit=$($rD.ExitCode) out=$($rD.Output)"
    $postD = @(Get-Calls | Where-Object { $_ -match '^api POST' })
    Assert 'D2 repair creates only the two missing automations (no new session)' (($postD.Count -eq 2) -and (@($postD | Where-Object { $_ -match '/api/session' }).Count -eq 0)) ($postD -join ' || ')
    Assert 'D3 repair reuses the live session id in prompts' (($rD.Output -match 'ses_prev') -and ($postD | Where-Object { $_ -match '/api/experimental/automation' } | ForEach-Object { $_ -match 'ses_prev' }).Count -eq 2) $rD.Output
    $stD = Get-ShiftState
    Assert 'D4 repaired state keeps live watchdog id + new ids' ($stD.automations.watchdog.id -eq 'aut_livewd' -and $stD.automations.tick.id -ne '' -and $stD.sessionID -eq 'ses_prev') ($stD | ConvertTo-Json -Depth 8)

    Write-Host '=== E. expired shift is not live ==='
    $seedExpired = @{
        seq = 20
        automations = @(
            @{ id = 'aut_old1'; name = 'factory-watchdog (zero-token, 10 min)'; status = 'active'; expires = 1000000000000; trigger = @{ type = 'cron'; cron = '*/10 * * * *'; tz = 'UTC' }; action = @{ type = 'shell'; command = 'pwsh -File x' } }
            @{ id = 'aut_old2'; name = 'factory supervisor tick (30 min)'; status = 'active'; expires = 1000000000000; trigger = @{ type = 'cron'; cron = '*/30 * * * *'; tz = 'UTC' }; action = @{ type = 'prompt'; prompt = 'tick'; to = @{ session = 'ses_old' } } }
            @{ id = 'aut_old3'; name = 'factory supervisor morning report (05:00Z)'; status = 'active'; expires = 1000000000000; trigger = @{ type = 'at'; at = '2020-01-01T00:00:00Z'; tz = 'UTC' }; action = @{ type = 'prompt'; prompt = 'report'; to = @{ session = 'ses_old' } } }
        )
    }
    Write-Text $statePath ($seedExpired | ConvertTo-Json -Depth 12)
    # Stale state file from an ended shift: its session must not be reused.
    Write-Text $shiftState (@{ sessionID = 'ses_old'; endAt = '2020-01-01T00:00:00Z' } | ConvertTo-Json -Depth 6)
    Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    $rE = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'E1 expired shift starts a new one (exit 0)' ($rE.ExitCode -eq 0) "exit=$($rE.ExitCode) out=$($rE.Output)"
    $postE = @(Get-Calls | Where-Object { $_ -match '^api POST' })
    Assert 'E2 expired shift creates session + 3 automations' ($postE.Count -eq 4) ($postE -join ' || ')
    Assert 'E3 new session id differs from expired one' ($rE.Output -match 'ses_fake21' -and -not ($rE.Output -match 'ses_old')) $rE.Output

    Write-Host '=== F. -UntilLocal same day and next day ==='
    $nowLocal = (Get-Date).ToUniversalTime().ToLocalTime().Date.AddHours(10).AddMinutes(15)
    $nowUtcF = $nowLocal.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
    $sameDayLocal = $nowLocal.Date.AddHours(14).AddMinutes(30)
    $sameDayEndUtc = $sameDayLocal.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
    Reset-Fake
    $rF1 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-UntilLocal', '14:30', '-DryRun', '-NowUtc', $nowUtcF))
    Assert 'F1 -UntilLocal same-day exits 0' ($rF1.ExitCode -eq 0) "exit=$($rF1.ExitCode) out=$($rF1.Output)"
    Assert 'F2 same-day end instant computed in UTC' ($rF1.Output -match [regex]::Escape($sameDayEndUtc)) ("want $sameDayEndUtc :: " + $rF1.Output)
    $nextDayLocal = $nowLocal.Date.AddHours(6)
    $nextDayEndUtc = $nextDayLocal.AddDays(1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
    Reset-Fake
    $rF2 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-UntilLocal', '06:00', '-DryRun', '-NowUtc', $nowUtcF))
    Assert 'F3 -UntilLocal past time rolls to next day' (($rF2.ExitCode -eq 0) -and ($rF2.Output -match [regex]::Escape($nextDayEndUtc))) ("want $nextDayEndUtc :: " + $rF2.Output)

    Write-Host '=== G. -Model with variant ==='
    Reset-Fake
    $rG = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '2', '-DryRun', '-NowUtc', $nowUtc, '-Model', 'basalt/qwen4-local#low'))
    Assert 'G1 explicit -Model with variant exits 0' ($rG.ExitCode -eq 0) "exit=$($rG.ExitCode) out=$($rG.Output)"
    Assert 'G2 model ref parsed into providerID/id/variant' (($rG.Output -match '"providerID":\s*"basalt"') -and ($rG.Output -match '"id":\s*"qwen4-local"') -and ($rG.Output -match '"variant":\s*"low"')) $rG.Output
    Assert 'G3 -Hours 2 sets a 2h window' ($rG.Output -match '2027-01-01T00:00:00Z') $rG.Output

    Write-Host '=== H. usage errors ==='
    Reset-Fake
    $rH1 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '4', '-UntilLocal', '06:00'))
    Assert 'H1 -Hours together with -UntilLocal is a usage error (exit 2)' (($rH1.ExitCode -eq 2) -and ($rH1.Output -match 'mutually exclusive')) "exit=$($rH1.ExitCode) out=$($rH1.Output)"
    $rH2 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '0'))
    Assert 'H2 -Hours 0 is a usage error (exit 2)' (($rH2.ExitCode -eq 2) -and ($rH2.Output -match '-Hours must be between 1 and 24')) "exit=$($rH2.ExitCode) out=$($rH2.Output)"
    $rH3 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-UntilLocal', '25:99'))
    Assert 'H3 bad -UntilLocal is a usage error (exit 2)' (($rH3.ExitCode -eq 2) -and ($rH3.Output -match "invalid -UntilLocal")) "exit=$($rH3.ExitCode) out=$($rH3.Output)"
    $rH4 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Model', 'no-slash-model', '-DryRun'))
    Assert 'H4 malformed -Model is a usage error (exit 2)' (($rH4.ExitCode -eq 2) -and ($rH4.Output -match "must be '<providerID>/<modelID>'")) "exit=$($rH4.ExitCode) out=$($rH4.Output)"
    Assert 'H5 usage errors made no API call' (@(Get-Calls | Where-Object { $_ -match '^api POST' }).Count -eq 0)

    Write-Host '=== I. API failure handling ==='
    Reset-Fake
    $env:FAKE_OC_MODE = 'list-fail'
    $rI1 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'I1 list failure without -DryRun fails closed (exit 1)' (($rI1.ExitCode -eq 1) -and ($rI1.Output -match 'idempotency check failed')) "exit=$($rI1.ExitCode) out=$($rI1.Output)"
    Assert 'I2 failed-closed run made no POST' (@(Get-Calls | Where-Object { $_ -match '^api POST' }).Count -eq 0)
    Reset-Fake
    $env:FAKE_OC_MODE = 'list-fail'
    $rI3 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-DryRun', '-NowUtc', $nowUtc))
    Assert 'I3 list failure with -DryRun warns and continues (exit 0)' (($rI3.ExitCode -eq 0) -and ($rI3.Output -match 'warning: live automation list unavailable')) "exit=$($rI3.ExitCode) out=$($rI3.Output)"
    Reset-Fake
    $env:FAKE_OC_MODE = 'session-fail'
    $rI4 = Invoke-Launcher -LauncherArgs (Base-Args -Extra @('-Hours', '8', '-NowUtc', $nowUtc))
    Assert 'I4 session create failure exits 1' (($rI4.ExitCode -eq 1) -and ($rI4.Output -match 'ERROR: opencode api POST /api/session failed')) "exit=$($rI4.ExitCode) out=$($rI4.Output)"
    Assert 'I5 session failure leaves no state file' (-not (Test-Path -LiteralPath $shiftState))
    Reset-Fake
}
finally {
    $env:FAKE_OC_LOG = ''
    $env:FAKE_OC_STATE = ''
    $env:FAKE_OC_MODE = ''
    $env:OPENCODE_SESSION_ID = ''
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
