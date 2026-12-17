# Idle-work scheduling policy tests (T061 / issue #126)
# Validates the deliverables exist and contain required policy sections.
# Compatible with Windows PowerShell 5.1 and PowerShell 7+.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path))
# repo root = three levels up from orchestration/harness
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

$pass = 0; $fail = 0; $failures = @()
function T($name, $cond) {
    if ($cond) { $script:pass++; Write-Host "PASS  $name" }
    else { $script:fail++; $script:failures += $name; Write-Host "FAIL  $name" }
}

$report = Join-Path $repo 'docs\reports\20261217-idle-work-investigation.md'
$policy = Join-Path $repo 'docs\workflow\idle-work-scheduling.md'
T 'T061a investigation report exists' (Test-Path $report)
T 'T061b scheduling policy exists' (Test-Path $policy)

$reportText = if (Test-Path $report) { Get-Content $report -Raw } else { '' }
$policyText = if (Test-Path $policy) { Get-Content $policy -Raw } else { '' }

T 'T061c report mentions blocking sites' ($reportText -match 'Where agents block')
T 'T061d report mentions existing capabilities' ($reportText -match 'Existing async')
T 'T061e policy mentions idle detection' ($policyText -match 'Idle detection')
T 'T061f policy mentions resource-aware' ($policyText -match 'Resource-aware')
T 'T061g policy mentions cancellation/recovery' ($policyText -match 'Execution and recovery')
T 'T061h policy mentions measurement' ($policyText -match 'Measurement')
T 'T061i policy states primary inference wins' ($policyText -match 'Primary inference always wins')
T 'T061j policy states no concurrent inference' ($policyText -match 'never\s*\n*.*concurrent inference' -or $policyText -match 'concurrent inference')
T 'T061k policy mentions maxParallel' ($policyText -match 'maxParallel')
T 'T061l policy mentions yield' ($policyText -match 'yield')

Write-Host ''
Write-Host "Results: $pass passed, $fail failed"
if ($failures.Count) { Write-Host "Failed: $($failures -join ', ')"; exit 1 }
exit 0
