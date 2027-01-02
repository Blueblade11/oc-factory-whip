# Hermetic tests for tools/auto-dispatch.ps1 (T393 / issue #483).
# Run with either edition:
#   pwsh -NoProfile -File tools/auto-dispatch-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/auto-dispatch-tests.ps1
# Exit code 0 = all pass, 1 = at least one failure.
param()
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
}
$ad = Join-Path $repoRoot 'tools\auto-dispatch.ps1'
$engine = Join-Path $repoRoot 'modules\factory-core\engine\harness.ps1'
$gpFile = Join-Path $repoRoot 'orchestration\state\global-pause.json'
$stopAllFile = Join-Path $repoRoot 'orchestration\state\stop-all.json'

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('auto-dispatch-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# T569 (#748): default-on owner lease - present a resolvable session identity and
# a hermetic live owner fixture for the engine/gate calls below (restored in the
# finally block). Without the fixture the repo-root gate would emit NO-OWNER and
# the plan would be globally HOLD.
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$env:OPENCODE_SESSION_ID = 'auto-dispatch-tests-suite'
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'auto-dispatch-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture

function New-Board {
    param([string]$Name)
    $p = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    & powershell -NoProfile -ExecutionPolicy Bypass -File $engine init -Project $p -MaxParallel 3 2>&1 | Out-Null
    return $p
}

function Add-Task {
    param($Proj, $Id, $Title, $Deps = @(), $Files = @(), $Priority = 5)
    $a = @('-Project', $Proj, 'add', '-Id', $Id, '-Title', $Title, '-Agent', 'implementer', '-Priority', "$Priority")
    if ($Deps.Count -gt 0) { $a += @('-Deps', ($Deps -join ',')) }
    if ($Files.Count -gt 0) { $a += @('-Files', ($Files -join ',')) }
    & powershell -NoProfile -ExecutionPolicy Bypass -File $engine @a 2>&1 | Out-Null
}

function Set-Status {
    param($Proj, $Id, $Status)
    $p = Join-Path $Proj '.harness\tasks.json'
    $st = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq $Id) { $t.status = $Status } }
    $st | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $p -Encoding UTF8
}

function Invoke-AD {
    param($Proj, [switch]$Json, [switch]$Dispatch, [string]$Edition = 'powershell', [string]$NowArg = '', [switch]$SkipGate)
    $a = @('-Project', $Proj)
    if ($Json) { $a += '-Json' }
    if ($Dispatch) { $a += '-Dispatch' }
    if ($NowArg) { $a += @('-Now', $NowArg) }
    if ($SkipGate) { $a += '-SkipGate' }
    if ($Edition -eq 'pwsh') { $out = & pwsh -NoProfile -File $ad @a 2>&1 }
    else { $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $ad @a 2>&1 }
    # LF-joined: Out-String would re-join child output lines with CRLF and mask
    # the canonical line-ending check.
    return (@($out | ForEach-Object { [string]$_ }) -join "`n")
}

$hadPause = Test-Path -LiteralPath $gpFile
$pauseBackup = $null
if ($hadPause) { $pauseBackup = Get-Content -LiteralPath $gpFile -Raw }
$hadStopAll = Test-Path -LiteralPath $stopAllFile
$stopAllBackup = $null
if ($hadStopAll) { $stopAllBackup = Get-Content -LiteralPath $stopAllFile -Raw }

$prevBudgetEnv = $env:AGENT_BUDGET_STATE_PATH

