#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/swarm-queue.ps1.

.DESCRIPTION
    Uses temp fixtures plus mock harness and mock dispatch-gate scripts
    (MOCK_HARNESS_NEXT_FILE / MOCK_GATE_VERDICT env seams). No network, no live
    board, no model calls. Covers:
      - GO plan (board maxParallel / in-flight / agent-budget slots, item shape,
        deterministic JSON, deferred no-slot)
      - gate HOLD / NO-OWNER / BLOCK verdicts, gate called with -NoRecord
      - owner presence liveness only (T1376): another live session, stale,
        missing or corrupt registry never refuses; v2 sessions map + legacy
        single-session file; gate still probed
      - budget caps, expired budget slots, corrupt budget fail-closed
      - board validation (Ready, deps, file-claim conflicts, in-flight overlaps)
      - global pause and harness failure
      - DryRun plan, -Loop items-ready and timeout bounds

    Run with either edition:
      pwsh -NoProfile -File tools/swarm-queue-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/swarm-queue-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$swarm = Join-Path $scriptDir 'swarm-queue.ps1'
if (-not (Test-Path -LiteralPath $swarm -PathType Leaf)) {
    Write-Error "swarm-queue.ps1 not found: $swarm"
    exit 2
}
$swarm = (Resolve-Path -LiteralPath $swarm).Path
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
$script:Failed = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:Failed += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('swarm-queue-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Fixture {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = if ($Object -is [string]) { $Object } else { $Object | ConvertTo-Json -Depth 20 }
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

function Invoke-Swarm {
    param([string[]]$SwarmArgs)
    $lines = @()
    $code = 0
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $swarm @SwarmArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Exit = [int]$code; Out = (@($lines) -join "`n") }
}

function Read-Parsed {
    param($Run)
    $j = $null
    try { $j = $Run.Out | ConvertFrom-Json } catch { }
    return $j
}

# --- mock seams -------------------------------------------------------------
$mockHarness = Join-Path $work 'mock-harness.ps1'
@'
$code = 0
if ($env:MOCK_HARNESS_EXIT) { $code = [int]$env:MOCK_HARNESS_EXIT }
if ($code -ne 0) {
    Write-Output "mock harness failure"
    exit $code
}
[System.IO.File]::ReadAllText($env:MOCK_HARNESS_NEXT_FILE)
exit 0
'@ | Set-Content -LiteralPath $mockHarness -Encoding Ascii

$mockGate = Join-Path $work 'mock-gate.ps1'
@'
$verdict = [string]$env:MOCK_GATE_VERDICT
if (-not $verdict) { $verdict = 'GO' }
$code = 0
if ($verdict -eq 'HOLD') { $code = 2 }
elseif ($verdict -eq 'NO-OWNER' -or $verdict -eq 'OWNER-CONFLICT') { $code = 2 }
elseif ($verdict -eq 'BLOCK') { $code = 3 }
if ($env:MOCK_GATE_LOG) {
    Add-Content -LiteralPath $env:MOCK_GATE_LOG -Value ($args -join ' ')
}
if ($env:MOCK_GATE_SEQ_FILE) {
    $n = 0
    if (Test-Path -LiteralPath $env:MOCK_GATE_SEQ_FILE) {
        try { $n = [int](Get-Content -LiteralPath $env:MOCK_GATE_SEQ_FILE -Raw) } catch { $n = 0 }
    }
    $n++
    Set-Content -LiteralPath $env:MOCK_GATE_SEQ_FILE -Value $n -Encoding Ascii
    $until = 0
    if ($env:MOCK_GATE_SEQ_UNTIL) { $until = [int]$env:MOCK_GATE_SEQ_UNTIL }
    if ($until -gt 0 -and $n -ge $until) { $verdict = 'GO'; $code = 0 }
}
[ordered]@{ verdict = $verdict; reason = "mock gate $verdict" } | ConvertTo-Json -Compress
exit $code
'@ | Set-Content -LiteralPath $mockGate -Encoding Ascii

$prevNext = $env:MOCK_HARNESS_NEXT_FILE
$prevExit = $env:MOCK_HARNESS_EXIT
$prevVerdict = $env:MOCK_GATE_VERDICT
$prevGateLog = $env:MOCK_GATE_LOG
$prevSeqFile = $env:MOCK_GATE_SEQ_FILE
$prevSeqUntil = $env:MOCK_GATE_SEQ_UNTIL
$prevOpenCodeSession = $env:OPENCODE_SESSION_ID

