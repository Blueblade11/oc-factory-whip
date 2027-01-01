#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic zero-inference merge queue for open pull requests.

.DESCRIPTION
    Single pass over open pull requests (via the `gh` CLI):
      - BEHIND PRs whose `selftest` check passed and that are mergeable have
        their base updated through an existing linked git worktree:
          git -C <worktree> fetch origin <base>
          git -C <worktree> merge --no-edit <remote>/<base>
          git -C <worktree> push <remote> HEAD:refs/heads/<head>
        Merge conflicts are aborted and reported explicitly with conflict paths.
      - CLEAN PRs whose `selftest` check passed and that are mergeable are
        first verified against the head commit's own check-runs
        (`gh api repos/<owner>/<repo>/commits/<headRefOid>/check-runs`,
        requiring a `selftest` run with conclusion `success` on that head SHA);
        unverified heads are skipped with reason `selftest-not-on-head`.
        Verified PRs are merged through the PR merge API (`gh pr merge --merge`).
        The helper never passes --admin, never force-pushes, and never bypasses
        checks.
      - DIRTY PRs are reported as conflicts without touching git.
      - PRs that do not satisfy every condition are reported as skipped with an
        explicit reason.

    Never merges an updated PR in the same pass: after the base update CI must
    re-run `selftest` and the PR must become CLEAN on the new head. This keeps
    the merge queue from blocking on CI: it returns a plan/report immediately.

    Exit codes:
      0  pass completed (including reported conflicts / skipped / dry-run)
      1  one or more git or gh command failures
      2  usage, missing gh CLI, or PR list query failure

.PARAMETER RepoPath
    Repository root or linked worktree used for `git worktree list` (default:
    repository containing this script).

.PARAMETER Repo
    owner/name passed to gh --repo (optional; gh infers from the repository).

.PARAMETER BaseBranch
    Base branch name (default main).

.PARAMETER Remote
    Git remote used for fetch/push (default origin).

.PARAMETER GhExe
    gh executable (test seam; default gh).

.PARAMETER Limit
    Maximum open PRs to inspect (default 100).

.PARAMETER Now
    Fixed ISO-8601 clock value for deterministic runs.

.PARAMETER MinHeadAgeMinutes
    Minimum minutes since the last `selftest` completion (default 10) before a
    BEHIND PR may have its base updated. Prevents base-update churn that would
    invalidate a fresh `selftest` head SHA before CI can settle. Also skips any
    PR whose head CI is still active (IN_PROGRESS/PENDING/QUEUED/WAITING/
    REQUESTED/EXPECTED). Use 0 to disable the age guard.

.PARAMETER DryRun
    Read-only plan: query PRs and resolve worktrees, but never run merge,
    fetch, push, or `gh pr merge`.

.PARAMETER Once
    Explicit single pass (the default; accepted for scheduler clarity).

.PARAMETER Json
    Emit compact canonical JSON instead of text.

.EXAMPLE
    pwsh tools/merge-queue.ps1 -RepoPath . -Once -DryRun

.EXAMPLE
    pwsh tools/merge-queue.ps1 -RepoPath . -Repo Blueblade11/oc-factory-whip -Once -Json
