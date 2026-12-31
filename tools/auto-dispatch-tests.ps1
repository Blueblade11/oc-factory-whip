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
    param($Proj, [switch]$Json, [string]$Edition = 'powershell', [string]$NowArg = '', [switch]$SkipGate)
    $a = @('-Project', $Proj)
    if ($Json) { $a += '-Json' }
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

try {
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
}
finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    if ($hadPause -and $pauseBackup -ne $null) { [System.IO.File]::WriteAllText($gpFile, $pauseBackup) }
    elseif (Test-Path -LiteralPath $gpFile) { Remove-Item -LiteralPath $gpFile -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }; exit 1 }
exit 0