$project = Join-Path $work 'project'
$harnessDir = Join-Path $project '.harness'
New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
$nextFile = Join-Path $work 'next.json'
$ownerOk = Join-Path $work 'owner-ok.json'
$ownerOther = Join-Path $work 'owner-other.json'
$ownerMulti = Join-Path $work 'owner-multi.json'
$ownerStale = Join-Path $work 'owner-stale.json'
$ownerCorrupt = Join-Path $work 'owner-corrupt.json'
$ownerMissing = Join-Path $work 'owner-missing.json'
$budgetOne = Join-Path $work 'budget-one.json'
$budgetEmpty = Join-Path $work 'budget-empty.json'
$budgetExpired = Join-Path $work 'budget-expired.json'
$budgetCorrupt = Join-Path $work 'budget-corrupt.json'
$nowFixed = '2026-12-31T12:05:00.0000000Z'

# T1208 (#1208): engine idle-TTL default is 3 min; the fixed clock is 12:05, so
# "live" fixtures must sit within 3 min of it (12:03 = 2 min idle), while the
# stale fixture (11:00 = 65 min idle) stays stale under any TTL.
Write-Fixture $ownerOk ([ordered]@{ sessionID = 'sess-owner'; host = 'test-host'; pid = 0; acquiredAt = '2026-12-31T12:00:00.0000000Z'; heartbeatAt = '2026-12-31T12:03:00.0000000Z' })
Write-Fixture $ownerOther ([ordered]@{ sessionID = 'sess-other'; host = 'test-host'; pid = 0; acquiredAt = '2026-12-31T12:00:00.0000000Z'; heartbeatAt = '2026-12-31T12:03:00.0000000Z' })
# T1376 (#1376): v2 multi-session presence registry fixture.
Write-Fixture $ownerMulti ([ordered]@{
    version = 2
    sessionID = 'sess-other'; host = 'test-host'; pid = 0
    acquiredAt = '2026-12-31T12:01:00.0000000Z'; heartbeatAt = '2026-12-31T12:04:00.0000000Z'
    sessions = [ordered]@{
        'sess-owner' = [ordered]@{ sessionID = 'sess-owner'; host = 'test-host'; pid = 0; acquiredAt = '2026-12-31T12:00:00.0000000Z'; heartbeatAt = '2026-12-31T12:03:00.0000000Z' }
        'sess-other' = [ordered]@{ sessionID = 'sess-other'; host = 'test-host'; pid = 0; acquiredAt = '2026-12-31T12:01:00.0000000Z'; heartbeatAt = '2026-12-31T12:04:00.0000000Z' }
    }
})
Write-Fixture $ownerStale ([ordered]@{ sessionID = 'sess-owner'; host = 'test-host'; pid = 0; acquiredAt = '2026-12-31T11:00:00.0000000Z'; heartbeatAt = '2026-12-31T11:00:00.0000000Z' })
Write-Fixture $ownerCorrupt '{not-json'
Write-Fixture $budgetOne ([ordered]@{ version = 1; maxTotal = 3; maxChildrenPerParent = 2; slots = @([ordered]@{ slot = 'slot-1'; lease_expires_at = '2026-12-31T12:30:00.0000000Z' }) })
Write-Fixture $budgetEmpty ([ordered]@{ version = 1; maxTotal = 3; maxChildrenPerParent = 2; slots = @() })
Write-Fixture $budgetExpired ([ordered]@{ version = 1; maxTotal = 3; maxChildrenPerParent = 2; slots = @([ordered]@{ slot = 'slot-old'; lease_expires_at = '2026-12-31T11:00:00.0000000Z' }) })
Write-Fixture $budgetCorrupt '{broken'