try {
    # T407 (#499): hermetic agent-budget fixture so the hung-worker preflight
    # advisory never reads the live orchestration/state/agent-budget.json.
    $budgetFixture = Join-Path $work 'agent-budget.json'
    [System.IO.File]::WriteAllText($budgetFixture, '{"slots":[]}', (New-Object System.Text.UTF8Encoding($false)))
    $env:AGENT_BUDGET_STATE_PATH = $budgetFixture

    # --- T1: prerequisite completion auto-promotes Pending -> Ready + emits entry
    $b1 = New-Board 't1'
    Add-Task $b1 'T001' 'prereq'
    Add-Task $b1 'T002' 'dependent' @('T001')
    $pre1 = (Invoke-AD $b1 -Json) | ConvertFrom-Json
    # T001 itself is Ready and dispatchable; the dependent must not appear yet.
    Assert 'T1 dependency unmet: dependent not emitted' (-not (@($pre1.tasks.id) -contains 'T002')) "ids=$(@($pre1.tasks.id) -join ',')"
    Set-Status $b1 'T001' 'Completed'
    $plan1 = (Invoke-AD $b1 -Json) | ConvertFrom-Json
    Assert 'T1 emits one task after prereq completion' ($plan1.tasks.Count -eq 1) "got=$($plan1.tasks.Count)"
    Assert 'T1 emitted id is the dependent' ($plan1.tasks[0].id -eq 'T002') "got=$($plan1.tasks[0].id)"
    Assert 'T1 entry carries deps' (@($plan1.tasks[0].deps) -contains 'T001')
    Assert 'T1 entry carries a gate verdict' ($null -ne $plan1.tasks[0].gate_verdict)
    Assert 'T1 entry carries model_hint field' ($plan1.tasks[0].PSObject.Properties.Name -contains 'model_hint')

    # --- T2: diamond dependency emits once when all deps satisfied
    $b2 = New-Board 't2'
    Add-Task $b2 'A' 'a'
    Add-Task $b2 'B' 'b'
    Add-Task $b2 'C' 'c' @('A', 'B')
    Set-Status $b2 'A' 'Completed'
    $mid2 = (Invoke-AD $b2 -Json) | ConvertFrom-Json
    Assert 'T2 half-satisfied diamond: C not emitted' (-not (@($mid2.tasks.id) -contains 'C')) "ids=$(@($mid2.tasks.id) -join ',')"
    Set-Status $b2 'B' 'Completed'
    $plan2 = (Invoke-AD $b2 -Json) | ConvertFrom-Json
    Assert 'T2 diamond emits once when all deps complete' ($plan2.tasks.Count -eq 1) "got=$($plan2.tasks.Count)"
    Assert 'T2 emitted id is C' ($plan2.tasks[0].id -eq 'C') "got=$($plan2.tasks[0].id)"

    # --- T3: no double-dispatch (in-flight tasks are never re-emitted)
    $b3 = New-Board 't3'
    Add-Task $b3 'T001' 'prereq'
    Add-Task $b3 'T002' 'dep' @('T001')
    Set-Status $b3 'T001' 'Completed'
    Set-Status $b3 'T002' 'Assigned'
    $plan3 = (Invoke-AD $b3 -Json) | ConvertFrom-Json
    Assert 'T3 assigned task not re-emitted' ($plan3.tasks.Count -eq 0) "got=$($plan3.tasks.Count)"
    Set-Status $b3 'T002' 'InProgress'
    $plan3b = (Invoke-AD $b3 -Json) | ConvertFrom-Json
    Assert 'T3 in-progress task not re-emitted' ($plan3b.tasks.Count -eq 0) "got=$($plan3b.tasks.Count)"
    # idempotent: two identical calls give identical plans
    $p3a = Invoke-AD $b3 -Json -NowArg '2026-01-01T00:00:00Z' -SkipGate
    $p3b = Invoke-AD $b3 -Json -NowArg '2026-01-01T00:00:00Z' -SkipGate
    Assert 'T3 repeated plan is byte-identical (idempotent)' ($p3a -eq $p3b)

    # --- T4: file-claim conflict exclusion
    $b4 = New-Board 't4'
    Add-Task $b4 'T001' 'prereq'
    Add-Task $b4 'T002' 'dep' @('T001') @('src\shared.cs')
    Add-Task $b4 'T003' 'inflight' @() @('src\shared.cs')
    Set-Status $b4 'T001' 'Completed'
    Set-Status $b4 'T003' 'Assigned'
    $plan4 = (Invoke-AD $b4 -Json) | ConvertFrom-Json
    Assert 'T4 conflict with in-flight excluded' ($plan4.tasks.Count -eq 0) "got=$($plan4.tasks.Count) ids=$($plan4.tasks.id -join ',')"
    Set-Status $b4 'T003' 'Completed'
    $plan4b = (Invoke-AD $b4 -Json) | ConvertFrom-Json
    Assert 'T4 no conflict after release' ($plan4b.tasks.Count -eq 1) "got=$($plan4b.tasks.Count)"

    # --- T5: global pause respected
    $b5 = New-Board 't5'
    Add-Task $b5 'T001' 'prereq'
    Add-Task $b5 'T002' 'dep' @('T001')
    Set-Status $b5 'T001' 'Completed'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $gpFile) | Out-Null
    @{ paused = $true; pausedAt = '2026-01-01T00:00:00Z' } | ConvertTo-Json | Set-Content -LiteralPath $gpFile -Encoding UTF8
    $plan5 = (Invoke-AD $b5 -Json) | ConvertFrom-Json
    Assert 'T5 pause: no tasks' ($plan5.tasks.Count -eq 0) "got=$($plan5.tasks.Count)"
    Assert 'T5 pause flagged' ($plan5.paused -eq $true)
    Assert 'T5 pause: gate HOLD' ($plan5.gate_verdict -eq 'HOLD') "got=$($plan5.gate_verdict)"
    Remove-Item -LiteralPath $gpFile -Force
    $plan5b = (Invoke-AD $b5 -Json) | ConvertFrom-Json
    Assert 'T5 resume: task emitted again' ($plan5b.tasks.Count -eq 1) "got=$($plan5b.tasks.Count)"

    # --- T6: maxParallel cap respected
    $b6 = New-Board 't6'
    Add-Task $b6 'P' 'prereq'
    for ($i = 1; $i -le 5; $i++) { Add-Task $b6 "D$i" "dep$i" @('P') }
    Set-Status $b6 'P' 'Completed'
    $plan6 = (Invoke-AD $b6 -Json) | ConvertFrom-Json
    Assert 'T6 cap: at most maxParallel tasks' ($plan6.tasks.Count -le 3) "got=$($plan6.tasks.Count)"
    Assert 'T6 slots reported' ([int]$plan6.slots -eq 3) "got=$($plan6.slots)"
    # consume a slot with an in-flight task -> cap drops to 2
    Set-Status $b6 'D1' 'InProgress'
    $plan6b = (Invoke-AD $b6 -Json) | ConvertFrom-Json
    Assert 'T6 in-flight reduces emitted count' ($plan6b.tasks.Count -le 2) "got=$($plan6b.tasks.Count)"

    # --- T9: a deliberately paused task is never dispatched
    & powershell -NoProfile -ExecutionPolicy Bypass -File $engine pause -Project $b6 -Id 'D2' -Reason 'owner hold' 2>&1 | Out-Null
    $plan9 = (Invoke-AD $b6 -Json) | ConvertFrom-Json
    Assert 'T9 paused task excluded from plan' (-not (@($plan9.tasks.id) -contains 'D2')) "ids=$(@($plan9.tasks.id) -join ',')"

    # --- T7: canonical JSON byte-identical across PS editions
    $b7 = New-Board 't7'
    Add-Task $b7 'T001' 'prereq'
    Add-Task $b7 'T002' 'dep' @('T001') @('a.ps1', 'b.ps1')
    Set-Status $b7 'T001' 'Completed'
    $frozen = '2026-01-01T00:00:00Z'
    $psOut = Invoke-AD $b7 -Json -NowArg $frozen -SkipGate
    $psFile = Join-Path $work 'ps.json'
    [System.IO.File]::WriteAllText($psFile, $psOut, (New-Object System.Text.UTF8Encoding($false)))
    if (Get-Command pwsh -ErrorAction SilentlyContinue) {
        $pwOut = Invoke-AD $b7 -Json -Edition pwsh -NowArg $frozen -SkipGate
        $pwFile = Join-Path $work 'pwsh.json'
        [System.IO.File]::WriteAllText($pwFile, $pwOut, (New-Object System.Text.UTF8Encoding($false)))
        $a = [System.IO.File]::ReadAllBytes($psFile)
        $b = [System.IO.File]::ReadAllBytes($pwFile)
        $identical = ($a.Length -eq $b.Length)
        if ($identical) { for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { $identical = $false; break } } }
        Assert 'T7 PS5.1 == PS7 byte-identical canonical JSON' $identical "ps=$($a.Length)B pwsh=$($b.Length)B"
        $hasBom = ($a.Length -ge 3 -and $a[0] -eq 0xEF -and $a[1] -eq 0xBB -and $a[2] -eq 0xBF)
        Assert 'T7 output has no BOM' (-not $hasBom)
        $hasCr = $false
        foreach ($byte in $a) { if ($byte -eq 13) { $hasCr = $true; break } }
        Assert 'T7 output is LF-only' (-not $hasCr)
    }
    else { Write-Host '  SKIP  T7 pwsh not available' }

    # --- T8: dot-sourced Get-AutoDispatchPlan has the same contract as the CLI
    . $ad
    $state8 = Read-AdState -HDir (Join-Path $b1 '.harness')
    $dsPlan = Get-AutoDispatchPlan -State $state8 -HarnessDir (Join-Path $b1 '.harness') -Now $frozen -SkipGate
    Assert 'T8 dot-sourced plan returns task list' (@($dsPlan.tasks).Count -eq 1) "got=$(@($dsPlan.tasks).Count)"
    Assert 'T8 dot-sourced plan is deterministic' ((ConvertTo-AdCanonicalJson -Obj $dsPlan) -match '"id":"T002"')

    # --- T10 (T948/#875): per-ticket weight class + light GO while heavy HOLD
    # Dot-source real classifier so weight derivation is real (board temp repo has no tools/).
    . (Join-Path $repoRoot 'tools\dispatch-throttle.ps1')
    $b10 = New-Board 't10'
    Add-Task $b10 'H1' 'heavy build' @() @('tools\dispatch-throttle.ps1') 1
    Add-Task $b10 'L1' 'light doc' @() @('docs\note.md') 2
    # Make L1 look like a doc/read-only task so classifier marks it light.
    $p10 = Join-Path $b10 '.harness\tasks.json'
    $st10 = Get-Content -LiteralPath $p10 -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($t in $st10.tasks) {
        if ($t.id -eq 'L1') { $t.agent = 'documenter'; $t.taskKind = 'doc'; $t.verify = @(); $t.files = @('docs/note.md') }
        if ($t.id -eq 'H1') { $t.agent = 'implementer'; $t.taskKind = 'harness'; $t.verify = @('1','3'); $t.files = @('tools/dispatch-throttle.ps1') }
    }
    $st10 | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $p10 -Encoding UTF8
    # Pin model hint to a remote model so classifier isn't forced heavy by local-model locality.
    function Invoke-AdWorkerModelSelect { param([string]$RepoRoot) return 'demo-provider/remote-model' }
    # Mock gate: HOLD heavy, GO light (class-aware per-ticket).
    function Invoke-AdDispatchGateFast {
        param([string]$RepoRoot,[string]$RequestedModel='',[string]$RequestedProvider='',[string]$TaskJson='',[string]$ModelLocalityJson='',[string]$Agent='',[string]$TaskKind='',[string]$Locality='')
        if ($TaskJson -match '"id"\s*:\s*"H1"') { return 'HOLD' }
        return 'GO'
    }
    $state10 = Read-AdState -HDir (Join-Path $b10 '.harness')
    $plan10 = Get-AutoDispatchPlan -State $state10 -HarnessDir (Join-Path $b10 '.harness') -Now $frozen
    $h10 = @($plan10.tasks | Where-Object { $_.id -eq 'H1' } | Select-Object -First 1)
    $l10 = @($plan10.tasks | Where-Object { $_.id -eq 'L1' } | Select-Object -First 1)
    Assert 'T10 heavy ticket present in plan' ($h10.Count -eq 1)
    Assert 'T10 light ticket present in plan' ($l10.Count -eq 1)
    Assert 'T10 heavy verdict HOLD' ($h10[0].gate_verdict -eq 'HOLD') "got=$($h10[0].gate_verdict)"
    Assert 'T10 light verdict GO despite heavy HOLD' ($l10[0].gate_verdict -eq 'GO') "got=$($l10[0].gate_verdict)"
    Assert 'T10 plan gate_verdict GO when any ticket dispatchable' ($plan10.gate_verdict -eq 'GO') "got=$($plan10.gate_verdict)"
    Assert 'T10 light weight_class carried' ($l10[0].weight_class -eq 'light') "got=$($l10[0].weight_class)"
    Assert 'T10 heavy weight_class carried' ($h10[0].weight_class -eq 'heavy') "got=$($h10[0].weight_class)"
    # Dispatch emits only GO tickets.
    $emit10 = @(@($plan10.tasks) | Where-Object { $_.gate_verdict -ne 'HOLD' })
    Assert 'T10 only light ticket dispatchable' ($emit10.Count -eq 1 -and $emit10[0].id -eq 'L1') "ids=$(@($emit10.id) -join ',')"

    # --- T11 (T407/#499): advisory/report-only hung-worker preflight in the plan
    $b11 = Join-Path $work 't11'
    $h11 = Join-Path $b11 '.harness'
    New-Item -ItemType Directory -Force -Path $h11 | Out-Null
    $now11 = '2026-01-01T05:00:00Z'
    $tasks11 = [ordered]@{
        maxParallel = 20
        tasks = @(
            [ordered]@{ id = 'T900'; title = 'stuck'; status = 'Assigned'; paused = $false; agent = 'implementer'; assignedAgent = 'implementer'; agentSlot = 'S1'; claimedAt = '2026-01-01T00:00:00Z'; updatedAt = '2026-01-01T00:00:00Z'; workerPid = $null; deps = @(); files = @(); priority = 1 },
            [ordered]@{ id = 'T901'; title = 'ready'; status = 'Ready'; paused = $false; agent = 'implementer'; deps = @(); files = @(); priority = 2 }
        )
    }
    $budget11 = [ordered]@{
        slots = @(
            [ordered]@{ slot_id = 'S1'; kind = 'top-level'; task_id = 'T900'; owner = 'implementer'; acquired_at = '2026-01-01T00:00:00Z'; lease_expires_at = '2026-01-01T01:00:00Z' }
        )
    }
    $tasks11Path = Join-Path $h11 'tasks.json'
    $journal11Path = Join-Path $h11 'journal.jsonl'
    $budget11Path = Join-Path $b11 'agent-budget.json'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tasks11Path, ($tasks11 | ConvertTo-Json -Depth 12), $utf8NoBom)
    [System.IO.File]::WriteAllText($budget11Path, ($budget11 | ConvertTo-Json -Depth 12), $utf8NoBom)
    [System.IO.File]::WriteAllText($journal11Path, ('{"at":"2026-01-01T04:55:00Z","cmd":"claim","task":"T900"}' + "`n"), $utf8NoBom)
    $env:AGENT_BUDGET_STATE_PATH = $budget11Path
    $hashBefore11 = @($tasks11Path, $journal11Path, $budget11Path) | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash }
    $raw11 = Invoke-AD $b11 -Json -NowArg $now11 -SkipGate
    $hashAfter11 = @($tasks11Path, $journal11Path, $budget11Path) | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash }
    $plan11 = $raw11 | ConvertFrom-Json
    $hp11 = $plan11.hung_worker_preflight
    Assert 'T11 plan carries hung_worker_preflight advisory' ($null -ne $hp11)
    Assert 'T11 advisory is report-only' ($hp11.mode -eq 'report-only')
    Assert 'T11 advisory auto_action false' ($hp11.auto_action -eq $false)
    Assert 'T11 advisory boundary: no mutation/kill/interrupt' (-not $hp11.boundary.board_mutation -and -not $hp11.boundary.budget_mutation -and -not $hp11.boundary.journal_mutation -and -not $hp11.boundary.session_interrupt -and -not $hp11.boundary.process_termination -and -not $hp11.boundary.cooldown_coupling)
    Assert 'T11 deterministic stuck-risk detected' ($hp11.status -eq 'stuck-risk') "got=$($hp11.status)"
    Assert 'T11 decision_required true on deterministic suspect' ($hp11.decision_required -eq $true)
    $s11 = @($hp11.suspects | Where-Object { $_.task -eq 'T900' })
    Assert 'T11 suspect T900 listed' ($s11.Count -eq 1 -and $s11[0].severity -eq 'critical') "count=$($s11.Count)"
    Assert 'T11 suspect reasons include stale claim + expired lease' (@($s11[0].reasons) -contains 'task-stale-claim' -and @($s11[0].reasons) -contains 'budget-slot-lease-expired') "reasons=$(@($s11[0].reasons) -join ',')"
    Assert 'T11 recommended actions are advisory reap/ask labels' (@($hp11.recommended_actions) -contains 'harness-reap-eligible' -and @($hp11.recommended_actions) -contains 'budget-reap-expired') "actions=$(@($hp11.recommended_actions) -join ',')"
    Assert 'T11 findings are deterministic-only (no heuristic process signals)' (@($hp11.findings | Where-Object { $_.code -match 'task-worker-pid-dead|task-worker-pid-reused|task-worker-alive-stale' }).Count -eq 0)
    Assert 'T11 advisory never blocks ready task' (@($plan11.tasks.id) -contains 'T901') "ids=$(@($plan11.tasks.id) -join ',')"
    Assert 'T11 advisory never forces HOLD gate verdict' ($plan11.gate_verdict -ne 'HOLD') "got=$($plan11.gate_verdict)"
    Assert 'T11 advisory scan mutates no input file' ((($hashBefore11 -join ',') -eq ($hashAfter11 -join ',')))
    $raw11b = Invoke-AD $b11 -Json -NowArg $now11 -SkipGate
    Assert 'T11 advisory output deterministic across runs' ($raw11 -eq $raw11b)

    # healthy fixture: no active claims -> advisory ok + observe only
    $b11b = Join-Path $work 't11b'
    $h11b = Join-Path $b11b '.harness'
    New-Item -ItemType Directory -Force -Path $h11b | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $h11b 'tasks.json'), (@{ maxParallel = 20; tasks = @([ordered]@{ id = 'R1'; title = 'ready'; status = 'Ready'; paused = $false; agent = 'implementer'; deps = @(); files = @(); priority = 1 }) } | ConvertTo-Json -Depth 12), $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $h11b 'journal.jsonl'), ('{"at":"2026-01-01T04:55:00Z","cmd":"add","task":"R1"}' + "`n"), $utf8NoBom)
    $env:AGENT_BUDGET_STATE_PATH = $budgetFixture
    $plan11b = (Invoke-AD $b11b -Json -NowArg $now11 -SkipGate) | ConvertFrom-Json
    Assert 'T11 healthy board: advisory status ok' ($plan11b.hung_worker_preflight.status -eq 'ok') "got=$($plan11b.hung_worker_preflight.status)"
    Assert 'T11 healthy board: observe-only action' ((@($plan11b.hung_worker_preflight.recommended_actions) -join ',') -eq 'observe') "got=$(@($plan11b.hung_worker_preflight.recommended_actions) -join ',')"
    Assert 'T11 healthy board: no decision required' ($plan11b.hung_worker_preflight.decision_required -eq $false)

    # fail-soft: missing scanner -> unavailable advisory, never throws
    $miss11 = Invoke-AdHungWorkerPreflight -RepoRoot (Join-Path $work 'no-repo') -HarnessDir $h11 -Now $now11
    Assert 'T11 missing scanner fails soft (unavailable)' ($miss11.status -eq 'unavailable' -and $miss11.auto_action -eq $false) "got=$($miss11.status)"
    # fail-soft: missing inputs -> input-error advisory, never throws
    $bad11 = Invoke-AdHungWorkerPreflight -RepoRoot $repoRoot -HarnessDir (Join-Path $work 'no-harness') -BudgetPath $budgetFixture -Now $now11
    Assert 'T11 missing inputs -> input-error advisory' ($bad11.status -eq 'input-error') "got=$($bad11.status)"
    # explicit skip switch
    $state11 = Read-AdState -HDir $h11
    $skip11 = Get-AutoDispatchPlan -State $state11 -HarnessDir $h11 -Now $now11 -SkipGate -SkipHungPreflight
    Assert 'T11 -SkipHungPreflight yields skipped advisory' ($skip11.hung_worker_preflight.status -eq 'skipped') "got=$($skip11.hung_worker_preflight.status)"

    # static boundary checks: deterministic-only, no kill/reap/cooldown coupling
    $adSource = Get-Content -LiteralPath $ad -Raw -Encoding UTF8
    Assert 'T11 wiring never requests process snapshot' ($adSource -notmatch 'IncludeProcessSnapshot')
    Assert 'T11 wiring contains no process kill' ($adSource -notmatch 'Stop-Process|taskkill|\.Kill\(')
    Assert 'T11 wiring has no rate-limit cooldown coupling' ($adSource -notmatch 'worker-model-cooldown')
    Assert 'T11 wiring never invokes harness/budget reap itself' ($adSource -notmatch "harness\.ps1[^\r\n]*-Id[^\r\n]*reap|agent-budget\.ps1[^\r\n]*-Reap")

    # --- T12 (T1085/#1061): stop-all sentinel blocks dispatch fail-closed and
    # persists reason/time; clear resumes; corrupt marker fails closed.
    $b12 = New-Board 't12'
    Add-Task $b12 'S001' 'ready task'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stopAllFile) | Out-Null
    @{ active = $true; reason = 'owner stop-all test'; setAt = '2026-01-02T03:04:05.0000000Z' } | ConvertTo-Json | Set-Content -LiteralPath $stopAllFile -Encoding UTF8
    $raw12 = Invoke-AD $b12 -Json
    $plan12 = $raw12 | ConvertFrom-Json
    Assert 'T12 stop-all: no tasks emitted' ($plan12.tasks.Count -eq 0) "got=$($plan12.tasks.Count)"
    Assert 'T12 stop-all: paused flag true' ($plan12.paused -eq $true) "got=$($plan12.paused)"
    Assert 'T12 stop-all: stop_all_active true' ($plan12.stop_all_active -eq $true) "got=$($plan12.stop_all_active)"
    Assert 'T12 stop-all: gate HOLD' ($plan12.gate_verdict -eq 'HOLD') "got=$($plan12.gate_verdict)"
    Assert 'T12 stop-all: reason exposed from state' ($plan12.stop_all_reason -eq 'owner stop-all test') "got=$($plan12.stop_all_reason)"
    # Compare the emitted raw JSON string: ConvertFrom-Json (PS 7.5+) coerces
    # ISO timestamps back to DateTime, hiding the contract this test guards.
    $setAtMatch12 = [regex]::Match($raw12, '"stop_all_set_at"\s*:\s*"([^"]*)"')
    $setAtRaw12 = if ($setAtMatch12.Success) { $setAtMatch12.Groups[1].Value } else { '' }
    Assert 'T12 stop-all: setAt exposed from state' ($setAtRaw12 -eq '2026-01-02T03:04:05.0000000Z') "got=$setAtRaw12"
    $dispatch12 = Invoke-AD $b12 -Dispatch
    Assert 'T12 stop-all: dispatch withheld' ($dispatch12 -match 'Dispatch withheld') "out=$dispatch12"
    Assert 'T12 stop-all: no dispatch directives emitted' ($dispatch12 -notmatch '=== ') "out=$dispatch12"
    # Clear (active=false) resumes dispatch.
    @{ active = $false; clearedAt = '2026-01-02T04:00:00.0000000Z' } | ConvertTo-Json | Set-Content -LiteralPath $stopAllFile -Encoding UTF8
    $plan12b = (Invoke-AD $b12 -Json) | ConvertFrom-Json
    Assert 'T12 clear: task emitted again' ($plan12b.tasks.Count -eq 1) "got=$($plan12b.tasks.Count)"
    Assert 'T12 clear: paused false' ($plan12b.paused -eq $false)
    Assert 'T12 clear: stop_all_active false' ($plan12b.stop_all_active -eq $false)
    # Corrupt stop-all marker fails closed (no tasks, HOLD).
    [System.IO.File]::WriteAllText($stopAllFile, '{not valid json', (New-Object System.Text.UTF8Encoding($false)))
    $plan12c = (Invoke-AD $b12 -Json) | ConvertFrom-Json
    Assert 'T12 corrupt marker: no tasks emitted' ($plan12c.tasks.Count -eq 0) "got=$($plan12c.tasks.Count)"
    Assert 'T12 corrupt marker: fail-closed flagged' ($plan12c.stop_all_fail_closed -eq $true)
    Assert 'T12 corrupt marker: gate HOLD' ($plan12c.gate_verdict -eq 'HOLD') "got=$($plan12c.gate_verdict)"
    # Empty / non-boolean marker also fails closed.
    [System.IO.File]::WriteAllText($stopAllFile, '{"active":"yes"}', (New-Object System.Text.UTF8Encoding($false)))
    $plan12d = (Invoke-AD $b12 -Json) | ConvertFrom-Json
    Assert 'T12 non-boolean active: fail closed HOLD' ($plan12d.tasks.Count -eq 0 -and $plan12d.gate_verdict -eq 'HOLD' -and $plan12d.stop_all_fail_closed -eq $true)
    [System.IO.File]::WriteAllText($stopAllFile, '', (New-Object System.Text.UTF8Encoding($false)))
    $plan12e = (Invoke-AD $b12 -Json) | ConvertFrom-Json
    Assert 'T12 empty marker: fail closed HOLD' ($plan12e.tasks.Count -eq 0 -and $plan12e.gate_verdict -eq 'HOLD' -and $plan12e.stop_all_fail_closed -eq $true)
    Remove-Item -LiteralPath $stopAllFile -Force
    # Corrupt global-pause state also fails closed (was fail-open before T1085).
    [System.IO.File]::WriteAllText($gpFile, '{corrupt', (New-Object System.Text.UTF8Encoding($false)))
    $plan12f = (Invoke-AD $b12 -Json) | ConvertFrom-Json
    Assert 'T12 corrupt global-pause: fail closed HOLD' ($plan12f.tasks.Count -eq 0 -and $plan12f.gate_verdict -eq 'HOLD' -and $plan12f.paused -eq $true)
    Remove-Item -LiteralPath $gpFile -Force

    # --- T12 (T1107/#1083, D-249): host-local cap bounds local dispatch only
    # Distinct board dir: the T1085 T12 block above already owns $work\t12 and
    # inits it with -MaxParallel 3; reusing the path would keep max_parallel=3
    # (engine init does not reset it) and starve the local-cap assertions.
    $b12 = Join-Path $work 't12-local-cap'
    New-Item -ItemType Directory -Force -Path $b12 | Out-Null
    & powershell -NoProfile -ExecutionPolicy Bypass -File $engine init -Project $b12 -MaxParallel 20 2>&1 | Out-Null
    Add-Task $b12 'R1' 'remote 1' @() @('r1.txt') 1
    Add-Task $b12 'R2' 'remote 2' @() @('r2.txt') 2
    Add-Task $b12 'L1' 'local 1' @() @('l1.txt') 3
    Add-Task $b12 'L2' 'local 2' @() @('l2.txt') 4
    Add-Task $b12 'L3' 'local 3' @() @('l3.txt') 5
    # Pin the local tasks to a local model; remote tasks stay unpinned (hint remote).
    $p12 = Join-Path $b12 '.harness\tasks.json'
    $st12 = Get-Content -LiteralPath $p12 -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($t in $st12.tasks) {
        if ($t.id -match '^L') { $t | Add-Member -NotePropertyName model -NotePropertyValue 'basalt/qwen4-local' -Force }
    }
    $st12 | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $p12 -Encoding UTF8
    $budget12 = Join-Path $work 'agent-budget-t12.json'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($budget12, '{"version":1,"maxTotal":20,"maxChildrenPerParent":2,"maxLocal":2,"slots":[]}', $utf8NoBom)
    $env:AGENT_BUDGET_STATE_PATH = $budget12
    function Invoke-AdWorkerModelSelect { param([string]$RepoRoot) return 'opencode-go/kimi-k2.5' }
    function Invoke-AdDispatchGateFast {
        param([string]$RepoRoot,[string]$RequestedModel='',[string]$RequestedProvider='',[string]$TaskJson='',[string]$ModelLocalityJson='',[string]$Agent='',[string]$TaskKind='',[string]$Locality='')
        return 'GO'
    }
    $state12 = Read-AdState -HDir (Join-Path $b12 '.harness')
    $plan12 = Get-AutoDispatchPlan -State $state12 -HarnessDir (Join-Path $b12 '.harness') -Now $frozen -SkipHungPreflight
    $ids12 = @($plan12.tasks | ForEach-Object { $_.id })
    $localIds12 = @($plan12.tasks | Where-Object { $_.locality -eq 'local' } | ForEach-Object { $_.id })
    Assert 'T12 local cap telemetry max/active/slots' ([int]$plan12.local_max -eq 2 -and [int]$plan12.local_active -eq 0 -and [int]$plan12.local_slots -eq 2) "max=$($plan12.local_max) active=$($plan12.local_active) slots=$($plan12.local_slots)"
    Assert 'T12 local dispatch bounded to 2 local tickets' ($localIds12.Count -eq 2) "local=$($localIds12 -join ',')"
    Assert 'T12 remote tickets are never throttled by local cap' (@($ids12 | Where-Object { $_ -match '^R' }).Count -eq 2) "ids=$($ids12 -join ',')"
    Assert 'T12 selected local ids are highest priority L1,L2' (($localIds12 -join ',') -eq 'L1,L2') "local=$($localIds12 -join ',')"
    Assert 'T12 entry locality carried' (@($plan12.tasks | Where-Object { $_.id -eq 'R1' -and $_.locality -eq 'remote' }).Count -eq 1)
    # active local slots consume the local cap: 1 active -> only 1 local ticket
    [System.IO.File]::WriteAllText($budget12, '{"version":1,"maxTotal":20,"maxChildrenPerParent":2,"maxLocal":2,"slots":[{"slot_id":"slot-a","kind":"top-level","owner":"w","task_id":"X","locality":"local","lease_expires_at":"2099-01-01T00:00:00.0000000Z"}]}', $utf8NoBom)
    $state12b = Read-AdState -HDir (Join-Path $b12 '.harness')
    $plan12b = Get-AutoDispatchPlan -State $state12b -HarnessDir (Join-Path $b12 '.harness') -Now $frozen -SkipHungPreflight
    $localIds12b = @($plan12b.tasks | Where-Object { $_.locality -eq 'local' } | ForEach-Object { $_.id })
    Assert 'T12 active local slot reduces local dispatch to 1' ($plan12b.local_active -eq 1 -and $localIds12b.Count -eq 1 -and $localIds12b[0] -eq 'L1') "active=$($plan12b.local_active) local=$($localIds12b -join ',')"
    # local model hint makes ALL dispatch local and bounded to 2, even unpinned tasks
    [System.IO.File]::WriteAllText($budget12, '{"version":1,"maxTotal":20,"maxChildrenPerParent":2,"maxLocal":2,"slots":[]}', $utf8NoBom)
    function Invoke-AdWorkerModelSelect { param([string]$RepoRoot) return 'basalt/qwen4-local' }
    $state12c = Read-AdState -HDir (Join-Path $b12 '.harness')
    $plan12c = Get-AutoDispatchPlan -State $state12c -HarnessDir (Join-Path $b12 '.harness') -Now $frozen -SkipHungPreflight
    Assert 'T12 local model hint bounds all dispatch to 2' (@($plan12c.tasks).Count -eq 2 -and @($plan12c.tasks | Where-Object { $_.locality -eq 'local' }).Count -eq 2) "count=$(@($plan12c.tasks).Count)"
    # restore remote hint mock + fixture budget for any later code
    function Invoke-AdWorkerModelSelect { param([string]$RepoRoot) return 'opencode-go/kimi-k2.5' }
    $env:AGENT_BUDGET_STATE_PATH = $budgetFixture
}
finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:AGENT_BUDGET_STATE_PATH = $prevBudgetEnv
    if ($hadPause -and $pauseBackup -ne $null) { [System.IO.File]::WriteAllText($gpFile, $pauseBackup) }
    elseif (Test-Path -LiteralPath $gpFile) { Remove-Item -LiteralPath $gpFile -Force -ErrorAction SilentlyContinue }
    if ($hadStopAll -and $stopAllBackup -ne $null) { [System.IO.File]::WriteAllText($stopAllFile, $stopAllBackup) }
    elseif (Test-Path -LiteralPath $stopAllFile) { Remove-Item -LiteralPath $stopAllFile -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }; exit 1 }
exit 0
