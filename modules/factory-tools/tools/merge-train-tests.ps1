#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for merge-train.ps1 (T1146 / issue #1250).

.DESCRIPTION
    Builds throwaway git repositories plus a stateful mock gh.cmd under TEMP
    (env seam MOCK_GH_DIR). No network, no live gh, no real PR, no branch
    protection change.

    Covers:
      - T1  batch of 3 CLEAN exact-head selftest PRs pre-flighted through
            shadow-merge-queue.ps1 and merged in order via the PR merge API
      - T2  seeded conflict ejected by bisect-split; remaining PRs pre-flighted
            and merged (conflicting PR never merged)
      - T3  no merge without exact-head selftest success: failed / missing /
            wrong app / wrong head / pending, and a selftest flip right before
            the merge call
      - T4  state survives restart: merged + ejected persist, only remaining
            PRs merge; pending-merge crash record reconciled with GitHub
      - T5  exponential backoff waits instead of busy polling; wait timeout
      - T6  G7 approval-required paths skipped
      - T7  -DryRun selects/pre-flights without merging or writing state
      - T8  405 merge API failure logs raw body, exits 1, clears pending
      - T9  -Fetch refreshes refs: stale head skipped without fetch (T1155 /
            #1291), merged once the fetched refs resolve the head locally

    Run with PowerShell 7:
      pwsh -NoProfile -File tools/merge-train-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = setup error.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$target = Join-Path $scriptDir 'merge-train.ps1'
if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
    Write-Host ("merge-train.ps1 not found: {0}" -f $target)
    exit 2
}
$shadow = Join-Path $scriptDir 'shadow-merge-queue.ps1'
if (-not (Test-Path -LiteralPath $shadow -PathType Leaf)) {
    $alt1 = Join-Path $scriptDir '..\modules\factory-tools\tools\shadow-merge-queue.ps1'
    $alt2 = Join-Path $scriptDir '..\..\..\modules\factory-tools\tools\shadow-merge-queue.ps1'
    if (Test-Path -LiteralPath $alt1 -PathType Leaf) { $shadow = (Resolve-Path -LiteralPath $alt1).Path }
    elseif (Test-Path -LiteralPath $alt2 -PathType Leaf) { $shadow = (Resolve-Path -LiteralPath $alt2).Path }
    else { Write-Host ("shadow-merge-queue.ps1 not found near {0}" -f $scriptDir); exit 2 }
}
$hostExe = (Get-Process -Id $PID).Path
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host ("  PASS  {0}" -f $Name) }
    else {
        $script:Fail++
        Write-Host ("  FAIL  {0} {1}" -f $Name, $Detail) -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('merge-train-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# --- mock gh.cmd (stateful, hermetic; reads MOCK_GH_DIR fixtures) ---
$mockGh = Join-Path $work 'mock-gh.cmd'
$mockBody = @'
@echo off
setlocal enabledelayedexpansion
if "%MOCK_GH_DIR%"=="" (
  echo MOCK_GH_DIR not set 1>&2
  exit /b 2
)
>>"%MOCK_GH_DIR%\calls.log" echo %*
if "%1"=="pr" goto pr
if "%1"=="api" goto api
goto unexpected

:pr
if "%2"=="list" goto prlist
if "%2"=="diff" goto prdiff
goto unexpected

:prlist
set "N=0"
if exist "%MOCK_GH_DIR%\prlist.count" set /p N=<"%MOCK_GH_DIR%\prlist.count"
set /a N+=1
>"%MOCK_GH_DIR%\prlist.count" echo !N!
set "F=%MOCK_GH_DIR%\prlist.json"
if exist "%MOCK_GH_DIR%\prlist-seq\!N!.json" set "F=%MOCK_GH_DIR%\prlist-seq\!N!.json"
if not exist "!F!" (
  echo missing prlist fixture 1>&2
  exit /b 1
)
type "!F!"
exit /b 0

:prdiff
set "PN=%3"
if exist "%MOCK_GH_DIR%\files-!PN!.txt" (
  type "%MOCK_GH_DIR%\files-!PN!.txt"
  exit /b 0
)
exit /b 0

:api
if "%2"=="--include" goto apimerge
set "EP=%2"
set "EP=!EP:?per_page=100=!"
echo !EP! | findstr /i /c:"/check-runs" >nul
if not errorlevel 1 goto apichecks
echo !EP! | findstr /i /c:"/pulls/" >nul
if not errorlevel 1 goto apiprdetail
goto unexpected

:apichecks
for /f "tokens=5 delims=/" %%a in ("!EP!") do set "SHA=%%a"
set "CN=0"
if exist "%MOCK_GH_DIR%\checks-!SHA!.count" set /p CN=<"%MOCK_GH_DIR%\checks-!SHA!.count"
set /a CN+=1
>"%MOCK_GH_DIR%\checks-!SHA!.count" echo !CN!
set "CF=%MOCK_GH_DIR%\checks-!SHA!.json"
if exist "%MOCK_GH_DIR%\checks-seq-!SHA!\!CN!.json" set "CF=%MOCK_GH_DIR%\checks-seq-!SHA!\!CN!.json"
if exist "!CF!" goto emitchecks
echo {"total_count":0,"check_runs":[]}
exit /b 0

:emitchecks
type "!CF!"
exit /b 0

:apiprdetail
for /f "tokens=5 delims=/" %%a in ("!EP!") do set "PN=%%a"
if exist "%MOCK_GH_DIR%\prdetail-!PN!.json" (
  type "%MOCK_GH_DIR%\prdetail-!PN!.json"
  exit /b 0
)
echo {"number":!PN!,"state":"open","merged":false}
exit /b 0

:apimerge
set "ME=%5"
for /f "tokens=5 delims=/" %%a in ("!ME!") do set "PN=%%a"
set "ST=200"
if exist "%MOCK_GH_DIR%\merge-status-!PN!.txt" set /p ST=<"%MOCK_GH_DIR%\merge-status-!PN!.txt"
if exist "%MOCK_GH_DIR%\merge-status.txt" set /p ST=<"%MOCK_GH_DIR%\merge-status.txt"
echo HTTP/2.0 !ST! response
echo content-type: application/json
echo.
if exist "%MOCK_GH_DIR%\merge-body.json" (
  type "%MOCK_GH_DIR%\merge-body.json"
) else (
  echo {"merged":true,"message":"Pull Request successfully merged"}
)
if "!ST!"=="200" exit /b 0
exit /b 1

:unexpected
echo unexpected args: %* 1>&2
exit /b 1
'@
[System.IO.File]::WriteAllText($mockGh, ($mockBody -replace "`r?`n", "`r`n") + "`r`n", [System.Text.Encoding]::ASCII)

function Write-FixtureJson {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 10), $utf8NoBom)
}

