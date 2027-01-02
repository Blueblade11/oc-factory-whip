#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/pr-head-selftest.ps1 (T1181).

.DESCRIPTION
    Builds fixture check-run TSV files + a mock gh .cmd under TEMP. No repo
    files are written, no live gh/network calls are made.

    Covers:
    - A. exact-head selftest completed+success -> exit 0, requests exact SHA
    - B. pending (in_progress) -> exit 1, state=pending
    - C. completed failure -> exit 1, state=failure
    - D. missing selftest -> exit 1, state=missing
    - E. success only on another SHA (stale run) -> exit 1, state=missing
    - F. multiple runs, newest (highest id) wins (both directions)
    - G. API failure / gh missing -> exit 2 (fail closed)
    - H. usage errors -> exit 2
    - I. -Pr resolves current head via pulls API then checks exact SHA
    - J. unparseable output -> exit 2

    Run with either edition:
      pwsh -NoProfile -File tools/pr-head-selftest-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/pr-head-selftest-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'pr-head-selftest.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
    Write-Error "pr-head-selftest.ps1 not found: $tool"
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

$work = Join-Path $env:TEMP ('pr-head-selftest-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-SelfTest {
    param([string[]]$ToolArgs)
    $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work "out-$n.txt"
    $errF = Join-Path $work "err-$n.txt"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool) + $ToolArgs
    $proc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    return [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Write-TsvFixture {
    param([string]$Name, [string[]]$Lines)
    $p = Join-Path $work $Name
    $text = (($Lines | ForEach-Object { "$_" }) -join "`n") + "`n"
    [System.IO.File]::WriteAllText($p, $text, $utf8NoBom)
    return $p
}

function Read-Log {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return (Get-Content -LiteralPath $Path -Raw) }
    return ''
}

# --- fixture SHAs / repo ---
$repo = 'Blueblade11/oc-factory-whip'
$sha1 = ('a' * 40)
$sha2 = ('b' * 40)

# --- mock gh ---
$mockGh = Join-Path $work 'mock-gh.cmd'
@'
@echo off
if not "%MOCK_GH_LOG%"=="" echo "%1 %2">>"%MOCK_GH_LOG%"
if "%1"=="--version" (
  echo gh version 9.9.9-mock
  exit /b 0
)
if not "%1"=="api" (
  echo unexpected args 1>&2
  exit /b 1
)
if "%MOCK_GH_FAIL%"=="1" (
  echo gh: HTTP 500 mock failure 1>&2
  exit /b 1
)
echo %2| findstr /C:"pulls" >nul
if not errorlevel 1 (
  echo %MOCK_GH_PR_SHA%
  exit /b 0
)
echo %2| findstr /C:"check-runs" >nul
if not errorlevel 1 (
  type "%MOCK_GH_CHECKRUNS%"
  exit /b 0
)
echo unexpected api path %2 1>&2
exit /b 1
'@ | Set-Content -LiteralPath $mockGh -Encoding Ascii

$fxSuccess = Write-TsvFixture 'success.tsv' @(
    "101`tselftest`tcompleted`tsuccess`t$sha1",
    "102`tpreflight`tcompleted`tsuccess`t$sha1"
)
$fxPending = Write-TsvFixture 'pending.tsv' @(
    "201`tselftest`tin_progress`t`t$sha1"
)
$fxFailure = Write-TsvFixture 'failure.tsv' @(
    "301`tselftest`tcompleted`tfailure`t$sha1"
)
$fxMissing = Write-TsvFixture 'missing.tsv' @(
    "401`tpreflight`tcompleted`tsuccess`t$sha1"
)
$fxWrongSha = Write-TsvFixture 'wrongsha.tsv' @(
    "501`tselftest`tcompleted`tsuccess`t$sha2"
)
$fxLatestFail = Write-TsvFixture 'latest-fail.tsv' @(
    "601`tselftest`tcompleted`tsuccess`t$sha1",
    "602`tselftest`tcompleted`tfailure`t$sha1"
)
$fxLatestOk = Write-TsvFixture 'latest-ok.tsv' @(
    "701`tselftest`tcompleted`tfailure`t$sha1",
    "702`tselftest`tcompleted`tsuccess`t$sha1"
)
$fxGarbage = Write-TsvFixture 'garbage.tsv' @(
    "not-a-tsv-line"
)

$logFile = Join-Path $work 'gh-args.log'
$env:MOCK_GH_LOG = $logFile
$env:MOCK_GH_FAIL = '0'
$env:MOCK_GH_PR_SHA = $sha1
$env:MOCK_GH_CHECKRUNS = $fxSuccess

function Reset-Log { if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force } }

