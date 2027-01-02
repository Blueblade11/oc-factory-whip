#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/merge-serialize.ps1 (T1186).

.DESCRIPTION
    Builds fixture directories plus a stateful mock gh.cmd under TEMP (env seam
    MOCK_GH_DIR). No network, no live gh, no repo writes.

    Covers:
      - S1  one CLEAN PR with exact-head selftest success is merged; MaxMerges
            caps the run; BEHIND is never merged; no update-branch without flag;
            open PRs are re-read after the merge
      - S2  never merges without exact-head selftest completed/success from app
            15368 (failure, wrong app, wrong head_sha, in_progress, read error)
      - S3  -AllowUpdateBranch updates at most ONE BEHIND PR with
            expected_head_sha pinned to its head, after the post-merge re-read,
            then stops the run
      - S4  405 and 422 on merge log the raw body and stop the run
      - S5  consecutive CLEAN PRs merge serially (one per pass) with a PR re-read
            between merges; bases are never batch-updated
      - S6  -DryRun performs no merge/update API writes
      - S7  -Once performs a single pass (at most one merge)

    Run with either edition:
      pwsh -NoProfile -File tools/merge-serialize-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/merge-serialize-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = setup error.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$target = Join-Path $scriptDir 'merge-serialize.ps1'
if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
    Write-Error "merge-serialize.ps1 not found: $target"
    exit 2
}
$hostExe = (Get-Process -Id $PID).Path
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('merge-serialize-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
if "%1"=="pr" goto prlist
if "%1"=="api" goto api
goto unexpected

:prlist
if not "%2"=="list" goto unexpected
if exist "%MOCK_GH_DIR%\prlist-fail.flag" exit /b 1
if exist "%MOCK_GH_DIR%\prlist-first.json" (
  if not exist "%MOCK_GH_DIR%\prlist-seen.flag" (
    echo seen>"%MOCK_GH_DIR%\prlist-seen.flag"
    type "%MOCK_GH_DIR%\prlist-first.json"
    exit /b 0
  )
)
type "%MOCK_GH_DIR%\prlist.json"
exit /b %errorlevel%

:api
if "%2"=="" goto unexpected
echo %2 | findstr /i /c:"/check-runs" >nul
if not errorlevel 1 goto checks
if /i not "%4"=="PUT" goto unexpected
echo %5 | findstr /i /c:"/merge" >nul
if not errorlevel 1 goto merge
echo %5 | findstr /i /c:"/update-branch" >nul
if not errorlevel 1 goto update
goto unexpected

:checks
set "EP=%2"
for /f "tokens=5 delims=/" %%S in ("!EP!") do set "CSHA=%%S"
if exist "%MOCK_GH_DIR%\checks-fail.flag" exit /b 1
if not exist "%MOCK_GH_DIR%\checks-!CSHA!.json" (
  echo checks fixture missing for !CSHA! 1>&2
  exit /b 1
)
type "%MOCK_GH_DIR%\checks-!CSHA!.json"
exit /b %errorlevel%

:merge
set "ST=%MOCK_GH_MERGE_STATUS%"
if "%ST%"=="" set "ST=200"
echo HTTP/2.0 %ST% response
echo content-type: application/json
echo.
if exist "%MOCK_GH_DIR%\merge-body.json" (
  type "%MOCK_GH_DIR%\merge-body.json"
) else (
  echo {"merged":true,"message":"Pull Request successfully merged"}
)
if "%ST%"=="200" exit /b 0
exit /b 1

:update
set "UST=%MOCK_GH_UPDATE_STATUS%"
if "%UST%"=="" set "UST=200"
echo HTTP/2.0 %UST% response
echo content-type: application/json
echo.
if exist "%MOCK_GH_DIR%\update-body.json" (
  type "%MOCK_GH_DIR%\update-body.json"
) else (
  echo {"message":"Updating pull request branch."}
)
if "%UST%"=="200" exit /b 0
exit /b 1

:unexpected
echo unexpected args: %* 1>&2
exit /b 1
'@
[System.IO.File]::WriteAllText($mockGh, ($mockBody -replace "`r?`n", "`r`n") + "`r`n", [System.Text.Encoding]::ASCII)

function Write-FixtureJson {
    param([string]$Path, $Object)
    [System.IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 10), $utf8NoBom)
}