$baseBoard = [ordered]@{
    version = 1
    project = 'swarm-fixture'
    maxParallel = 3
    tasks   = @(
        [ordered]@{ id = 'T001'; title = 'task one'; status = 'Ready'; priority = 2; agent = 'worker'; files = @('tools/a.ps1'); deps = @(); issue = 101 },
        [ordered]@{ id = 'T002'; title = 'task two'; status = 'Ready'; priority = 3; agent = 'worker'; files = @('tools/b.ps1'); deps = @('T000'); issue = 102 },
        [ordered]@{ id = 'T003'; title = 'task three'; status = 'Ready'; priority = 4; agent = 'worker'; files = @('tools/c.ps1'); deps = @(); issue = 103 },
        [ordered]@{ id = 'T000'; title = 'done dep'; status = 'Completed'; priority = 1; agent = 'worker'; files = @(); deps = @(); issue = 100 },
        [ordered]@{ id = 'T004'; title = 'in progress'; status = 'InProgress'; priority = 5; agent = 'worker'; files = @('tools/shared.ps1'); deps = @(); issue = 104 },
        [ordered]@{ id = 'T005'; title = 'conflicting'; status = 'Ready'; priority = 6; agent = 'worker'; files = @('tools/shared.ps1'); deps = @(); issue = 105 },
        [ordered]@{ id = 'T006'; title = 'unmet deps'; status = 'Ready'; priority = 7; agent = 'worker'; files = @('tools/d.ps1'); deps = @('T004'); issue = 106 },
        [ordered]@{ id = 'T007'; title = 'overlaps selected'; status = 'Ready'; priority = 8; agent = 'worker'; files = @('tools/a.ps1'); deps = @(); issue = 107 }
    )
}
Write-Fixture (Join-Path $harnessDir 'tasks.json') $baseBoard

$nextTasks = @(
    [ordered]@{ id = 'T001'; title = 'task one'; status = 'Ready'; priority = 2; agent = 'worker'; deps = @(); files = @('tools/a.ps1'); model_hint = 'free/model'; issue = 101 },
    [ordered]@{ id = 'T002'; title = 'task two'; status = 'Ready'; priority = 3; agent = 'worker'; deps = @('T000'); files = @('tools/b.ps1'); model_hint = 'free/model'; issue = 102 },
    [ordered]@{ id = 'T003'; title = 'task three'; status = 'Ready'; priority = 4; agent = 'worker'; deps = @(); files = @('tools/c.ps1'); model_hint = 'free/model'; issue = 103 }
)
$nextOk = [ordered]@{ inFlight = 1; maxParallel = 3; tasks = $nextTasks }

function Set-Next {
    param($Object)
    Write-Fixture $nextFile $Object
    # T1396 (#1408): keep the board tasks.json maxParallel in sync with the mock
    # harness's reported maxParallel so the shared resolver is the single source.
    $mp = $null
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains('maxParallel')) { $mp = $Object['maxParallel'] }
    }
    elseif ($null -ne $Object.PSObject -and $null -ne $Object.PSObject.Properties['maxParallel']) {
        $mp = $Object.PSObject.Properties['maxParallel'].Value
    }
    if ($null -ne $mp -and [int]$mp -gt 0) {
        $baseBoard['maxParallel'] = [int]$mp
        Write-Fixture (Join-Path $harnessDir 'tasks.json') $baseBoard
    }
}

function Common-Args {
    param([string]$OwnerPath, [string]$BudgetPath, [string]$Session = 'sess-owner')
    $list = @(
        '-Project', $project,
        '-HarnessDir', $harnessDir,
        '-HarnessScript', $mockHarness,
        '-GateScript', $mockGate,
        '-OwnerStatePath', $OwnerPath,
        '-BudgetStatePath', $BudgetPath
    )
    if (-not [string]::IsNullOrEmpty($Session)) { $list += @('-SessionID', $Session) }
    $list += @('-Now', $nowFixed, '-Json')
    return $list
}

