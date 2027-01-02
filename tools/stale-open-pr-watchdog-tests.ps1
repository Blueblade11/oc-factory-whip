#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/stale-open-pr-watchdog.ps1 (T925 / #847).

.DESCRIPTION
    Builds fixture boards + a mock gh .cmd (MOCK_GH_PR_JSON env seam) under TEMP.
    No repo files are written, no live gh/network/model calls are made.

    Covers:
    - A. -Json report: Completed tasks with open PRs (task-id token in
         title/branch, issue number in title/body, string issue field), open PRs
         older than -Days, PRs BEHIND/DIRTY, open PR count
    - B. human report sections + read-only (tasks.json bytes unchanged)
    - C. missing gh -> fail-soft warning, exit 0
    - D. gh pr list failure -> warning with error, exit 0

    Run with either edition:
      pwsh -NoProfile -File tools/stale-open-pr-watchdog-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/stale-open-pr-watchdog-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$watchdog = Join-Path $scriptDir 'stale-open-pr-watchdog.ps1'
if (-not (Test-Path -LiteralPath $watchdog -PathType Leaf)) {
    Write-Error "stale-open-pr-watchdog.ps1 not found: $watchdog"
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

$work = Join-Path $env:TEMP ('stale-open-pr-watchdog-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-Watchdog {
    param([string[]]$WatchArgs)
    $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work "out-$n.txt"
    $errF = Join-Path $work "err-$n.txt"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdog) + $WatchArgs
    $proc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    return [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Get-FileSha {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path)))).Replace('-', '') }
    finally { $sha.Dispose() }
}

# --- fixture board ---
$tasksPath = Join-Path $work 'tasks.json'
$board = [ordered]@{
    version = 1
    project = 'watchdog-fixture'
    tasks   = @(
        [ordered]@{ id = 'T551'; title = 'stale completed task'; status = 'Completed'; issue = 734 },
        [ordered]@{ id = 'T999'; title = 'docs-only completed task'; status = 'Completed'; issue = 999 },
        [ordered]@{ id = 'T555'; title = 'still in flight'; status = 'InProgress'; issue = 555 },
        [ordered]@{ id = 'T010'; title = 'string-issue completed task'; status = 'Completed'; issue = '#1010' }
    )
}
[System.IO.File]::WriteAllText($tasksPath, ($board | ConvertTo-Json -Depth 8), $utf8NoBom)
$tasksHashBefore = Get-FileSha $tasksPath

# --- mock gh (read-only .cmd reading MOCK_GH_PR_JSON) ---
$mockGh = Join-Path $work 'mock-gh.cmd'
@'
@echo off
if "%1"=="--version" (
  echo gh version 9.9.9-mock
  exit /b 0
)
if "%1"=="pr" (
  type "%MOCK_GH_PR_JSON%"
  if errorlevel 1 exit /b 1
  exit /b 0
)
echo unexpected args 1>&2
exit /b 1
'@ | Set-Content -LiteralPath $mockGh -Encoding Ascii

$now = (Get-Date).ToUniversalTime()
$prJsonPath = Join-Path $work 'open-prs.json'
$openPrs = @(
    [ordered]@{
        number = 734; title = 'T551: guard fix'; body = ''; headRefName = 'fix/pr734'
        createdAt = $now.AddDays(-31).ToString('o'); mergeStateStatus = 'BEHIND'
    },
    [ordered]@{
        number = 999; title = 'docs update'; body = 'Refs #999'; headRefName = 'docs/no-task-id'
        createdAt = $now.AddDays(-2).ToString('o'); mergeStateStatus = 'CLEAN'
    },
    [ordered]@{
        number = 777; title = 'T555: stray work'; body = ''; headRefName = 'work/pr777'
        createdAt = $now.AddDays(-10).ToString('o'); mergeStateStatus = 'DIRTY'
    },
    [ordered]@{
        number = 888; title = 'recent clean PR'; body = ''; headRefName = 'feat/recent'
        createdAt = $now.AddDays(-1).ToString('o'); mergeStateStatus = 'CLEAN'
    },
    [ordered]@{
        number = 1010; title = 'Maintenance sweep'; body = 'Closes #1010'; headRefName = 'chore/sweep'
        createdAt = $now.AddDays(-0.5).ToString('o'); mergeStateStatus = 'CLEAN'
    }
)
[System.IO.File]::WriteAllText($prJsonPath, ($openPrs | ConvertTo-Json -Depth 5), $utf8NoBom)