function New-PrFixture {
    param([int]$Number, [string]$HeadSha, [string]$State = 'CLEAN', [bool]$Draft = $false)
    return [ordered]@{
        number = $Number
        title = ("PR #{0}" -f $Number)
        isDraft = $Draft
        headRefOid = $HeadSha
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

function Set-ChecksFixture {
    param([string]$Dir, [string]$Sha, [object[]]$Runs)
    $payload = [ordered]@{ total_count = @($Runs).Count; check_runs = @($Runs) }
    Write-FixtureJson (Join-Path $Dir ("checks-{0}.json" -f $Sha)) $payload
}

function New-Scenario {
    param([string]$Name)
    $dir = Join-Path $work ('scenario-' + $Name)
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $env:MOCK_GH_DIR = $dir
    Remove-Item Env:\MOCK_GH_MERGE_STATUS -ErrorAction SilentlyContinue
    Remove-Item Env:\MOCK_GH_UPDATE_STATUS -ErrorAction SilentlyContinue
    return $dir
}

function Invoke-MergeSerialize {
    param([string[]]$ExtraArgs)
    $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work ("out-{0}.txt" -f $n)
    $errF = Join-Path $work ("err-{0}.txt" -f $n)
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $target, '-Repo', 'Blueblade11/oc-factory-whip', '-GhExe', $mockGh) + $ExtraArgs
    $proc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    return [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path -LiteralPath $outF) { [string](Get-Content -LiteralPath $outF -Raw) } else { '' })
        Err  = $(if (Test-Path -LiteralPath $errF) { [string](Get-Content -LiteralPath $errF -Raw) } else { '' })
    }
}

function Get-Calls {
    param([string]$Dir)
    $log = Join-Path $Dir 'calls.log'
    if (-not (Test-Path -LiteralPath $log)) { return @() }
    return @(Get-Content -LiteralPath $log | ForEach-Object { [string]$_ })
}

function Get-CallIndexes {
    param([string[]]$Calls, [string]$Pattern)
    $idx = @()
    for ($i = 0; $i -lt @($Calls).Count; $i++) {
        if ($Calls[$i] -match $Pattern) { $idx += $i }
    }
    return $idx
}

