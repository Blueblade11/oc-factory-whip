#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/merge-queue.ps1.

.DESCRIPTION
    Builds a throwaway local git repository + bare origin under TEMP, linked
    worktrees for two open PR branches, and a mock gh.cmd (MOCK_GH_LIST_JSON /
    MOCK_GH_CALL_LOG env seams). No network and no live gh calls are made.

    Covers:
      - DryRun inventory: CLEAN -> would-merge, BEHIND -> would-update,
        missing worktree -> blocked, selftest fail/pending -> skipped,
        DIRTY -> explicit conflict, base mismatch -> skipped, non-mergeable ->
        skipped; no gh pr merge and no git mutation
      - real pass: BEHIND branch updated via linked worktree (fetch/merge/push),
        conflict branch aborted and reported with paths, CLEAN PR merged via
        `gh pr merge --merge` only (never --admin), updated PR never merged in
        the same pass, main never pushed directly
      - gh pr merge failure -> exit 1 + error result
      - missing gh CLI / gh pr list failure -> exit 2 fail closed
      - base-update churn guard: active head CI / fresh selftest skip
        update-base with no branch mutation; -MinHeadAgeMinutes overrides age
      - exact-head-SHA selftest check-run precheck: success on matching head ->
        merge; failure / wrong head_sha / other check name / empty / gh api
        failure -> skipped with reason selftest-not-on-head and no gh pr merge

    Run with either edition:
      pwsh -NoProfile -File tools/merge-queue-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/merge-queue-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$mergeQueue = Join-Path $scriptDir 'merge-queue.ps1'
if (-not (Test-Path -LiteralPath $mergeQueue -PathType Leaf)) {
    Write-Error "merge-queue.ps1 not found: $mergeQueue"
    exit 2
}
$mergeQueue = (Resolve-Path -LiteralPath $mergeQueue).Path
$hostExe = (Get-Process -Id $PID).Path

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Error 'git is required for merge-queue tests'
    exit 2
}

$script:Pass = 0
$script:Fail = 0
$script:Failed = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:Failed += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('merge-queue-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-MergeQueueProcess {
    param([string[]]$QueueArgs)
    $lines = @()
    $code = 0
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $mergeQueue @QueueArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Exit = [int]$code; Out = (@($lines) -join "`n") }
}

function Read-Parsed {
    param($Run)
    $j = $null
    try { $j = $Run.Out | ConvertFrom-Json } catch { }
    return $j
}

function Invoke-Git {
    param([string[]]$GitArgs)
    $lines = @()
    $code = 127
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& git @GitArgs 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Exit = [int]$code; Out = (@($lines) -join "`n") }
}

function Assert-GitOk {
    param([string]$Label, [string[]]$GitArgs)
    $r = Invoke-Git -GitArgs $GitArgs
    if ($r.Exit -ne 0) { throw "git setup failed ($Label): $($r.Out)" }
}