$prevMockJson = $env:MOCK_GH_PR_JSON
$env:MOCK_GH_PR_JSON = $prJsonPath
try {
    # --- A. JSON report ---
    $rA = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', $mockGh, '-Days', '7', '-Json')
    $jA = $null
    try { $jA = $rA.Out | ConvertFrom-Json } catch { }
    Assert 'A1 -Json exits 0 and emits parseable JSON' ($rA.Exit -eq 0 -and $null -ne $jA) "exit=$($rA.Exit) err=$($rA.Err)"
    Assert 'A2 gh availability detected' ($jA -and $jA.ghAvailable -eq $true) "ghAvailable=$($jA.ghAvailable)"
    Assert 'A3 open PR count = 5' ($jA -and $jA.openPrCount -eq 5) "count=$($jA.openPrCount)"
    $cwo = @($jA.completedWithOpenPr)
    $cwoTasks = @($cwo | ForEach-Object { [string]$_.tasks }) | Sort-Object
    Assert 'A4 Completed-with-open-PR = PR734->T551, PR999->T999, PR1010->T010' (
        $cwo.Count -eq 3 -and ($cwoTasks -join ',') -eq 'T010,T551,T999') "tasks=$($cwoTasks -join ',')"
    $stale = @($jA.staleOpenPrs | ForEach-Object { [int]$_.pr } | Sort-Object)
    Assert 'A5 open PRs older than 7 days = 734, 777' (
        $stale.Count -eq 2 -and ($stale -join ',') -eq '734,777') "stale=$($stale -join ',')"
    $bd = @($jA.behindOrDirty | ForEach-Object { "$($_.pr):$($_.mergeStateStatus)" } | Sort-Object)
    Assert 'A6 BEHIND/DIRTY PRs = 734:BEHIND, 777:DIRTY' (
        $bd.Count -eq 2 -and ($bd -join ',') -eq '734:BEHIND,777:DIRTY') "bd=$($bd -join ',')"

    # --- B. human report + read-only ---
    $rB = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', $mockGh, '-Days', '7')
    $outB = [string]$rB.Out
    Assert 'B1 human report exits 0 and prints all three sections' (
        $rB.Exit -eq 0 -and
        $outB -match 'Completed tasks with open PRs \(3\)' -and
        $outB -match 'Open PRs older than 7 days \(2\)' -and
        $outB -match 'Open PRs BEHIND/DIRTY \(2\)') "exit=$($rB.Exit) out=$outB"
    Assert 'B2 human report names the stale PRs and tasks' (
        $outB -match 'PR #734' -and $outB -match 'PR #999' -and $outB -match 'T551' -and $outB -match 'BEHIND' -and $outB -match 'DIRTY')
    Assert 'B3 tasks.json unchanged (read-only)' ((Get-FileSha $tasksPath) -eq $tasksHashBefore)

    # --- C. missing gh -> fail-soft warning, exit 0 ---
    $rC = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', (Join-Path $work 'no-such-gh.exe'), '-Json')
    $jC = $null
    try { $jC = $rC.Out | ConvertFrom-Json } catch { }
    Assert 'C1 missing gh fails soft: exit 0, ghAvailable=false, no PRs' (
        $rC.Exit -eq 0 -and $jC -and $jC.ghAvailable -eq $false -and $jC.openPrCount -eq 0) "exit=$($rC.Exit) out=$($rC.Out)"
    $rC2 = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', (Join-Path $work 'no-such-gh.exe'))
    Assert 'C2 human report warns when gh unavailable' (
        $rC2.Exit -eq 0 -and [string]$rC2.Out -match 'WARNING: gh CLI unavailable') "exit=$($rC2.Exit) out=$($rC2.Out)"

    # --- D. gh pr list failure -> warning with error, exit 0 ---
    $env:MOCK_GH_PR_JSON = Join-Path $work 'missing-prs.json'
    $rD = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', $mockGh, '-Json')
    $jD = $null
    try { $jD = $rD.Out | ConvertFrom-Json } catch { }
    Assert 'D1 gh pr list failure fails soft: exit 0, ghAvailable=true, ghError set' (
        $rD.Exit -eq 0 -and $jD -and $jD.ghAvailable -eq $true -and $jD.ghError -and $jD.openPrCount -eq 0) "exit=$($rD.Exit) err=$($jD.ghError)"
    $rD2 = Invoke-Watchdog @('-TasksPath', $tasksPath, '-GhExe', $mockGh)
    Assert 'D2 human report warns when gh pr list failed' (
        $rD2.Exit -eq 0 -and [string]$rD2.Out -match 'WARNING: gh pr list failed') "exit=$($rD2.Exit) out=$($rD2.Out)"
}
finally {
    if ($null -eq $prevMockJson) { Remove-Item Env:\MOCK_GH_PR_JSON -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_PR_JSON = $prevMockJson }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
