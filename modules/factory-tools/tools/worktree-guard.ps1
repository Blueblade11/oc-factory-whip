#Requires -Version 5.1
<#
.SYNOPSIS
    Worktree existence / liveness guard (T464 / issue #589, Class 2).

.DESCRIPTION
    Standalone, read-only check usable at dispatch and resume time:
      - validates the worktree path exists;
      - validates it is a git worktree;
      - validates the checked-out branch matches the expected branch;
      - reports stale-resume conditions (missing path, branch mismatch, detached
        HEAD when a branch is expected).

    Does not mutate the filesystem or git state.

.PARAMETER Path
    Worktree directory path to validate.

.PARAMETER ExpectedBranch
    Expected branch name. If omitted, any (non-detached) branch is accepted.

.PARAMETER TaskId
    Optional board task id for context in the report.

.PARAMETER SessionId
    Optional session id for context in the report.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$ExpectedBranch = '',
    [string]$TaskId = '',
    [string]$SessionId = ''
)

$ErrorActionPreference = 'Stop'

$now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$resolvedPath = $Path
try { $resolvedPath = [System.IO.Path]::GetFullPath($Path) } catch { }

$exists = (Test-Path -LiteralPath $resolvedPath -PathType Container)
$isGit = $false
$branch = $null
$reasons = New-Object System.Collections.Generic.List[string]

if (-not $exists) {
    $reasons.Add("worktree path does not exist: $resolvedPath")
} else {
    $gitDir = Join-Path $resolvedPath '.git'
    if (Test-Path -LiteralPath $gitDir) {
        $isGit = $true
    } else {
        $reasons.Add('path is not a git worktree (.git missing)')
    }
}

if ($exists -and $isGit) {
    try {
        $branchRaw = (& git -C $resolvedPath rev-parse --abbrev-ref HEAD 2>&1)
        if ($LASTEXITCODE -ne 0) { throw "git rev-parse failed: $branchRaw" }
        $branch = ([string]$branchRaw).Trim()
        if ($branch -eq 'HEAD') {
            $reasons.Add('worktree is in detached HEAD state')
            $branch = $null
        }
    } catch {
        $reasons.Add("unable to determine checked-out branch: $($_.Exception.Message)")
    }
}

$branchMatches = $true
if ($ExpectedBranch) {
    if (-not $branch) {
        $branchMatches = $false
    } elseif ($branch -ne $ExpectedBranch) {
        $branchMatches = $false
        $reasons.Add("branch mismatch: checked out '$branch', expected '$ExpectedBranch'")
    }
}

$staleResume = (-not $exists) -or (-not $isGit) -or (-not $branchMatches)

$ok = $exists -and $isGit -and $branchMatches -and (-not $staleResume)

$report = [ordered]@{
    ok              = $ok
    path            = $resolvedPath
    exists          = $exists
    is_git          = $isGit
    branch          = $branch
    expected_branch = $(if ($ExpectedBranch) { $ExpectedBranch } else { $null })
    branch_matches  = $branchMatches
    stale_resume    = $staleResume
    task_id         = $(if ($TaskId) { $TaskId } else { $null })
    session_id      = $(if ($SessionId) { $SessionId } else { $null })
    reasons         = @($reasons)
    checked_at      = $now
}

Write-Output ($report | ConvertTo-Json -Depth 10)
if ($ok) { exit 0 } else { exit 1 }