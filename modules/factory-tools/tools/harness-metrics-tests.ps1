# harness-metrics-tests.ps1 - hermetic tests for harness-metrics.ps1
# (T320 / #376, T306 section5.2 step 2). Temp fixtures only; no real project state.
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/harness-metrics-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/harness-metrics-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$metricScript = Join-Path $PSScriptRoot 'harness-metrics.ps1'
$pass = 0
$fail = 0
function Assert { param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('hm-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-Root { param([string]$Name)
    $r = Join-Path $work $Name
    $h = Join-Path $r '.harness'
    New-Item -ItemType Directory -Force -Path $h | Out-Null
    return $r
}
function Write-Journal { param([string]$Root, [string[]]$Lines)
    $h = Join-Path $Root '.harness'
    [System.IO.File]::WriteAllLines((Join-Path $h 'journal.jsonl'), $Lines, (New-Object System.Text.UTF8Encoding($false)))
}
function Write-Tasks { param([string]$Root, [object[]]$Tasks)
    $h = Join-Path $Root '.harness'
    $obj = [ordered]@{ schema = 'harness-tasks/v1'; tasks = $Tasks }
    $json = $obj | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText((Join-Path $h 'tasks.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
}

. $metricScript

try {
    # --- 1. Basic cycle metrics ---
    $r1 = New-Root 'basic'
    Write-Journal -Root $r1 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"T001","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"T001","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"T001","detail":"started"}',
        '{"at":"2026-01-01T01:35:00Z","cmd":"impl-done","task":"T001","detail":"done"}',
        '{"at":"2026-01-01T01:50:00Z","cmd":"verify","task":"T001","detail":"stage=1 result=pass note=ok"}',
        '{"at":"2026-01-01T02:00:00Z","cmd":"complete","task":"T001","detail":"deliverables=[]"}'
    )
    Write-Tasks -Root $r1 -Tasks @(@{ id='T001'; deps=@(); createdAt='2026-01-01T00:00:00Z'; status='Completed' })
    $m1 = Get-HarnessMetrics -HarnessDir (Join-Path $r1 '.harness')
    Assert '1a lead median 3600s (complete-claim)' ($m1.metrics.lead_time_seconds.median -eq 3600) "got=$($m1.metrics.lead_time_seconds.median)"
    Assert '1b impl median 1800s (impl-done-start)' ($m1.metrics.implementation_time_seconds.median -eq 1800) "got=$($m1.metrics.implementation_time_seconds.median)"
    Assert '1c verify median 900s (last-verify-impl-done)' ($m1.metrics.verification_time_seconds.median -eq 900) "got=$($m1.metrics.verification_time_seconds.median)"
    Assert '1d one completed cycle' ($m1.journal.completedCycles -eq 1) "got=$($m1.journal.completedCycles)"
    Assert '1e rework zero' ($m1.metrics.rework_per_completed_cycle.median -eq 0) "got=$($m1.metrics.rework_per_completed_cycle.median)"
    Assert '1f no recovery incidents' ($m1.metrics.recovery_incidents.count -eq 0) "got=$($m1.metrics.recovery_incidents.count)"

    # --- 2. Lead fallback to start.at when no claim ---
    $r2 = New-Root 'fallback'
    Write-Journal -Root $r2 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"T002","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"start","task":"T002","detail":"started"}',
        '{"at":"2026-01-01T02:00:00Z","cmd":"complete","task":"T002","detail":"deliverables=[]"}'
    )
    $m2 = Get-HarnessMetrics -HarnessDir (Join-Path $r2 '.harness')
    Assert '2a lead fallback uses start (3600s)' ($m2.metrics.lead_time_seconds.median -eq 3600) "got=$($m2.metrics.lead_time_seconds.median)"
    Assert '2b fallback counted' ($m2.diagnostics.leadTimeFallbackToStart -eq 1) "got=$($m2.diagnostics.leadTimeFallbackToStart)"

    # --- 3. Rework counts fail + verify-fail + reopen per cycle ---
    $r3 = New-Root 'rework'
    Write-Journal -Root $r3 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"T003","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"T003","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"T003","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"fail","task":"T003","detail":"reason=x"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"reopen","task":"T003","detail":"reopened"}',
        '{"at":"2026-01-01T01:30:00Z","cmd":"claim","task":"T003","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:35:00Z","cmd":"start","task":"T003","detail":"started"}',
        '{"at":"2026-01-01T01:40:00Z","cmd":"impl-done","task":"T003","detail":"done"}',
        '{"at":"2026-01-01T01:45:00Z","cmd":"verify-fail","task":"T003","detail":"stage=1 note=nope"}',
        '{"at":"2026-01-01T01:50:00Z","cmd":"verify","task":"T003","detail":"stage=1 result=pass note=ok"}',
        '{"at":"2026-01-01T02:00:00Z","cmd":"complete","task":"T003","detail":"deliverables=[]"}'
    )
    $m3 = Get-HarnessMetrics -HarnessDir (Join-Path $r3 '.harness')
    # fail + reopen + verify-fail = 3
    Assert '3a rework count is 3 (fail+reopen+verify-fail)' ($m3.metrics.rework_per_completed_cycle.median -eq 3) "got=$($m3.metrics.rework_per_completed_cycle.median)"
    Assert '3b fail events total 1' ($m3.metrics.rework_per_completed_cycle.fail_events -eq 1) "got=$($m3.metrics.rework_per_completed_cycle.fail_events)"
    Assert '3c verify_fail events total 1' ($m3.metrics.rework_per_completed_cycle.verify_fail_events -eq 1) "got=$($m3.metrics.rework_per_completed_cycle.verify_fail_events)"
    Assert '3d reopen events total 1' ($m3.metrics.rework_per_completed_cycle.reopen_events -eq 1) "got=$($m3.metrics.rework_per_completed_cycle.reopen_events)"

    # --- 4. Queue wait uses dep completion / add.at ---
    $r4 = New-Root 'queue'
    Write-Journal -Root $r4 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"A","detail":"title=a"}',
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"B","detail":"title=b"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"A","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"start","task":"A","detail":"started"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"impl-done","task":"A","detail":"done"}',
        '{"at":"2026-01-01T01:30:00Z","cmd":"complete","task":"A","detail":"deliverables=[]"}',
        '{"at":"2026-01-01T02:30:00Z","cmd":"claim","task":"B","detail":"agent=impl"}',
        '{"at":"2026-01-01T02:35:00Z","cmd":"start","task":"B","detail":"started"}',
        '{"at":"2026-01-01T02:40:00Z","cmd":"impl-done","task":"B","detail":"done"}',
        '{"at":"2026-01-01T02:50:00Z","cmd":"complete","task":"B","detail":"deliverables=[]"}'
    )
    Write-Tasks -Root $r4 -Tasks @(
        @{ id='A'; deps=@(); createdAt='2026-01-01T00:00:00Z'; status='Completed' },
        @{ id='B'; deps=@('A'); createdAt='2026-01-01T00:00:00Z'; status='Completed' }
    )
    $m4 = Get-HarnessMetrics -HarnessDir (Join-Path $r4 '.harness')
    # A: queue wait = claim(01:00) - add(00:00) = 3600
    # B: queue wait = claim(02:30) - A.complete(01:30) = 3600
    Assert '4a queue wait median 3600s' ($m4.metrics.queue_wait_seconds.median -eq 3600) "got=$($m4.metrics.queue_wait_seconds.median)"
    Assert '4b queue wait n=2' ($m4.metrics.queue_wait_seconds.n -eq 2) "got=$($m4.metrics.queue_wait_seconds.n)"

    # --- 5. Recovery incident: reap followed by later verify ---
    $r5 = New-Root 'reap'
    Write-Journal -Root $r5 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"R1","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"R1","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"R1","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"reap","task":"R1","detail":"requeued to Ready"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"verify","task":"R1","detail":"stage=1 result=pass note=late"}'
    )
    $m5 = Get-HarnessMetrics -HarnessDir (Join-Path $r5 '.harness')
    Assert '5a suspicious reap counted' ($m5.metrics.recovery_incidents.count -eq 1) "got=$($m5.metrics.recovery_incidents.count)"
    Assert '5b reap events counted' ($m5.metrics.recovery_incidents.reap_events -eq 1) "got=$($m5.metrics.recovery_incidents.reap_events)"

    # --- 6. Integration time N/A when no merge events ---
    $r6 = New-Root 'nomerge'
    Write-Journal -Root $r6 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"M1","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"M1","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"M1","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"impl-done","task":"M1","detail":"done"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"complete","task":"M1","detail":"deliverables=[]"}'
    )
    $m6 = Get-HarnessMetrics -HarnessDir (Join-Path $r6 '.harness')
    Assert '6a integration median null' ($null -eq $m6.metrics.integration_time_seconds.median) "got=$($m6.metrics.integration_time_seconds.median)"
    Assert '6b integration n=0' ($m6.metrics.integration_time_seconds.n -eq 0) "got=$($m6.metrics.integration_time_seconds.n)"

    # --- 7. JSON output mode + schema keys ---
    $r7 = New-Root 'jsonmode'
    Write-Journal -Root $r7 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"J1","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"J1","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"J1","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"impl-done","task":"J1","detail":"done"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"complete","task":"J1","detail":"deliverables=[]"}'
    )
    $jsonOut = Invoke-HarnessMetricsReport -HarnessDir (Join-Path $r7 '.harness') -Json
    $parsed = $jsonOut | ConvertFrom-Json
    Assert '7a schema is harness-metrics/v1' ($parsed.schema -eq 'harness-metrics/v1') "got=$($parsed.schema)"
    Assert '7b has metrics.lead_time_seconds' ($null -ne $parsed.metrics.lead_time_seconds) "missing"
    Assert '7c has caveats' ($parsed.caveats.Count -gt 0) "count=$($parsed.caveats.Count)"
    Assert '7d has diagnostics' ($null -ne $parsed.diagnostics) "missing"

    # --- 8. Malformed line skipped, no crash ---
    $r8 = New-Root 'malformed'
    $lines8 = @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"X1","detail":"title=x"}',
        'THIS IS NOT JSON',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"X1","detail":"agent=impl"}',
        '{"at":"2026-01-01T02:00:00Z","cmd":"complete","task":"X1","detail":"deliverables=[]"}'
    )
    Write-Journal -Root $r8 -Lines $lines8
    $m8 = Get-HarnessMetrics -HarnessDir (Join-Path $r8 '.harness')
    Assert '8a malformed line counted' ($m8.journal.badLines -eq 1) "got=$($m8.journal.badLines)"
    Assert '8b still computes lead time' ($m8.metrics.lead_time_seconds.n -eq 1) "n=$($m8.metrics.lead_time_seconds.n)"

    # --- 9. Empty journal -> no crash, null medians ---
    $r9 = New-Root 'empty'
    Write-Journal -Root $r9 -Lines @()
    $m9 = Get-HarnessMetrics -HarnessDir (Join-Path $r9 '.harness')
    Assert '9a completedCycles 0' ($m9.journal.completedCycles -eq 0) "got=$($m9.journal.completedCycles)"
    Assert '9b lead median null' ($null -eq $m9.metrics.lead_time_seconds.median) "got=$($m9.metrics.lead_time_seconds.median)"
    Assert '9c rework n 0' ($m9.metrics.rework_per_completed_cycle.n -eq 0) "got=$($m9.metrics.rework_per_completed_cycle.n)"

    # --- 10. Text report contains expected sections ---
    $r10 = New-Root 'text'
    Write-Journal -Root $r10 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"T10","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"T10","detail":"agent=impl"}',
        '{"at":"2026-01-01T02:00:00Z","cmd":"complete","task":"T10","detail":"deliverables=[]"}'
    )
    $txt = Invoke-HarnessMetricsReport -HarnessDir (Join-Path $r10 '.harness')
    Assert '10a text has Metrics header' ($txt -match '## Metrics') "missing"
    Assert '10b text has Caveats header' ($txt -match '## Caveats') "missing"
    Assert '10c text has Lead time' ($txt -match 'Lead time') "missing"
    Assert '10d text has Recovery incidents' ($txt -match 'Recovery incidents') "missing"

    # --- 11. verify-fail cmd events counted as rework + verification time + recovery ---
    $r11 = New-Root 'verifyfail'
    Write-Journal -Root $r11 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"VF1","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"VF1","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"VF1","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"impl-done","task":"VF1","detail":"done"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"verify-fail","task":"VF1","detail":"stage=1 note=nope"}',
        '{"at":"2026-01-01T01:30:00Z","cmd":"verify","task":"VF1","detail":"stage=1 result=pass note=ok"}',
        '{"at":"2026-01-01T01:40:00Z","cmd":"complete","task":"VF1","detail":"deliverables=[]"}'
    )
    $m11 = Get-HarnessMetrics -HarnessDir (Join-Path $r11 '.harness')
    Assert '11a verify_fail events total 1' ($m11.metrics.rework_per_completed_cycle.verify_fail_events -eq 1) "got=$($m11.metrics.rework_per_completed_cycle.verify_fail_events)"
    Assert '11b rework count is 1' ($m11.metrics.rework_per_completed_cycle.median -eq 1) "got=$($m11.metrics.rework_per_completed_cycle.median)"
    Assert '11c verification time computed with verify-fail' ($m11.metrics.verification_time_seconds.n -eq 1) "n=$($m11.metrics.verification_time_seconds.n)"

    # recovery: reap followed by verify-fail counts as suspicious
    $r12 = New-Root 'reapvf'
    Write-Journal -Root $r12 -Lines @(
        '{"at":"2026-01-01T00:00:00Z","cmd":"add","task":"RV1","detail":"title=x"}',
        '{"at":"2026-01-01T01:00:00Z","cmd":"claim","task":"RV1","detail":"agent=impl"}',
        '{"at":"2026-01-01T01:05:00Z","cmd":"start","task":"RV1","detail":"started"}',
        '{"at":"2026-01-01T01:10:00Z","cmd":"reap","task":"RV1","detail":"requeued"}',
        '{"at":"2026-01-01T01:20:00Z","cmd":"verify-fail","task":"RV1","detail":"stage=1 note=nope"}'
    )
    $m12 = Get-HarnessMetrics -HarnessDir (Join-Path $r12 '.harness')
    Assert '12a suspicious reap via verify-fail counted' ($m12.metrics.recovery_incidents.count -eq 1) "got=$($m12.metrics.recovery_incidents.count)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) { exit 1 }
exit 0
