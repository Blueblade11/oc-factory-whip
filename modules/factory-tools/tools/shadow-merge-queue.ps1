#Requires -Version 5.1
<#
.SYNOPSIS
    Shadow integration queue: pre-merge admitted PR branches locally before the
    serial PR merges (T319, issue #375; follow-through on T305/#349, T306/#351).

.DESCRIPTION
    Option Q3 (hybrid shadow queue) from the swarm architecture design
    (.harness/evidence/T306/SWARM-ARCHITECTURE-DESIGN.md, section 3.3 and 5.2):
    keep per-PR policy and PR-API merges, but run a local shadow integration of
    the next K admitted branches ahead of the orchestrator's serial merge step,
    so merge conflicts and broken integrations are found BEFORE a real PR is
    merged.

    For each run the helper:

      1. resolves -BaseRef and every -Branches entry to a commit (all must
         exist; nothing is fetched - run git fetch first if the refs must be
         current);
      2. creates a detached temporary git worktree at the base commit;
      3. merges the branches in the given order (--no-ff), recording per branch
         whether it pre-merged or conflicted. A conflicting branch is ejected
         and the rest of the queue is still tried, so one run shows every
         branch's status. Conflict paths are reported.
      4. optionally runs -CheckCommand inside the shadow worktree (the
         integrated tree) and records its exit code;
      5. emits a deterministic JSON/text report (merge order, conflicts, check
         result, recommendation) and removes the worktree.

    It NEVER pushes, never merges or closes a real PR, never changes branch
    protection and never writes to the source working tree or its refs. The
    orchestrator still merges the real PRs through the PR API, in the validated
    order.

    Determinism: merge commits in the shadow worktree use a fixed identity and
    fixed author/committer dates, so the same repo state and branch order give
    the same report bytes. -CheckCommand output is included and is only as
    deterministic as the command itself.

    This is a pre-flight aid, not a gate replacement: G1-G8 and the
    merge-admission / merge-readiness records still decide every real merge
    (docs/workflow/autonomous-merge-policy.md).

.PARAMETER Branches
    Branch names or any git commit-ish, in intended merge order. They must
    already resolve in -RepoPath.

.PARAMETER BaseRef
    Integration base. Default origin/main.

.PARAMETER RepoPath
    Repository to read refs from. Default: the current directory.

.PARAMETER CheckCommand
    Optional PowerShell command run in the shadow worktree after the
    pre-merges. Exit code 0 = pass; any other exit code blocks the
    recommendation. It runs synchronously (no timeout) in a child PowerShell of
    the same edition.

.PARAMETER Json
    Emit the JSON report instead of the text report.

.PARAMETER ReportPath
    Also write the JSON report to this file.

.PARAMETER KeepShadow
    Keep the temporary shadow worktree (debugging) and print its path to
    stderr. The caller must remove it with: git worktree remove --force <path>

.EXAMPLE
    pwsh tools/shadow-merge-queue.ps1 -Branches worktree-a,worktree-b

.EXAMPLE
    pwsh tools/shadow-merge-queue.ps1 -Branches worktree-a,worktree-b `
        -CheckCommand 'pwsh -NoProfile -File tools/module-layout-tests.ps1' -Json

.OUTPUTS
    Text report (default) or JSON (-Json). Exit codes: 0 = merge recommended,
    1 = do not merge (conflict or check failure), 2 = usage/environment error.

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string[]]$Branches = @(),
    [string]$BaseRef = 'origin/main',
    [string]$RepoPath = '.',
    [string]$CheckCommand,
    [switch]$Json,
    [string]$ReportPath,
    [switch]$KeepShadow
)

$script:ShadowFixedDate = '2000-01-01T00:00:00 +0000'
$script:ShadowMaxCheckOutputLines = 40

function Invoke-ShadowGit {
    # Native git wrapper: keeps stderr from becoming a terminating error under
    # $ErrorActionPreference = 'Stop' on Windows PowerShell 5.1 and always
    # returns the exit code.
    param([string]$Repo, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Repo) { $out = & git -C $Repo @GitArgs 2>&1 | Out-String }
        else { $out = & git @GitArgs 2>&1 | Out-String }
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Output = ([string]$out).TrimEnd(); ExitCode = $code }
}

function Resolve-ShadowCommit {
    # Full commit SHA for a ref, or $null when it does not resolve.
    param([string]$Repo, [string]$Ref)
    if (-not $Ref) { return $null }
    $r = Invoke-ShadowGit -Repo $Repo -GitArgs @('rev-parse', '--verify', '--quiet', "$Ref^{commit}")
    if ($r.ExitCode -ne 0) { return $null }
    return $r.Output.Trim()
}

function Get-ShadowConflictPaths {
    # Unmerged paths of the current (failed) merge, ordinal-sorted.
    param([string]$ShadowDir)
    $r = Invoke-ShadowGit -Repo $ShadowDir -GitArgs @('diff', '--name-only', '--diff-filter=U')
    if ($r.ExitCode -ne 0) { return @() }
    $paths = @($r.Output -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $sorted = [string[]]$paths
    [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    return @($sorted)
}

function Invoke-ShadowMergeQueue {
    <#
    .SYNOPSIS
        Run the shadow integration queue and return the report object.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Branches = @(),
        [string]$BaseRef = 'origin/main',
        [string]$RepoPath = '.',
        [string]$CheckCommand,
        [switch]$KeepShadow
    )
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git was not found on PATH' }
    # Each entry may itself be comma-separated ("-Branches a,b" from a -File
    # invocation arrives as one string); comma is the documented separator.
    $branchList = @($Branches | ForEach-Object { [string]$_ -split ',' } |
        Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
    if ($branchList.Count -lt 1) { throw 'at least one branch is required: -Branches a,b,...' }
    if (-not $BaseRef) { throw '-BaseRef must not be empty' }
    $repoFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepoPath)
    if (-not (Test-Path -LiteralPath $repoFull -PathType Container)) { throw "repo path not found: $repoFull" }
    $probe = Invoke-ShadowGit -Repo $repoFull -GitArgs @('rev-parse', '--git-dir')
    if ($probe.ExitCode -ne 0) { throw "not a git repository: $repoFull" }

    $baseCommit = Resolve-ShadowCommit -Repo $repoFull -Ref $BaseRef
    if (-not $baseCommit) { throw "base ref does not resolve to a commit: $BaseRef" }

    $entries = @()
    for ($i = 0; $i -lt $branchList.Count; $i++) {
        $name = $branchList[$i]
        $tip = Resolve-ShadowCommit -Repo $repoFull -Ref $name
        if (-not $tip) { throw "branch does not resolve to a commit: $name" }
        $entries += [pscustomobject]@{ Order = $i + 1; Name = $name; Tip = $tip }
    }

    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('shadow-merge-queue-' + [guid]::NewGuid().ToString('N'))
    $shadowDir = Join-Path $tempRoot 'shadow'
    $hooksDir = Join-Path $tempRoot 'hooks'
    New-Item -ItemType Directory -Force -Path $hooksDir | Out-Null

    $branchReports = @()
    $mergedOrder = @()
    $conflicts = @()
    $check = [ordered]@{ ran = $false; command = $null; exit_code = $null; status = 'skipped'; output = @() }
    $reachable = $true
    $worktreeClean = $true
    $shadowHead = $baseCommit

    try {
        $add = Invoke-ShadowGit -Repo $repoFull -GitArgs @('worktree', 'add', '--detach', '--quiet', $shadowDir, $baseCommit)
        if ($add.ExitCode -ne 0) { throw "git worktree add failed: $($add.Output)" }

        # Fixed identity and dates: the shadow merge commits (and therefore the
        # report) are reproducible for the same inputs. Hooks and rerere are
        # disabled so a local config can never resolve or reject a merge behind
        # the queue's back.
        $savedEnv = @{}
        foreach ($v in 'GIT_AUTHOR_DATE', 'GIT_COMMITTER_DATE', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') {
            $savedEnv[$v] = [Environment]::GetEnvironmentVariable($v)
        }
        $env:GIT_AUTHOR_DATE = $script:ShadowFixedDate
        $env:GIT_COMMITTER_DATE = $script:ShadowFixedDate
        $env:GIT_AUTHOR_NAME = 'shadow-merge-queue'
        $env:GIT_AUTHOR_EMAIL = 'shadow-queue@invalid'
        $env:GIT_COMMITTER_NAME = 'shadow-merge-queue'
        $env:GIT_COMMITTER_EMAIL = 'shadow-queue@invalid'
        try {
            foreach ($e in $entries) {
                $before = (Invoke-ShadowGit -Repo $shadowDir -GitArgs @('rev-parse', 'HEAD')).Output.Trim()
                $msg = "shadow: merge $($e.Name)"
                $merge = Invoke-ShadowGit -Repo $shadowDir -GitArgs @(
                    '-c', 'user.name=shadow-merge-queue', '-c', 'user.email=shadow-queue@invalid',
                    '-c', 'commit.gpgsign=false', '-c', 'merge.gpgSign=false',
                    '-c', "core.hooksPath=$hooksDir",
                    '-c', 'rerere.enabled=false', '-c', 'rerere.autoUpdate=false',
                    '-c', 'advice.detachedHead=false',
                    'merge', '--no-ff', '--no-edit', '-m', $msg, $e.Tip
                )
                if ($merge.ExitCode -eq 0) {
                    $after = (Invoke-ShadowGit -Repo $shadowDir -GitArgs @('rev-parse', 'HEAD')).Output.Trim()
                    $status = 'merged'
                    if ($after -eq $before) { $status = 'already-merged' }
                    $mergedOrder += $e.Name
                    $branchReports += [ordered]@{
                        order = $e.Order; name = $e.Name; tip = $e.Tip; status = $status
                        merge_commit = $after; conflicts = @(); detail = ''
                    }
                }
                else {
                    $paths = @(Get-ShadowConflictPaths -ShadowDir $shadowDir)
                    $detail = ''
                    if ($paths.Count -eq 0) {
                        $detail = @(($merge.Output -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1) -join ''
                    }
                    Invoke-ShadowGit -Repo $shadowDir -GitArgs @('merge', '--abort') | Out-Null
                    $conflicts += [ordered]@{ branch = $e.Name; paths = @($paths); detail = $detail }
                    $branchReports += [ordered]@{
                        order = $e.Order; name = $e.Name; tip = $e.Tip; status = 'conflict'
                        merge_commit = $null; conflicts = @($paths); detail = $detail
                    }
                }
            }
        }
        finally {
            foreach ($v in $savedEnv.Keys) {
                # $null must REMOVE the variable: passing $null to a .NET string
                # parameter would set an empty string (which git treats as an
                # empty identity), so go through the env: provider instead.
                if ($null -eq $savedEnv[$v]) { Remove-Item -Path ("env:" + $v) -ErrorAction SilentlyContinue }
                else { Set-Item -Path ("env:" + $v) -Value $savedEnv[$v] }
            }
        }

        $shadowHead = (Invoke-ShadowGit -Repo $shadowDir -GitArgs @('rev-parse', 'HEAD')).Output.Trim()
        foreach ($e in $entries) {
            if ($mergedOrder -notcontains $e.Name) { continue }
            $anc = Invoke-ShadowGit -Repo $shadowDir -GitArgs @('merge-base', '--is-ancestor', $e.Tip, $shadowHead)
            if ($anc.ExitCode -ne 0) { $reachable = $false }
        }
        $statusOut = Invoke-ShadowGit -Repo $shadowDir -GitArgs @('status', '--porcelain')
        $worktreeClean = ($statusOut.ExitCode -eq 0) -and (-not $statusOut.Output)

        if ($CheckCommand -and $mergedOrder.Count -gt 0) {
            $hostExe = (Get-Process -Id $PID).Path
            Push-Location $shadowDir
            try {
                $prev = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $checkOut = & $hostExe -NoProfile -Command $CheckCommand 2>&1 | Out-String
                    $checkCode = $LASTEXITCODE
                }
                finally { $ErrorActionPreference = $prev }
            }
            finally { Pop-Location }
            $checkStatus = 'failed'
            if ($checkCode -eq 0) { $checkStatus = 'passed' }
            $check = [ordered]@{
                ran = $true; command = $CheckCommand; exit_code = [int]$checkCode; status = $checkStatus
                output = @(($checkOut -split "`r?`n") | Where-Object { $_.TrimEnd() } | Select-Object -Last $script:ShadowMaxCheckOutputLines)
            }
        }
    }
    finally {
        if ($KeepShadow) {
            [Console]::Error.WriteLine("shadow-merge-queue: kept shadow worktree: $shadowDir")
        }
        else {
            Invoke-ShadowGit -Repo $repoFull -GitArgs @('worktree', 'remove', '--force', $shadowDir) | Out-Null
            if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
            Invoke-ShadowGit -Repo $repoFull -GitArgs @('worktree', 'prune') | Out-Null
        }
    }

    $reasons = @()
    $conflictNames = @($conflicts | ForEach-Object { $_.branch })
    if ($conflictNames.Count -gt 0) {
        $reasons += ("{0} branch(es) did not pre-merge cleanly: {1}" -f $conflictNames.Count, ($conflictNames -join ', '))
    }
    if ($check.ran -and $check.exit_code -ne 0) {
        $reasons += ("check command failed (exit {0})" -f $check.exit_code)
    }
    if (-not $reachable) { $reasons += 'shadow validation failed: merged tip(s) are not reachable from the shadow head' }
    if (-not $worktreeClean) { $reasons += 'shadow validation failed: worktree is not clean after the pre-merges' }
    $recommendation = 'merge'
    if ($reasons.Count -gt 0) {
        $recommendation = 'do-not-merge'
        $reason = $reasons -join '; '
    }
    elseif ($check.ran) {
        $reason = ("all {0} branch(es) pre-merged cleanly; check passed" -f $mergedOrder.Count)
    }
    else {
        $reason = ("all {0} branch(es) pre-merged cleanly; no check command given" -f $mergedOrder.Count)
    }

    return [ordered]@{
        schema         = 1
        tool           = 'shadow-merge-queue'
        base_ref       = $BaseRef
        base_commit    = $baseCommit
        branches       = @($branchReports)
        merge_order    = @($mergedOrder)
        conflicts      = @($conflicts)
        check          = $check
        validation     = [ordered]@{ merged_tips_reachable = $reachable; worktree_clean = $worktreeClean }
        shadow_head    = $shadowHead
        recommendation = $recommendation
        reason         = $reason
    }
}

function Get-ShadowMergeQueueExitCode {
    # 0 = merge recommended, 1 = do not merge, 2 = no report (usage/IO error).
    param($Report)
    if ($null -eq $Report) { return 2 }
    if ($Report.recommendation -eq 'merge') { return 0 }
    return 1
}

function Format-ShadowMergeQueueReport {
    # Deterministic human-readable rendering of a report object.
    param($Report)
    $lines = @()
    $baseShort = [string]$Report.base_commit
    if ($baseShort.Length -gt 7) { $baseShort = $baseShort.Substring(0, 7) }
    $lines += ("shadow-merge-queue: base {0} @ {1}" -f $Report.base_ref, $baseShort)
    foreach ($b in @($Report.branches)) {
        $tipShort = [string]$b.tip
        if ($tipShort.Length -gt 7) { $tipShort = $tipShort.Substring(0, 7) }
        $label = ([string]$b.status).ToUpperInvariant()
        if ($b.status -eq 'conflict') {
            $where = @($b.conflicts) -join ', '
            if (-not $where) { $where = [string]$b.detail }
            $lines += ("  {0}. {1,-14} {2} @ {3}: {4}" -f $b.order, $label, $b.name, $tipShort, $where)
        }
        else {
            $mergeShort = ''
            if ($b.merge_commit) {
                $mergeShort = [string]$b.merge_commit
                if ($mergeShort.Length -gt 7) { $mergeShort = $mergeShort.Substring(0, 7) }
                $mergeShort = ' -> ' + $mergeShort
            }
            $lines += ("  {0}. {1,-14} {2} @ {3}{4}" -f $b.order, $label, $b.name, $tipShort, $mergeShort)
        }
    }
    if ($Report.check.ran) {
        $lines += ("check: exit {0} ({1}) [{2}]" -f $Report.check.exit_code, $Report.check.status, $Report.check.command)
        foreach ($l in @($Report.check.output)) { $lines += ("  | " + $l) }
    }
    else {
        $lines += 'check: skipped (no -CheckCommand, or nothing pre-merged)'
    }
    $orderText = '<none>'
    if (@($Report.merge_order).Count -gt 0) { $orderText = @($Report.merge_order) -join ' -> ' }
    $lines += ("merge order: " + $orderText)
    $lines += ("recommendation: {0} - {1}" -f $Report.recommendation, $Report.reason)
    return ($lines -join [Environment]::NewLine)
}

function Write-ShadowMergeQueueReport {
    # Emit the report: JSON to -ReportPath (always when given) and either JSON
    # (-Json) or text to the pipeline.
    param($Report, [switch]$Json, [string]$ReportPath)
    $jsonText = $Report | ConvertTo-Json -Depth 8
    if ($ReportPath) {
        $dir = Split-Path -Parent $ReportPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Set-Content -LiteralPath $ReportPath -Value $jsonText -Encoding UTF8
    }
    if ($Json) { return $jsonText }
    return (Format-ShadowMergeQueueReport -Report $Report)
}

# --- CLI (runs only when executed, not when dot-sourced) --------------------------
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $shadowReport = Invoke-ShadowMergeQueue -Branches $Branches -BaseRef $BaseRef -RepoPath $RepoPath `
            -CheckCommand $CheckCommand -KeepShadow:$KeepShadow
        Write-ShadowMergeQueueReport -Report $shadowReport -Json:$Json -ReportPath $ReportPath
        exit (Get-ShadowMergeQueueExitCode -Report $shadowReport)
    }
    catch {
        [Console]::Error.WriteLine("shadow-merge-queue: $($_.Exception.Message)")
        exit 2
    }
}
