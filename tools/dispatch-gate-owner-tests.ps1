#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for T500/#645 owner-lease + dispatch-gate OWNER-CONFLICT.
.DESCRIPTION
    Covers: second-session claim refusal, stale-owner expiry/takeover, owner
    release, OWNER-CONFLICT gate verdict including exempt path, and zero state
    mutation on refusal. PS7-only.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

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
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Task one','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','a.txt','-Verify','1,6','-Id','T001') | Out-Null
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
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

    Write-Host 'F. dispatch-gate OWNER-CONFLICT (including exempt path)'
    $p = New-TestProject 'gate'
    # no owner => gate behaves normally (GO in exempt path)
    $go = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath (Join-Path $p '.harness\owner.json') -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $goCode = $LASTEXITCODE
    $goObj = $null; try { $goObj = ($go -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F1 no owner => exempt gate GO' ($goCode -eq 0 -and $null -ne $goObj -and $goObj.verdict -eq 'GO')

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

    # same session => GO
    $same = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-owner' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $sameCode = $LASTEXITCODE
    $sameObj = $null; try { $sameObj = ($same -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F4 same session => GO' ($sameCode -eq 0 -and $null -ne $sameObj -and $sameObj.verdict -eq 'GO')

    # exempt wrapper also honours OWNER-CONFLICT
    $conf2 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $conf2Code = $LASTEXITCODE
    $conf2Obj = $null; try { $conf2Obj = ($conf2 -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F5 dispatch-gate-exempt honours OWNER-CONFLICT' ($conf2Code -eq 2 -and $null -ne $conf2Obj -and $conf2Obj.verdict -eq 'OWNER-CONFLICT')

    # stale owner in gate => no conflict
    $staleOwner = [ordered]@{ sessionID='ses-dead'; host='host-a'; pid=999999; acquiredAt='2000-01-01T00:00:00.0000000+00:00'; heartbeatAt='2000-01-01T00:00:00.0000000+00:00' }
    $stalePath = Join-Path $work 'stale-owner.json'
    $staleOwner | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stalePath -Encoding UTF8
    $stale = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $stalePath -SessionID 'ses-other' -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') 2>&1 | ForEach-Object { $_.ToString() }
    $staleCode = $LASTEXITCODE
    $staleObj = $null; try { $staleObj = ($stale -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F6 stale owner does not block gate' ($staleCode -eq 0 -and $null -ne $staleObj -and $staleObj.verdict -eq 'GO')

    Write-Host 'G. live owner takeover refused'
    $p = New-TestProject 'takelive'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-live','-OwnerHost','host-a') | Out-Null
    $take = Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','takeover','-SessionID','ses-other','-OwnerHost','host-b','-Reason','want it') -AllowFail
    Assert 'G1 takeover of live different owner refused' ($take.Exit -ne 0 -and $take.Text -match 'OWNER-CONFLICT' -and $take.Text -match 'stale')
    $own = Read-Owner $p
    Assert 'G2 owner unchanged after refused takeover' ($own.sessionID -eq 'ses-live')

    Write-Host ''
    Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail)
    if ($fail -gt 0) { Write-Host "Failures: $($failures -join ', ')" -ForegroundColor Red; exit 1 }
    exit 0
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

