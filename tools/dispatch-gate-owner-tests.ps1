#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for T500/#645 + T1376/#1376 owner presence + dispatch-gate overlap.
.DESCRIPTION
    T1376 (#1376) task-scoped concurrency model: owner.json is a multi-session
    PRESENCE registry (liveness only, never a whole-board exclusion). Covers:
    cross-session concurrent claims of non-conflicting Ready tasks, per-task
    in-flight claim refusal + file-overlap refusal, owner command lifecycle,
    stale presence expiry/pruning + takeover refusal while live, dispatch-gate
    GO when presence is absent/stale/different and HOLD (exit 2, OVERLAP) only
    on a genuine in-flight file overlap (including the exempt path), engine
    presence registration/heartbeat from the env session identity, and
    fail-closed refusal when no session identity resolves. PS7-only.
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

    Write-Host 'B. concurrent cross-session claims + per-task in-flight refusal (T1376)'
    $p = New-TestProject 'claimconcurrent'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Task one','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','a.txt','-Verify','1,6','-Id','T001','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Task two','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','b.txt','-Verify','1,6','-Id','T002','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    $claimA = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T001','-Agent','worker-a','-SessionID','ses-owner','-OwnerHost','host-a')
    Assert 'B1 ses-owner claims T001' ($claimA.Text -match 'T001 -> Assigned')
    $claimB = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T002','-Agent','worker-b','-SessionID','ses-other','-OwnerHost','host-b')
    Assert 'B2 ses-other concurrently claims non-conflicting T002 (different live session)' ($claimB.Text -match 'T002 -> Assigned')
    $state = Read-Tasks $p
    $tB1 = Get-Task $state 'T001'; $tB2 = Get-Task $state 'T002'
    Assert 'B3 both tasks in-flight under their claiming sessions' ($tB1.status -eq 'Assigned' -and $tB1.sessionID -eq 'ses-owner' -and $tB1.host -eq 'host-a' -and $tB2.status -eq 'Assigned' -and $tB2.sessionID -eq 'ses-other' -and $tB2.host -eq 'host-b')
    $ownB = Read-Owner $p
    Assert 'B4 owner.json v2 presence lists both live sessions (mirror = latest)' ($ownB.version -eq 2 -and $null -ne $ownB.sessions.'ses-owner' -and $null -ne $ownB.sessions.'ses-other' -and $ownB.sessionID -eq 'ses-other')
    $before = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    $claimRefuse = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T001','-Agent','worker-c','-SessionID','ses-other','-OwnerHost','host-b') -AllowFail
    Assert 'B5 claim of in-flight task under different live session refused' ($claimRefuse.Exit -ne 0 -and $claimRefuse.Text -match "Cannot claim task 'T001'" -and $claimRefuse.Text -match "different live sessionID 'ses-owner'" -and $claimRefuse.Text -match 'ses-other')
    $after = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    Assert 'B6 tasks.json unchanged on in-flight claim refusal' ($before -eq $after)
    $tB1b = Get-Task (Read-Tasks $p) 'T001'
    Assert 'B7 T001 still Assigned to ses-owner / worker-a' ($tB1b.status -eq 'Assigned' -and $tB1b.sessionID -eq 'ses-owner' -and $tB1b.assignedAgent -eq 'worker-a')

    Write-Host 'C. claim records identity + cross-session file-overlap refusal (T1376)'
    $state = Read-Tasks $p; $t = Get-Task $state 'T001'
    Assert 'C1 task records sessionID and host' ($t.sessionID -eq 'ses-owner' -and $t.host -eq 'host-a' -and $t.assignedAgent -eq 'worker-a')
    $journal = Get-Content -LiteralPath (Join-Path $p '.harness\journal.jsonl') -Raw
    Assert 'C2 claim journal records sessionID/host' ($journal -match "cmd.*claim" -and $journal -match "sessionID='ses-owner'" -and $journal -match "host='host-a'")
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Overlap one','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','a.txt','-Verify','1,6','-Id','T003','-SessionID','ses-other','-OwnerHost','host-b') | Out-Null
    $ov = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T003','-Agent','worker-c','-SessionID','ses-other','-OwnerHost','host-b') -AllowFail
    Assert 'C3 overlapping file claim refused (cross-session)' ($ov.Exit -ne 0 -and $ov.Text -match 'File-ownership conflict' -and $ov.Text -match 'T001:a\.txt')
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','Overlap nested','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','a.txt\sub.txt','-Verify','1,6','-Id','T004','-SessionID','ses-other','-OwnerHost','host-b') | Out-Null
    $ov2 = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T004','-Agent','worker-c','-SessionID','ses-owner','-OwnerHost','host-a') -AllowFail
    Assert 'C4 nested path overlap refused (one path inside the other)' ($ov2.Exit -ne 0 -and $ov2.Text -match 'File-ownership conflict' -and $ov2.Text -match 'T001:a\.txt')

    Write-Host 'D. concurrent board mutations for different live sessions (T1376)'
    $p = New-TestProject 'mutate'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    $add = Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','X','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','x.txt','-Verify','1,6','-Id','T010','-SessionID','ses-other') -AllowFail
    Assert 'D1 add succeeds for a different live session (presence is not exclusion)' ($add.Exit -eq 0 -and $add.Text -match 'T010 ->')
    $state = Read-Tasks $p
    $ownD = Read-Owner $p
    Assert 'D2 task added and both sessions present in owner.json' ((@($state.tasks | Where-Object { $_.id -eq 'T010' }).Count) -eq 1 -and $null -ne $ownD.sessions.'ses-owner' -and $null -ne $ownD.sessions.'ses-other')

    Write-Host 'E. stale owner expiry + takeover requires reason'
    $p = New-TestProject 'stale'
    Invoke-Harness -HarnessArgs @('owner','-Project',$p,'-Action','acquire','-SessionID','ses-dead','-OwnerHost','host-a') | Out-Null
    # Make owner stale: dead PID + old heartbeat.
    $ownerPath = Join-Path $p '.harness\owner.json'
    $own = Get-Content -LiteralPath $ownerPath -Raw | ConvertFrom-Json
    $own.pid = 999999
    $own.heartbeatAt = '2000-01-01T00:00:00.0000000+00:00'
    foreach ($sp in @($own.sessions.PSObject.Properties)) {
        $sp.Value.pid = 999999
        $sp.Value.heartbeatAt = '2000-01-01T00:00:00.0000000+00:00'
    }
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
    foreach ($sp in @($own.sessions.PSObject.Properties)) {
        $sp.Value.pid = 999999
        $sp.Value.heartbeatAt = '2000-01-01T00:00:00.0000000+00:00'
    }
    $own | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownerPath2 -Encoding UTF8
    $acq = Invoke-Harness -HarnessArgs @('owner','-Project',$p2,'-Action','acquire','-SessionID','ses-fresh','-OwnerHost','host-c')
    Assert 'E5 stale owner can be acquired over by new session' ($acq.Text -match 'OWNER-ACQUIRED' -and $acq.Text -match 'ses-fresh')

    Write-Host 'F. dispatch-gate: presence never refuses; HOLD only on genuine overlap (T1376)'
    $p = New-TestProject 'gate'
    $ownerPath = Join-Path $p '.harness\owner.json'
    $guardPath = Join-Path $env:TEMP 'no-such-guard.ps1'
    # F1: no owner.json + no in-flight overlap => GO (no NO-OWNER refusal)
    $go = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $goCode = $LASTEXITCODE
    $goObj = $null; try { $goObj = ($go -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F1 missing owner.json => GO (presence is not required)' ($goCode -eq 0 -and $null -ne $goObj -and $goObj.verdict -eq 'GO') "code=$goCode verdict=$($goObj.verdict)"
    # T1192/D7 (#1208): sub-1 OwnerTtlMinutes is clamped to 1 with a warning.
    $clamp = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -OwnerTtlMinutes 0 -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $clampText = $clamp -join "`n"
    $clampObj = $null
    $clampOpen = $clampText.IndexOf('{'); $clampClose = $clampText.LastIndexOf('}')
    if ($clampOpen -ge 0 -and $clampClose -gt $clampOpen) {
        try { $clampObj = $clampText.Substring($clampOpen, $clampClose - $clampOpen + 1) | ConvertFrom-Json } catch {}
    }
    Assert 'F1c sub-1 OwnerTtlMinutes clamped to 1 with warning (T1192/D7)' (($clampText -match 'clamped to 1 minute') -and ($null -ne $clampObj) -and ($clampObj.verdict -eq 'GO')) "clamp=$clampText"

    # live presence of another session => GO (no whole-board OWNER-CONFLICT)
    $now = (Get-Date).ToUniversalTime().ToString('o')
    $ownerObj = [ordered]@{ sessionID='ses-owner'; host='host-a'; pid=$PID; acquiredAt=$now; heartbeatAt=$now }
    $ownerObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownerPath -Encoding UTF8
    $conf = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $confCode = $LASTEXITCODE
    $confObj = $null; try { $confObj = ($conf -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F2 different live session present => GO (no OWNER-CONFLICT)' ($confCode -eq 0 -and $null -ne $confObj -and $confObj.verdict -eq 'GO') "code=$confCode verdict=$($confObj.verdict)"

    # same session => GO
    $same = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-owner' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $sameCode = $LASTEXITCODE
    $sameObj = $null; try { $sameObj = ($same -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F3 same session present => GO' ($sameCode -eq 0 -and $null -ne $sameObj -and $sameObj.verdict -eq 'GO')

    # env OPENCODE_SESSION_ID resolver: matching or different presence both GO
    $env:OPENCODE_SESSION_ID = 'ses-owner'
    try {
        $envGo = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
        $envCode = $LASTEXITCODE
        $envObj = $null; try { $envObj = ($envGo -join "`n") | ConvertFrom-Json } catch {}
        Assert 'F4b env OPENCODE_SESSION_ID matches owner => GO (no explicit -SessionID)' ($envCode -eq 0 -and $null -ne $envObj -and $envObj.verdict -eq 'GO')
        $env:OPENCODE_SESSION_ID = 'ses-intruder'
        $envConf = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
        $envConfObj = $null; try { $envConfObj = ($envConf -join "`n") | ConvertFrom-Json } catch {}
        Assert 'F4c env OPENCODE_SESSION_ID different from presence => GO (no whole-board exclusion)' ($LASTEXITCODE -eq 0 -and $null -ne $envConfObj -and $envConfObj.verdict -eq 'GO')
    }
    finally { $env:OPENCODE_SESSION_ID = 'owner-lease-tests-suite' }

    # exempt wrapper: another live session is not refused
    $conf2 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $conf2Code = $LASTEXITCODE
    $conf2Obj = $null; try { $conf2Obj = ($conf2 -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F5 dispatch-gate-exempt GO when presence is another live session' ($conf2Code -eq 0 -and $null -ne $conf2Obj -and $conf2Obj.verdict -eq 'GO')

    # stale presence in gate => GO (stale entry is not a refusal)
    $staleOwner = [ordered]@{ sessionID='ses-dead'; host='host-a'; pid=999999; acquiredAt='2000-01-01T00:00:00.0000000+00:00'; heartbeatAt='2000-01-01T00:00:00.0000000+00:00' }
    $stalePath = Join-Path $work 'stale-owner.json'
    $staleOwner | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stalePath -Encoding UTF8
    $stale = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $stalePath -SessionID 'ses-other' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $staleCode = $LASTEXITCODE
    $staleObj = $null; try { $staleObj = ($stale -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F6 stale presence => GO (no NO-OWNER refusal)' ($staleCode -eq 0 -and $null -ne $staleObj -and $staleObj.verdict -eq 'GO')
    $noOwnerExempt = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $stalePath -SessionID 'ses-other' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $noOwnerExemptObj = $null; try { $noOwnerExemptObj = ($noOwnerExempt -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F7 dispatch-gate-exempt forwards stale-presence GO (no NO-OWNER)' ($LASTEXITCODE -eq 0 -and $null -ne $noOwnerExemptObj -and $noOwnerExemptObj.verdict -eq 'GO')

    # Genuine overlap: dispatch file claims overlap an in-flight board task
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','In-flight one','-Desc','d','-Outcome','o','-Accept','a','-Agent','implementer','-Priority','1','-Files','src/app.ps1','-Verify','1,6','-Id','T100','-SessionID','ses-owner','-OwnerHost','host-a','-NoIssueCheck') | Out-Null
    Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T100','-Agent','worker-a','-SessionID','ses-owner','-OwnerHost','host-a') | Out-Null
    $ovGate = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -Files 'src/app.ps1' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $ovGateCode = $LASTEXITCODE
    $ovGateObj = $null; try { $ovGateObj = ($ovGate -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F8 overlapping -Files => HOLD exit 2 with overlaps' ($ovGateCode -eq 2 -and $null -ne $ovGateObj -and $ovGateObj.verdict -eq 'HOLD' -and (@($ovGateObj.overlaps) -contains 'T100:src/app.ps1')) "code=$ovGateCode verdict=$($ovGateObj.verdict) overlaps=$($ovGateObj.overlaps -join ',')"
    Assert 'F8b HOLD reason names overlap + D-248 live claim never stolen' (($ovGateObj.reason -match '^OVERLAP:') -and ($ovGateObj.reason -match 'file-claim overlap with in-flight task\(s\)') -and ($ovGateObj.reason -match 'T100:src/app\.ps1') -and ($ovGateObj.reason -match 'D-248'))
    $ovNested = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -Files 'src/app.ps1/sub.txt' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $ovNestedCode = $LASTEXITCODE
    $ovNestedObj = $null; try { $ovNestedObj = ($ovNested -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F9 nested path overlap => HOLD' ($ovNestedCode -eq 2 -and $null -ne $ovNestedObj -and $ovNestedObj.verdict -eq 'HOLD' -and (@($ovNestedObj.overlaps) -contains 'T100:src/app.ps1'))
    $taskJsonPath = Join-Path $work 'task-overlap.json'
    [ordered]@{ id='T999'; files=@('src/app.ps1') } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $taskJsonPath -Encoding UTF8
    $ovTj = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -TaskJson $taskJsonPath -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $ovTjCode = $LASTEXITCODE
    $ovTjObj = $null; try { $ovTjObj = ($ovTj -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F10 -TaskJson file overlap => HOLD' ($ovTjCode -eq 2 -and $null -ne $ovTjObj -and $ovTjObj.verdict -eq 'HOLD' -and (@($ovTjObj.overlaps) -contains 'T100:src/app.ps1'))
    $goNo = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -DispatchExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -Files 'docs/readme.md' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $goNoCode = $LASTEXITCODE
    $goNoObj = $null; try { $goNoObj = ($goNo -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F11 non-overlapping files => GO' ($goNoCode -eq 0 -and $null -ne $goNoObj -and $goNoObj.verdict -eq 'GO')
    $ovEx = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gateExempt -Json -OwnerStatePath $ownerPath -SessionID 'ses-other' -Files 'src/app.ps1' -ModelDriftGuardPath $guardPath 2>&1 | ForEach-Object { $_.ToString() }
    $ovExCode = $LASTEXITCODE
    $ovExObj = $null; try { $ovExObj = ($ovEx -join "`n") | ConvertFrom-Json } catch {}
    Assert 'F12 dispatch-gate-exempt honours OVERLAP HOLD' ($ovExCode -eq 2 -and $null -ne $ovExObj -and $ovExObj.verdict -eq 'HOLD' -and (@($ovExObj.overlaps) -contains 'T100:src/app.ps1'))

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
    # H4: in-flight task claim by a different live session refused before state change
    Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T002','-Agent','worker-a','-OwnerHost','host-a') | Out-Null
    $beforeH4 = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    $claim = Invoke-Harness -HarnessArgs @('claim','-Project',$p,'-Id','T002','-Agent','worker-x','-SessionID','ses-intruder') -AllowFail
    $afterH4 = Get-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Raw
    Assert 'H4 cross-session claim of in-flight task refused before state change' ($claim.Exit -ne 0 -and $claim.Text -match 'different live sessionID' -and $claim.Text -match 'owner-lease-tests-suite' -and $beforeH4 -eq $afterH4)
    # H5: unresolvable identity fails closed with an actionable message
    $savedSid = $env:OPENCODE_SESSION_ID
    Remove-Item Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue
    try {
        $anon = Invoke-Harness -HarnessArgs @('pause','-Project',$p,'-Id','T001') -AllowFail
        Assert 'H5 no identity fails closed (OWNER-LEASE REQUIRED)' ($anon.Exit -ne 0 -and $anon.Text -match 'OWNER-LEASE REQUIRED' -and $anon.Text -match 'OPENCODE_SESSION_ID')
    }
    finally { $env:OPENCODE_SESSION_ID = $savedSid }
    # H6: stale presence entries expire/prune; next mutation registers the new session
    $ownPathH6 = Join-Path $p '.harness\owner.json'
    $ownH6 = Get-Content -LiteralPath $ownPathH6 -Raw | ConvertFrom-Json
    $ownH6.heartbeatAt = '2020-01-01T00:00:00.0000000+00:00'
    foreach ($sp in @($ownH6.sessions.PSObject.Properties)) {
        $sp.Value.heartbeatAt = '2020-01-01T00:00:00.0000000+00:00'
    }
    $ownH6 | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ownPathH6 -Encoding UTF8
    Invoke-Harness -HarnessArgs @('add','-Project',$p,'-Title','H6','-Files','h6.txt','-NoIssueCheck','-Id','T003','-SessionID','ses-new') | Out-Null
    $ownH6b = Read-Owner $p
    $hbH6 = Get-OwnerInstant $ownH6b.heartbeatAt
    Assert 'H6 stale presence expired/pruned; next mutation registers ses-new' ($ownH6b.sessionID -eq 'ses-new' -and $hbH6.Year -gt 2020)

    # T1393 / #1387: board-scope resolution (cross-project carve-out).
    Write-Host '  [T1393] board-scoped dispatch-gate (cross-project carve-out)' -ForegroundColor Cyan
    $pA = New-TestProject 't1393-board-a'
    $pB = New-TestProject 't1393-board-b'
    try {
        # Board A has an in-flight task claiming shared.txt (live owner ses-A).
        Invoke-Harness -HarnessArgs @('add','-Project',$pA,'-Title','A1','-Files','shared.txt','-NoIssueCheck','-Id','TA001') | Out-Null
        Invoke-Harness -HarnessArgs @('claim','-Project',$pA,'-Id','TA001','-Agent','worker-a','-SessionID','ses-A','-OwnerHost','host-a') | Out-Null
        # Board B is a different project with no overlapping in-flight work.
        Invoke-Harness -HarnessArgs @('add','-Project',$pB,'-Title','B1','-Files','other.txt','-NoIssueCheck','-Id','TB001') | Out-Null

        $gateJsonA = Join-Path $env:TEMP ("t1393-gate-a-" + [guid]::NewGuid().ToString('N').Substring(0,6) + '.json')
        $gateJsonB = Join-Path $env:TEMP ("t1393-gate-b-" + [guid]::NewGuid().ToString('N').Substring(0,6) + '.json')
        $taskOverlap = Join-Path $env:TEMP ("t1393-task-" + [guid]::NewGuid().ToString('N').Substring(0,6) + '.json')
        @{ id='TX1'; files=@('shared.txt') } | ConvertTo-Json | Set-Content -LiteralPath $taskOverlap -Encoding UTF8

        # (1) -Project resolves that project's owner.json (board scope explicit).
        $gA = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -Project $pA -TaskJson $taskOverlap -Json -NoRecord 2>$null | Out-String
        $gAExit = $LASTEXITCODE
        $gAObj = $null; try { $gAObj = $gA | ConvertFrom-Json } catch {}
        $expectedA = (Join-Path $pA '.harness\owner.json')
        Assert 'T1393 -Project resolves target board owner.json' ($null -ne $gAObj -and $gAObj.boardScopePath -eq $expectedA -and $gAObj.boardScopeSource -eq 'project')

        # (2) Cross-project dispatch: gate scoped to board B must NOT HOLD because of board A's live owner/overlap.
        $gB = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -Project $pB -TaskJson $taskOverlap -Json -NoRecord 2>$null | Out-String
        $gBExit = $LASTEXITCODE
        $gBObj = $null; try { $gBObj = $gB | ConvertFrom-Json } catch {}
        $expectedB = (Join-Path $pB '.harness\owner.json')
        Assert 'T1393 cross-project dispatch scoped to target board does NOT HOLD on other board overlap' ($gBExit -ne 2 -and $null -ne $gBObj -and $gBObj.verdict -ne 'HOLD' -and $gBObj.boardScopePath -eq $expectedB -and $gBObj.boardScopeSource -eq 'project')

        # (3) Board's own overlap still refuses fail-closed.
        Assert 'T1393 target board own overlap still HOLDs fail-closed' ($gAExit -eq 2 -and $null -ne $gAObj -and $gAObj.verdict -eq 'HOLD' -and ($gAObj.reason -match 'OVERLAP'))

        # (4) No-context invocation warns (cwd fallback) and reports scope source.
        $pEmpty = Join-Path $env:TEMP ("t1393-empty-" + [guid]::NewGuid().ToString('N').Substring(0,6))
        New-Item -ItemType Directory -Force -Path $pEmpty | Out-Null
        # Run from a dir with no explicit project to trigger cwd warning; capture stderr+stdout
        $prev = Get-Location
        try {
            Set-Location -LiteralPath $pEmpty
            $noCtxOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File $gate -TaskJson $taskOverlap -Json -NoRecord 2>&1 | Out-String
            $noCtxExit = $LASTEXITCODE
        } finally { Set-Location -LiteralPath $prev.Path }
        $noCtxText = $noCtxOut
        $noCtxObj = $null
        try {
            $start = $noCtxText.IndexOf('{'); $end = $noCtxText.LastIndexOf('}')
            if ($start -ge 0 -and $end -gt $start) { $noCtxObj = $noCtxText.Substring($start, $end - $start + 1) | ConvertFrom-Json }
        } catch {}
        Assert 'T1393 no-context invocation warns about cwd board scope' ($noCtxText -match 'BOARD-SCOPE WARNING' -and $noCtxText -match 'cwd' -and $null -ne $noCtxObj -and $noCtxObj.boardScopeSource -eq 'cwd')

    } finally {
        Remove-Item -LiteralPath $pA -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $pB -Recurse -Force -ErrorAction SilentlyContinue
    }

    # T1393 carve-out wording pin (shift-left)
    $agents = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\config\AGENTS.md') -Raw
    $agentsMirror = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\modules\factory-config\config\AGENTS.md') -Raw
    $carveoutNeedle = 'cross-repo/workspace dispatch is not gated by another board''s lease, #1387'
    Assert 'T1393 carve-out wording pinned in config/AGENTS.md' ($agents -match [regex]::Escape($carveoutNeedle))
    Assert 'T1393 carve-out wording pinned in module mirror' ($agentsMirror -match [regex]::Escape($carveoutNeedle))
    Assert 'T1393 AGENTS.md mirror byte-identical' ($agents -ceq $agentsMirror)
    $leaseDoc = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\docs\workflow\harness-owner-lease.md') -Raw
    Assert 'T1393 lease doc pins board-scope carve-out' ($leaseDoc -match 'board being mutated' -and $leaseDoc -match '#1387' -and $leaseDoc -match 'explicit `-Project`')

    Write-Host ''
    Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail)
    if ($fail -gt 0) { Write-Host "Failures: $($failures -join ', ')" -ForegroundColor Red; exit 1 }
    exit 0
}
finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