$prevDir = $env:MOCK_GH_DIR
$prevMergeStatus = $env:MOCK_GH_MERGE_STATUS
$prevUpdateStatus = $env:MOCK_GH_UPDATE_STATUS
try {
    # =====================================================================
    # S1: merge one CLEAN exact-head selftest-success PR; MaxMerges=1;
    #     BEHIND never merged; no update without -AllowUpdateBranch;
    #     re-read after merge
    # =====================================================================
    Write-Host 'S1: serialized merge, MaxMerges cap, BEHIND skipped, post-merge re-read'
    $d1 = New-Scenario 's1'
    Set-ChecksFixture $d1 'sha10' @(New-CheckRunFixture -HeadSha 'sha10')
    Set-ChecksFixture $d1 'sha12' @(New-CheckRunFixture -HeadSha 'sha12')
    Set-ChecksFixture $d1 'sha13' @(New-CheckRunFixture -HeadSha 'sha13')
    Write-FixtureJson (Join-Path $d1 'prlist-first.json') @(
        (New-PrFixture 10 'sha10' 'CLEAN'),
        (New-PrFixture 12 'sha12' 'BEHIND'),
        (New-PrFixture 13 'sha13' 'CLEAN')
    )
    Write-FixtureJson (Join-Path $d1 'prlist.json') @(
        (New-PrFixture 12 'sha12' 'BEHIND'),
        (New-PrFixture 13 'sha13' 'CLEAN')
    )
    $r1 = Invoke-MergeSerialize @('-MaxMerges', '1')
    $c1 = Get-Calls $d1
    $m1 = @(Get-CallIndexes $c1 '/merge ')
    $l1 = @(Get-CallIndexes $c1 '^pr list ')
    $u1 = @(Get-CallIndexes $c1 '/update-branch')
    Assert 'S1.1 exit 0' ($r1.Exit -eq 0) ("exit=$($r1.Exit) out=$($r1.Out) err=$($r1.Err)")
    Assert 'S1.2 exactly one merge call, for PR #10' ($m1.Count -eq 1 -and $c1[$m1[0]] -match '/pulls/10/merge') ("calls=$($c1 -join ' | ')")
    Assert 'S1.3 merge uses PUT merge_method=merge and never --admin' (
        ($m1.Count -eq 1) -and ($c1[$m1[0]] -match '--method PUT') -and ($c1[$m1[0]] -match 'merge_method=merge') -and
        -not (@($c1 | Where-Object { $_ -match '--admin' }).Count -gt 0)) ("merge=$($c1[$m1[0]])")
    Assert 'S1.4 BEHIND PR #12 and second CLEAN PR #13 never merged (MaxMerges=1)' (
        -not (@($c1 | Where-Object { $_ -match '/pulls/(12|13)/merge' }).Count -gt 0))
    Assert 'S1.5 no update-branch without -AllowUpdateBranch' ($u1.Count -eq 0) ("updateCalls=$($u1.Count)")
    Assert 'S1.6 open PRs re-read after merge (list -> merge -> list)' (
        $l1.Count -ge 2 -and $m1.Count -eq 1 -and $l1[0] -lt $m1[0] -and $l1[1] -gt $m1[0]) ("listIdx=$($l1 -join ',') mergeIdx=$($m1 -join ',')")
    Assert 'S1.7 output reports post-merge re-read' ($r1.Out -match 'RE-READ: open PRs after PR #10 merge')

    # =====================================================================
    # S2: never merges without exact-head selftest completed/success app 15368
    # =====================================================================
    Write-Host 'S2: selftest gate (failure, wrong app, wrong head, in_progress, read error; BEHIND)'
    $d2 = New-Scenario 's2'
    Set-ChecksFixture $d2 'sha20' @(New-CheckRunFixture -HeadSha 'sha20' -Status 'completed' -Conclusion 'failure')
    Set-ChecksFixture $d2 'sha21' @(New-CheckRunFixture -HeadSha 'sha21' -Status 'completed' -Conclusion 'success' -AppId 99999)
    Set-ChecksFixture $d2 'sha22' @(New-CheckRunFixture -HeadSha 'sha-OTHER' -Status 'completed' -Conclusion 'success')
    Set-ChecksFixture $d2 'sha23' @(New-CheckRunFixture -HeadSha 'sha23' -Status 'in_progress' -Conclusion '')
    Set-ChecksFixture $d2 'sha24' @(New-CheckRunFixture -HeadSha 'sha24')
    Write-FixtureJson (Join-Path $d2 'prlist.json') @(
        (New-PrFixture 20 'sha20' 'CLEAN'),
        (New-PrFixture 21 'sha21' 'CLEAN'),
        (New-PrFixture 22 'sha22' 'CLEAN'),
        (New-PrFixture 23 'sha23' 'CLEAN'),
        (New-PrFixture 24 'sha24' 'BEHIND'),
        (New-PrFixture 25 'sha25' 'CLEAN')
    )
    $r2 = Invoke-MergeSerialize @('-MaxMerges', '3')
    $c2 = Get-Calls $d2
    $m2 = @(Get-CallIndexes $c2 '/merge ')
    $u2 = @(Get-CallIndexes $c2 '/update-branch')
    $chk2 = @(Get-CallIndexes $c2 '/check-runs')
    Assert 'S2.1 exit 0 and no candidate' ($r2.Exit -eq 0 -and $r2.Out -match 'NO-CANDIDATE') ("exit=$($r2.Exit) out=$($r2.Out)")
    Assert 'S2.2 zero merge calls (selftest gate fails closed)' ($m2.Count -eq 0) ("mergeCalls=$($m2.Count)")
    Assert 'S2.3 zero update-branch calls' ($u2.Count -eq 0)
    Assert 'S2.4 checks fetched only for CLEAN PRs 20,21,22,23,25 (not BEHIND #24)' (
        ($chk2.Count -eq 5) -and
        -not (@($c2 | Where-Object { $_ -match '/commits/sha24/' }).Count -gt 0)) ("checks=$($chk2.Count) calls=$($c2 -join ' | ')")
    Assert 'S2.5 output explains each skip (selftest gate / check read fail)' (
        $r2.Out -match 'skip PR #20' -and $r2.Out -match 'skip PR #21' -and $r2.Out -match 'skip PR #22' -and
        $r2.Out -match 'skip PR #23' -and $r2.Out -match 'skip PR #25: check-runs read failed')

    # =====================================================================
    # S3: -AllowUpdateBranch updates at most ONE BEHIND PR after merge+re-read,
    #     pinned with expected_head_sha, then stops so CI settles
    # =====================================================================
    Write-Host 'S3: -AllowUpdateBranch single BEHIND update after merge, pinned head, stop'
    $d3 = New-Scenario 's3'
    Set-ChecksFixture $d3 'sha30' @(New-CheckRunFixture -HeadSha 'sha30')
    Write-FixtureJson (Join-Path $d3 'prlist-first.json') @(
        (New-PrFixture 30 'sha30' 'CLEAN'),
        (New-PrFixture 31 'sha31' 'BEHIND'),
        (New-PrFixture 32 'sha32' 'BEHIND')
    )
    Write-FixtureJson (Join-Path $d3 'prlist.json') @(
        (New-PrFixture 31 'sha31' 'BEHIND'),
        (New-PrFixture 32 'sha32' 'BEHIND')
    )
    $r3 = Invoke-MergeSerialize @('-MaxMerges', '5', '-AllowUpdateBranch')
    $c3 = Get-Calls $d3
    $m3 = @(Get-CallIndexes $c3 '/merge ')
    $u3 = @(Get-CallIndexes $c3 '/update-branch')
    $l3 = @(Get-CallIndexes $c3 '^pr list ')
    Assert 'S3.1 exit 0' ($r3.Exit -eq 0) ("exit=$($r3.Exit) out=$($r3.Out) err=$($r3.Err)")
    Assert 'S3.2 merge only PR #30 (BEHIND #31/#32 never merged)' (
        $m3.Count -eq 1 -and $c3[$m3[0]] -match '/pulls/30/merge' -and
        -not (@($c3 | Where-Object { $_ -match '/pulls/(31|32)/merge' }).Count -gt 0)) ("calls=$($c3 -join ' | ')")
    Assert 'S3.3 exactly one update-branch call, for lowest BEHIND PR #31' (
        $u3.Count -eq 1 -and $c3[$u3[0]] -match '/pulls/31/update-branch') ("updateCalls=$($u3.Count) calls=$($c3 -join ' | ')")
    Assert 'S3.4 update-branch pins expected_head_sha=sha31 and uses PUT' (
        ($u3.Count -eq 1) -and ($c3[$u3[0]] -match 'expected_head_sha=sha31') -and ($c3[$u3[0]] -match '--method PUT')) ("update=$($c3[$u3[0]])")
    Assert 'S3.5 update happens after merge and after post-merge re-read' (
        $l3.Count -ge 2 -and $u3.Count -eq 1 -and $m3.Count -eq 1 -and $m3[0] -lt $l3[1] -and $l3[1] -lt $u3[0]) ("listIdx=$($l3 -join ',') mergeIdx=$($m3 -join ',') updateIdx=$($u3 -join ',')")
    Assert 'S3.6 run stops after the single update (no further pass / no second update)' (
        $r3.Out -match 'UPDATED-BRANCH: PR #31' -and $r3.Out -match 'stopping run so its CI can settle' -and $l3.Count -eq 2) ("listCalls=$($l3.Count)")

    # =====================================================================
    # S4a: 405 on merge logs raw body and stops the run
    # =====================================================================
    Write-Host 'S4a: HTTP 405 on merge logs raw body and stops'
    $d4a = New-Scenario 's4a'
    Set-ChecksFixture $d4a 'sha40' @(New-CheckRunFixture -HeadSha 'sha40')
    Write-FixtureJson (Join-Path $d4a 'prlist.json') @((New-PrFixture 40 'sha40' 'CLEAN'))
    Write-FixtureJson (Join-Path $d4a 'merge-body.json') ([ordered]@{
        message = 'Pull Request is not mergeable (405 raw fixture body)'
        documentation_url = 'https://docs.github.com/rest/pulls/pulls#merge-a-pull-request'
    })
    $env:MOCK_GH_MERGE_STATUS = '405'
    $r4a = Invoke-MergeSerialize @('-MaxMerges', '3')
    $c4a = Get-Calls $d4a
    $m4a = @(Get-CallIndexes $c4a '/merge ')
    Assert 'S4a.1 exit 1 on 405' ($r4a.Exit -eq 1) ("exit=$($r4a.Exit) out=$($r4a.Out)")
    Assert 'S4a.2 raw body logged' ($r4a.Out -match '405 raw fixture body') ("out=$($r4a.Out)")
    Assert 'S4a.3 reports HTTP 405 and stops iteration' ($r4a.Out -match 'MERGE-FAILED: HTTP 405' -and $r4a.Out -match 'stopping iteration') 
    Assert 'S4a.4 only one merge attempt (no retry loop), no update-branch' (
        $m4a.Count -eq 1 -and @(Get-CallIndexes $c4a '/update-branch').Count -eq 0 -and $r4a.Out -match 'merged=0')
    Remove-Item Env:\MOCK_GH_MERGE_STATUS -ErrorAction SilentlyContinue

    # =====================================================================
    # S4b: 422 on merge logs raw body and stops the run
    # =====================================================================
    Write-Host 'S4b: HTTP 422 on merge logs raw body and stops'
    $d4b = New-Scenario 's4b'
    Set-ChecksFixture $d4b 'sha42' @(New-CheckRunFixture -HeadSha 'sha42')
    Write-FixtureJson (Join-Path $d4b 'prlist.json') @((New-PrFixture 42 'sha42' 'CLEAN'))
    Write-FixtureJson (Join-Path $d4b 'merge-body.json') ([ordered]@{
        message = 'Pull request is not mergeable (422 raw fixture body)'
    })
    $env:MOCK_GH_MERGE_STATUS = '422'
    $r4b = Invoke-MergeSerialize @('-MaxMerges', '3')
    $c4b = Get-Calls $d4b
    $m4b = @(Get-CallIndexes $c4b '/merge ')
    Assert 'S4b.1 exit 1 on 422' ($r4b.Exit -eq 1) ("exit=$($r4b.Exit) out=$($r4b.Out)")
    Assert 'S4b.2 raw body logged' ($r4b.Out -match '422 raw fixture body') ("out=$($r4b.Out)")
    Assert 'S4b.3 reports HTTP 422 and stops iteration' ($r4b.Out -match 'MERGE-FAILED: HTTP 422' -and $r4b.Out -match 'stopping iteration')
    Assert 'S4b.4 only one merge attempt' ($m4b.Count -eq 1 -and $r4b.Out -match 'merged=0')
    Remove-Item Env:\MOCK_GH_MERGE_STATUS -ErrorAction SilentlyContinue

    # =====================================================================
    # S5: two CLEAN PRs merge serially, one per pass, with re-read between
    # =====================================================================
    Write-Host 'S5: serial merges across passes with PR re-read between merges'
    $d5 = New-Scenario 's5'
    Set-ChecksFixture $d5 'sha50' @(New-CheckRunFixture -HeadSha 'sha50')
    Set-ChecksFixture $d5 'sha51' @(New-CheckRunFixture -HeadSha 'sha51')
    Write-FixtureJson (Join-Path $d5 'prlist-first.json') @(
        (New-PrFixture 50 'sha50' 'CLEAN'),
        (New-PrFixture 51 'sha51' 'CLEAN')
    )
    Write-FixtureJson (Join-Path $d5 'prlist.json') @((New-PrFixture 51 'sha51' 'CLEAN'))
    $r5 = Invoke-MergeSerialize @('-MaxMerges', '2')
    $c5 = Get-Calls $d5
    $m5 = @(Get-CallIndexes $c5 '/merge ')
    $l5 = @(Get-CallIndexes $c5 '^pr list ')
    Assert 'S5.1 exit 0, merged=2' ($r5.Exit -eq 0 -and $r5.Out -match 'merged=2') ("exit=$($r5.Exit) out=$($r5.Out)")
    Assert 'S5.2 two merge calls in order PR #50 then PR #51' (
        $m5.Count -eq 2 -and $c5[$m5[0]] -match '/pulls/50/merge' -and $c5[$m5[1]] -match '/pulls/51/merge') ("calls=$($c5 -join ' | ')")
    Assert 'S5.3 PR re-read between the two merges and after the second' (
        $l5.Count -ge 3 -and $m5.Count -eq 2 -and
        @($l5 | Where-Object { $_ -gt $m5[0] -and $_ -lt $m5[1] }).Count -ge 1 -and
        @($l5 | Where-Object { $_ -gt $m5[1] }).Count -ge 1) ("listIdx=$($l5 -join ',') mergeIdx=$($m5 -join ',')")
    Assert 'S5.4 no update-branch and no batched base update' (
        @(Get-CallIndexes $c5 '/update-branch').Count -eq 0)

    # =====================================================================
    # S6: DryRun performs no write API calls
    # =====================================================================
    Write-Host 'S6: -DryRun read-only'
    $d6 = New-Scenario 's6'
    Set-ChecksFixture $d6 'sha60' @(New-CheckRunFixture -HeadSha 'sha60')
    Write-FixtureJson (Join-Path $d6 'prlist.json') @(
        (New-PrFixture 60 'sha60' 'CLEAN'),
        (New-PrFixture 61 'sha61' 'BEHIND')
    )
    $r6 = Invoke-MergeSerialize @('-MaxMerges', '2', '-DryRun', '-AllowUpdateBranch')
    $c6 = Get-Calls $d6
    Assert 'S6.1 exit 0' ($r6.Exit -eq 0) ("exit=$($r6.Exit) out=$($r6.Out)")
    Assert 'S6.2 no merge or update-branch API calls' (
        @(Get-CallIndexes $c6 '/merge ').Count -eq 0 -and @(Get-CallIndexes $c6 '/update-branch').Count -eq 0 -and
        -not (@($c6 | Where-Object { $_ -match '--method PUT' }).Count -gt 0)) ("calls=$($c6 -join ' | ')")
    Assert 'S6.3 output prints planned merge and single planned update' (
        $r6.Out -match 'DRY-RUN: would merge PR #60' -and $r6.Out -match 'DRY-RUN: would update-branch PR #61') ("out=$($r6.Out)")

    # =====================================================================
    # S7: -Once performs a single pass (at most one merge)
    # =====================================================================
    Write-Host 'S7: -Once single pass'
    $d7 = New-Scenario 's7'
    Set-ChecksFixture $d7 'sha70' @(New-CheckRunFixture -HeadSha 'sha70')
    Set-ChecksFixture $d7 'sha71' @(New-CheckRunFixture -HeadSha 'sha71')
    Write-FixtureJson (Join-Path $d7 'prlist-first.json') @(
        (New-PrFixture 70 'sha70' 'CLEAN'),
        (New-PrFixture 71 'sha71' 'CLEAN')
    )
    Write-FixtureJson (Join-Path $d7 'prlist.json') @((New-PrFixture 71 'sha71' 'CLEAN'))
    $r7 = Invoke-MergeSerialize @('-MaxMerges', '5', '-Once')
    $c7 = Get-Calls $d7
    $m7 = @(Get-CallIndexes $c7 '/merge ')
    Assert 'S7.1 exit 0, merged=1' ($r7.Exit -eq 0 -and $r7.Out -match 'merged=1') ("exit=$($r7.Exit) out=$($r7.Out)")
    Assert 'S7.2 exactly one merge call (PR #70)' ($m7.Count -eq 1 -and $c7[$m7[0]] -match '/pulls/70/merge') ("calls=$($c7 -join ' | ')")
    Assert 'S7.3 only one pass (initial list + post-merge re-read)' (@(Get-CallIndexes $c7 '^pr list ').Count -eq 2) ("listCalls=$(@(Get-CallIndexes $c7 '^pr list ').Count)")
}
finally {
    if ($null -eq $prevDir) { Remove-Item Env:\MOCK_GH_DIR -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_DIR = $prevDir }
    if ($null -eq $prevMergeStatus) { Remove-Item Env:\MOCK_GH_MERGE_STATUS -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_MERGE_STATUS = $prevMergeStatus }
    if ($null -eq $prevUpdateStatus) { Remove-Item Env:\MOCK_GH_UPDATE_STATUS -ErrorAction SilentlyContinue }
    else { $env:MOCK_GH_UPDATE_STATUS = $prevUpdateStatus }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