#>
[CmdletBinding()]
param(
    [string]$RepoPath = '',
    [string]$Repo = '',
    [string]$BaseBranch = 'main',
    [string]$Remote = 'origin',
    [string]$GhExe = 'gh',
    [int]$Limit = 100,
    [int]$MinHeadAgeMinutes = 10,
    [string]$Now = '',
    [switch]$DryRun,
    [switch]$Once,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$script:MergeToolsDir = $PSScriptRoot

function Get-MergeProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function ConvertTo-MergeStringArray {
    param($Value)
    $out = @()
    foreach ($v in @($Value)) {
        if ($null -eq $v) { continue }
        $s = [string]$v
        if ($s -ne '') { $out += $s }
    }
    return @($out)
}

function Invoke-MergeCommand {
    param([string]$Exe, [string[]]$ArgList)
    $lines = @()
    $code = 127
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $Exe @ArgList 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    catch {
        $lines = @($_.Exception.Message)
        $code = 127
    }
    finally {
        $ErrorActionPreference = $prev
    }
    return [ordered]@{
        exitCode = [int]$code
        text     = (@($lines) -join "`n").Trim()
        lines    = @($lines)
    }
}

function Get-MergeSelftestState {
    param($Pr)
    $rollup = Get-MergeProp $Pr 'statusCheckRollup' $null
    if ($null -eq $rollup) { return 'unknown' }
    $found = $false
    $passed = $false
    $failed = $false
    foreach ($c in @($rollup)) {
        if ($null -eq $c) { continue }
        $name = [string](Get-MergeProp $c 'name' '')
        if ([string]::IsNullOrWhiteSpace($name)) { $name = [string](Get-MergeProp $c 'context' '') }
        if ($name -ne 'selftest') { continue }
        $found = $true
        $conclusion = [string](Get-MergeProp $c 'conclusion' '')
        $state = [string](Get-MergeProp $c 'state' '')
        if ($conclusion -in @('FAILURE', 'CANCELLED', 'TIMED_OUT', 'ACTION_REQUIRED', 'STARTUP_FAILURE') -or $state -in @('FAILURE', 'ERROR')) {
            $failed = $true
        }
        elseif ($conclusion -eq 'SUCCESS' -or $state -eq 'SUCCESS') {
            $passed = $true
        }
    }
    if ($failed) { return 'fail' }
    if ($passed) { return 'pass' }
    if ($found) { return 'pending' }
    return 'missing'
}

function Get-MergeActiveHeadCi {
    param($Pr)
    $rollup = Get-MergeProp $Pr 'statusCheckRollup' $null
    if ($null -eq $rollup) { return @() }
    $active = @()
    foreach ($c in @($rollup)) {
        if ($null -eq $c) { continue }
        $name = [string](Get-MergeProp $c 'name' '')
        if ([string]::IsNullOrWhiteSpace($name)) { $name = [string](Get-MergeProp $c 'context' '') }
        if ([string]::IsNullOrWhiteSpace($name)) { $name = 'check' }
        $status = ([string](Get-MergeProp $c 'status' '')).ToUpperInvariant()
        $state = ([string](Get-MergeProp $c 'state' '')).ToUpperInvariant()
        $label = ''
        if ($status -in @('IN_PROGRESS', 'PENDING', 'QUEUED', 'WAITING', 'REQUESTED')) { $label = $status }
        elseif ($state -in @('PENDING', 'EXPECTED')) { $label = $state }
        if ($label -ne '') { $active += "$name=$label" }
    }
    return @($active)
}

function Get-MergeSelftestCompletedAt {
    param($Pr)
    $rollup = Get-MergeProp $Pr 'statusCheckRollup' $null
    if ($null -eq $rollup) { return $null }
    $latest = $null
    foreach ($c in @($rollup)) {
        if ($null -eq $c) { continue }
        $name = [string](Get-MergeProp $c 'name' '')
        if ([string]::IsNullOrWhiteSpace($name)) { $name = [string](Get-MergeProp $c 'context' '') }
        if ($name -ne 'selftest') { continue }
        $utc = $null
        foreach ($prop in @('completedAt', 'startedAt', 'createdAt')) {
            $raw = Get-MergeProp $c $prop $null
            if ($null -eq $raw) { continue }
            if ($raw -is [DateTimeOffset]) {
                $utc = $raw.ToUniversalTime()
                break
            }
            if ($raw -is [DateTime]) {
                $dt = [DateTime]$raw
                if ($dt.Kind -eq [DateTimeKind]::Unspecified) { $dt = [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
                $utc = [DateTimeOffset]$dt.ToUniversalTime()
                break
            }
            $stamp = [string]$raw
            if ([string]::IsNullOrWhiteSpace($stamp)) { continue }
            $parsed = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($stamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
                $utc = $parsed.ToUniversalTime()
                break
            }
        }
        if ($null -ne $utc) {
            if ($null -eq $latest -or $utc -gt $latest) { $latest = $utc }
        }
    }
    return $latest
}

function Get-MergeHeadSelftestVerified {
    param([string]$GhPath, [string]$RepoName, [string]$HeadOid)
    if ([string]::IsNullOrWhiteSpace($HeadOid)) { return $false }
    $repoSlug = $RepoName
    if ([string]::IsNullOrWhiteSpace($repoSlug)) { $repoSlug = '{owner}/{repo}' }
    $endpoint = "repos/$repoSlug/commits/$HeadOid/check-runs"
    $run = Invoke-MergeCommand -Exe $GhPath -ArgList @('api', $endpoint)
    if ($run.exitCode -ne 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($run.text)) { return $false }
    $parsed = $null
    try { $parsed = $run.text | ConvertFrom-Json -ErrorAction Stop }
    catch { return $false }
    $runs = Get-MergeProp $parsed 'check_runs' $null
    if ($null -eq $runs) { return $false }
    foreach ($cr in @($runs)) {
        if ($null -eq $cr) { continue }
        $name = [string](Get-MergeProp $cr 'name' '')
        if ($name -ne 'selftest') { continue }
        $conclusion = [string](Get-MergeProp $cr 'conclusion' '')
        if ($conclusion -ne 'success') { continue }
        $checkSha = [string](Get-MergeProp $cr 'head_sha' '')
        if (-not [string]::IsNullOrWhiteSpace($checkSha) -and $checkSha -ne $HeadOid) { continue }
        return $true
    }
    return $false
}

function Get-MergeWorktrees {
    param([string]$RepoFull)
    $r = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $RepoFull, 'worktree', 'list', '--porcelain')
    if ($r.exitCode -ne 0) { return @() }
    $list = @()
    $curPath = $null
    $curBranch = $null
    $curHead = $null
    foreach ($line in ($r.text -split "`r?`n")) {
        if ($line -match '^worktree (.+)$') {
            $curPath = $Matches[1].Trim()
            $curBranch = $null
            $curHead = $null
        }
        elseif ($line -match '^branch refs/heads/(.+)$') {
            $curBranch = $Matches[1].Trim()
        }
        elseif ($line -match '^HEAD (.+)$') {
            $curHead = $Matches[1].Trim()
        }
        elseif ([string]::IsNullOrWhiteSpace($line) -and -not [string]::IsNullOrWhiteSpace($curPath)) {
            $list += [pscustomobject]@{ Path = $curPath; Branch = $curBranch; Head = $curHead }
            $curPath = $null
            $curBranch = $null
            $curHead = $null
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($curPath)) {
        $list += [pscustomobject]@{ Path = $curPath; Branch = $curBranch; Head = $curHead }
    }
    return @($list)
}

function Find-MergeWorktree {
    param($Worktrees, [string]$Branch)
    foreach ($w in @($Worktrees)) {
        if ($null -eq $w) { continue }
        if (-not [string]::IsNullOrWhiteSpace($w.Branch) -and [string]$w.Branch -eq $Branch) { return $w }
    }
    return $null
}

function ConvertTo-MergeCanonicalJson {
    param($Obj)
    $json = $Obj | ConvertTo-Json -Depth 20 -Compress
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    return $json
}

function Get-MergeInstant {
    param([string]$FixedNow)
    if (-not [string]::IsNullOrWhiteSpace($FixedNow)) {
        $parsed = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($FixedNow, [ref]$parsed)) { return $parsed.ToUniversalTime() }
        throw "invalid -Now timestamp: $FixedNow"
    }
    return [DateTimeOffset]::UtcNow
}

function Invoke-MergeQueue {
    param(
        [string]$RepoFull,
        [string]$RepoName,
        [string]$Base,
        [string]$RemoteName,
        [string]$GhPath,
        [int]$PrLimit,
        [int]$MinHeadAge,
        [DateTimeOffset]$Clock,
        [bool]$DryRunFlag
    )
    $at = $Clock.ToUniversalTime().ToString('o')
    $counts = [ordered]@{
        merged       = 0
        updated      = 0
        would_merge  = 0
        would_update = 0
        conflicts    = 0
        skipped      = 0
        blocked      = 0
        errors       = 0
    }
    $results = @()
    $conflicts = @()

    $doc = [ordered]@{
        generated_at = $at
        repo         = $RepoName
        repo_path    = $RepoFull
        base_branch  = $Base
        remote       = $RemoteName
        min_head_age_minutes = $MinHeadAge
        dry_run      = [bool]$DryRunFlag
        gh_available = $false
        results      = @()
        conflicts    = @()
        counts       = $counts
        error        = ''
    }

    $ver = Invoke-MergeCommand -Exe $GhPath -ArgList @('--version')
    if ($ver.exitCode -ne 0) {
        $doc.error = "gh CLI unavailable ('$GhPath' --version exit $($ver.exitCode)): $($ver.text)"
        return [ordered]@{ document = $doc; exitCode = 2 }
    }
    $doc.gh_available = $true

    $fields = 'number,title,headRefName,baseRefName,mergeStateStatus,mergeable,isDraft,statusCheckRollup,headRefOid,url'
    $listArgs = @('pr', 'list', '--state', 'open', '--limit', [string]$PrLimit, '--json', $fields)
    if (-not [string]::IsNullOrWhiteSpace($RepoName)) { $listArgs += @('--repo', $RepoName) }
    $listRun = Invoke-MergeCommand -Exe $GhPath -ArgList $listArgs
    if ($listRun.exitCode -ne 0) {
        $doc.error = "gh pr list failed (exit $($listRun.exitCode)): $($listRun.text)"
        return [ordered]@{ document = $doc; exitCode = 2 }
    }
    $prs = @()
    if (-not [string]::IsNullOrWhiteSpace($listRun.text)) {
        try {
            $parsed = $listRun.text | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed) { $prs = @($parsed) }
        }
        catch {
            $doc.error = "gh pr list returned unparseable JSON: $($_.Exception.Message)"
            return [ordered]@{ document = $doc; exitCode = 2 }
        }
    }

    $worktrees = @()
    $worktreesLoaded = $false

    foreach ($pr in $prs) {
        $number = 0
        try { $number = [int](Get-MergeProp $pr 'number' 0) } catch { $number = 0 }
        $title = [string](Get-MergeProp $pr 'title' '')
        $head = [string](Get-MergeProp $pr 'headRefName' '')
        $prBase = [string](Get-MergeProp $pr 'baseRefName' '')
        $state = [string](Get-MergeProp $pr 'mergeStateStatus' '')
        $mergeable = [string](Get-MergeProp $pr 'mergeable' '')
        $hasMergeable = $false
        if ($pr -is [System.Collections.IDictionary]) { $hasMergeable = $pr.Contains('mergeable') }
        else { $hasMergeable = $null -ne $pr.PSObject.Properties['mergeable'] }
        $isDraft = [bool](Get-MergeProp $pr 'isDraft' $false)
        $url = [string](Get-MergeProp $pr 'url' '')
        $headOid = [string](Get-MergeProp $pr 'headRefOid' '')
        $selftest = Get-MergeSelftestState -Pr $pr

        $res = [ordered]@{
            number            = $number
            title             = $title
            head              = $head
            base              = $prBase
            mergeStateStatus  = $state
            mergeable         = $mergeable
            selftest          = $selftest
            selftest_head_verified = $false
            action            = 'none'
            status            = 'skipped'
            worktree          = ''
            conflict_paths    = @()
            detail            = ''
            url               = $url
        }

        if ($prBase -ne $Base) {
            $res.detail = "base '$prBase' does not match configured base '$Base'"
            $counts.skipped++
            $results += $res
            continue
        }
        if ($isDraft) {
            $res.detail = 'draft PR'
            $counts.skipped++
            $results += $res
            continue
        }
        if ($state -eq 'DIRTY') {
            $res.action = 'report-conflict'
            $res.status = 'conflict'
            $res.detail = 'mergeStateStatus=DIRTY (PR conflicts with base branch)'
            $counts.conflicts++
            $conflicts += [ordered]@{ number = $number; head = $head; kind = 'dirty'; paths = @(); detail = $res.detail }
            $results += $res
            continue
        }
        if ($selftest -ne 'pass') {
            $res.detail = "selftest check state=$selftest"
            $counts.skipped++
            $results += $res
            continue
        }
        if ($hasMergeable -and $mergeable -ne 'MERGEABLE') {
            $res.detail = "mergeable=$mergeable"
            $counts.skipped++
            $results += $res
            continue
        }

        if ($state -eq 'CLEAN') {
            $res.action = 'merge'
            $headVerified = Get-MergeHeadSelftestVerified -GhPath $GhPath -RepoName $RepoName -HeadOid $headOid
            $res.selftest_head_verified = [bool]$headVerified
            if (-not $headVerified) {
                $res.status = 'skipped'
                $res.detail = 'selftest-not-on-head'
                $counts.skipped++
                $results += $res
                continue
            }
            $mergeArgs = @('pr', 'merge', [string]$number, '--merge')
            if (-not [string]::IsNullOrWhiteSpace($RepoName)) { $mergeArgs += @('--repo', $RepoName) }
            if (-not [string]::IsNullOrWhiteSpace($headOid)) { $mergeArgs += @('--match-head-commit', $headOid) }
            if ($DryRunFlag) {
                $res.status = 'would-merge'
                $res.detail = 'mergeStateStatus=CLEAN; selftest pass; would call gh pr merge --merge'
                $counts.would_merge++
                $results += $res
                continue
            }
            $mergeRun = Invoke-MergeCommand -Exe $GhPath -ArgList $mergeArgs
            if ($mergeRun.exitCode -eq 0) {
                $res.status = 'merged'
                $res.detail = 'merged via PR merge API (gh pr merge --merge)'
                $counts.merged++
            }
            else {
                $res.status = 'error'
                $res.detail = "gh pr merge failed (exit $($mergeRun.exitCode)): $($mergeRun.text)"
                $counts.errors++
            }
            $results += $res
            continue
        }

        if ($state -eq 'BEHIND') {
            $res.action = 'update-base'
            $activeChecks = @(Get-MergeActiveHeadCi -Pr $pr)
            if ($activeChecks.Count -gt 0) {
                $res.status = 'skipped'
                $res.detail = "head CI still active ($($activeChecks -join ', ')); deferring update-base until CI settles"
                $counts.skipped++
                $results += $res
                continue
            }
            if ($MinHeadAge -gt 0) {
                $selftestAt = Get-MergeSelftestCompletedAt -Pr $pr
                if ($null -eq $selftestAt) {
                    $res.status = 'skipped'
                    $res.detail = "selftest completion time unknown (cannot enforce MinHeadAgeMinutes=$MinHeadAge); deferring update-base"
                    $counts.skipped++
                    $results += $res
                    continue
                }
                $ageMinutes = ($Clock.ToUniversalTime() - $selftestAt).TotalMinutes
                if ($ageMinutes -lt $MinHeadAge) {
                    $ageText = [Math]::Round($ageMinutes, 2).ToString([System.Globalization.CultureInfo]::InvariantCulture)
                    $res.status = 'skipped'
                    $res.detail = "selftest completed $ageText min ago (< MinHeadAgeMinutes=$MinHeadAge); deferring update-base"
                    $counts.skipped++
                    $results += $res
                    continue
                }
            }
            if (-not $worktreesLoaded) {
                $worktrees = @(Get-MergeWorktrees -RepoFull $RepoFull)
                $worktreesLoaded = $true
            }
            $wt = Find-MergeWorktree -Worktrees $worktrees -Branch $head
            if ($null -eq $wt) {
                $res.status = 'blocked'
                $res.detail = "no linked worktree found for branch '$head' (cannot update base)"
                $counts.blocked++
                $results += $res
                continue
            }
            $res.worktree = [string]$wt.Path
            $dirty = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'status', '--porcelain')
            if ($dirty.exitCode -ne 0) {
                $res.status = 'error'
                $res.detail = "git status failed in worktree: $($dirty.text)"
                $counts.errors++
                $results += $res
                continue
            }
            if (-not [string]::IsNullOrWhiteSpace($dirty.text)) {
                $res.status = 'blocked'
                $res.detail = 'worktree has uncommitted changes (refusing to update base)'
                $counts.blocked++
                $results += $res
                continue
            }
            if ($DryRunFlag) {
                $res.status = 'would-update'
                $res.detail = "would fetch $RemoteName $Base, merge --no-edit $RemoteName/$Base, push $RemoteName HEAD:refs/heads/$head"
                $counts.would_update++
                $results += $res
                continue
            }

            $beforeRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'rev-parse', 'HEAD')
            $beforeHead = ''
            if ($beforeRun.exitCode -eq 0) { $beforeHead = $beforeRun.text.Trim() }

            $fetchRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'fetch', $RemoteName, $Base)
            if ($fetchRun.exitCode -ne 0) {
                $res.status = 'error'
                $res.detail = "git fetch $RemoteName $Base failed (exit $($fetchRun.exitCode)): $($fetchRun.text)"
                $counts.errors++
                $results += $res
                continue
            }
            $mergeRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, '-c', 'commit.gpgsign=false', 'merge', '--no-edit', "$RemoteName/$Base")
            if ($mergeRun.exitCode -ne 0) {
                $pathRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'diff', '--name-only', '--diff-filter=U')
                $paths = @()
                if ($pathRun.exitCode -eq 0) { $paths = @(ConvertTo-MergeStringArray ($pathRun.text -split "`r?`n")) }
                $inMerge = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'rev-parse', '-q', '--verify', 'MERGE_HEAD')
                $wasConflict = ($inMerge.exitCode -eq 0) -or ($paths.Count -gt 0)
                if ($wasConflict) {
                    $abortRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'merge', '--abort')
                    $res.status = 'conflict'
                    $res.action = 'update-base'
                    $res.conflict_paths = @($paths)
                    $detailText = ''
                    if ($paths.Count -gt 0) { $detailText = "merge conflict in: $($paths -join ', ')" }
                    else { $detailText = "merge conflict: $($mergeRun.text)" }
                    if ($abortRun.exitCode -ne 0) { $detailText = "$detailText (merge --abort failed: $($abortRun.text))" }
                    $res.detail = $detailText
                    $counts.conflicts++
                    $conflicts += [ordered]@{ number = $number; head = $head; kind = 'merge-conflict'; paths = @($paths); detail = $detailText }
                }
                else {
                    $res.status = 'error'
                    $res.detail = "git merge failed (exit $($mergeRun.exitCode)): $($mergeRun.text)"
                    $counts.errors++
                }
                $results += $res
                continue
            }
            $afterRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'rev-parse', 'HEAD')
            $afterHead = ''
            if ($afterRun.exitCode -eq 0) { $afterHead = $afterRun.text.Trim() }
            if ($afterHead -eq $beforeHead -and -not [string]::IsNullOrWhiteSpace($afterHead)) {
                $res.status = 'up-to-date'
                $res.detail = "branch already contains $RemoteName/$Base; nothing pushed"
                $counts.updated++
                $results += $res
                continue
            }
            $pushRun = Invoke-MergeCommand -Exe 'git' -ArgList @('-C', $wt.Path, 'push', $RemoteName, "HEAD:refs/heads/$head")
            if ($pushRun.exitCode -ne 0) {
                $res.status = 'error'
                $res.detail = "git push $RemoteName HEAD:refs/heads/$head failed (exit $($pushRun.exitCode)): $($pushRun.text)"
                $counts.errors++
                $results += $res
                continue
            }
            $res.status = 'updated'
            $res.detail = "merged $RemoteName/$Base into $head and pushed $afterHead"
            $counts.updated++
            $results += $res
            continue
        }

        $res.detail = "mergeStateStatus=$state (not eligible)"
        $counts.skipped++
        $results += $res
    }

    $doc.results = @($results)
    $doc.conflicts = @($conflicts)
    $exitCode = 0
    if ([int]$counts.errors -gt 0) { $exitCode = 1 }
    return [ordered]@{ document = $doc; exitCode = $exitCode }
}

