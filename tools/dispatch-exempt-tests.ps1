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
# T1160 (#665): hermetic home. The agent-pin override guard (D-254) resolves a
# DEFAULT config at <home>/.config/opencode/opencode.json when the caller passes
# no -AgentPinConfigPath; on a host with a local-model pin that hard-BLOCKS every
# gate CLI call. Point USERPROFILE at an empty temp home so the default config is
# absent -> "no agents => no pins => PASS" regardless of host pins (env restored
# in the finally block).
$prevUserProfile = $env:USERPROFILE
$fakeHome = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $fakeHome | Out-Null
$env:USERPROFILE = $fakeHome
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

    # E3: policy file false/absent -> normal D-232 host-load policy (D-234
    # Lightweight qualified 2026-12-27) behavior (HOLD under extreme load)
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
        Assert 'E4 policy true -> GO/0, no lease/state writes, D-238 label' (
            $r4.Verdict -eq 'GO' -and $r4.RecommendedDelaySec -eq 0 -and -not (Test-Path -LiteralPath $sp4) -and
            $r4.Reason -match 'D-238 deterministic-test exemption' -and $r4.Reason -match 'task-agnostic' -and
            $r4.Reason -match 'cap from board maxParallel via agent-budget' -and $r4.Reason -notmatch 'D-236') "verdict=$($r4.Verdict) reason=$($r4.Reason)"
    }
    finally {
        if ($null -ne $orig) { [System.IO.File]::WriteAllText($pol,$orig,(New-Object System.Text.UTF8Encoding($false))) }
    }

    # T1109 / #1085: table-driven admission label paths (2026-12-27 policy:
    # light/remote free in parallel, local-heavy queued, D-238 deterministic-test
    # task-agnostic exemption with the cap from board maxParallel via
    # agent-budget; no D-236 label drift).
    $lightW = [pscustomobject]@{ class = 'light'; predictedCpuThreads = 2; predictedRamMB = 128; gpuLocal = $false; localModel = $false; source = 'test:light' }
    $heavyW = [pscustomobject]@{ class = 'heavy'; predictedCpuThreads = 12; predictedRamMB = 2048; gpuLocal = $false; localModel = $false; source = 'test:heavy' }
    $labelCases = @(
        @{ Name = 'exempt switch'; Weight = $null; Cpu = 99; Exempt = $true; Verdict = 'GO'; Must = @('D-238 deterministic-test exemption', 'task-agnostic', 'cap from board maxParallel via agent-budget', '2026-12-27 policy'); MustNot = @('D-236') },
        @{ Name = 'remote/light free in parallel'; Weight = $lightW; Cpu = 88; Exempt = $false; Verdict = 'GO'; Must = @('light/remote free in parallel', '2026-12-27 policy', 'light class'); MustNot = @('D-236') },
        @{ Name = 'local-heavy queued by headroom GO'; Weight = $heavyW; Cpu = 10; Exempt = $false; Verdict = 'GO'; Must = @('local-heavy queued by headroom', '2026-12-27 policy', 'heavy admission ok'); MustNot = @('D-236') },
        @{ Name = 'local-heavy queued on saturation HOLD'; Weight = $heavyW; Cpu = 80; Exempt = $false; Verdict = 'HOLD'; Must = @('CPU load 80%'); MustNot = @('D-236') }
    )
    foreach ($c in $labelCases) {
        $r = Invoke-DispatchThrottleDecision -CpuPercent $c.Cpu -WaveProcs 1 -WaveThreads 10 -LogicalCpus 16 -TaskWeight $c.Weight -DispatchExempt:$c.Exempt -NoRecord -Now $now -PagesInputPerSec 0 -AvailableMB 16384 -TotalMB 32768 -MemoryCompressionMB 0
        $ok = ($r.Verdict -eq $c.Verdict)
        foreach ($m in $c.Must) { if ($r.Reason -notlike "*$m*") { $ok = $false } }
        foreach ($m in $c.MustNot) { if ($r.Reason -like "*$m*") { $ok = $false } }
        Assert "L($($c.Name)) label path -> $($c.Verdict)" $ok "verdict=$($r.Verdict) reason=$($r.Reason)"
    }
    $gateText = [System.IO.File]::ReadAllText($GatePath)
    $throttleText = [System.IO.File]::ReadAllText((Join-Path $scriptDir 'dispatch-throttle.ps1'))
    $fastText = [System.IO.File]::ReadAllText((Join-Path $scriptDir 'dispatch-gate-fast.ps1'))
    Assert 'L(static) gate/throttle carry no D-236 remote-inference exemption label' (
        ($gateText -notmatch 'D-236 remote inference') -and ($throttleText -notmatch 'D-236 remote inference') -and
        ($gateText -notmatch 'dispatch-exempt: D-236') -and ($throttleText -notmatch 'dispatch-exempt: D-236'))
    Assert 'L(static) fast preset attributed to D-236 (not D-234)' (
        $fastText -match '\(D-236' -and $fastText -notmatch '\(D-234')

    # E5: existing gate tests preserved via direct CLI smoke with -DispatchExempt
    $exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $GatePath -DispatchExempt -NoRecord -Json -CpuPercent 99 -WaveProcs 200 -WaveThreads 9000 -LogicalCpus 4 2>&1 | Out-String
    Assert 'E5 CLI -DispatchExempt -Json -> verdict GO and delay 0' ($out -match '"verdict"\s*:\s*"GO"' -and $out -match '"recommendedDelaySec"\s*:\s*0' -and $out -match '"taskAgnostic"\s*:\s*true') $out
    Assert 'E5b CLI exempt reason cites D-238 deterministic-test (not D-236)' (
        $out -match 'D-238 deterministic-test exemption' -and $out -match 'cap from board maxParallel via agent-budget' -and $out -notmatch 'D-236') $out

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
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
