#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/ci-wait-probe.ps1 (T1183).

.DESCRIPTION
    Builds fixture gh JSON (run list + per-run jobs) and a mock gh .cmd under
    TEMP (env seams MOCK_GH_RUNS_JSON / MOCK_GH_JOBS_DIR). No repo files are
    written, no live gh/network/model calls are made.

    Covers:
    - A. -Json report: per-run queue latency, longest job runtime, span,
         headroom, queue/job ratio, worst job, flags (slow_queue, queue_heavy,
         timeout_risk, still_queued), jobs API failure fail-soft, boundary
         queue == WarnQueueSec
    - B. human report sections + read-only probe source (no mutating gh verbs)
    - C. missing gh -> fail-soft, exit 0; gh run list failure -> gh_error
    - D. -FailOnRisk exit 1 on findings, exit 0 on clean fixture, default exit 0
    - E. pure Measure-CiWaitRun helper (dot-source, no gh)

    Run with either edition:
      pwsh -NoProfile -File tools/ci-wait-probe-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/ci-wait-probe-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = missing probe.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$probe = Join-Path $scriptDir 'ci-wait-probe.ps1'
if (-not (Test-Path -LiteralPath $probe -PathType Leaf)) {
    Write-Error "ci-wait-probe.ps1 not found: $probe"
    exit 2
}
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('ci-wait-probe-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$jobsDir = Join-Path $work 'jobs'
New-Item -ItemType Directory -Force -Path $jobsDir | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-Probe {
    param([string[]]$ProbeArgs)
    $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work "out-$n.txt"
    $errF = Join-Path $work "err-$n.txt"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probe) + $ProbeArgs
    $proc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    return [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Get-RunById {
    param($Report, [int]$Id)
    foreach ($r in @($Report.runs)) { if ([int]$r.id -eq $Id) { return $r } }
    return $null
}

# --- mock gh (read-only .cmd reading MOCK_GH_RUNS_JSON / MOCK_GH_JOBS_DIR) ---
$mockGh = Join-Path $work 'mock-gh.cmd'
@'
@echo off
if "%1"=="--version" (
  echo gh version 9.9.9-mock
  exit /b 0
)
if "%1"=="run" (
  type "%MOCK_GH_RUNS_JSON%"
  if errorlevel 1 exit /b 1
  exit /b 0
)
if "%1"=="api" goto :api
echo unexpected args 1>&2
exit /b 1
:api
set "RUNID="
for /f "tokens=1-7 delims=/" %%a in ("%2") do set "RUNID=%%f"
if not defined RUNID (
  echo bad api endpoint 1>&2
  exit /b 1
)
if not exist "%MOCK_GH_JOBS_DIR%\jobs-%RUNID%.json" (
  echo jobs not found for run %RUNID% 1>&2
  exit /b 1
)
type "%MOCK_GH_JOBS_DIR%\jobs-%RUNID%.json"
exit /b 0
'@ | Set-Content -LiteralPath $mockGh -Encoding Ascii

# --- fixtures ---
$runsPath = Join-Path $work 'runs.json'
$runs = @(
    [ordered]@{
        databaseId = 1005; workflowName = 'CI'; headBranch = 'fix/boundary'; event = 'pull_request'
        status = 'completed'; conclusion = 'failure'
        createdAt = '2026-01-05T00:00:00Z'; startedAt = '2026-01-05T00:05:00Z'; updatedAt = '2026-01-05T00:10:00Z'
    },
    [ordered]@{
        databaseId = 1004; workflowName = 'CI'; headBranch = 'feat/queued'; event = 'pull_request'
        status = 'queued'; conclusion = ''
        createdAt = '2026-01-04T00:00:00Z'; startedAt = $null; updatedAt = '2026-01-04T00:00:00Z'
    },
    [ordered]@{
        databaseId = 1003; workflowName = 'CI'; headBranch = 'feat/queue-heavy'; event = 'push'
        status = 'completed'; conclusion = 'success'
        createdAt = '2026-01-03T00:00:00Z'; startedAt = '2026-01-03T00:08:00Z'; updatedAt = '2026-01-03T00:15:00Z'
    },
    [ordered]@{
        databaseId = 1002; workflowName = 'CI'; headBranch = 'feat/risk'; event = 'pull_request'
        status = 'completed'; conclusion = 'failure'
        createdAt = '2026-01-02T00:00:00Z'; startedAt = '2026-01-02T00:20:00Z'; updatedAt = '2026-01-02T00:49:00Z'
    },
    [ordered]@{
        databaseId = 1001; workflowName = 'CI'; headBranch = 'main'; event = 'push'
        status = 'completed'; conclusion = 'success'
        createdAt = '2026-01-01T00:00:00Z'; startedAt = '2026-01-01T00:01:00Z'; updatedAt = '2026-01-01T00:11:00Z'
    }
)
[System.IO.File]::WriteAllText($runsPath, ($runs | ConvertTo-Json -Depth 5), $utf8NoBom)

$jobs1001 = [ordered]@{
    total_count = 1
    jobs = @(
        [ordered]@{ id = 1; name = 'selftest_ps7'; status = 'completed'; conclusion = 'success'
            created_at = '2026-01-01T00:01:00Z'; started_at = '2026-01-01T00:01:00Z'; completed_at = '2026-01-01T00:11:00Z' }
    )
}
$jobs1002 = [ordered]@{
    total_count = 2
    jobs = @(
        [ordered]@{ id = 2; name = 'dispatch_ps7'; status = 'completed'; conclusion = 'success'
            created_at = '2026-01-02T00:20:00Z'; started_at = '2026-01-02T00:20:00Z'; completed_at = '2026-01-02T00:30:00Z' },
        [ordered]@{ id = 3; name = 'targeted_tool_tests'; status = 'completed'; conclusion = 'failure'
            created_at = '2026-01-02T00:20:00Z'; started_at = '2026-01-02T00:20:00Z'; completed_at = '2026-01-02T00:44:00Z' }
    )
}
$jobs1003 = [ordered]@{
    total_count = 1
    jobs = @(
        [ordered]@{ id = 4; name = 'Self-tests (PowerShell 7)'; status = 'completed'; conclusion = 'success'
            created_at = '2026-01-03T00:08:00Z'; started_at = '2026-01-03T00:08:00Z'; completed_at = '2026-01-03T00:13:00Z' }
    )
}
$jobs1004 = [ordered]@{ total_count = 0; jobs = @() }
# run 1005 intentionally has no jobs file -> gh api fails soft

$jobsFixtures = @{ '1001' = $jobs1001; '1002' = $jobs1002; '1003' = $jobs1003; '1004' = $jobs1004 }
foreach ($k in $jobsFixtures.Keys) {
    [System.IO.File]::WriteAllText((Join-Path $jobsDir "jobs-$k.json"), ($jobsFixtures[$k] | ConvertTo-Json -Depth 6), $utf8NoBom)
}

$prevRunsJson = $env:MOCK_GH_RUNS_JSON
$prevJobsDir = $env:MOCK_GH_JOBS_DIR
$env:MOCK_GH_RUNS_JSON = $runsPath
$env:MOCK_GH_JOBS_DIR = $jobsDir
$nowArg = '2026-01-04T00:12:00Z'
try {
    # --- A. JSON report ---
    $rA = Invoke-Probe @('-GhExe', $mockGh, '-Now', $nowArg, '-Json')
    $jA = $null
    try { $jA = $rA.Out | ConvertFrom-Json } catch { }
    Assert 'A1 -Json exits 0 and emits parseable JSON' ($rA.Exit -eq 0 -and $null -ne $jA) "exit=$($rA.Exit) err=$($rA.Err)"
    Assert 'A2 gh available, 5 runs, thresholds reported' (
        $jA -and $jA.gh_available -eq $true -and [int]$jA.run_count -eq 5 -and
        [int]$jA.thresholds.warn_queue_sec -eq 300 -and [int]$jA.thresholds.heavy_timeout_sec -eq 2700) "run_count=$($jA.run_count)"

    $r1 = Get-RunById $jA 1001
    Assert 'A3 run 1001 healthy: queue=60s, longest=600s, headroom=24%, no flags' (
        $null -ne $r1 -and [int]$r1.queue_sec -eq 60 -and [int]$r1.longest_job_sec -eq 600 -and
        [int]$r1.headroom_pct -eq 24 -and @($r1.flags).Count -eq 0 -and [string]$r1.worst_job -eq 'selftest_ps7' -and
        [double]$r1.queue_vs_job -eq 0.1) "queue=$($r1.queue_sec) longest=$($r1.longest_job_sec) flags=$(@($r1.flags) -join ',')"

    $r2 = Get-RunById $jA 1002
    $f2 = @($r2.flags | Sort-Object)
    Assert 'A4 run 1002 slow queue + timeout risk: queue=1200s, longest=1440s, span=2640s, flags=slow_queue,timeout_risk' (
        $null -ne $r2 -and [int]$r2.queue_sec -eq 1200 -and [int]$r2.longest_job_sec -eq 1440 -and
        [int]$r2.span_sec -eq 2640 -and [int]$r2.headroom_pct -eq 98 -and [double]$r2.queue_vs_job -eq 0.83 -and
        [string]$r2.worst_job -eq 'targeted_tool_tests' -and ($f2 -join ',') -eq 'slow_queue,timeout_risk') "flags=$($f2 -join ',') queue=$($r2.queue_sec) longest=$($r2.longest_job_sec)"

    $r3 = Get-RunById $jA 1003
    $f3 = @($r3.flags | Sort-Object)
    Assert 'A5 run 1003 queue dominated (not risk): queue=480s, longest=300s, ratio=1.6, flags=queue_heavy,slow_queue' (
        $null -ne $r3 -and [int]$r3.queue_sec -eq 480 -and [int]$r3.longest_job_sec -eq 300 -and
        [double]$r3.queue_vs_job -eq 1.6 -and [int]$r3.headroom_pct -eq 29 -and
        [string]$r3.worst_job -eq 'Self-tests (PowerShell 7)' -and ($f3 -join ',') -eq 'queue_heavy,slow_queue') "flags=$($f3 -join ',') ratio=$($r3.queue_vs_job)"

    $r4 = Get-RunById $jA 1004
    $f4 = @($r4.flags | Sort-Object)
    Assert 'A6 run 1004 still queued: queue=720s from -Now, longest null, flags=slow_queue,still_queued' (
        $null -ne $r4 -and [int]$r4.queue_sec -eq 720 -and $null -eq $r4.longest_job_sec -and
        $null -eq $r4.span_sec -and $r4.still_queued -eq $true -and ($f4 -join ',') -eq 'slow_queue,still_queued') "flags=$($f4 -join ',') queue=$($r4.queue_sec)"

    $r5 = Get-RunById $jA 1005
    Assert 'A7 run 1005 boundary queue==WarnQueueSec flags slow_queue and jobs API failure fails soft' (
        $null -ne $r5 -and [int]$r5.queue_sec -eq 300 -and (@($r5.flags) -join ',') -eq 'slow_queue' -and
        ($null -ne $r5.jobs_error) -and [string]$r5.jobs_error -match 'jobs not found') "queue=$($r5.queue_sec) flags=$(@($r5.flags) -join ',') err=$($r5.jobs_error)"

    Assert 'A8 summary counts: flagged=4 slow_queue=4 queue_heavy=1 timeout_risk=1 still_queued=1' (
        [int]$jA.flagged_count -eq 4 -and [int]$jA.slow_queue_count -eq 4 -and [int]$jA.queue_heavy_count -eq 1 -and
        [int]$jA.timeout_risk_count -eq 1 -and [int]$jA.still_queued_count -eq 1) "flagged=$($jA.flagged_count) slow=$($jA.slow_queue_count) heavy=$($jA.queue_heavy_count) risk=$($jA.timeout_risk_count) queued=$($jA.still_queued_count)"

    # --- B. human report + read-only probe source ---
    $rB = Invoke-Probe @('-GhExe', $mockGh, '-Now', $nowArg)
    $outB = [string]$rB.Out
    Assert 'B1 human report exits 0 and prints runs + summary sections' (
        $rB.Exit -eq 0 -and $outB -match '=== runs \(5\) ===' -and $outB -match '=== summary ===' -and
        $outB -match 'RUN 1002' -and $outB -match 'QUEUE|queue=20m00s') "exit=$($rB.Exit) out=$outB"
    Assert 'B2 human report shows flags and durations' (
        $outB -match 'slow_queue,timeout_risk' -and $outB -match 'queue=8m00s \(480s\)' -and
        $outB -match 'longest-job=4m00s \(240s\)|longest-job=5m00s \(300s\)' -and
        $outB -match 'worst-job=targeted_tool_tests' -and
        $outB -match 'slow_queue=4 queue_heavy=1 timeout_risk=1 still_queued=1 flagged=4') "out=$outB"
    $probeSrc = [System.IO.File]::ReadAllText($probe)
    $forbidden = @('run cancel', 'run rerun', 'run delete', "'--method'", '"--method"', '-X POST', '-X PATCH', '-X DELETE')
    $hits = @()
    foreach ($p in $forbidden) { if ($probeSrc.IndexOf($p, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $hits += $p } }
    Assert 'B3 probe source is read-only (no mutating gh verbs/flags)' ($hits.Count -eq 0) ("hits=" + ($hits -join ','))

    # --- C. gh missing / gh run list failure -> fail-soft ---
    $rC = Invoke-Probe @('-GhExe', (Join-Path $work 'no-such-gh.exe'), '-Json')
    $jC = $null
    try { $jC = $rC.Out | ConvertFrom-Json } catch { }
    Assert 'C1 missing gh fails soft: exit 0, gh_available=false, 0 runs' (
        $rC.Exit -eq 0 -and $jC -and $jC.gh_available -eq $false -and [int]$jC.run_count -eq 0) "exit=$($rC.Exit) out=$($rC.Out)"
    $rC2 = Invoke-Probe @('-GhExe', (Join-Path $work 'no-such-gh.exe'))
    Assert 'C2 human report warns when gh unavailable' (
        $rC2.Exit -eq 0 -and [string]$rC2.Out -match 'WARNING: gh CLI unavailable')

    $env:MOCK_GH_RUNS_JSON = Join-Path $work 'missing-runs.json'
    $rD = Invoke-Probe @('-GhExe', $mockGh, '-Json')
    $jD = $null
    try { $jD = $rD.Out | ConvertFrom-Json } catch { }
    Assert 'C3 gh run list failure fails soft: exit 0, gh_available=true, gh_error set, 0 runs' (
        $rD.Exit -eq 0 -and $jD -and $jD.gh_available -eq $true -and $jD.gh_error -and [int]$jD.run_count -eq 0) "exit=$($rD.Exit) err=$($jD.gh_error)"
    $rD2 = Invoke-Probe @('-GhExe', $mockGh)
    Assert 'C4 human report warns when gh run list failed' (
        $rD2.Exit -eq 0 -and [string]$rD2.Out -match 'WARNING: gh run list failed')
    $env:MOCK_GH_RUNS_JSON = $runsPath

    # --- D. -FailOnRisk (default exit 0 with findings is covered by A1) ---
    $riskPath = Join-Path $work 'runs-risk.json'
    [System.IO.File]::WriteAllText($riskPath, (@($runs[3]) | ConvertTo-Json -Depth 5), $utf8NoBom)
    $env:MOCK_GH_RUNS_JSON = $riskPath
    $rE1 = Invoke-Probe @('-GhExe', $mockGh, '-Now', $nowArg, '-Json', '-FailOnRisk')
    Assert 'D1 -FailOnRisk exits 1 when a run is flagged' ($rE1.Exit -eq 1 -and [int](($rE1.Out | ConvertFrom-Json).flagged_count) -eq 1) "exit=$($rE1.Exit) err=$($rE1.Err)"
    $cleanPath = Join-Path $work 'runs-clean.json'
    [System.IO.File]::WriteAllText($cleanPath, (@($runs[4]) | ConvertTo-Json -Depth 5), $utf8NoBom)
    $env:MOCK_GH_RUNS_JSON = $cleanPath
    $rE2 = Invoke-Probe @('-GhExe', $mockGh, '-Now', $nowArg, '-Json', '-FailOnRisk')
    Assert 'D2 -FailOnRisk exits 0 when no run is flagged (clean fixture)' (
        $rE2.Exit -eq 0 -and [int](($rE2.Out | ConvertFrom-Json).flagged_count) -eq 0) "exit=$($rE2.Exit) out=$($rE2.Out)"
    $env:MOCK_GH_RUNS_JSON = $runsPath

    # --- E. pure helper (dot-source, no gh) ---
    . $probe
    $mE = Measure-CiWaitRun -Run ([pscustomobject]@{
            databaseId = 42; status = 'completed'; conclusion = 'success'
            createdAt = '2026-01-01T00:00:00Z'; startedAt = '2026-01-01T00:06:00Z'; updatedAt = '2026-01-01T00:12:00Z'
        }) -Jobs @(
            [pscustomobject]@{ name = 'a'; created_at = '2026-01-01T00:06:00Z'; started_at = '2026-01-01T00:07:00Z'; completed_at = '2026-01-01T00:12:00Z' }
        ) -NowUtc ([datetime]::Parse('2026-01-01T00:00:00Z').ToUniversalTime()) -WarnQueueSec 300 -HeavyTimeoutSec 2700 -RiskMarginSec 300
    Assert 'E1 Measure-CiWaitRun: queue=360s longest=300s span=660s flags=slow_queue,queue_heavy' (
        [int]$mE.queue_sec -eq 360 -and [int]$mE.longest_job_sec -eq 300 -and [int]$mE.span_sec -eq 660 -and
        [int]$mE.headroom_pct -eq 24 -and (@($mE.flags) -join ',') -eq 'slow_queue,queue_heavy' -and
        [int]$mE.worst_job_queue_sec -eq 60) "queue=$($mE.queue_sec) longest=$($mE.longest_job_sec) flags=$(@($mE.flags) -join ',')"
}
finally {
    if ($null -eq $prevRunsJson) { Remove-Item Env:\MOCK_GH_RUNS_JSON -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_RUNS_JSON = $prevRunsJson }
    if ($null -eq $prevJobsDir) { Remove-Item Env:\MOCK_GH_JOBS_DIR -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_JOBS_DIR = $prevJobsDir }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