try {
    # --- A. exact-head success ---
    Reset-Log
    $rA = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jA = $null
    try { $jA = $rA.Out | ConvertFrom-Json } catch { }
    Assert 'A1 success: exit 0, ok=true, state=success, runId=101' (
        $rA.Exit -eq 0 -and $null -ne $jA -and $jA.ok -eq $true -and $jA.state -eq 'success' -and [long]$jA.runId -eq 101 -and $jA.sha -eq $sha1
    ) "exit=$($rA.Exit) out=$($rA.Out) err=$($rA.Err)"
    $logA = Read-Log $logFile
    Assert 'A2 exact-head commit check-runs URL used (repos/<repo>/commits/<sha>/check-runs)' (
        $logA -match ("api repos/{0}/commits/{1}/check-runs" -f [regex]::Escape($repo), $sha1)
    ) "log=$logA"
    Assert 'A3 read-only: no mutating gh verbs invoked' (
        $logA -notmatch '\b(pr|issue|release|repo|secret|workflow|gist)\b' -and $logA -notmatch 'POST|PATCH|DELETE|PUT'
    ) "log=$logA"

    # --- A4 human report ---
    $rH = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh)
    Assert 'A4 human report exits 0 and names state=success' (
        $rH.Exit -eq 0 -and [string]$rH.Out -match 'state=success' -and [string]$rH.Out -match 'check=selftest'
    ) "exit=$($rH.Exit) out=$($rH.Out) err=$($rH.Err)"

    # --- B. pending ---
    $env:MOCK_GH_CHECKRUNS = $fxPending
    $rB = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jB = $null
    try { $jB = $rB.Out | ConvertFrom-Json } catch { }
    Assert 'B1 pending: exit 1, state=pending, status=in_progress' (
        $rB.Exit -eq 1 -and $jB -and $jB.state -eq 'pending' -and $jB.status -eq 'in_progress' -and $jB.ok -eq $false
    ) "exit=$($rB.Exit) out=$($rB.Out) err=$($rB.Err)"

    # --- C. completed failure ---
    $env:MOCK_GH_CHECKRUNS = $fxFailure
    $rC = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jC = $null
    try { $jC = $rC.Out | ConvertFrom-Json } catch { }
    Assert 'C1 failure: exit 1, state=failure, conclusion=failure' (
        $rC.Exit -eq 1 -and $jC -and $jC.state -eq 'failure' -and $jC.conclusion -eq 'failure' -and $jC.ok -eq $false
    ) "exit=$($rC.Exit) out=$($rC.Out) err=$($rC.Err)"

    # --- D. missing selftest ---
    $env:MOCK_GH_CHECKRUNS = $fxMissing
    $rD = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jD = $null
    try { $jD = $rD.Out | ConvertFrom-Json } catch { }
    Assert 'D1 missing: exit 1, state=missing, checkCount=1' (
        $rD.Exit -eq 1 -and $jD -and $jD.state -eq 'missing' -and [int]$jD.checkCount -eq 1 -and $jD.ok -eq $false
    ) "exit=$($rD.Exit) out=$($rD.Out) err=$($rD.Err)"

    # --- E. success only on another SHA (stale run) ---
    $env:MOCK_GH_CHECKRUNS = $fxWrongSha
    $rE = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jE = $null
    try { $jE = $rE.Out | ConvertFrom-Json } catch { }
    Assert 'E1 wrong-SHA success ignored: exit 1, state=missing, detail names other SHA' (
        $rE.Exit -eq 1 -and $jE -and $jE.state -eq 'missing' -and [string]$jE.detail -match $sha2
    ) "exit=$($rE.Exit) out=$($rE.Out)"

    # --- F. multiple runs, newest (highest id) wins ---
    $env:MOCK_GH_CHECKRUNS = $fxLatestFail
    $rF1 = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jF1 = $null
    try { $jF1 = $rF1.Out | ConvertFrom-Json } catch { }
    Assert 'F1 newest run failure overrides older success: exit 1, runId=602, state=failure' (
        $rF1.Exit -eq 1 -and $jF1 -and [long]$jF1.runId -eq 602 -and $jF1.state -eq 'failure'
    ) "exit=$($rF1.Exit) out=$($rF1.Out)"

    $env:MOCK_GH_CHECKRUNS = $fxLatestOk
    $rF2 = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jF2 = $null
    try { $jF2 = $rF2.Out | ConvertFrom-Json } catch { }
    Assert 'F2 newest run success overrides older failure: exit 0, runId=702, state=success' (
        $rF2.Exit -eq 0 -and $jF2 -and [long]$jF2.runId -eq 702 -and $jF2.state -eq 'success' -and $jF2.ok -eq $true
    ) "exit=$($rF2.Exit) out=$($rF2.Out)"

    # --- G. API failure / gh missing -> exit 2 ---
    $env:MOCK_GH_CHECKRUNS = $fxSuccess
    $env:MOCK_GH_FAIL = '1'
    $rG1 = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jG1 = $null
    try { $jG1 = $rG1.Out | ConvertFrom-Json } catch { }
    Assert 'G1 check-runs API failure: exit 2, state=error' (
        $rG1.Exit -eq 2 -and $jG1 -and $jG1.state -eq 'error' -and $jG1.ok -eq $false -and [string]$jG1.detail -match 'HTTP 500'
    ) "exit=$($rG1.Exit) out=$($rG1.Out) err=$($rG1.Err)"
    $env:MOCK_GH_FAIL = '0'
    $rG2 = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', (Join-Path $work 'no-such-gh.exe'), '-Json')
    $jG2 = $null
    try { $jG2 = $rG2.Out | ConvertFrom-Json } catch { }
    Assert 'G2 missing gh executable: exit 2, state=error' (
        $rG2.Exit -eq 2 -and $jG2 -and $jG2.state -eq 'error'
    ) "exit=$($rG2.Exit) out=$($rG2.Out) err=$($rG2.Err)"

    # --- H. usage errors -> exit 2 ---
    $rH1 = Invoke-SelfTest @('-GhExe', $mockGh, '-Json')
    Assert 'H1 no Repo/Sha: exit 2' ($rH1.Exit -eq 2) "exit=$($rH1.Exit) out=$($rH1.Out)"
    $rH2 = Invoke-SelfTest @('-Repo', 'noslash', '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    Assert 'H2 malformed Repo: exit 2' ($rH2.Exit -eq 2) "exit=$($rH2.Exit) out=$($rH2.Out)"
    $rH3 = Invoke-SelfTest @('-Repo', $repo, '-GhExe', $mockGh, '-Json')
    Assert 'H3 neither -Sha nor -Pr: exit 2' ($rH3.Exit -eq 2) "exit=$($rH3.Exit) out=$($rH3.Out)"
    $rH4 = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-Pr', '7', '-GhExe', $mockGh, '-Json')
    Assert 'H4 -Sha and -Pr together: exit 2' ($rH4.Exit -eq 2) "exit=$($rH4.Exit) out=$($rH4.Out)"
    $rH5 = Invoke-SelfTest @('-Repo', $repo, '-Sha', 'deadbeef', '-GhExe', $mockGh, '-Json')
    Assert 'H5 short/non-40-hex Sha: exit 2' ($rH5.Exit -eq 2) "exit=$($rH5.Exit) out=$($rH5.Out)"

    # --- I. -Pr resolves current head then checks exact SHA ---
    Reset-Log
    $env:MOCK_GH_CHECKRUNS = $fxSuccess
    $env:MOCK_GH_PR_SHA = $sha1
    $rI = Invoke-SelfTest @('-Repo', $repo, '-Pr', '7', '-GhExe', $mockGh, '-Json')
    $jI = $null
    try { $jI = $rI.Out | ConvertFrom-Json } catch { }
    $logI = Read-Log $logFile
    Assert 'I1 -Pr success: exit 0, resolved sha, pulls + commits exact-SHA calls logged' (
        $rI.Exit -eq 0 -and $jI -and $jI.ok -eq $true -and $jI.sha -eq $sha1 -and
        $logI -match ("api repos/{0}/pulls/7" -f [regex]::Escape($repo)) -and
        $logI -match ("commits/{0}/check-runs" -f $sha1)
    ) "exit=$($rI.Exit) out=$($rI.Out) log=$logI"

    $env:MOCK_GH_PR_SHA = $sha2
    $rI2 = Invoke-SelfTest @('-Repo', $repo, '-Pr', '7', '-GhExe', $mockGh, '-Json')
    $jI2 = $null
    try { $jI2 = $rI2.Out | ConvertFrom-Json } catch { }
    Assert 'I2 -Pr head moved to SHA without selftest: exit 1, state=missing' (
        $rI2.Exit -eq 1 -and $jI2 -and $jI2.state -eq 'missing' -and $jI2.sha -eq $sha2
    ) "exit=$($rI2.Exit) out=$($rI2.Out)"

    $env:MOCK_GH_PR_SHA = 'not-a-sha'
    $rI3 = Invoke-SelfTest @('-Repo', $repo, '-Pr', '7', '-GhExe', $mockGh, '-Json')
    Assert 'I3 -Pr returns non-SHA head: exit 2' ($rI3.Exit -eq 2) "exit=$($rI3.Exit) out=$($rI3.Out)"
    $env:MOCK_GH_PR_SHA = $sha1

    # --- J. unparseable output -> exit 2 ---
    $env:MOCK_GH_CHECKRUNS = $fxGarbage
    $rJ = Invoke-SelfTest @('-Repo', $repo, '-Sha', $sha1, '-GhExe', $mockGh, '-Json')
    $jJ = $null
    try { $jJ = $rJ.Out | ConvertFrom-Json } catch { }
    Assert 'J1 unparseable check-runs output: exit 2, state=error' (
        $rJ.Exit -eq 2 -and $jJ -and $jJ.state -eq 'error'
    ) "exit=$($rJ.Exit) out=$($rJ.Out) err=$($rJ.Err)"
}
finally {
    foreach ($v in @('MOCK_GH_LOG', 'MOCK_GH_FAIL', 'MOCK_GH_PR_SHA', 'MOCK_GH_CHECKRUNS')) {
        Remove-Item ("Env:" + $v) -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
