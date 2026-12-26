#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the task-agnostic deterministic always-GO dispatch exception
    (D-238 / T394 / #486).
#>
[CmdletBinding()]
param([string]$GatePath = '')
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $GatePath) { $GatePath = Join-Path $scriptDir 'dispatch-gate.ps1' }
. (Join-Path $scriptDir 'dispatch-throttle.ps1')

$passed = 0; $failed = 0
function Assert([string]$name,[bool]$cond,[string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}
$work = Join-Path $env:TEMP ('dispatch-exempt-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
# T569 (#748): default-on owner lease - pin a hermetic live owner fixture so
# the exempt-path CLI smoke assertions still exercise their branches.
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'dispatch-exempt-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'dispatch-exempt-tests-suite'
$now = [DateTimeOffset]::UtcNow
try {
    # E1: -DispatchExempt GO/0 under extreme CPU, waves, cooldown, ramp-up, heavy child kind
    $sp1 = Join-Path $work 'state-e1.json'
    $r1 = Invoke-DispatchThrottleDecision -CpuPercent 99 -WaveProcs 200 -WaveThreads 9000 -LogicalCpus 4 `
        -ChildKind @('godot','harness') -DispatchExempt -StatePath $sp1 -Now $now
    Assert 'E1 extreme load + heavy child -> GO/0, no lease/state writes' (
        $r1.Verdict -eq 'GO' -and $r1.RecommendedDelaySec -eq 0 -and
        $r1.Reason -match 'dispatch-exempt' -and -not (Test-Path -LiteralPath $sp1)) "verdict=$($r1.Verdict) delay=$($r1.RecommendedDelaySec)"

    # E2: task-agnostic - identical output across different child kinds/tickets/cost classes
    $sets = @(@(), @('light'), @('godot'), @('harness'), @('serve','godot'))
    $sigs = @()
    foreach ($ck in $sets) {
        $r = Invoke-DispatchThrottleDecision -CpuPercent 88 -WaveProcs 50 -WaveThreads 1200 -LogicalCpus 8 -ChildKind $ck -DispatchExempt -NoRecord -Now $now
        $sigs += "$($r.Verdict)|$($r.RecommendedDelaySec)|$($r.Reason)"
    }
    Assert 'E2 task-agnostic: identical GO/0 reason across all child kinds' (@($sigs | Select-Object -Unique).Count -eq 1) "sigs=$($sigs -join ';')"

    # E3: policy file false/absent -> normal D-232/D-234 behavior (HOLD under extreme load)
    $sp3 = Join-Path $work 'state-e3.json'
    $r3 = Invoke-DispatchThrottleDecision -CpuPercent 99 -WaveProcs 100 -WaveThreads 9000 -LogicalCpus 8 -ChildKind @('godot') -StatePath $sp3 -Now $now
    Assert 'E3 policy absent -> normal HOLD under saturation' ($r3.Verdict -eq 'HOLD') "verdict=$($r3.Verdict)"

    # E4: policy file true -> GO/0 without switch
    $pol = Join-Path $scriptDir 'dispatch-exempt.json'
    $backup = Join-Path $work 'policy.bak'
    $orig = if (Test-Path -LiteralPath $pol) { [System.IO.File]::ReadAllText($pol) } else { $null }
    try {
        [System.IO.File]::WriteAllText($pol, "{`"dispatch_exempt`": true}`n", (New-Object System.Text.UTF8Encoding($false)))
        $sp4 = Join-Path $work 'state-e4.json'
        $r4 = Invoke-DispatchThrottleDecision -CpuPercent 99 -WaveProcs 200 -WaveThreads 9000 -LogicalCpus 4 -ChildKind @('godot') -StatePath $sp4 -Now $now
        Assert 'E4 policy true -> GO/0, no lease/state writes' (
            $r4.Verdict -eq 'GO' -and $r4.RecommendedDelaySec -eq 0 -and -not (Test-Path -LiteralPath $sp4)) "verdict=$($r4.Verdict)"
    }
    finally {
        if ($null -ne $orig) { [System.IO.File]::WriteAllText($pol,$orig,(New-Object System.Text.UTF8Encoding($false))) }
    }

    # E5: existing gate tests preserved via direct CLI smoke with -DispatchExempt
    $exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $GatePath -DispatchExempt -NoRecord -Json -CpuPercent 99 -WaveProcs 200 -WaveThreads 9000 -LogicalCpus 4 2>&1 | Out-String
    Assert 'E5 CLI -DispatchExempt -Json -> verdict GO and delay 0' ($out -match '"verdict"\s*:\s*"GO"' -and $out -match '"recommendedDelaySec"\s*:\s*0' -and $out -match '"taskAgnostic"\s*:\s*true') $out

    # E6: no queue/state mutation on exempt + -Dequeue / -CancelTicket (Defect A regression)
    $q6 = Join-Path $work 'queue-e6.json'
    $qorig = '{`"queue`":[{`"seq`":1,`"ticket`":`"T-KEEP`",`"priority`":1}]}'
    [System.IO.File]::WriteAllText($q6,$qorig,(New-Object System.Text.UTF8Encoding($false)))
    & $exe -NoProfile -ExecutionPolicy Bypass -File $GatePath -DispatchExempt -NoRecord -Dequeue -QueuePath $q6 2>&1 | Out-Null
    & $exe -NoProfile -ExecutionPolicy Bypass -File $GatePath -DispatchExempt -NoRecord -CancelTicket 'T-KEEP' -QueuePath $q6 2>&1 | Out-Null
    Assert 'E6 exempt + Dequeue/CancelTicket leaves queue untouched' ([System.IO.File]::ReadAllText($q6) -match 'T-KEEP')

    # E7: probe-independent (Defect B regression) - JSON has zeroed host metrics
    $e7 = & $exe -NoProfile -ExecutionPolicy Bypass -File $GatePath -DispatchExempt -NoRecord -Json 2>&1 | Out-String
    Assert 'E7 exempt JSON reports no CIM host probing (cpu/cores/waveTrees=0)' (
        $e7 -match '"cpuPercent"\s*:\s*0' -and $e7 -match '"logicalCpus"\s*:\s*0' -and $e7 -match '"waveProcessTrees"\s*:\s*0') $e7
}
finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