function New-PrFixture {
    param([int]$Number, [string]$HeadSha, [string]$Branch, [string]$State = 'CLEAN', [bool]$Draft = $false)
    return [ordered]@{
        number = $Number
        title = ("PR #{0}" -f $Number)
        isDraft = $Draft
        headRefOid = $HeadSha
        headRefName = $Branch
        baseRefName = 'main'
        mergeStateStatus = $State
    }
}

function New-CheckRunFixture {
    param(
        [string]$HeadSha,
        [string]$Status = 'completed',
        [string]$Conclusion = 'success',
        [string]$Name = 'selftest',
        [int]$AppId = 15368
    )
    $cr = [ordered]@{
        name = $Name
        status = $Status
        head_sha = $HeadSha
        app = [ordered]@{ id = $AppId; slug = 'github-actions' }
    }
    if ($null -ne $Conclusion -and $Conclusion -ne '') { $cr['conclusion'] = $Conclusion }
    else { $cr['conclusion'] = $null }
    return $cr
}

function Set-Checks {
    param([string]$Dir, [string]$Sha, [object[]]$Runs)
    $payload = [ordered]@{ total_count = @($Runs).Count; check_runs = @($Runs) }
    Write-FixtureJson (Join-Path $Dir ("checks-{0}.json" -f $Sha)) $payload
}