function Write-TextFile {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

function Write-Fixture {
    param([string]$Path, $Object)
    $json = if ($Object -is [string]) { $Object } else { $Object | ConvertTo-Json -Depth 20 }
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

function Get-NormalizedPath {
    param([string]$Path)
    return ([System.IO.Path]::GetFullPath($Path)).Replace('\', '/').TrimEnd('/')
}

# --- git fixture ------------------------------------------------------------
$originBare = Join-Path $work 'origin.git'
Assert-GitOk 'init bare' @('init', '--bare', '-q', $originBare)
$repo = Join-Path $work 'repo'
Assert-GitOk 'init repo' @('init', '-q', '-b', 'main', $repo)
Assert-GitOk 'config name' @('-C', $repo, 'config', 'user.name', 'merge-queue-tests')
Assert-GitOk 'config email' @('-C', $repo, 'config', 'user.email', 'merge-queue-tests@invalid')
Assert-GitOk 'config gpg' @('-C', $repo, 'config', 'commit.gpgsign', 'false')
Assert-GitOk 'config autocrlf' @('-C', $repo, 'config', 'core.autocrlf', 'false')

Write-TextFile (Join-Path $repo 'base.txt') "base`n"
Assert-GitOk 'add base' @('-C', $repo, 'add', 'base.txt')
Assert-GitOk 'commit base' @('-C', $repo, 'commit', '-q', '-m', 'initial')
Assert-GitOk 'remote add' @('-C', $repo, 'remote', 'add', 'origin', $originBare)
Assert-GitOk 'push main initial' @('-C', $repo, 'push', '-q', '-u', 'origin', 'main')

Assert-GitOk 'branch behind' @('-C', $repo, 'checkout', '-q', '-b', 'feat/behind')
Write-TextFile (Join-Path $repo 'behind.txt') "behind feature`n"
Assert-GitOk 'add behind' @('-C', $repo, 'add', 'behind.txt')
Assert-GitOk 'commit behind' @('-C', $repo, 'commit', '-q', '-m', 'behind feature')
Assert-GitOk 'push behind' @('-C', $repo, 'push', '-q', '-u', 'origin', 'feat/behind')

Assert-GitOk 'back to main 1' @('-C', $repo, 'checkout', '-q', 'main')
Assert-GitOk 'branch conflict' @('-C', $repo, 'checkout', '-q', '-b', 'feat/conflict')
Write-TextFile (Join-Path $repo 'base.txt') "feature line`n"
Assert-GitOk 'add conflict' @('-C', $repo, 'add', 'base.txt')
Assert-GitOk 'commit conflict' @('-C', $repo, 'commit', '-q', '-m', 'conflicting feature')
Assert-GitOk 'push conflict' @('-C', $repo, 'push', '-q', '-u', 'origin', 'feat/conflict')

Assert-GitOk 'back to main 2' @('-C', $repo, 'checkout', '-q', 'main')
Assert-GitOk 'branch clean' @('-C', $repo, 'checkout', '-q', '-b', 'feat/clean')
Write-TextFile (Join-Path $repo 'clean.txt') "clean feature`n"
Assert-GitOk 'add clean' @('-C', $repo, 'add', 'clean.txt')
Assert-GitOk 'commit clean' @('-C', $repo, 'commit', '-q', '-m', 'clean feature')
Assert-GitOk 'push clean' @('-C', $repo, 'push', '-q', '-u', 'origin', 'feat/clean')

Assert-GitOk 'back to main active-ci base' @('-C', $repo, 'checkout', '-q', 'main')
Assert-GitOk 'branch active-ci' @('-C', $repo, 'checkout', '-q', '-b', 'feat/active-ci')
Write-TextFile (Join-Path $repo 'active-ci.txt') "active ci feature`n"
Assert-GitOk 'add active-ci' @('-C', $repo, 'add', 'active-ci.txt')
Assert-GitOk 'commit active-ci' @('-C', $repo, 'commit', '-q', '-m', 'active ci feature')
Assert-GitOk 'push active-ci' @('-C', $repo, 'push', '-q', '-u', 'origin', 'feat/active-ci')

Assert-GitOk 'back to main fresh base' @('-C', $repo, 'checkout', '-q', 'main')
Assert-GitOk 'branch fresh' @('-C', $repo, 'checkout', '-q', '-b', 'feat/fresh')
Write-TextFile (Join-Path $repo 'fresh.txt') "fresh feature`n"
Assert-GitOk 'add fresh' @('-C', $repo, 'add', 'fresh.txt')
Assert-GitOk 'commit fresh' @('-C', $repo, 'commit', '-q', '-m', 'fresh feature')
Assert-GitOk 'push fresh' @('-C', $repo, 'push', '-q', '-u', 'origin', 'feat/fresh')

Assert-GitOk 'back to main 3' @('-C', $repo, 'checkout', '-q', 'main')
Write-TextFile (Join-Path $repo 'base.txt') "main line`n"
Assert-GitOk 'add main advance' @('-C', $repo, 'add', 'base.txt')
Assert-GitOk 'commit main advance' @('-C', $repo, 'commit', '-q', '-m', 'main advance')
Assert-GitOk 'push main advance' @('-C', $repo, 'push', '-q', 'origin', 'main')

$wtBehind = Join-Path $work 'wt-behind'
$wtConflict = Join-Path $work 'wt-conflict'
$wtActiveCi = Join-Path $work 'wt-active-ci'
$wtFresh = Join-Path $work 'wt-fresh'
Assert-GitOk 'add worktree behind' @('-C', $repo, 'worktree', 'add', '-q', $wtBehind, 'feat/behind')
Assert-GitOk 'add worktree conflict' @('-C', $repo, 'worktree', 'add', '-q', $wtConflict, 'feat/conflict')
Assert-GitOk 'add worktree active-ci' @('-C', $repo, 'worktree', 'add', '-q', $wtActiveCi, 'feat/active-ci')
Assert-GitOk 'add worktree fresh' @('-C', $repo, 'worktree', 'add', '-q', $wtFresh, 'feat/fresh')

$mainShaBefore = (Invoke-Git @('-C', $repo, 'rev-parse', 'main')).Out.Trim()
$behindShaBefore = (Invoke-Git @('-C', $repo, 'rev-parse', 'feat/behind')).Out.Trim()
$conflictShaBefore = (Invoke-Git @('-C', $repo, 'rev-parse', 'feat/conflict')).Out.Trim()
$cleanSha = (Invoke-Git @('-C', $repo, 'rev-parse', 'feat/clean')).Out.Trim()
$originBehindBefore = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/behind')).Out.Trim()
$originConflictBefore = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/conflict')).Out.Trim()
$activeCiShaBefore = (Invoke-Git @('-C', $repo, 'rev-parse', 'feat/active-ci')).Out.Trim()
$freshShaBefore = (Invoke-Git @('-C', $repo, 'rev-parse', 'feat/fresh')).Out.Trim()
$originActiveCiBefore = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/active-ci')).Out.Trim()
$originFreshBefore = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/fresh')).Out.Trim()

# --- mock gh ----------------------------------------------------------------
$mockGh = Join-Path $work 'mock-gh.cmd'
@'
@echo off
echo %*>>"%MOCK_GH_CALL_LOG%"
if "%1"=="--version" goto :ver
if "%1"=="pr" if "%2"=="list" goto :list
if "%1"=="pr" if "%2"=="merge" goto :merge
if "%1"=="api" goto :api
echo unexpected gh args: %* 1>&2
exit /b 1
:ver
echo gh version 9.9.9-mock
exit /b 0
:list
if not exist "%MOCK_GH_LIST_JSON%" exit /b 1
type "%MOCK_GH_LIST_JSON%"
exit /b 0
:merge
if defined MOCK_GH_MERGE_FAIL (
  echo merge rejected by mock 1>&2
  exit /b 1
)
echo merged %3
exit /b 0
:api
set "SHA="
for /f "tokens=5 delims=/" %%e in ("%2") do set "SHA=%%e"
if exist "%MOCK_GH_CHECKRUNS_DIR%\fail-%SHA%" (
  echo api failure injected by mock 1>&2
  exit /b 1
)
if exist "%MOCK_GH_CHECKRUNS_DIR%\checkruns-%SHA%.json" (
  type "%MOCK_GH_CHECKRUNS_DIR%\checkruns-%SHA%.json"
  exit /b 0
)
echo {"total_count":0,"check_runs":[]}
exit /b 0
'@ | Set-Content -LiteralPath $mockGh -Encoding Ascii

$callLog = Join-Path $work 'gh-calls.log'
$listFile = Join-Path $work 'pr-list.json'
$checkDir = Join-Path $work 'checkruns'
New-Item -ItemType Directory -Force -Path $checkDir | Out-Null

function Write-CheckRuns {
    param([string]$Sha, $Runs)
    $runsArray = @($Runs)
    $doc = [ordered]@{ total_count = $runsArray.Count; check_runs = $runsArray }
    Write-Fixture (Join-Path $checkDir ("checkruns-$Sha.json")) $doc
}

$prList = @(
    [ordered]@{
        number = 11; title = 'T101: clean PR'; headRefName = 'feat/clean'; baseRefName = 'main'
        mergeStateStatus = 'CLEAN'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = $cleanSha; url = 'https://example.invalid/pr/11'
    },
    [ordered]@{
        number = 12; title = 'T102: behind PR'; headRefName = 'feat/behind'; baseRefName = 'main'
        mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ context = 'selftest'; state = 'SUCCESS'; createdAt = '2026-12-31T11:00:00Z' })
        headRefOid = $behindShaBefore; url = 'https://example.invalid/pr/12'
    },
    [ordered]@{
        number = 13; title = 'T103: behind conflicting PR'; headRefName = 'feat/conflict'; baseRefName = 'main'
        mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = $conflictShaBefore; url = 'https://example.invalid/pr/13'
    },
    [ordered]@{
        number = 14; title = 'T104: behind without worktree'; headRefName = 'feat/no-worktree'; baseRefName = 'main'
        mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = '0000000000000000000000000000000000000000'; url = 'https://example.invalid/pr/14'
    },
    [ordered]@{
        number = 15; title = 'T105: selftest failed'; headRefName = 'feat/fail'; baseRefName = 'main'
        mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'FAILURE'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = '0000000000000000000000000000000000000001'; url = 'https://example.invalid/pr/15'
    },
    [ordered]@{
        number = 16; title = 'T106: dirty PR'; headRefName = 'feat/dirty'; baseRefName = 'main'
        mergeStateStatus = 'DIRTY'; mergeable = 'CONFLICTING'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = '0000000000000000000000000000000000000002'; url = 'https://example.invalid/pr/16'
    },
    [ordered]@{
        number = 17; title = 'T107: release branch PR'; headRefName = 'feat/release'; baseRefName = 'release'
        mergeStateStatus = 'CLEAN'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = '0000000000000000000000000000000000000003'; url = 'https://example.invalid/pr/17'
    },
    [ordered]@{
        number = 18; title = 'T108: selftest pending'; headRefName = 'feat/pending'; baseRefName = 'main'
        mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'QUEUED'; conclusion = '' })
        headRefOid = '0000000000000000000000000000000000000004'; url = 'https://example.invalid/pr/18'
    },
    [ordered]@{
        number = 19; title = 'T109: clean but not mergeable'; headRefName = 'feat/not-mergeable'; baseRefName = 'main'
        mergeStateStatus = 'CLEAN'; mergeable = 'CONFLICTING'; isDraft = $false
        statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' })
        headRefOid = '0000000000000000000000000000000000000005'; url = 'https://example.invalid/pr/19'
    }
)
Write-Fixture $listFile $prList
Write-CheckRuns -Sha $cleanSha -Runs @(
    [ordered]@{ name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = $cleanSha }
)

