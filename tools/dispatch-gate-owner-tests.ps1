#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for T500/#645 owner-lease + dispatch-gate OWNER-CONFLICT.
.DESCRIPTION
    Covers: second-session claim refusal, stale-owner expiry/takeover, owner
    release, OWNER-CONFLICT gate verdict including exempt path, NO-OWNER gate
    verdict for a missing/stale lease (T569/#748 default-on lease), engine
    auto-acquire/heartbeat from the env session identity, and zero state
    mutation on refusal. PS7-only.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

# T569 (#748): default-on owner lease - the suite must present a resolvable
# session identity for anonymous engine mutations; sections that assert
# cross-session behaviour pass -SessionID explicitly. Restored at the end.
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$env:OPENCODE_SESSION_ID = 'owner-lease-tests-suite'

# T076/T503 hermetic isolation (proven pattern from harness-tests.ps1).
if (-not $env:AGENT_BUDGET_STATE_PATH) { $env:AGENT_BUDGET_STATE_PATH = Join-Path $env:TEMP "harness-agent-budget-$PID.json" }
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $env:AGENT_BUDGET_STATE_PATH
if (-not $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE) {
    $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = Join-Path $env:TEMP "harness-agent-budget-gate-go-$PID.json"
    @{ verdict = 'GO'; reason = 'hermetic test fixture (T503)' } | ConvertTo-Json | Set-Content $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE
}

$harness = Join-Path $PSScriptRoot '..\orchestration\harness\harness.ps1'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
$gateExempt = Join-Path $PSScriptRoot 'dispatch-gate-exempt.ps1'
foreach ($p in @($harness,$gate,$gateExempt)) { if (-not (Test-Path -LiteralPath $p)) { Write-Error "missing $p"; exit 2 } }
$harness = (Resolve-Path -LiteralPath $harness).Path
$gate = (Resolve-Path -LiteralPath $gate).Path
$gateExempt = (Resolve-Path -LiteralPath $gateExempt).Path

$pass = 0; $fail = 0; $failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Harness {
    param([string[]]$HarnessArgs, [switch]$AllowFail)
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $harness @HarnessArgs 2>&1 | ForEach-Object { $_.ToString() }
    $code = $LASTEXITCODE
    if (-not $AllowFail -and $code -ne 0) { throw "harness failed ($code): $($out -join "`n") args=$($HarnessArgs -join ' ')" }
    return [pscustomobject]@{ Exit=$code; Out=@($out); Text=(@($out) -join "`n") }
}

function Read-Tasks([string]$ProjectPath) {
    $p = Join-Path $ProjectPath '.harness\tasks.json'
    return Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
}
function Read-Owner([string]$ProjectPath) {
    $p = Join-Path $ProjectPath '.harness\owner.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
}
function Get-Task([object]$State, [string]$Id) {
    return @($State.tasks | Where-Object { $_.id -eq $Id })[0]
}
function Get-OwnerInstant($Value) {
    # ConvertFrom-Json may hand back a [DateTime] (PS auto-parse) or the raw
    # ISO string; normalize to [DateTimeOffset] either way (T569 hermetic).
    if ($null -eq $Value) { throw 'owner instant missing' }
    if ($Value -is [DateTimeOffset]) { return $Value }
    if ($Value -is [DateTime]) { return [DateTimeOffset]$Value }
    return [DateTimeOffset]::Parse([string]$Value)
}
function New-TestProject([string]$Name) {
    $root = Join-Path $env:TEMP ("owner-lease-tests-$Name-" + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Invoke-Harness -HarnessArgs @('init','-Project',$root) | Out-Null
    return $root
}

$work = Join-Path $env:TEMP ('owner-lease-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    Write-Host 'A. owner command basic lifecycle'
    $p = New-TestProject 'lifecycle'
    $st = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','status')
    Assert 'A1 status reports no owner' ($st.Text -match 'owner.exists=False' -and $st.Text -match 'owner.live=False')
    $acq = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-A','-OwnerHost','host-a')
    Assert 'A2 acquire succeeds' ($acq.Text -match 'OWNER-ACQUIRED' -and $acq.Text -match "sessionID='ses-A'")
    $own = Read-Owner $p
    Assert 'A3 owner.json written with schema fields' ($null -ne $own -and $own.sessionID -eq 'ses-A' -and $own.host -eq 'host-a' -and ($null -ne $own.pid) -and ($own.pid -ge 0) -and $own.acquiredAt -and $own.heartbeatAt)
    $hb = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','heartbeat','-SessionID','ses-A','-OwnerHost','host-a')
    Assert 'A4 heartbeat succeeds' ($hb.Text -match 'OWNER-HEARTBEAT')
    $own2 = Read-Owner $p
    $hb2 = if ($own2.heartbeatAt -is [DateTime]) { [DateTimeOffset]$own2.heartbeatAt } else { [DateTimeOffset]::Parse([string]$own2.heartbeatAt) }; $hb1 = if ($own.heartbeatAt -is [DateTime]) { [DateTimeOffset]$own.heartbeatAt } else { [DateTimeOffset]::Parse([string]$own.heartbeatAt) }; Assert 'A5 heartbeat updates heartbeatAt' ($hb2 -ge $hb1)
    $rel = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','release','-SessionID','ses-A')
    Assert 'A6 release succeeds' ($rel.Text -match 'OWNER-RELEASED')
    Assert 'A7 owner.json removed on release' (-not (Test-Path -LiteralPath (Join-Path $p '.harness\owner.json')))
    $rel2 = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','release','-SessionID','ses-A')
    Assert 'A8 release is idempotent when no owner' ($rel2.Text -match 'idempotent')

    Write-Host 'B. second-session claim refusal + zero state mutation'
    $p = New-TestProject 'claimrefuse'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Task one','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','a.txt','-Verify','1,6','-Id','T001','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    $before = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    $claim = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T001','-Agent','worker-a','-SessionID','ses-other','-OwnerHost','host-b') -AllowFail
    Assert 'B1 different live session claim refused' ($claim.Exit -ne 0 -and $claim.Text -match 'OWNER-CONFLICT' -and $claim.Text -match 'ses-owner')
    $after = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    Assert 'B2 tasks.json unchanged on refusal' ($before -eq $after)
    $state = Read-Tasks $p
    $t = Get-Task $state 'T001'
    Assert 'B3 task still Ready / unclaimed' ($t.status -eq 'Ready' -and $null -eq $t.assignedAgent)

    Write-Host 'C. owning session can claim and session identity is recorded'
    $claim2 = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T001','-Agent','worker-a','-SessionID','ses-owner','-OwnerHost','host-a')
    Assert 'C1 owner session claim succeeds' ($claim2.Text -match 'T001 -> Assigned')
    $state = Read-Tasks $p; $t = Get-Task $state 'T001'
    Assert 'C2 task records sessionID and host' ($t.sessionID -eq 'ses-owner' -and $t.host -eq 'host-a' -and $t.assignedAgent -eq 'worker-a')
    $journal = Get-Content -LiteralPath (Join-Path $p '.harness\journal.jsonl') -Raw
    Assert 'C3 claim journal records sessionID/host' ($journal -match "cmd.*claim" -and $journal -match "sessionID='ses-owner'" -and $journal -match "host='host-a'")

    Write-Host 'D. mutating commands refuse for different live owner'
    $p = New-TestProject 'mutate'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    $add = Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','X','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','x.txt','-Verify','1,6','-Id','T010','-SessionID','ses-other') -AllowFail
    Assert 'D1 add refused for different live session' ($add.Exit -ne 0 -and $add.Text -match 'OWNER-CONFLICT')
    $state = Read-Tasks $p
    Assert 'D2 no task added on refusal' (-not (@($state.tasks | Where-Object { $_.id -eq 'T010' }).Count))

    Write-Host 'E. stale owner expiry + takeover requires reason'
    $p = New-TestProject 'stale'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-dead','-OwnerHost','host-a') | Out-Null
    # Make owner stale: dead PID + old heartbeat.
    $ownerPath = Join-Path $p '.harness\owner.json'
    $own = Get-Content -LiteralPath $ownerPath -Raw | ConvertFrom-Json
    $own.pid = 999999
    $own.heartbeatAt = '2000-01-01T00:00:00.0000000+00:00'
    $own | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownerPath -Encoding UTF8
    $st = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','status','-OwnerTtlMinutes','15')
    Assert 'E1 stale owner reported not live' ($st.Text -match 'owner.live=False' -and $st.Text -match 'stale')
    $takeNoReason = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','takeover','-SessionID','ses-new','-OwnerHost','host-b') -AllowFail
    Assert 'E2 takeover without reason refused' ($takeNoReason.Exit -ne 0 -and $takeNoReason.Text -match 'Reason')
    $take = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','takeover','-SessionID','ses-new','-OwnerHost','host-b','-Reason','dead owner pid/heartbeat stale')
    Assert 'E3 takeover succeeds with reason' ($take.Text -match 'OWNER-TAKEOVER' -and $take.Text -match 'ses-new')
    $own2 = Read-Owner $p
    Assert 'E4 owner replaced by new session' ($own2.sessionID -eq 'ses-new' -and $own2.host -eq 'host-b')
    # stale owner allows new acquire too
    $p2 = New-TestProject 'stale-acquire'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p2,'-Action','acquire','-SessionID','ses-dead2','-OwnerHost','host-a') | Out-Null
    $ownerPath2 = Join-Path $p2 '.harness\owner.json'
    $own = Get-Content -LiteralPath $ownerPath2 -Raw | ConvertFrom-Json
    $own.pid = 999999; $own.heartbeatAt = '2000-01-01T00:00:00.0000000+00:00'
    $own | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownerPath2 -Encoding UTF8
    $acq = Invoke-Harness -HarnessArgs @('owner','-Project',$p2,'-Action','acquire','-SessionID','ses-fresh','-OwnerHost','host-c')
    Assert 'E5 stale owner can be acquired over by new session' ($acq.Text -match 'OWNER-ACQUIRED' -and $acq.Text -match 'ses-fresh')

    Write-Host 'F. dispatch-gate OWNER-CONFLICT + NO-OWNER (including exempt path)'
    $p = New-TestProject 'gate'
    # no owner => NO-OWNER verdict (T569 default-on lease: HOLD by design)
    $go = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath (Join-Path $p '.harness\owner.json') -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $goCode = $LASTEXITCODE
    $goObj = $null; try { $goObj = ($go -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F1 no owner => NO-OWNER verdict (T569 default-on lease)' ($goCode -eq 2 -and $null -ne $goObj -and $goObj.verdict -eq 'NO-OWNER') "code=$goCode verdict=$($goObj.verdict)"
    Assert 'F1b NO-OWNER reason names the missing lease path' (($goObj.reason -match 'NO-OWNER') -and ($goObj.reason -match 'owner\.json'))
    # T1192/D7 (#1208): sub-1 OwnerTtlMinutes is clamped to 1 with a warning
    # (a zero/negative staleness window would make every holder look instantly
    # stale), not silently accepted.
    $clamp = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath (Join-Path $p '.harness\owner.json') -OwnerTtlMinutes 0 -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $clampText = $clamp -join "`n"
    Assert 'F1c sub-1 OwnerTtlMinutes clamped to 1 with warning (T1192/D7)' (($clampText -match 'clamped to 1 minute') -and ($clampText -match 'NO-OWNER'))

    # live owner, different caller => OWNER-CONFLICT
    $now = (Get-Date).ToUniversalTime().ToString('o')
    $ownerObj = [ordered]@{ sessionID='ses-owner'; host='host-a'; pid=$PID; acquiredAt=$now; heartbeatAt=$now }
    $ownerPath = Join-Path $p '.harness\owner.json'
    $ownerObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownerPath -Encoding UTF8
    $conf = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $confCode = $LASTEXITCODE
    $confObj = $null; try { $confObj = ($conf -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F2 different session => OWNER-CONFLICT verdict' ($confCode -eq 2 -and $null -ne $confObj -and $confObj.verdict -eq 'OWNER-CONFLICT')
    Assert 'F3 conflict reason names owner session/host' (($confObj.reason -match 'ses-owner') -and ($confObj.reason -match 'host-a'))
    # T1028 / #991 + T1192/D5 (#1208): the stand-down verdict must carry the
    # zero-token-idle rule AND the idle-TTL semantics: an idle holder's lease
    # auto-expires (no release announcement required); a LIVE lease is never
    # force-handed off (D-248).
    Assert 'F3b conflict reason carries stand-down zero-token-idle + idle-TTL wording' (($confObj.reason -match 'zero-token idle') -and ($confObj.reason -match 'idle TTL') -and ($confObj.reason -match 'auto-expires') -and ($confObj.reason -match 'D-248'))

    # same session => GO
    $same = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-owner' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $sameCode = $LASTEXITCODE
    $sameObj = $null; try { $sameObj = ($same -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F4 same session => GO' ($sameCode -eq 0 -and $null -ne $sameObj -and $sameObj.verdict -eq 'GO')

    # T569: env OPENCODE_SESSION_ID is forwarded as the -SessionID default
    $env:OPENCODE_SESSION_ID = 'ses-owner'
    try {
        $envGo = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
        $envCode = $LASTEXITCODE
        $envObj = $null; try { $envObj = ($envGo -join "`n") | ConvertFrom-Json } catch {}
        Assert 'F4b env OPENCODE_SESSION_ID matches owner => GO (no explicit -SessionID)' ($envCode -eq 0 -and $null -ne $envObj -and $envObj.verdict -eq 'GO')
        $env:OPENCODE_SESSION_ID = 'ses-intruder'
        $envConf = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
        $envConfObj = $null; try { $envConfObj = ($envConf -join "`n") | ConvertFrom-Json } catch {}
        Assert 'F4c env OPENCODE_SESSION_ID different from owner => OWNER-CONFLICT' ($LASTEXITCODE -eq 2 -and $null -ne $envConfObj -and $envConfObj.verdict -eq 'OWNER-CONFLICT')
    }
    finally { $env:OPENCODE_SESSION_ID = 'owner-lease-tests-suite' }

    # exempt wrapper also honours OWNER-CONFLICT
    $conf2 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $conf2Code = $LASTEXITCODE
    $conf2Obj = $null; try { $conf2Obj = ($conf2 -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F5 dispatch-gate-exempt honours OWNER-CONFLICT' ($conf2Code -eq 2 -and $null -ne $conf2Obj -and $conf2Obj.verdict -eq 'OWNER-CONFLICT')

    # stale owner in gate => NO-OWNER (T569: stale lease no longer silently GO)
    $staleOwner = [ordered]@{ sessionID='ses-dead'; host='host-a'; pid=999999; acquiredAt='2000-01-01T00:00:00.0000000+00:00'; heartbeatAt='2000-01-01T00:00:00.0000000+00:00' }
    $stalePath = Join-Path $work 'stale-owner.json'
    $staleOwner | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stalePath -Encoding UTF8
    $stale = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $stalePath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $staleCode = $LASTEXITCODE
    $staleObj = $null; try { $staleObj = ($stale -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F6 stale owner => NO-OWNER verdict (T569)' ($staleCode -eq 2 -and $null -ne $staleObj -and $staleObj.verdict -eq 'NO-OWNER')
    Assert 'F6b NO-OWNER stale reason mentions staleness' ($staleObj.reason -match 'stale')

    # exempt wrapper forwards NO-OWNER too (fail closed, never bypassed)
    $noOwnerExempt = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $stalePath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $noOwnerExemptObj = $null; try { $noOwnerExemptObj = ($noOwnerExempt -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F7 dispatch-gate-exempt honours NO-OWNER' ($LASTEXITCODE -eq 2 -and $null -ne $noOwnerExemptObj -and $noOwnerExemptObj.verdict -eq 'NO-OWNER')

    Write-Host 'G. live owner takeover refused'
    $p = New-TestProject 'takelive'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-live','-OwnerHost','host-a') | Out-Null
    $take = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','takeover','-SessionID','ses-other','-OwnerHost','host-b','-Reason','want it') -AllowFail
    Assert 'G1 takeover of live different owner refused' ($take.Exit -ne 0 -and $take.Text -match 'OWNER-CONFLICT' -and $take.Text -match 'stale')
    $own = Read-Owner $p
    Assert 'G2 owner unchanged after refused takeover' ($own.sessionID -eq 'ses-live')

    Write-Host 'H. engine default-on auto-acquire/heartbeat/fail-closed (T569)'
    $p = New-TestProject 'autolease'
    # H1: first mutation auto-acquires the lease from the env session identity
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','H1','-Files','h1.txt','-NoIssueCheck','-Id','T001') | Out-Null
    $own = Read-Owner $p
    Assert 'H1 first mutation auto-acquires lease from env session' ($null -ne $own -and $own.sessionID -eq 'owner-lease-tests-suite' -and $own.acquiredAt -and $own.heartbeatAt)
    $jH = Get-Content -LiteralPath (Join-Path $p '.harness\journal.jsonl') -Raw
    Assert 'H2 auto-acquire journalled (owner-acquire, source=auto)' ($jH -match 'owner-acquire' -and $jH -match 'owner-lease-tests-suite' -and $jH -match 'source=auto')
    # H3: same session idempotent + heartbeat refresh
    $a1 = Get-OwnerInstant $own.acquiredAt
    $hb1 = Get-OwnerInstant $own.heartbeatAt
    Start-Sleep -Milliseconds 1100
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','H3','-Files','h3.txt','-NoIssueCheck','-Id','T002') | Out-Null
    $own2 = Read-Owner $p
    $hb2 = Get-OwnerInstant $own2.heartbeatAt
    $a2 = Get-OwnerInstant $own2.acquiredAt
    Assert 'H3 same-session mutation heartbeats lease (acquiredAt preserved)' ($own2.sessionID -eq 'owner-lease-tests-suite' -and $hb2 -gt $hb1 -and $a2 -eq $a1)
    # H4: live different owner refused before state change
    $beforeH4 = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    $claim = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T002','-Agent','worker-x','-SessionID','ses-intruder') -AllowFail
    $afterH4 = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    Assert 'H4 live different owner refused OWNER-CONFLICT before state change' ($claim.Exit -ne 0 -and $claim.Text -match 'OWNER-CONFLICT' -and $beforeH4 -eq $afterH4)
    # H5: unresolvable identity fails closed with an actionable message
    $savedSid = $env:OPENCODE_SESSION_ID
    Remove-Item Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue
    try {
        $anon = Invoke-Harness -HarnessArgs @('pause','-Project',$p,'-Id','T001') -AllowFail
        Assert 'H5 no identity fails closed (OWNER-LEASE REQUIRED)' ($anon.Exit -ne 0 -and $anon.Text -match 'OWNER-LEASE REQUIRED' -and $anon.Text -match 'OPENCODE_SESSION_ID')
    }
    finally { $env:OPENCODE_SESSION_ID = $savedSid }
    # H6: stale lease auto-taken-over by the next mutation
    $ownPathH6 = Join-Path $p '.harness\owner.json'
    $ownH6 = Get-Content -LiteralPath $ownPathH6 -Raw | ConvertFrom-Json
    $ownH6.heartbeatAt = '2020-01-01T00:00:00.0000000+00:00'
    $ownH6 | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownPathH6 -Encoding UTF8
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','H6','-Files','h6.txt','-NoIssueCheck','-Id','T003','-SessionID','ses-new') | Out-Null
    $ownH6b = Read-Owner $p
    $hbH6 = Get-OwnerInstant $ownH6b.heartbeatAt
    Assert 'H6 stale lease auto-taken-over by next mutation' ($ownH6b.sessionID -eq 'ses-new' -and $hbH6.Year -gt 2020)

    Write-Host ''
    Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail)
    if ($fail -gt 0) { Write-Host "Failures: $($failures -join ', ')" -ForegroundColor Red; exit 1 }
    exit 0
}
finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