function Set-Files {
    param([string]$Dir, [int]$Number, [string[]]$Files)
    [System.IO.File]::WriteAllText((Join-Path $Dir ("files-{0}.txt" -f $Number)), (($Files -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
}

function New-Scenario {
    param([string]$Name)
    $dir = Join-Path $work ('mock-' + $Name)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}
function Invoke-TestGit {
    param([string]$Repo, [string[]]$GitArgs, [switch]$AllowFail)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $Repo @GitArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    if ($code -ne 0 -and -not $AllowFail) {
        throw ("git {0} failed (exit {1}): {2}" -f ($GitArgs -join ' '), $code, $out)
    }
    return [pscustomobject]@{ Output = ([string]$out).Trim(); ExitCode = $code }
}

function New-TestRepo {
    param([string]$Name)
    $repo = Join-Path $work ('repo-' + $Name)
    New-Item -ItemType Directory -Force -Path $repo | Out-Null
    Invoke-TestGit $repo @('init', '-q', '-b', 'main') | Out-Null
    Invoke-TestGit $repo @('config', 'user.email', 'test@example.invalid') | Out-Null
    Invoke-TestGit $repo @('config', 'user.name', 'Test') | Out-Null
    Invoke-TestGit $repo @('config', 'commit.gpgsign', 'false') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $repo 'README.md'), "base`n", [System.Text.Encoding]::ASCII)
    [System.IO.File]::WriteAllText((Join-Path $repo 'shared.txt'), "base`n", [System.Text.Encoding]::ASCII)
    Invoke-TestGit $repo @('add', '-A') | Out-Null
    Invoke-TestGit $repo @('commit', '-q', '-m', 'base') | Out-Null
    $base = (Invoke-TestGit $repo @('rev-parse', 'HEAD')).Output
    Invoke-TestGit $repo @('update-ref', 'refs/remotes/origin/main', $base) | Out-Null
    return $repo
}

function Add-TestBranch {
    param([string]$Repo, [string]$Branch, [hashtable]$Files, [string]$From = 'main')
    Invoke-TestGit $Repo @('checkout', '-q', '-b', $Branch, $From) | Out-Null
    foreach ($rel in @($Files.Keys | Sort-Object)) {
        $full = Join-Path $Repo ($rel -replace '/', '\')
        $dir = Split-Path -Parent $full
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [System.IO.File]::WriteAllText($full, [string]$Files[$rel], [System.Text.Encoding]::ASCII)
    }
    Invoke-TestGit $Repo @('add', '-A') | Out-Null
    Invoke-TestGit $Repo @('commit', '-q', '-m', $Branch) | Out-Null
    $sha = (Invoke-TestGit $Repo @('rev-parse', 'HEAD')).Output
    Invoke-TestGit $Repo @('checkout', '-q', 'main') | Out-Null
    return $sha
}

function Get-Calls {
    param([string]$Dir)
    $p = Join-Path $Dir 'calls.log'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @() }
    return @(Get-Content -LiteralPath $p | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Get-MergeOrder {
    param([string]$Dir)
    $order = @()
    foreach ($c in @(Get-Calls -Dir $Dir)) {
        if ($c -match '/pulls/(\d+)/merge') { $order += [int]$Matches[1] }
    }
    return $order
}

function Invoke-Train {
    param([string]$RepoPath, [string]$MockDir, [string[]]$ExtraArgs)
    $allArgs = @(
        '-Repo', 'Blueblade11/oc-factory-whip',
        '-RepoPath', $RepoPath,
        '-StatePath', (Join-Path $MockDir 'state.json'),
        '-ShadowQueueScript', $shadow,
        '-GhExe', $mockGh
    )
    $hasWait = $false
    foreach ($a in @($ExtraArgs)) { if ($a -eq '-WaitTimeoutSeconds') { $hasWait = $true } }
    if (-not $hasWait) { $allArgs += @('-WaitTimeoutSeconds', '0') }
    $allArgs += @($ExtraArgs)
    $saved = $env:MOCK_GH_DIR
    $env:MOCK_GH_DIR = $MockDir
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $out = & $hostExe -NoProfile -File $target @allArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
        $sw.Stop()
    }
    finally { $env:MOCK_GH_DIR = $saved }
    return [pscustomobject]@{ Code = $code; Out = [string]$out; Elapsed = $sw.Elapsed.TotalSeconds }
}

function Read-State {
    param([string]$Dir)
    $p = Join-Path $Dir 'state.json'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json)
}

function Get-StateMergeNumbers {
    param($State)
    $nums = @()
    if ($null -eq $State) { return $nums }
    foreach ($m in @($State.merged)) { if ($null -ne $m) { $nums += [int]$m.number } }
    return $nums
}

function Get-StateEjectNumbers {
    param($State)
    $nums = @()
    if ($null -eq $State) { return $nums }
    foreach ($e in @($State.ejected)) { if ($null -ne $e) { $nums += [int]$e.number } }
    return $nums
}

# ========================================================================
Write-Host 'T1. batch of 3 pre-flighted and merged in order'
$repo1 = New-TestRepo 't1'
$h1 = Add-TestBranch $repo1 'pr1' @{ 'shared.txt' = "pr1`n" }
$h2 = Add-TestBranch $repo1 'pr2' @{ 'pr2.txt' = "pr2`n" }
$h3 = Add-TestBranch $repo1 'pr3' @{ 'pr3.txt' = "pr3`n" }
$m1 = New-Scenario 't1'
Write-FixtureJson (Join-Path $m1 'prlist.json') @(
    (New-PrFixture 1 $h1 'pr1'), (New-PrFixture 2 $h2 'pr2'), (New-PrFixture 3 $h3 'pr3')
)
Set-Checks $m1 $h1 @(New-CheckRunFixture -HeadSha $h1)
Set-Checks $m1 $h2 @(New-CheckRunFixture -HeadSha $h2)
Set-Checks $m1 $h3 @(New-CheckRunFixture -HeadSha $h3)
Set-Files $m1 1 @('docs/a.md')
Set-Files $m1 2 @('docs/b.md')
Set-Files $m1 3 @('docs/c.md')
$r1 = Invoke-Train -RepoPath $repo1 -MockDir $m1 -ExtraArgs @('-MaxBatch', '3', '-MaxMerges', '3', '-Once')
$order1 = @(Get-MergeOrder -Dir $m1)
Assert 'T1 exit 0' ($r1.Code -eq 0) ("exit={0} out={1}" -f $r1.Code, $r1.Out)
Assert 'T1 PRs merged in order 1,2,3' (($order1 -join ',') -eq '1,2,3') ("order={0} out={1}" -f ($order1 -join ','), $r1.Out)
Assert 'T1 pre-flight ran over all 3 branches' ($r1.Out -match 'PREFLIGHT: batch=\[#1,#2,#3\] recommendation=merge') $r1.Out
Assert 'T1 batch logged' ($r1.Out -match 'BATCH 1: pre-flighted \[#1,#2,#3\]') $r1.Out
$st1 = Read-State -Dir $m1
Assert 'T1 state has 3 merged and no pending' ((@(Get-StateMergeNumbers $st1) -join ',') -eq '1,2,3' -and $null -eq $st1.pending) ($st1 | ConvertTo-Json -Depth 5)

# ========================================================================
Write-Host 'T2. seeded conflict ejected by bisect-split'
$repo2 = New-TestRepo 't2'
$c1 = Add-TestBranch $repo2 'pr1' @{ 'shared.txt' = "alpha`n" }
$c2 = Add-TestBranch $repo2 'pr2' @{ 'shared.txt' = "beta`n" }
$c3 = Add-TestBranch $repo2 'pr3' @{ 'pr3.txt' = "pr3`n" }
$m2 = New-Scenario 't2'
Write-FixtureJson (Join-Path $m2 'prlist.json') @(
    (New-PrFixture 1 $c1 'pr1'), (New-PrFixture 2 $c2 'pr2'), (New-PrFixture 3 $c3 'pr3')
)
Set-Checks $m2 $c1 @(New-CheckRunFixture -HeadSha $c1)
Set-Checks $m2 $c2 @(New-CheckRunFixture -HeadSha $c2)
Set-Checks $m2 $c3 @(New-CheckRunFixture -HeadSha $c3)
Set-Files $m2 1 @('docs/a.md'); Set-Files $m2 2 @('docs/b.md'); Set-Files $m2 3 @('docs/c.md')
$r2 = Invoke-Train -RepoPath $repo2 -MockDir $m2 -ExtraArgs @('-MaxBatch', '3', '-Once')
$order2 = @(Get-MergeOrder -Dir $m2)
Assert 'T2 exit 0' ($r2.Code -eq 0) ("exit={0} out={1}" -f $r2.Code, $r2.Out)
Assert 'T2 conflicting PR #2 never merged' (-not ($order2 -contains 2)) ("order={0}" -f ($order2 -join ','))
Assert 'T2 remaining PRs merged in order 1,3' (($order2 -join ',') -eq '1,3') ("order={0} out={1}" -f ($order2 -join ','), $r2.Out)
Assert 'T2 bisect prefix [#1] passed' ($r2.Out -match 'BISECT: prefix=\[#1\] result=pass') $r2.Out
Assert 'T2 bisect prefix [#1,#2] failed' ($r2.Out -match 'BISECT: prefix=\[#1,#2\] result=fail') $r2.Out
Assert 'T2 bad PR ejected' ($r2.Out -match 'EJECT: PR #2 ') $r2.Out
$st2 = Read-State -Dir $m2
Assert 'T2 state ejected #2 with conflict reason' ((@(Get-StateEjectNumbers $st2) -join ',') -eq '2' -and [string]$st2.ejected[0].reason -match 'conflict') ($st2 | ConvertTo-Json -Depth 5)
# ========================================================================
Write-Host 'T3. no merge without exact-head selftest success'
$repo3 = New-TestRepo 't3'
$s1 = Add-TestBranch $repo3 'pr1' @{ 'pr1.txt' = "pr1`n" }

function New-T3Scenario {
    param([string]$Name)
    $d = New-Scenario $Name
    Write-FixtureJson (Join-Path $d 'prlist.json') @((New-PrFixture 1 $s1 'pr1'))
    Set-Files $d 1 @('docs/a.md')
    return $d
}

$m3a = New-T3Scenario 't3a'
Set-Checks $m3a $s1 @(New-CheckRunFixture -HeadSha $s1 -Conclusion 'failure')
$r3a = Invoke-Train -RepoPath $repo3 -MockDir $m3a -ExtraArgs @('-Once')
Assert 'T3a failed selftest -> exit 0, no merge' ($r3a.Code -eq 0 -and @(Get-MergeOrder -Dir $m3a).Count -eq 0) ("exit={0} out={1}" -f $r3a.Code, $r3a.Out)
Assert 'T3a logged failed verdict' ($r3a.Out -match 'verdict=failed') $r3a.Out

$m3b = New-T3Scenario 't3b'
Set-Checks $m3b $s1 @(New-CheckRunFixture -HeadSha $s1 -AppId 999)
$r3b = Invoke-Train -RepoPath $repo3 -MockDir $m3b -ExtraArgs @('-Once')
Assert 'T3b wrong app id -> no merge' ($r3b.Code -eq 0 -and @(Get-MergeOrder -Dir $m3b).Count -eq 0) ("exit={0} out={1}" -f $r3b.Code, $r3b.Out)

$m3c = New-T3Scenario 't3c'
Set-Checks $m3c $s1 @(New-CheckRunFixture -HeadSha ('0' * 40))
$r3c = Invoke-Train -RepoPath $repo3 -MockDir $m3c -ExtraArgs @('-Once')
Assert 'T3c wrong head_sha -> no merge' ($r3c.Code -eq 0 -and @(Get-MergeOrder -Dir $m3c).Count -eq 0) ("exit={0} out={1}" -f $r3c.Code, $r3c.Out)

$m3d = New-T3Scenario 't3d'
Set-Checks $m3d $s1 @(New-CheckRunFixture -HeadSha $s1 -Status 'in_progress' -Conclusion '')
$r3d = Invoke-Train -RepoPath $repo3 -MockDir $m3d -ExtraArgs @('-Once')
Assert 'T3d pending selftest with no wait -> no merge' ($r3d.Code -eq 0 -and @(Get-MergeOrder -Dir $m3d).Count -eq 0) ("exit={0} out={1}" -f $r3d.Code, $r3d.Out)

# selftest flips to failure between selection and the immediate pre-merge recheck
$m3e = New-T3Scenario 't3e'
Set-Checks $m3e $s1 @(New-CheckRunFixture -HeadSha $s1)
Write-FixtureJson (Join-Path $m3e ("checks-seq-{0}\1.json" -f $s1)) ([ordered]@{ total_count = 1; check_runs = @((New-CheckRunFixture -HeadSha $s1)) })
Write-FixtureJson (Join-Path $m3e ("checks-seq-{0}\2.json" -f $s1)) ([ordered]@{ total_count = 1; check_runs = @((New-CheckRunFixture -HeadSha $s1 -Conclusion 'failure')) })
$r3e = Invoke-Train -RepoPath $repo3 -MockDir $m3e -ExtraArgs @('-Once')
Assert 'T3e selftest flip before merge -> no merge' ($r3e.Code -eq 0 -and @(Get-MergeOrder -Dir $m3e).Count -eq 0) ("exit={0} out={1}" -f $r3e.Code, $r3e.Out)
Assert 'T3e logged MERGE-SKIP blocked with selftest verdict' ($r3e.Out -match 'MERGE-SKIP: PR #1 status=blocked reason=selftest verdict=failed') $r3e.Out

# ========================================================================
Write-Host 'T4. state survives restart + pending crash reconciliation'
$repo4 = New-TestRepo 't4'
$t1 = Add-TestBranch $repo4 'pr1' @{ 'shared.txt' = "alpha`n" }
$t2 = Add-TestBranch $repo4 'pr2' @{ 'shared.txt' = "beta`n" }
$t3 = Add-TestBranch $repo4 'pr3' @{ 'pr3.txt' = "pr3`n" }
$m4 = New-Scenario 't4'
Write-FixtureJson (Join-Path $m4 'prlist.json') @(
    (New-PrFixture 1 $t1 'pr1'), (New-PrFixture 2 $t2 'pr2'), (New-PrFixture 3 $t3 'pr3')
)
Set-Checks $m4 $t1 @(New-CheckRunFixture -HeadSha $t1)
Set-Checks $m4 $t2 @(New-CheckRunFixture -HeadSha $t2)
Set-Checks $m4 $t3 @(New-CheckRunFixture -HeadSha $t3)
Set-Files $m4 1 @('docs/a.md'); Set-Files $m4 2 @('docs/b.md'); Set-Files $m4 3 @('docs/c.md')
$r4a = Invoke-Train -RepoPath $repo4 -MockDir $m4 -ExtraArgs @('-MaxBatch', '3', '-MaxMerges', '1', '-Once')
Assert 'T4 run1 exit 0 and merged #1 only' ($r4a.Code -eq 0 -and ((@(Get-MergeOrder -Dir $m4) -join ',') -eq '1')) ("exit={0} order={1} out={2}" -f $r4a.Code, ((Get-MergeOrder -Dir $m4) -join ','), $r4a.Out)
$st4a = Read-State -Dir $m4
Assert 'T4 run1 state merged=[1] ejected=[2]' (((@(Get-StateMergeNumbers $st4a) -join ',') -eq '1') -and ((@(Get-StateEjectNumbers $st4a) -join ',') -eq '2')) ($st4a | ConvertTo-Json -Depth 5)

$r4b = Invoke-Train -RepoPath $repo4 -MockDir $m4 -ExtraArgs @('-MaxBatch', '3', '-Once')
$order4 = @(Get-MergeOrder -Dir $m4)
Assert 'T4 run2 exit 0 and merged only #3 after restart' ($r4b.Code -eq 0 -and (($order4 -join ',') -eq '1,3')) ("exit={0} order={1} out={2}" -f $r4b.Code, ($order4 -join ','), $r4b.Out)
Assert 'T4 run2 skipped already-merged #1 and ejected #2' ($r4b.Out -match 'skip PR #1: already merged' -and $r4b.Out -match 'skip PR #2: ejected by pre-flight') $r4b.Out
$st4b = Read-State -Dir $m4
Assert 'T4 state accumulated merged=[1,3] ejected=[2]' (((@(Get-StateMergeNumbers $st4b) -join ',') -eq '1,3') -and ((@(Get-StateEjectNumbers $st4b) -join ',') -eq '2')) ($st4b | ConvertTo-Json -Depth 5)

# crash mid-merge: pending record written before merge call is reconciled on restart
$m4c = New-Scenario 't4c'
$st4c = [ordered]@{
    schema = 1; repo = 'Blueblade11/oc-factory-whip'; base_branch = 'main'; updated_at = '2026-01-01T00:00:00Z'
    merged = @(); ejected = @()
    pending = [ordered]@{ number = 2; head = $t2; branch = 'pr2'; phase = 'merging'; started_at = '2026-01-01T00:00:00Z' }
}
Write-FixtureJson (Join-Path $m4c 'state.json') $st4c
Write-FixtureJson (Join-Path $m4c 'prdetail-2.json') ([ordered]@{ number = 2; state = 'closed'; merged = $true; merge_commit_sha = ('a' * 40) })
Write-FixtureJson (Join-Path $m4c 'prlist.json') @((New-PrFixture 1 $t1 'pr1'))
Set-Checks $m4c $t1 @(New-CheckRunFixture -HeadSha $t1)
Set-Files $m4c 1 @('docs/a.md')
$r4c = Invoke-Train -RepoPath $repo4 -MockDir $m4c -ExtraArgs @('-Once')
$st4cAfter = Read-State -Dir $m4c
Assert 'T4c pending reconcile exit 0 and recorded merged #2' ($r4c.Code -eq 0 -and $r4c.Out -match 'RECOVER: pending merge PR #2' -and $r4c.Out -match 'RECOVER: PR #2 was already merged') ("exit={0} out={1}" -f $r4c.Code, $r4c.Out)
Assert 'T4c pending cleared and #2 not re-merged' ($null -eq $st4cAfter.pending -and -not (@(Get-MergeOrder -Dir $m4c) -contains 2)) ($st4cAfter | ConvertTo-Json -Depth 5)
# ========================================================================
Write-Host 'T5. exponential backoff waits instead of busy polling'
$repo5 = New-TestRepo 't5'
$w1 = Add-TestBranch $repo5 'pr1' @{ 'pr1.txt' = "pr1`n" }
$m5 = New-Scenario 't5'
Write-FixtureJson (Join-Path $m5 'prlist-seq\1.json') @((New-PrFixture 1 $w1 'pr1' 'BEHIND'))
Write-FixtureJson (Join-Path $m5 'prlist-seq\2.json') @((New-PrFixture 1 $w1 'pr1' 'BEHIND'))
Write-FixtureJson (Join-Path $m5 'prlist.json') @((New-PrFixture 1 $w1 'pr1' 'CLEAN'))
Set-Checks $m5 $w1 @(New-CheckRunFixture -HeadSha $w1)
Set-Files $m5 1 @('docs/a.md')
$r5 = Invoke-Train -RepoPath $repo5 -MockDir $m5 -ExtraArgs @('-MaxMerges', '1', '-PollInitialSeconds', '0.05', '-PollMaxSeconds', '0.12', '-WaitTimeoutSeconds', '5')
Assert 'T5 exit 0 and merged #1 after transient wait' ($r5.Code -eq 0 -and ((@(Get-MergeOrder -Dir $m5) -join ',') -eq '1')) ("exit={0} out={1}" -f $r5.Code, $r5.Out)
Assert 'T5 logged backoff waits' ($r5.Out -match 'WAIT: no ready candidate' -and $r5.Out -match 'backoff sleep=0\.05' -and $r5.Out -match 'backoff sleep=0\.1') $r5.Out
Assert 'T5 waited with backoff (elapsed >= 0.13s)' ($r5.Elapsed -ge 0.13) ("elapsed={0}" -f $r5.Elapsed)

$m5b = New-Scenario 't5b'
Write-FixtureJson (Join-Path $m5b 'prlist.json') @((New-PrFixture 1 $w1 'pr1' 'BEHIND'))
Set-Checks $m5b $w1 @(New-CheckRunFixture -HeadSha $w1)
Set-Files $m5b 1 @('docs/a.md')
$r5b = Invoke-Train -RepoPath $repo5 -MockDir $m5b -ExtraArgs @('-MaxMerges', '1', '-PollInitialSeconds', '0.05', '-PollMaxSeconds', '0.05', '-WaitTimeoutSeconds', '0.15')
Assert 'T5b wait timeout exits 0 without merge' ($r5b.Code -eq 0 -and @(Get-MergeOrder -Dir $m5b).Count -eq 0) ("exit={0} out={1}" -f $r5b.Code, $r5b.Out)
Assert 'T5b logged WAIT-TIMEOUT' ($r5b.Out -match 'WAIT-TIMEOUT') $r5b.Out

# ========================================================================
Write-Host 'T6. G7 approval-required paths skipped'
$repo6 = New-TestRepo 't6'
$g1 = Add-TestBranch $repo6 'pr1' @{ '.github/workflows/x.yml' = "name: x`n" }
$g2 = Add-TestBranch $repo6 'pr2' @{ 'docs/x.md' = "docs`n" }
$m6 = New-Scenario 't6'
Write-FixtureJson (Join-Path $m6 'prlist.json') @((New-PrFixture 1 $g1 'pr1'), (New-PrFixture 2 $g2 'pr2'))
Set-Checks $m6 $g1 @(New-CheckRunFixture -HeadSha $g1)
Set-Checks $m6 $g2 @(New-CheckRunFixture -HeadSha $g2)
Set-Files $m6 1 @('.github/workflows/x.yml')
Set-Files $m6 2 @('docs/x.md')
$r6 = Invoke-Train -RepoPath $repo6 -MockDir $m6 -ExtraArgs @('-Once')
Assert 'T6 exit 0 and merged only non-G7 PR #2' ($r6.Code -eq 0 -and ((@(Get-MergeOrder -Dir $m6) -join ',') -eq '2')) ("exit={0} out={1}" -f $r6.Code, $r6.Out)
Assert 'T6 logged G7 skip for #1' ($r6.Out -match 'skip PR #1: G7 approval-required path') $r6.Out

# ========================================================================
Write-Host 'T7. -DryRun selects/pre-flights without merging or state write'
$repo7 = New-TestRepo 't7'
$d1 = Add-TestBranch $repo7 'pr1' @{ 'pr1.txt' = "pr1`n" }
$m7 = New-Scenario 't7'
Write-FixtureJson (Join-Path $m7 'prlist.json') @((New-PrFixture 1 $d1 'pr1'))
Set-Checks $m7 $d1 @(New-CheckRunFixture -HeadSha $d1)
Set-Files $m7 1 @('docs/a.md')
$r7 = Invoke-Train -RepoPath $repo7 -MockDir $m7 -ExtraArgs @('-DryRun', '-Once')
Assert 'T7 dry-run exit 0, no merge, no state file' ($r7.Code -eq 0 -and @(Get-MergeOrder -Dir $m7).Count -eq 0 -and $null -eq (Read-State -Dir $m7)) ("exit={0} out={1}" -f $r7.Code, $r7.Out)
Assert 'T7 dry-run pre-flighted and logged plan' ($r7.Out -match 'PREFLIGHT: batch=\[#1\] recommendation=merge' -and $r7.Out -match 'DRY-RUN: would merge batch \[#1\]') $r7.Out

# ========================================================================
Write-Host 'T8. 405 merge API failure fails closed and clears pending'
$repo8 = New-TestRepo 't8'
$f1 = Add-TestBranch $repo8 'pr1' @{ 'pr1.txt' = "pr1`n" }
$m8 = New-Scenario 't8'
Write-FixtureJson (Join-Path $m8 'prlist.json') @((New-PrFixture 1 $f1 'pr1'))
Set-Checks $m8 $f1 @(New-CheckRunFixture -HeadSha $f1)
Set-Files $m8 1 @('docs/a.md')
[System.IO.File]::WriteAllText((Join-Path $m8 'merge-status-1.txt'), '405', [System.Text.Encoding]::ASCII)
Write-FixtureJson (Join-Path $m8 'merge-body.json') ([ordered]@{ message = 'Base branch was modified. Review and try the merge again.' })
$r8 = Invoke-Train -RepoPath $repo8 -MockDir $m8 -ExtraArgs @('-MaxMerges', '1', '-Once')
$st8 = Read-State -Dir $m8
Assert 'T8 merge failure exit 1' ($r8.Code -eq 1) ("exit={0} out={1}" -f $r8.Code, $r8.Out)
Assert 'T8 logged MERGE-FAILED with http 405 and raw body' ($r8.Out -match 'MERGE-FAILED: PR #1 http=405' -and $r8.Out -match 'Base branch was modified') $r8.Out
Assert 'T8 state pending cleared and nothing merged' ($null -ne $st8 -and $null -eq $st8.pending -and @(Get-StateMergeNumbers $st8).Count -eq 0) ($st8 | ConvertTo-Json -Depth 5)

# ========================================================================
Write-Host 'T9. -Fetch refreshes refs so stale heads merge (T1155 / #1291)'
$origin9 = Join-Path $work 'origin-t9.git'
New-Item -ItemType Directory -Force -Path $origin9 | Out-Null
Invoke-TestGit $origin9 @('init', '-q', '--bare', '-b', 'main') | Out-Null
$repo9 = New-TestRepo 't9'
Invoke-TestGit $repo9 @('remote', 'add', 'origin', $origin9) | Out-Null
Invoke-TestGit $repo9 @('push', '-q', 'origin', 'main') | Out-Null
# A second machine pushes a PR branch head that $repo9 has never fetched:
# the head object is absent locally until a fetch brings it in.
$dev9 = Join-Path $work 'repo-t9-dev'
Invoke-TestGit $work @('clone', '-q', $origin9, $dev9) | Out-Null
Invoke-TestGit $dev9 @('config', 'user.email', 'test@example.invalid') | Out-Null
Invoke-TestGit $dev9 @('config', 'user.name', 'Test') | Out-Null
Invoke-TestGit $dev9 @('config', 'commit.gpgsign', 'false') | Out-Null
Invoke-TestGit $dev9 @('checkout', '-q', '-b', 'pr1', 'main') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $dev9 'pr1.txt'), "pr1`n", [System.Text.Encoding]::ASCII)
Invoke-TestGit $dev9 @('add', '-A') | Out-Null
Invoke-TestGit $dev9 @('commit', '-q', '-m', 'pr1') | Out-Null
$h9 = (Invoke-TestGit $dev9 @('rev-parse', 'HEAD')).Output
Invoke-TestGit $dev9 @('push', '-q', 'origin', 'pr1') | Out-Null
$m9 = New-Scenario 't9'
Write-FixtureJson (Join-Path $m9 'prlist.json') @((New-PrFixture 1 $h9 'pr1'))
Set-Checks $m9 $h9 @(New-CheckRunFixture -HeadSha $h9)
Set-Files $m9 1 @('docs/a.md')