$prevList = $env:MOCK_GH_LIST_JSON
$prevLog = $env:MOCK_GH_CALL_LOG
$prevMergeFail = $env:MOCK_GH_MERGE_FAIL
$prevCheckDir = $env:MOCK_GH_CHECKRUNS_DIR
$env:MOCK_GH_LIST_JSON = $listFile
$env:MOCK_GH_CALL_LOG = $callLog
$env:MOCK_GH_MERGE_FAIL = ''
$env:MOCK_GH_CHECKRUNS_DIR = $checkDir

function Run-Queue {
    param([string[]]$ExtraArgs)
    $argsList = @('-RepoPath', $repo, '-Repo', 'Test/Repo', '-BaseBranch', 'main', '-Remote', 'origin', '-GhExe', $mockGh, '-Now', '2026-12-31T12:05:00.0000000Z', '-Json') + $ExtraArgs
    return Invoke-MergeQueueProcess -QueueArgs $argsList
}

function Get-ResultsByNumber {
    param($Doc)
    $map = @{}
    foreach ($r in @($Doc.results)) { $map[[int]$r.number] = $r }
    return $map
}

try {
    Write-Host 'A. DryRun inventory (no mutations)'
    if (Test-Path -LiteralPath $callLog) { Remove-Item -LiteralPath $callLog -Force }
    $rDry = Run-Queue -ExtraArgs @('-Once', '-DryRun')
    $jDry = Read-Parsed $rDry
    $byDry = Get-ResultsByNumber $jDry
    Assert 'A1 DryRun exits 0 and emits parseable JSON' ($rDry.Exit -eq 0 -and $null -ne $jDry) "exit=$($rDry.Exit) out=$($rDry.Out)"
    Assert 'A2 dry_run=true, gh_available=true, base=main' ($jDry.dry_run -eq $true -and $jDry.gh_available -eq $true -and $jDry.base_branch -eq 'main')
    Assert 'A3 all 9 open PRs reported' (@($jDry.results).Count -eq 9) "count=$(@($jDry.results).Count)"
    Assert 'A4 CLEAN+selftest pass -> would-merge' ($byDry[[int]11].action -eq 'merge' -and $byDry[[int]11].status -eq 'would-merge' -and $byDry[[int]11].selftest -eq 'pass' -and $byDry[[int]11].selftest_head_verified -eq $true)
    Assert 'A5 BEHIND+selftest pass -> would-update with linked worktree' ($byDry[[int]12].action -eq 'update-base' -and $byDry[[int]12].status -eq 'would-update' -and (Split-Path -Leaf ([string]$byDry[[int]12].worktree)) -eq 'wt-behind') "worktree=$($byDry[[int]12].worktree)"
    Assert 'A6 BEHIND conflict branch -> would-update with linked worktree' ($byDry[[int]13].status -eq 'would-update' -and (Split-Path -Leaf ([string]$byDry[[int]13].worktree)) -eq 'wt-conflict')
    Assert 'A7 BEHIND without linked worktree -> blocked' ($byDry[[int]14].status -eq 'blocked' -and $byDry[[int]14].detail -like '*no linked worktree*')
    Assert 'A8 selftest failure -> skipped' ($byDry[[int]15].status -eq 'skipped' -and $byDry[[int]15].detail -like '*selftest*fail*')
    Assert 'A9 DIRTY PR -> explicit conflict' ($byDry[[int]16].action -eq 'report-conflict' -and $byDry[[int]16].status -eq 'conflict')
    Assert 'A10 non-base branch -> skipped' ($byDry[[int]17].status -eq 'skipped' -and $byDry[[int]17].detail -like '*does not match configured base*')
    Assert 'A11 selftest pending -> skipped' ($byDry[[int]18].status -eq 'skipped' -and $byDry[[int]18].detail -like '*selftest*pending*')
    Assert 'A12 CLEAN but mergeable=CONFLICTING -> skipped' ($byDry[[int]19].status -eq 'skipped' -and $byDry[[int]19].detail -like '*mergeable=CONFLICTING*')
    Assert 'A13 counts dry-run (would_merge=1, would_update=2, conflicts=1, blocked=1, skipped=4, errors=0)' (
        $jDry.counts.would_merge -eq 1 -and $jDry.counts.would_update -eq 2 -and $jDry.counts.conflicts -eq 1 -and $jDry.counts.blocked -eq 1 -and $jDry.counts.skipped -eq 4 -and $jDry.counts.errors -eq 0 -and $jDry.counts.merged -eq 0 -and $jDry.counts.updated -eq 0) "counts=$($jDry.counts | ConvertTo-Json -Compress)"
    Assert 'A14 top-level conflicts lists PR 16' (@($jDry.conflicts).Count -eq 1 -and @($jDry.conflicts)[0].number -eq 16)
    $dryLog = if (Test-Path -LiteralPath $callLog) { Get-Content -LiteralPath $callLog -Raw } else { '' }
    Assert 'A15 DryRun never calls gh pr merge' ($dryLog -notmatch 'pr merge') "log=$dryLog"
    $originBehindDry = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/behind')).Out.Trim()
    Assert 'A16 DryRun leaves origin feat/behind unchanged' ($originBehindDry -eq $originBehindBefore)
    Assert 'A17 DryRun leaves worktrees clean' ([string]::IsNullOrWhiteSpace((Invoke-Git @('-C', $wtBehind, 'status', '--porcelain')).Out))

    Write-Host 'B. Real pass: base update via worktree + PR API merge'
    if (Test-Path -LiteralPath $callLog) { Remove-Item -LiteralPath $callLog -Force }
    $rReal = Run-Queue -ExtraArgs @('-Once')
    $jReal = Read-Parsed $rReal
    $byReal = Get-ResultsByNumber $jReal
    Assert 'B1 real pass exits 0' ($rReal.Exit -eq 0 -and $null -ne $jReal) "exit=$($rReal.Exit) out=$($rReal.Out)"
    Assert 'B2 CLEAN PR 11 merged' ($byReal[[int]11].action -eq 'merge' -and $byReal[[int]11].status -eq 'merged' -and $byReal[[int]11].selftest_head_verified -eq $true)
    Assert 'B3 BEHIND PR 12 updated (not merged this pass)' ($byReal[[int]12].action -eq 'update-base' -and $byReal[[int]12].status -eq 'updated')
    Assert 'B4 BEHIND conflict PR 13 reported as conflict with paths' ($byReal[[int]13].status -eq 'conflict' -and (@($byReal[[int]13].conflict_paths) -contains 'base.txt')) "detail=$($byReal[[int]13].detail) paths=$(@($byReal[[int]13].conflict_paths) -join ',')"
    Assert 'B5 missing worktree PR 14 still blocked' ($byReal[[int]14].status -eq 'blocked')
    Assert 'B6 selftest fail/pending PRs still skipped' ($byReal[[int]15].status -eq 'skipped' -and $byReal[[int]18].status -eq 'skipped')
    Assert 'B7 DIRTY PR 16 still conflict' ($byReal[[int]16].status -eq 'conflict')
    Assert 'B8 counts real (merged=1, updated=1, conflicts=2, blocked=1, skipped=4, errors=0)' (
        $jReal.counts.merged -eq 1 -and $jReal.counts.updated -eq 1 -and $jReal.counts.conflicts -eq 2 -and $jReal.counts.blocked -eq 1 -and $jReal.counts.skipped -eq 4 -and $jReal.counts.errors -eq 0 -and $jReal.counts.would_merge -eq 0 -and $jReal.counts.would_update -eq 0) "counts=$($jReal.counts | ConvertTo-Json -Compress)"
    Assert 'B9 top-level conflicts = PR 13 + PR 16' (@($jReal.conflicts).Count -eq 2 -and (@($jReal.conflicts | Sort-Object { $_.number } | ForEach-Object { [int]$_.number }) -join ',') -eq '13,16')

    $realLog = if (Test-Path -LiteralPath $callLog) { Get-Content -LiteralPath $callLog -Raw } else { '' }
    $mergeCalls = @($realLog -split "`r?`n" | Where-Object { $_ -match 'pr merge' })
    Assert 'B10 exactly one gh pr merge call (only CLEAN PR 11)' ($mergeCalls.Count -eq 1 -and $mergeCalls[0] -match 'pr merge 11 ' -and $mergeCalls[0] -notmatch 'pr merge 1[23]') "calls=$($mergeCalls -join ' | ')"
    Assert 'B11 gh pr merge uses --merge and --match-head-commit' ($mergeCalls[0] -match '--merge' -and $mergeCalls[0] -match '--match-head-commit' -and $mergeCalls[0] -match [regex]::Escape($cleanSha)) "call=$($mergeCalls[0])"
    Assert 'B12 never passes --admin' ($realLog -notmatch '--admin')

    $newBehindHead = (Invoke-Git @('-C', $wtBehind, 'rev-parse', 'HEAD')).Out.Trim()
    $originBehindAfter = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/behind')).Out.Trim()
    Assert 'B13 worktree HEAD advanced with merge commit' ($newBehindHead -ne $behindShaBefore -and $newBehindHead -ne $originBehindBefore) "before=$behindShaBefore after=$newBehindHead"
    Assert 'B14 merge commit contains previous branch tip and main' ((Invoke-Git @('-C', $wtBehind, 'merge-base', '--is-ancestor', $behindShaBefore, $newBehindHead)).Exit -eq 0 -and (Invoke-Git @('-C', $repo, 'merge-base', '--is-ancestor', $mainShaBefore, $newBehindHead)).Exit -eq 0)
    Assert 'B15 origin feat/behind was pushed the merge commit' ($originBehindAfter -eq $newBehindHead) "origin=$originBehindAfter head=$newBehindHead"
    Assert 'B16 worktree behind is clean after update' ([string]::IsNullOrWhiteSpace((Invoke-Git @('-C', $wtBehind, 'status', '--porcelain')).Out))
    $mainShaAfter = (Invoke-Git @('-C', $repo, 'rev-parse', 'main')).Out.Trim()
    $originMainAfter = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/main')).Out.Trim()
    Assert 'B17 main branch untouched (no direct push to main)' ($mainShaAfter -eq $mainShaBefore -and $originMainAfter -eq $mainShaBefore)
    $originConflictAfter = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/conflict')).Out.Trim()
    Assert 'B18 conflict branch not pushed / origin unchanged' ($originConflictAfter -eq $originConflictBefore)
    Assert 'B19 conflict worktree clean after merge --abort' ([string]::IsNullOrWhiteSpace((Invoke-Git @('-C', $wtConflict, 'status', '--porcelain')).Out) -and (Invoke-Git @('-C', $wtConflict, 'rev-parse', '-q', '--verify', 'MERGE_HEAD')).Exit -ne 0)
    Assert 'B20 conflict worktree HEAD unchanged' ((Invoke-Git @('-C', $wtConflict, 'rev-parse', 'HEAD')).Out.Trim() -eq $conflictShaBefore)

    Write-Host 'C. gh pr merge failure, missing gh, list failure'
    $singleList = Join-Path $work 'pr-single.json'
    Write-Fixture $singleList @($prList[0])
    $env:MOCK_GH_LIST_JSON = $singleList
    $env:MOCK_GH_MERGE_FAIL = '1'
    $rFail = Run-Queue -ExtraArgs @('-Once')
    $jFail = Read-Parsed $rFail
    Assert 'C1 gh pr merge failure -> exit 1 + error count=1' ($rFail.Exit -eq 1 -and $jFail -and $jFail.counts.errors -eq 1) "exit=$($rFail.Exit) out=$($rFail.Out)"
    Assert 'C2 failed PR result status=error with gh failure detail' ($jFail -and @($jFail.results)[0].status -eq 'error' -and @($jFail.results)[0].detail -like '*gh pr merge failed*')
    $env:MOCK_GH_MERGE_FAIL = ''

    $env:MOCK_GH_LIST_JSON = $listFile
    $rMissingGh = Invoke-MergeQueueProcess -QueueArgs @('-RepoPath', $repo, '-BaseBranch', 'main', '-GhExe', (Join-Path $work 'does-not-exist-gh.cmd'), '-Once', '-Json')
    $jMissingGh = Read-Parsed $rMissingGh
    Assert 'C3 missing gh CLI -> exit 2 fail closed' ($rMissingGh.Exit -eq 2 -and $jMissingGh -and $jMissingGh.gh_available -eq $false -and $jMissingGh.error -like '*gh CLI unavailable*') "exit=$($rMissingGh.Exit) out=$($rMissingGh.Out)"

    $env:MOCK_GH_LIST_JSON = (Join-Path $work 'missing-pr-list.json')
    $rListFail = Run-Queue -ExtraArgs @('-Once')
    $jListFail = Read-Parsed $rListFail
    Assert 'C4 gh pr list failure -> exit 2 fail closed' ($rListFail.Exit -eq 2 -and $jListFail -and $jListFail.error -like '*gh pr list failed*') "exit=$($rListFail.Exit) out=$($rListFail.Out)"
    $env:MOCK_GH_LIST_JSON = $listFile

    Write-Host 'D. Human report + canonical JSON'
    $rHuman = Invoke-MergeQueueProcess -QueueArgs @('-RepoPath', $repo, '-BaseBranch', 'main', '-GhExe', $mockGh, '-Once', '-DryRun')
    # Reuse the JSON requirement only for shape; human run uses env fixture list and must not regress.
    Assert 'D1 DryRun without -Json exits 0' ($rHuman.Exit -eq 0) "exit=$($rHuman.Exit) out=$($rHuman.Out)"
    Assert 'D2 human/JSON output has no CR bytes' ($rDry.Out -notmatch "`r" -and $jReal.Out -notmatch "`r")
    $rDryAgain = Run-Queue -ExtraArgs @('-Once', '-DryRun')
    Assert 'D3 identical DryRun input -> byte-identical JSON' ($rDryAgain.Out -eq $rDry.Out)

    Write-Host 'E. Base-update churn guard (active head CI / fresh selftest)'
    $churnList = Join-Path $work 'pr-churn.json'
    Write-Fixture $churnList @(
        [ordered]@{
            number = 21; title = 'T1168: behind PR with active head CI'; headRefName = 'feat/active-ci'; baseRefName = 'main'
            mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
            statusCheckRollup = @(
                [ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T11:00:00Z' },
                [ordered]@{ name = 'selftest-pwsh7'; status = 'IN_PROGRESS'; conclusion = ''; startedAt = '2026-12-31T12:04:30Z' }
            )
            headRefOid = $activeCiShaBefore; url = 'https://example.invalid/pr/21'
        },
        [ordered]@{
            number = 22; title = 'T1168: behind PR with fresh selftest'; headRefName = 'feat/fresh'; baseRefName = 'main'
            mergeStateStatus = 'BEHIND'; mergeable = 'MERGEABLE'; isDraft = $false
            statusCheckRollup = @(
                [ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS'; completedAt = '2026-12-31T12:04:00Z' }
            )
            headRefOid = $freshShaBefore; url = 'https://example.invalid/pr/22'
        }
    )
    $env:MOCK_GH_LIST_JSON = $churnList

    $rChurnDry = Run-Queue -ExtraArgs @('-Once', '-DryRun')
    $jChurnDry = Read-Parsed $rChurnDry
    $byChurnDry = Get-ResultsByNumber $jChurnDry
    Assert 'E1 active head CI -> update-base skipped (no would-update)' ($rChurnDry.Exit -eq 0 -and $byChurnDry[[int]21].action -eq 'update-base' -and $byChurnDry[[int]21].status -eq 'skipped' -and $byChurnDry[[int]21].detail -like '*head CI still active*selftest-pwsh7=IN_PROGRESS*') "result=$($byChurnDry[[int]21] | ConvertTo-Json -Compress)"
    Assert 'E2 fresh selftest (< default 10 min) -> update-base skipped' ($byChurnDry[[int]22].action -eq 'update-base' -and $byChurnDry[[int]22].status -eq 'skipped' -and $byChurnDry[[int]22].detail -like '*MinHeadAgeMinutes=10*') "result=$($byChurnDry[[int]22] | ConvertTo-Json -Compress)"
    Assert 'E3 churn dry-run counts would_update=0 skipped=2 errors=0' ($jChurnDry.counts.would_update -eq 0 -and $jChurnDry.counts.skipped -eq 2 -and $jChurnDry.counts.errors -eq 0 -and $jChurnDry.min_head_age_minutes -eq 10) "counts=$($jChurnDry.counts | ConvertTo-Json -Compress)"

    $rChurnConfig = Run-Queue -ExtraArgs @('-Once', '-DryRun', '-MinHeadAgeMinutes', '1')
    $jChurnConfig = Read-Parsed $rChurnConfig
    $byChurnConfig = Get-ResultsByNumber $jChurnConfig
    Assert 'E4 -MinHeadAgeMinutes 1 allows 1-min-old selftest (would-update)' ($rChurnConfig.Exit -eq 0 -and $byChurnConfig[[int]22].status -eq 'would-update' -and $jChurnConfig.min_head_age_minutes -eq 1) "result=$($byChurnConfig[[int]22] | ConvertTo-Json -Compress)"
    Assert 'E5 active head CI still skipped regardless of MinHeadAgeMinutes' ($byChurnConfig[[int]21].status -eq 'skipped' -and $jChurnConfig.counts.would_update -eq 1 -and $jChurnConfig.counts.skipped -eq 1) "counts=$($jChurnConfig.counts | ConvertTo-Json -Compress)"

    if (Test-Path -LiteralPath $callLog) { Remove-Item -LiteralPath $callLog -Force }
    $rChurnReal = Run-Queue -ExtraArgs @('-Once')
    $jChurnReal = Read-Parsed $rChurnReal
    $byChurnReal = Get-ResultsByNumber $jChurnReal
    $originActiveCiAfter = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/active-ci')).Out.Trim()
    $originFreshAfter = (Invoke-Git @('--git-dir', $originBare, 'rev-parse', 'refs/heads/feat/fresh')).Out.Trim()
    $activeCiHeadAfter = (Invoke-Git @('-C', $wtActiveCi, 'rev-parse', 'HEAD')).Out.Trim()
    $freshHeadAfter = (Invoke-Git @('-C', $wtFresh, 'rev-parse', 'HEAD')).Out.Trim()
    Assert 'E6 real pass: active CI + fresh selftest both skipped, nothing updated' ($rChurnReal.Exit -eq 0 -and $byChurnReal[[int]21].status -eq 'skipped' -and $byChurnReal[[int]22].status -eq 'skipped' -and $jChurnReal.counts.updated -eq 0 -and $jChurnReal.counts.skipped -eq 2) "counts=$($jChurnReal.counts | ConvertTo-Json -Compress)"
    Assert 'E7 no churn: origin feat/active-ci and feat/fresh unchanged' ($originActiveCiAfter -eq $originActiveCiBefore -and $originFreshAfter -eq $originFreshBefore) "active=$originActiveCiAfter/$originActiveCiBefore fresh=$originFreshAfter/$originFreshBefore"
    Assert 'E8 no churn: worktree HEADs unchanged and clean' ($activeCiHeadAfter -eq $activeCiShaBefore -and $freshHeadAfter -eq $freshShaBefore -and [string]::IsNullOrWhiteSpace((Invoke-Git @('-C', $wtActiveCi, 'status', '--porcelain')).Out) -and [string]::IsNullOrWhiteSpace((Invoke-Git @('-C', $wtFresh, 'status', '--porcelain')).Out))
    $churnLog = if (Test-Path -LiteralPath $callLog) { Get-Content -LiteralPath $callLog -Raw } else { '' }
    Assert 'E9 skipped churn PRs never call gh pr merge' ($churnLog -notmatch 'pr merge') "log=$churnLog"
    Write-Host 'F. Exact-head-SHA selftest check-run precheck'
    $goodSha = '1111111111111111111111111111111111111111'
    $failSha = '2222222222222222222222222222222222222222'
    $wrongSha = '3333333333333333333333333333333333333333'
    $otherSha = '4444444444444444444444444444444444444444'
    $emptySha = '5555555555555555555555555555555555555555'
    $apiFailSha = '6666666666666666666666666666666666666666'
    Write-CheckRuns -Sha $goodSha -Runs @(
        [ordered]@{ name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = $goodSha }
    )
    Write-CheckRuns -Sha $failSha -Runs @(
        [ordered]@{ name = 'selftest'; status = 'completed'; conclusion = 'failure'; head_sha = $failSha }
    )
    Write-CheckRuns -Sha $wrongSha -Runs @(
        [ordered]@{ name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = $goodSha }
    )
    Write-CheckRuns -Sha $otherSha -Runs @(
        [ordered]@{ name = 'build'; status = 'completed'; conclusion = 'success'; head_sha = $otherSha }
    )
    Write-Fixture (Join-Path $checkDir "checkruns-$emptySha.json") '{"total_count":0,"check_runs":[]}'
    Write-Fixture (Join-Path $checkDir "fail-$apiFailSha") '1'

    function New-CheckPr {
        param([int]$Number, [string]$Head, [string]$Sha)
        return [ordered]@{
            number = $Number; title = "E$Number check-run PR"; headRefName = $Head; baseRefName = 'main'
            mergeStateStatus = 'CLEAN'; mergeable = 'MERGEABLE'; isDraft = $false
            statusCheckRollup = @([ordered]@{ name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS' })
            headRefOid = $Sha; url = "https://example.invalid/pr/$Number"
        }
    }
    $checkPrs = @(
        (New-CheckPr 21 'feat/good-head' $goodSha),
        (New-CheckPr 22 'feat/fail-head' $failSha),
        (New-CheckPr 23 'feat/wrong-sha-head' $wrongSha),
        (New-CheckPr 24 'feat/other-name-head' $otherSha),
        (New-CheckPr 25 'feat/empty-head' $emptySha),
        (New-CheckPr 26 'feat/api-fail-head' $apiFailSha)
    )
    $checkList = Join-Path $work 'pr-checkruns.json'
    Write-Fixture $checkList $checkPrs
    $env:MOCK_GH_LIST_JSON = $checkList
    if (Test-Path -LiteralPath $callLog) { Remove-Item -LiteralPath $callLog -Force }
    $rCheck = Run-Queue -ExtraArgs @('-Once', '-DryRun')
    $jCheck = Read-Parsed $rCheck
    $byCheck = Get-ResultsByNumber $jCheck
    Assert 'F1 check-run DryRun exits 0' ($rCheck.Exit -eq 0 -and $null -ne $jCheck) "exit=$($rCheck.Exit) out=$($rCheck.Out)"
    Assert 'F2 selftest success on exact head -> would-merge + verified=true' ($byCheck[[int]21].action -eq 'merge' -and $byCheck[[int]21].status -eq 'would-merge' -and $byCheck[[int]21].selftest_head_verified -eq $true)
    Assert 'F3 selftest failure on head -> skipped selftest-not-on-head' ($byCheck[[int]22].status -eq 'skipped' -and $byCheck[[int]22].detail -eq 'selftest-not-on-head' -and $byCheck[[int]22].selftest_head_verified -eq $false)
    Assert 'F4 success on different head_sha -> skipped selftest-not-on-head' ($byCheck[[int]23].status -eq 'skipped' -and $byCheck[[int]23].detail -eq 'selftest-not-on-head' -and $byCheck[[int]23].selftest_head_verified -eq $false)
    Assert 'F5 other check-run name only -> skipped selftest-not-on-head' ($byCheck[[int]24].status -eq 'skipped' -and $byCheck[[int]24].detail -eq 'selftest-not-on-head')
    Assert 'F6 no check-runs -> skipped selftest-not-on-head' ($byCheck[[int]25].status -eq 'skipped' -and $byCheck[[int]25].detail -eq 'selftest-not-on-head')
    Assert 'F7 gh api failure -> skipped selftest-not-on-head (fail closed)' ($byCheck[[int]26].status -eq 'skipped' -and $byCheck[[int]26].detail -eq 'selftest-not-on-head' -and $byCheck[[int]26].selftest_head_verified -eq $false)
    Assert 'F8 counts (would_merge=1, skipped=5, errors=0)' (
        $jCheck.counts.would_merge -eq 1 -and $jCheck.counts.skipped -eq 5 -and $jCheck.counts.merged -eq 0 -and $jCheck.counts.errors -eq 0) "counts=$($jCheck.counts | ConvertTo-Json -Compress)"
    $checkLog = if (Test-Path -LiteralPath $callLog) { Get-Content -LiteralPath $callLog -Raw } else { '' }
    $apiCalls = @($checkLog -split "`r?`n" | Where-Object { $_ -match '^api ' })
    $expectedEndpoints = @($goodSha, $failSha, $wrongSha, $otherSha, $emptySha, $apiFailSha | ForEach-Object { "api repos/Test/Repo/commits/$_/check-runs" })
    $missingEndpoints = @($expectedEndpoints | Where-Object { $apiCalls -notcontains $_ })
    Assert 'F9 exact check-runs endpoint queried for each candidate head' ($apiCalls.Count -eq 6 -and $missingEndpoints.Count -eq 0) "calls=$($apiCalls -join ' | ')"
    Assert 'F10 DryRun never calls gh pr merge on unverified heads' ($checkLog -notmatch 'pr merge')

    $badList = Join-Path $work 'pr-checkruns-bad.json'
    Write-Fixture $badList @($checkPrs[1], $checkPrs[2], $checkPrs[3], $checkPrs[4], $checkPrs[5])
    $env:MOCK_GH_LIST_JSON = $badList
    if (Test-Path -LiteralPath $callLog) { Remove-Item -LiteralPath $callLog -Force }
    $rCheckReal = Run-Queue -ExtraArgs @('-Once')
    $jCheckReal = Read-Parsed $rCheckReal
    Assert 'F11 real pass with only unverified heads exits 0 and skips all' ($rCheckReal.Exit -eq 0 -and $jCheckReal -and $jCheckReal.counts.skipped -eq 5 -and $jCheckReal.counts.merged -eq 0 -and $jCheckReal.counts.errors -eq 0) "exit=$($rCheckReal.Exit) out=$($rCheckReal.Out)"
    $checkRealLog = if (Test-Path -LiteralPath $callLog) { Get-Content -LiteralPath $callLog -Raw } else { '' }
    Assert 'F12 real pass never calls gh pr merge when selftest not on head' ($checkRealLog -notmatch 'pr merge')
    $env:MOCK_GH_LIST_JSON = $listFile
}
finally {
    $env:MOCK_GH_LIST_JSON = $prevList
    $env:MOCK_GH_CALL_LOG = $prevLog
    $env:MOCK_GH_MERGE_FAIL = $prevMergeFail
    $env:MOCK_GH_CHECKRUNS_DIR = $prevCheckDir
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
Write-Host ("merge-queue tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
