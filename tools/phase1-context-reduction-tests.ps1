#Requires -Version 7.0
# Aggregator: hermetic phase-1 deterministic context reduction tests (T511/#667).
# Every suite is fixture-only: no network, no live .harness state, no config edits.
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$suites = @(
    'bounded-report-tests.ps1',
    'context-never-compress-tests.ps1',
    'context-compiler-tests.ps1',
    'tool-output-artifact-tests.ps1',
    'decisions-index-archive-tests.ps1',
    'context-budget-lint-tests.ps1',
    'context-budget-compact-tests.ps1'
)
$totalPass = 0
$totalFail = 0
foreach ($s in $suites) {
    $path = Join-Path $PSScriptRoot $s
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Assert-T511 "suite exists: $s" $false 'missing suite file'
        continue
    }
    Write-Host "=== $s ==="
    $r = Invoke-T511Script $path
    $m = [regex]::Match($r.Out, 'Results:\s*(\d+) passed,\s*(\d+) failed')
    $legacy = [regex]::Match($r.Out, 'PASS=(\d+)\s+FAIL=(\d+)')
    if ($m.Success -or $legacy.Success) {
        $hit = if ($m.Success) { $m } else { $legacy }
        $p = [int]$hit.Groups[1].Value
        $f = [int]$hit.Groups[2].Value
        $totalPass += $p
        $totalFail += $f
        Assert-T511 "suite $s (exit $($r.Exit))" ($r.Exit -eq 0 -and $f -eq 0) $r.Out
    }
    else {
        $totalFail++
        Assert-T511 "suite $s reported results" $false $r.Out
    }
}
Write-Host "T511 phase-1 totals: $totalPass passed, $totalFail failed"
if ($totalFail -gt 0) { exit 1 }
exit 0