# Stale refs (no -Fetch): head object missing -> candidate skipped, nothing merged.
$r9a = Invoke-Train -RepoPath $repo9 -MockDir $m9 -ExtraArgs @('-Once')
Assert 'T9 stale refs skip head, no merge' ($r9a.Code -eq 0 -and @(Get-MergeOrder -Dir $m9).Count -eq 0 -and $r9a.Out -match 'not present in local repo') ("exit={0} out={1}" -f $r9a.Code, $r9a.Out)

# With -Fetch: refs refresh, the head resolves locally, and the PR merges.
$r9b = Invoke-Train -RepoPath $repo9 -MockDir $m9 -ExtraArgs @('-Fetch', '-Once')
$order9 = @(Get-MergeOrder -Dir $m9)
Assert 'T9 -Fetch logs the ref refresh' ($r9b.Out -match 'FETCH: refreshing refs') $r9b.Out
Assert 'T9 -Fetch merges the previously stale PR' ($r9b.Code -eq 0 -and ($order9 -join ',') -eq '1') ("exit={0} order={1} out={2}" -f $r9b.Code, ($order9 -join ','), $r9b.Out)
$st9 = Read-State -Dir $m9
Assert 'T9 state merged=[1]' ((@(Get-StateMergeNumbers $st9) -join ',') -eq '1') ($st9 | ConvertTo-Json -Depth 5)

# ========================================================================
Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -eq 0) {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    exit 0
}
Write-Host ("test temp dir kept: {0}" -f $work)
exit 1
