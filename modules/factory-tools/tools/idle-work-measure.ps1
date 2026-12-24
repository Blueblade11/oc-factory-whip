<#
.SYNOPSIS
  T061 measurement: baseline vs idle-work scheduling (simulated).
#>
param(
    [int]$Trials = 5,
    [double]$WaitSec = 2,
    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
# the scheduler is installed beside this script (same tools dir), in the repo
# module and in the live install alike.
$sched = Join-Path $PSScriptRoot 'idle-work-scheduler.ps1'

function New-Board($dir) {
    New-Item -ItemType Directory -Force -Path (Join-Path $dir '.harness') | Out-Null
    $tasks = @()
    for ($i = 1; $i -le 3; $i++) {
        $tasks += [pscustomobject]@{
            id = "BG$i"; title = "BG$i"; description = ''; outcome = 'done'; accept = 'ac';
            agent = 'documenter'; deps = @(); priority = $i; status = 'Ready';
            files = @("docs/bg$i.md"); verify = @(1,2,3,4,5,6); attempts = 0; maxAttempts = 3;
            verification = @(); handoff = $null; usage = $null; deliverables = @();
            blockReason = $null; paused = $false; notes = $null; receiptOps = @();
            requiresModel = $false
        }
    }
    $board = [pscustomobject]@{ version = 1; project = $dir; maxParallel = 3; tasks = $tasks }
    $board | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $dir '.harness\tasks.json') -Encoding UTF8
}

$baseline = @()
$impl = @()
for ($t = 1; $t -le $Trials; $t++) {
    # baseline
    $dir = Join-Path $env:TEMP ("t061meas-base-" + [guid]::NewGuid().ToString('N'))
    New-Board $dir
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds ([int]($WaitSec * 1000))
    $sw.Stop()
    $baseline += [pscustomobject]@{ trial = $t; waitSec = [math]::Round($sw.Elapsed.TotalSeconds, 3); tasksCompleted = 0 }
    Remove-Item $dir -Recurse -Force

    # implementation
    $dir = Join-Path $env:TEMP ("t061meas-impl-" + [guid]::NewGuid().ToString('N'))
    New-Board $dir
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = & $sched -Project $dir -PrimaryWaitSec $WaitSec -Json 2>&1
    $json = ($r | Out-String) | ConvertFrom-Json
    $completed = 0
    foreach ($c in @($json.candidates)) {
        # simulate fast local micro-task (docs/analysis style)
        Start-Sleep -Milliseconds 50
        $completed++
    }
    # primary resumes after wait
    $remaining = [math]::Max(0, ($WaitSec * 1000) - $sw.ElapsedMilliseconds)
    if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int]$remaining) }
    $sw.Stop()
    $impl += [pscustomobject]@{ trial = $t; waitSec = [math]::Round($sw.Elapsed.TotalSeconds, 3); tasksCompleted = $completed; overheadMs = [math]::Round($sw.ElapsedMilliseconds - ($WaitSec * 1000), 2) }
    Remove-Item $dir -Recurse -Force
}

$summary = [pscustomobject]@{
    trials = $Trials
    waitSec = $WaitSec
    baselineTasksCompletedTotal = ($baseline | Measure-Object -Property tasksCompleted -Sum).Sum
    implementationTasksCompletedTotal = ($impl | Measure-Object -Property tasksCompleted -Sum).Sum
    baselineAvgWaitSec = [math]::Round(($baseline | Measure-Object -Property waitSec -Average).Average, 3)
    implementationAvgWaitSec = [math]::Round(($impl | Measure-Object -Property waitSec -Average).Average, 3)
    implementationAvgOverheadMs = [math]::Round(($impl | Measure-Object -Property overheadMs -Average).Average, 2)
}

$result = [pscustomobject]@{ summary = $summary; baseline = $baseline; implementation = $impl }

if ($OutputPath) {
    $result | ConvertTo-Json -Depth 6 | Set-Content $OutputPath -Encoding UTF8
}
$result | ConvertTo-Json -Depth 6
Write-Host ''
Write-Host 'Summary:'
Write-Host "Baseline total tasks completed: $($summary.baselineTasksCompletedTotal)"
Write-Host "Implementation total tasks completed: $($summary.implementationTasksCompletedTotal)"
Write-Host "Implementation avg overhead ms: $($summary.implementationAvgOverheadMs)"