try {
    $env:OPENCODE_SESSION_ID = ''
    $env:MOCK_HARNESS_EXIT = ''
    $env:MOCK_GATE_SEQ_FILE = ''
    $env:MOCK_GATE_SEQ_UNTIL = ''
    $env:MOCK_GATE_VERDICT = 'GO'
    $env:MOCK_HARNESS_NEXT_FILE = $nextFile

    Write-Host 'A. GO plan + board/budget slot enforcement'
    Set-Next $nextOk
    $r = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-Once'))
    $j = Read-Parsed $r
    Assert 'A1 exit 0 on GO' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'A2 status GO and gate GO' ($j -and $j.status -eq 'GO' -and $j.gate_verdict -eq 'GO') "status=$($j.status) gate=$($j.gate_verdict)"
    Assert 'A3 owner lease accepted' ($j -and $j.owner.status -eq 'OK' -and $j.owner.sessionID -eq 'sess-owner' -and $j.owner.live -eq $true)
    Assert 'A4 board slots = maxParallel(3)-inFlight(1)=2' ($j.board.maxParallel -eq 3 -and $j.board.inFlight -eq 1 -and $j.board.slots -eq 2) "board=$($j.board | ConvertTo-Json -Compress)"
    Assert 'A5 budget active=1 max=3 slots=2' ($j.budget.active -eq 1 -and $j.budget.maxTotal -eq 3 -and $j.budget.slots -eq 2)
    Assert 'A6 effective slots = min(board,budget)=2' ($j.effective_slots -eq 2)
    Assert 'A7 items = T001,T002 (2)' (@($j.items).Count -eq 2 -and @($j.items | ForEach-Object { $_.id }) -join ',' -eq 'T001,T002') "items=$(@($j.items | ForEach-Object { $_.id }) -join ',')"
    Assert 'A8 deferred T003 no-slot' (@($j.deferred | Where-Object { $_.id -eq 'T003' -and $_.reason -eq 'no-slot' }).Count -eq 1)
    $i1 = @($j.items)[0]
    Assert 'A9 item shape (id/title/agent/priority/files/model_hint/issue/gate_verdict)' ($i1.id -eq 'T001' -and $i1.title -eq 'task one' -and $i1.agent -eq 'worker' -and $i1.priority -eq 2 -and @($i1.files) -contains 'tools/a.ps1' -and $i1.model_hint -eq 'free/model' -and $i1.issue -eq 101 -and $i1.gate_verdict -eq 'GO')
    Assert 'A10 generated_at uses -Now' ($r.Out -match '"generated_at":"2026-12-31T12:05:00\.0000000Z"')
    Assert 'A11 dry_run false' ($j.dry_run -eq $false)

    Write-Host 'B. DryRun + deterministic canonical JSON'
    $rDry = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-DryRun'))
    $jDry = Read-Parsed $rDry
    Assert 'B1 DryRun exit 0 and dry_run=true' ($rDry.Exit -eq 0 -and $jDry -and $jDry.dry_run -eq $true)
    Assert 'B2 DryRun emits same items' (@($jDry.items).Count -eq 2 -and @($jDry.items | ForEach-Object { $_.id }) -join ',' -eq 'T001,T002')
    Assert 'B3 JSON output is single-line compact LF' ($rDry.Out -notmatch "`r" -and ($rDry.Out -split "`n").Count -eq 1) "lines=$(($rDry.Out -split "`n").Count)"
    $rDry2 = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-DryRun'))
    Assert 'B4 identical input -> byte-identical JSON' ($rDry.Out -eq $rDry2.Out)

    Write-Host 'C. Gate verdict handling and -NoRecord probe'
    $gateLog = Join-Path $work 'gate.log'
    if (Test-Path -LiteralPath $gateLog) { Remove-Item -LiteralPath $gateLog -Force }
    $env:MOCK_GATE_LOG = $gateLog
    $env:MOCK_GATE_VERDICT = 'HOLD'
    $rHold = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-Once'))
    $jHold = Read-Parsed $rHold
    Assert 'C1 gate HOLD -> exit 2, status HOLD, no items' ($rHold.Exit -eq 2 -and $jHold.status -eq 'HOLD' -and @($jHold.items).Count -eq 0) "exit=$($rHold.Exit) status=$($jHold.status)"
    Assert 'C2 gate HOLD reason propagated' ($jHold.gate_reason -eq 'mock gate HOLD') "reason=$($jHold.gate_reason)"
    Assert 'C3 gate invoked with -NoRecord and -OwnerStatePath' ((Test-Path $gateLog) -and ((Get-Content $gateLog -Raw) -match '-NoRecord') -and ((Get-Content $gateLog -Raw) -match '-OwnerStatePath')) "log=$(if (Test-Path $gateLog) { Get-Content $gateLog -Raw } else { '' })"
    $env:MOCK_GATE_VERDICT = 'NO-OWNER'
    $rNo = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-Once'))
    $jNo = Read-Parsed $rNo
    Assert 'C4 gate NO-OWNER -> exit 2 status NO-OWNER' ($rNo.Exit -eq 2 -and $jNo.status -eq 'NO-OWNER' -and @($jNo.items).Count -eq 0)
    $env:MOCK_GATE_VERDICT = 'BLOCK'
    $rBlock = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-Once'))
    $jBlock = Read-Parsed $rBlock
    Assert 'C5 gate BLOCK -> exit 3 status BLOCK' ($rBlock.Exit -eq 3 -and $jBlock.status -eq 'BLOCK')
    $env:MOCK_GATE_VERDICT = 'GO'
    $env:MOCK_GATE_LOG = ''

    Write-Host 'D. Presence liveness only (no whole-board exclusion, T1376)'
    Set-Next $nextOk
    $gateLog2 = Join-Path $work 'gate-owner.log'
    if (Test-Path -LiteralPath $gateLog2) { Remove-Item -LiteralPath $gateLog2 -Force }
    $env:MOCK_GATE_LOG = $gateLog2
    $gateCalls = 0
    $rOther = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOther -BudgetPath $budgetOne -Session 'sess-owner') + @('-Once'))
    $jOther = Read-Parsed $rOther
    Assert 'D1 live presence of another session does not refuse (OK, GO plan)' ($rOther.Exit -eq 0 -and $jOther.status -eq 'GO' -and $jOther.owner.status -eq 'OK' -and $jOther.owner.live -eq $true -and $jOther.owner.callerPresent -eq $false) "exit=$($rOther.Exit) status=$($jOther.status) owner=$($jOther.owner | ConvertTo-Json -Compress)"
    $gateCalls++
    $c1 = if (Test-Path -LiteralPath $gateLog2) { @(Get-Content -LiteralPath $gateLog2).Count } else { 0 }
    Assert 'D2 gate IS probed when another live session is present' (($c1 -eq $gateCalls) -and ((Get-Content -LiteralPath $gateLog2 -Raw) -match '-OwnerStatePath')) "calls=$c1"
    $rMulti = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerMulti -BudgetPath $budgetOne -Session 'sess-owner') + @('-Once'))
    $jMulti = Read-Parsed $rMulti
    Assert 'D3 v2 multi-session registry: caller live among 2, OK/GO' ($rMulti.Exit -eq 0 -and $jMulti.status -eq 'GO' -and $jMulti.owner.status -eq 'OK' -and $jMulti.owner.liveSessionCount -eq 2 -and $jMulti.owner.callerPresent -eq $true -and $jMulti.owner.sessionID -eq 'sess-owner') "exit=$($rMulti.Exit) owner=$($jMulti.owner | ConvertTo-Json -Compress)"
    $rThird = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerMulti -BudgetPath $budgetOne -Session 'sess-third') + @('-Once'))
    $jThird = Read-Parsed $rThird
    Assert 'D4 v2 registry caller not listed: presence-only OK/GO (2 live, no refusal)' ($rThird.Exit -eq 0 -and $jThird.status -eq 'GO' -and $jThird.owner.status -eq 'OK' -and $jThird.owner.liveSessionCount -eq 2 -and $jThird.owner.callerPresent -eq $false) "exit=$($rThird.Exit) owner=$($jThird.owner | ConvertTo-Json -Compress)"
    $rStale = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerStale -BudgetPath $budgetOne) + @('-Once'))
    $jStale = Read-Parsed $rStale
    Assert 'D5 stale presence only -> OK/GO with live=false, liveSessionCount=0' ($rStale.Exit -eq 0 -and $jStale.status -eq 'GO' -and $jStale.owner.status -eq 'OK' -and $jStale.owner.live -eq $false -and $jStale.owner.liveSessionCount -eq 0) "exit=$($rStale.Exit) status=$($jStale.status)"
    $rMissing = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerMissing -BudgetPath $budgetOne) + @('-Once'))
    $jMissing = Read-Parsed $rMissing
    Assert 'D6 missing presence registry -> OK/GO (exists=false, not refused)' ($rMissing.Exit -eq 0 -and $jMissing.status -eq 'GO' -and $jMissing.owner.status -eq 'OK' -and $jMissing.owner.exists -eq $false -and $jMissing.owner.live -eq $false) "exit=$($rMissing.Exit) status=$($jMissing.status)"
    $rCorrupt = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerCorrupt -BudgetPath $budgetOne) + @('-Once'))
    $jCorrupt = Read-Parsed $rCorrupt
    Assert 'D7 corrupt presence -> treated as no live presence, not refused' ($rCorrupt.Exit -eq 0 -and $jCorrupt.status -eq 'GO' -and $jCorrupt.owner.status -eq 'OK' -and $jCorrupt.owner.corrupt -eq $true -and $jCorrupt.owner.live -eq $false) "exit=$($rCorrupt.Exit) owner=$($jCorrupt.owner | ConvertTo-Json -Compress)"
    $rNoSid = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne -Session '') + @('-Once'))
    $jNoSid = Read-Parsed $rNoSid
    Assert 'D8 empty caller identity is presence-only (OK/GO, no refusal)' ($rNoSid.Exit -eq 0 -and $jNoSid.status -eq 'GO' -and $jNoSid.owner.status -eq 'OK' -and $jNoSid.owner.callerPresent -eq $false) "exit=$($rNoSid.Exit) owner=$($jNoSid.owner | ConvertTo-Json -Compress)"
    $gateCalls += 6
    $cEnd = if (Test-Path -LiteralPath $gateLog2) { @(Get-Content -LiteralPath $gateLog2).Count } else { 0 }
    Assert 'D9 gate probed on every presence case (no early refusal)' ($cEnd -eq $gateCalls) "calls=$cEnd expected=$gateCalls"
    $env:MOCK_GATE_LOG = ''

    Write-Host 'E. Budget caps and fail-closed budget'
    $nextFit1 = @(
        [ordered]@{ id = 'T001'; title = 'task one'; status = 'Ready'; priority = 2; agent = 'worker'; deps = @(); files = @('tools/a.ps1'); model_hint = ''; issue = 101 },
        [ordered]@{ id = 'T002'; title = 'task two'; status = 'Ready'; priority = 3; agent = 'worker'; deps = @('T000'); files = @('tools/b.ps1'); model_hint = ''; issue = 102 }
    )
    Set-Next ([ordered]@{ inFlight = 1; maxParallel = 3; tasks = $nextFit1 })
    $rBudgetExpired = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetExpired) + @('-Once'))
    $jBudgetExpired = Read-Parsed $rBudgetExpired
    Assert 'E1 expired budget slot reaped -> active=0 slots=3' ($jBudgetExpired.budget.active -eq 0 -and $jBudgetExpired.budget.slots -eq 3)
    Assert 'E2 expired budget still limited by board slots=2' ($jBudgetExpired.effective_slots -eq 2 -and @($jBudgetExpired.items).Count -eq 2)
    $rBudgetEmpty = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Once'))
    $jBudgetEmpty = Read-Parsed $rBudgetEmpty
    Assert 'E3 budget maxTotal cap (3) still board-limited' ($jBudgetEmpty.budget.maxTotal -eq 3 -and $jBudgetEmpty.effective_slots -eq 2)
    $rBudgetCorrupt = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetCorrupt) + @('-Once'))
    $jBudgetCorrupt = Read-Parsed $rBudgetCorrupt
    Assert 'E4 corrupt budget fail closed (slots=0, items=0, GO)' ($rBudgetCorrupt.Exit -eq 0 -and $jBudgetCorrupt.budget.corrupt -eq $true -and $jBudgetCorrupt.budget.slots -eq 0 -and @($jBudgetCorrupt.items).Count -eq 0)
    # T1396 (#1408): stored budget maxTotal is never authoritative - board maxParallel (3) wins.
    $budgetStoredDiff = Join-Path $work 'budget-stored-diff.json'
    Write-Fixture $budgetStoredDiff ([ordered]@{ version = 1; maxTotal = 1; maxChildrenPerParent = 2; slots = @([ordered]@{ slot = 'only'; lease_expires_at = '2026-12-31T12:30:00.0000000Z' }) })
    $rBudgetDiff = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetStoredDiff) + @('-Once'))
    $jBudgetDiff = Read-Parsed $rBudgetDiff
    Assert 'E5 stored maxTotal ignored (board 3 wins): active=1 slots=2 items=2' ($rBudgetDiff.Exit -eq 0 -and $jBudgetDiff.budget.maxTotal -eq 3 -and $jBudgetDiff.budget.slots -eq 2 -and @($jBudgetDiff.items).Count -eq 2) "exit=$($rBudgetDiff.Exit) budget=$($jBudgetDiff.budget | ConvertTo-Json -Compress)"
    $budgetFull = Join-Path $work 'budget-full.json'
    Write-Fixture $budgetFull ([ordered]@{ version = 1; maxTotal = 9; maxChildrenPerParent = 2; slots = @(
        [ordered]@{ slot = 's1'; lease_expires_at = '2026-12-31T12:30:00.0000000Z' },
        [ordered]@{ slot = 's2'; lease_expires_at = '2026-12-31T12:30:00.0000000Z' },
        [ordered]@{ slot = 's3'; lease_expires_at = '2026-12-31T12:30:00.0000000Z' }
    ) })
    $rBudgetFull = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetFull) + @('-Once'))
    $jBudgetFull = Read-Parsed $rBudgetFull
    Assert 'E6 full board budget (3 active of board cap 3) -> slots 0, items 0, deferred no-slot, exit 0' ($rBudgetFull.Exit -eq 0 -and $jBudgetFull.effective_slots -eq 0 -and @($jBudgetFull.items).Count -eq 0 -and @($jBudgetFull.deferred | Where-Object { $_.reason -eq 'no-slot' }).Count -eq 2) "exit=$($rBudgetFull.Exit) slots=$($jBudgetFull.effective_slots)"

    Write-Host 'F. Board validation: status, deps, file conflicts, maxParallel'
    Set-Next ([ordered]@{ inFlight = 3; maxParallel = 3; tasks = $nextFit1 })
    $rNoSlots = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetOne) + @('-Once'))
    $jNoSlots = Read-Parsed $rNoSlots
    Assert 'F1 inFlight==maxParallel -> slots 0, items 0' ($rNoSlots.Exit -eq 0 -and $jNoSlots.effective_slots -eq 0 -and @($jNoSlots.items).Count -eq 0)
    $mixedNext = @(
        [ordered]@{ id = 'T004'; title = 'in progress'; status = 'InProgress'; priority = 5; agent = 'worker'; deps = @(); files = @('tools/shared.ps1'); issue = 104 },
        [ordered]@{ id = 'T005'; title = 'conflicting'; status = 'Ready'; priority = 6; agent = 'worker'; deps = @(); files = @('tools/shared.ps1'); issue = 105 },
        [ordered]@{ id = 'T006'; title = 'unmet deps'; status = 'Ready'; priority = 7; agent = 'worker'; deps = @('T004'); files = @('tools/d.ps1'); issue = 106 },
        [ordered]@{ id = 'T001'; title = 'task one'; status = 'Ready'; priority = 2; agent = 'worker'; deps = @(); files = @('tools/a.ps1'); issue = 101 },
        [ordered]@{ id = 'T007'; title = 'overlaps selected'; status = 'Ready'; priority = 8; agent = 'worker'; deps = @(); files = @('tools/a.ps1'); issue = 107 }
    )
    Set-Next ([ordered]@{ inFlight = 1; maxParallel = 5; tasks = $mixedNext })
    $rMixed = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Once'))
    $jMixed = Read-Parsed $rMixed
    Assert 'F2 non-Ready board task deferred board-status' (@($jMixed.deferred | Where-Object { $_.id -eq 'T004' -and $_.reason -eq 'board-status:InProgress' }).Count -eq 1) "deferred=$($jMixed.deferred | ConvertTo-Json -Compress)"
    Assert 'F3 file conflict with in-flight task deferred' (@($jMixed.deferred | Where-Object { $_.id -eq 'T005' -and $_.reason -like 'file-conflict:*' }).Count -eq 1)
    Assert 'F4 unmet deps deferred' (@($jMixed.deferred | Where-Object { $_.id -eq 'T006' -and $_.reason -eq 'deps-unmet' }).Count -eq 1)
    Assert 'F5 selected T001 emitted once' (@($jMixed.items | Where-Object { $_.id -eq 'T001' }).Count -eq 1)
    Assert 'F6 second selection overlapping T001 deferred file-conflict' (@($jMixed.deferred | Where-Object { $_.id -eq 'T007' -and $_.reason -like 'file-conflict:selected:*' }).Count -eq 1) "items=$($jMixed.items | ConvertTo-Json -Compress) deferred=$($jMixed.deferred | ConvertTo-Json -Compress)"
    # T1396 (#1408): board maxParallel change (5) is picked up by both board and budget caps.
    Assert 'F7 board maxParallel 5 propagates to budget.maxTotal and effective slots' ($jMixed.board.maxParallel -eq 5 -and $jMixed.budget.maxTotal -eq 5 -and $jMixed.effective_slots -eq 4) "board=$($jMixed.board | ConvertTo-Json -Compress) budget=$($jMixed.budget | ConvertTo-Json -Compress) eff=$($jMixed.effective_slots)"

    Write-Host 'G. Pause, harness failure, gate missing'
    Set-Next ([ordered]@{ inFlight = 0; maxParallel = 0; paused = $true; note = 'GLOBAL PAUSE ACTIVE'; tasks = @() })
    $rPause = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Once'))
    $jPause = Read-Parsed $rPause
    Assert 'G1 global pause -> HOLD exit 2' ($rPause.Exit -eq 2 -and $jPause.status -eq 'HOLD' -and $jPause.reason -eq 'GLOBAL PAUSE ACTIVE')
    Set-Next ([ordered]@{ inFlight = 0; maxParallel = 3; refused = $true; note = 'health probe down'; tasks = @() })
    $rRefused = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Once'))
    $jRefused = Read-Parsed $rRefused
    Assert 'G2 harness refused -> HOLD exit 2 with note' ($rRefused.Exit -eq 2 -and $jRefused.status -eq 'HOLD' -and $jRefused.reason -like '*health probe down*')
    Set-Next ([ordered]@{ inFlight = 1; maxParallel = 3; tasks = $nextFit1 })
    $env:MOCK_HARNESS_EXIT = '1'
    $rHf = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Once'))
    $jHf = Read-Parsed $rHf
    Assert 'G3 harness next failure -> ERROR exit 3' ($rHf.Exit -eq 3 -and $jHf.status -eq 'ERROR' -and $jHf.reason -like '*harness next failed*')
    $env:MOCK_HARNESS_EXIT = ''
    $missingGate = Join-Path $work 'missing-gate.ps1'
    $badArgs = @('-Project', $project, '-HarnessDir', $harnessDir, '-HarnessScript', $mockHarness, '-GateScript', $missingGate, '-OwnerStatePath', $ownerOk, '-BudgetStatePath', $budgetEmpty, '-SessionID', 'sess-owner', '-Now', $nowFixed, '-Json')
    $rMg = Invoke-Swarm -SwarmArgs ($badArgs + @('-Once'))
    $jMg = Read-Parsed $rMg
    Assert 'G4 missing gate script -> ERROR exit 3 (fail closed)' ($rMg.Exit -eq 3 -and $jMg.status -eq 'ERROR' -and $jMg.reason -like '*gate script not found*')

    Write-Host 'H. Loop mode bounded interval/timeout'
    $seqFile = Join-Path $work 'gate-seq.txt'
    if (Test-Path -LiteralPath $seqFile) { Remove-Item -LiteralPath $seqFile -Force }
    $env:MOCK_GATE_SEQ_FILE = $seqFile
    $env:MOCK_GATE_SEQ_UNTIL = '2'
    $env:MOCK_GATE_VERDICT = 'HOLD'
    $loopArgs = (Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Loop', '-IntervalSec', '1', '-MaxMinutes', '0.08')
    $rLoop = Invoke-Swarm -SwarmArgs $loopArgs
    $jLoop = Read-Parsed $rLoop
    Assert 'H1 loop waits through HOLD then exits 0 on GO items' ($rLoop.Exit -eq 0 -and $jLoop -and $jLoop.status -eq 'GO' -and $jLoop.exit_reason -eq 'items-ready' -and @($jLoop.items).Count -eq 2) "exit=$($rLoop.Exit) out=$($rLoop.Out)"
    Assert 'H2 loop ran at least 2 passes' ($jLoop.run -ge 2)
    $env:MOCK_GATE_SEQ_FILE = ''
    $env:MOCK_GATE_SEQ_UNTIL = ''
    $env:MOCK_GATE_VERDICT = 'HOLD'
    $t0 = Get-Date
    $rTimeout = Invoke-Swarm -SwarmArgs ((Common-Args -OwnerPath $ownerOk -BudgetPath $budgetEmpty) + @('-Loop', '-IntervalSec', '1', '-MaxMinutes', '0.02'))
    $elapsed = ((Get-Date) - $t0).TotalSeconds
    $jTimeout = Read-Parsed $rTimeout
    Assert 'H3 loop times out with exit 3 and exit_reason timeout' ($rTimeout.Exit -eq 3 -and $jTimeout -and $jTimeout.exit_reason -eq 'timeout' -and $jTimeout.status -eq 'HOLD') "exit=$($rTimeout.Exit) out=$($rTimeout.Out)"
    Assert 'H4 loop timeout is bounded (elapsed < 15s)' ($elapsed -lt 15) "elapsed=$([Math]::Round($elapsed,2))s"
    $env:MOCK_GATE_VERDICT = 'GO'
}
finally {
    $env:MOCK_HARNESS_NEXT_FILE = $prevNext
    $env:MOCK_HARNESS_EXIT = $prevExit
    $env:MOCK_GATE_VERDICT = $prevVerdict
    $env:MOCK_GATE_LOG = $prevGateLog
    $env:MOCK_GATE_SEQ_FILE = $prevSeqFile
    $env:MOCK_GATE_SEQ_UNTIL = $prevSeqUntil
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSession
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
Write-Host ("swarm-queue tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