function Write-MergeReport {
    param($Document, [bool]$AsJson)
    if ($AsJson) {
        Write-Output (ConvertTo-MergeCanonicalJson $Document)
        return
    }
    Write-Output ("merge-queue: dry_run={0} base={1} results={2} merged={3} updated={4} conflicts={5} skipped={6} blocked={7} errors={8}" -f `
        $Document.dry_run, $Document.base_branch, @($Document.results).Count, `
        $Document.counts.merged, $Document.counts.updated, $Document.counts.conflicts, `
        $Document.counts.skipped, $Document.counts.blocked, $Document.counts.errors)
    if ($Document.error) { Write-Output ("  error: " + $Document.error) }
    foreach ($r in @($Document.results)) {
        $line = "  PR #{0} [{1}/{2}] {3} state={4} selftest={5}" -f $r.number, $r.action, $r.status, $r.head, $r.mergeStateStatus, $r.selftest
        if ($r.worktree) { $line += " worktree=$($r.worktree)" }
        if ($r.detail) { $line += " - $($r.detail)" }
        Write-Output $line
        foreach ($p in @($r.conflict_paths)) { Write-Output ("    conflict: " + $p) }
    }
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------
if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ([string]::IsNullOrWhiteSpace($RepoPath)) {
            $repoFull = [System.IO.Path]::GetFullPath((Join-Path $script:MergeToolsDir '..'))
        }
        else {
            $repoFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepoPath)
        }
        if (-not (Test-Path -LiteralPath $repoFull -PathType Container)) {
            [Console]::Error.WriteLine("merge-queue: repo path not found: $repoFull")
            exit 2
        }
        if ($MinHeadAgeMinutes -lt 0) {
            [Console]::Error.WriteLine('merge-queue: MinHeadAgeMinutes must be >= 0')
            exit 2
        }
        $clock = Get-MergeInstant -FixedNow $Now
        $run = Invoke-MergeQueue -RepoFull $repoFull -RepoName $Repo -Base $BaseBranch -RemoteName $Remote `
            -GhPath $GhExe -PrLimit $Limit -MinHeadAge $MinHeadAgeMinutes -Clock $clock -DryRunFlag ([bool]$DryRun)
        Write-MergeReport -Document $run.document -AsJson ([bool]$Json)
        exit $run.exitCode
    }
    catch {
        [Console]::Error.WriteLine("merge-queue: $($_.Exception.Message)")
        exit 2
    }
}
