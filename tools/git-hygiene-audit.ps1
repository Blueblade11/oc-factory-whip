#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only git hygiene audit: worktrees, local branches, stashes and primary-branch divergence (T338, #278).

.DESCRIPTION
    Inventories the local git state of a repository and classifies every item as
    KEEP / REVIEW / CLEANABLE with an explicit reason and safe, advisory commands.
    It NEVER executes a cleanup: no branch is deleted, no worktree removed or
    pruned, no stash dropped, no ref moved, no fetch performed.

    Sections:
      worktrees  git worktree list --porcelain (locked, prunable, dirty, unpushed,
                 detached HEAD, merged/pushed branches)
      branches   every refs/heads branch: upstream/ahead-behind (unpushed), no
                 remote counterpart, upstream gone, merged vs unmerged
      stashes    git stash list (always REVIEW: keep until reviewed)
      primary    local primary branch (main/master) vs origin/<primary>:
                 in-sync, behind (fast-forward safe), ahead, diverged

    Classification means:
      KEEP       active or authoritative; leave alone.
      REVIEW     a human/owner decision is needed (unpushed work, dirty tree,
                 locked worktree, unreviewed stash, unmerged branch, divergence).
      CLEANABLE  no unique work is at risk; the suggested command is a safe
                 (non-forced) cleanup once the owner authorizes it.

    Only local remote-tracking refs are consulted - no fetch is run - so
    "pushed"/"merged" verdicts are as fresh as the last fetch. Worktree
    comparisons against a branch use the branch name, not a live network state.

    Read-only guarantee: only local git queries run (`for-each-ref`,
    `rev-list`, `merge-base --is-ancestor`, `status`, `worktree list`,
    `stash list`, `show-ref`, ...), and GIT_OPTIONAL_LOCKS=0 is set for the
    duration of the run so `git status` cannot opportunistically rewrite the
    index. The audit never writes to the repository.

.PARAMETER Root
    Repository (or any path inside it, including a worktree). Default: the
    repository containing this script (discovered from the script location),
    else the current directory.

.PARAMETER Json
    Emit a single machine-readable JSON document on the success stream instead
    of the human report. Verbose details still go to the verbose stream.

.EXAMPLE
    pwsh tools/git-hygiene-audit.ps1

.EXAMPLE
    pwsh tools/git-hygiene-audit.ps1 -Root D:\oc-factory-whip -Json | ConvertFrom-Json

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Read-only.
    Tests: pwsh tools/git-hygiene-audit-tests.ps1
    Procedure: docs/workflow/git-hygiene.md
#>
[CmdletBinding()]
param(
    [string]$Root,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

function Normalize-FullPath {
    param([string]$Path)
    return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
}

function Resolve-AuditRoot {
    # Explicit -Root wins; otherwise walk up from the script location to the
    # repo that contains tools/; fall back to the current directory.
    param([string]$Explicit)
    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit)) { throw "root not found: $Explicit" }
        return (Normalize-FullPath $Explicit)
    }
    $dir = $PSScriptRoot
    while ($dir) {
        if (Test-Path -LiteralPath (Join-Path $dir '.git')) { return (Normalize-FullPath $dir) }
        $parent = Split-Path -Parent $dir
        if (-not $parent -or $parent -eq $dir) { break }
        $dir = $parent
    }
    return (Normalize-FullPath (Get-Location).Path)
}

function Invoke-GitRead {
    # Run one local, read-only git command and capture its exit code and
    # non-empty output lines. stderr is merged into the output, never thrown.
    param(
        [string[]]$GitArgs,
        [string]$WorkDir
    )
    if (-not $WorkDir) { $WorkDir = $script:RepoRoot }
    # Windows PowerShell 5.1 turns native stderr into a terminating error when
    # it is redirected under ErrorActionPreference=Stop; keep it non-terminating
    # here so failed queries are reported through ExitCode instead.
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & git -C $WorkDir @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $savedEap
    }
    $lines = @()
    foreach ($entry in @($raw)) {
        if ($null -eq $entry) { continue }
        $text = [string]$entry
        if ($text.Length -eq 0) { continue }
        $lines += $text
    }
    return [pscustomobject]@{
        ExitCode = $code
        Lines    = $lines
        Text     = ($lines -join "`n")
    }
}

function Test-RefExists {
    param([string]$Ref)
    if (-not $Ref) { return $false }
    $r = Invoke-GitRead -GitArgs @('rev-parse', '--verify', '--quiet', $Ref)
    return ($r.ExitCode -eq 0 -and $r.Text)
}

function Test-CommitAncestor {
    # True when $Ancestor is reachable from $Descendant (i.e. merged).
    param([string]$Ancestor, [string]$Descendant)
    if (-not $Ancestor -or -not $Descendant) { return $false }
    $r = Invoke-GitRead -GitArgs @('merge-base', '--is-ancestor', $Ancestor, $Descendant)
    return ($r.ExitCode -eq 0)
}

function Get-AheadBehindCounts {
    # Ahead = commits in $Left not in $Right; Behind = commits in $Right not in $Left.
    param([string]$Left, [string]$Right)
    if (-not (Test-RefExists $Left) -or -not (Test-RefExists $Right)) { return $null }
    $r = Invoke-GitRead -GitArgs @('rev-list', '--left-right', '--count', "$Left...$Right")
    if ($r.ExitCode -ne 0) { return $null }
    $m = [regex]::Match($r.Text, '(\d+)\s+(\d+)')
    if (-not $m.Success) { return $null }
    return [pscustomobject]@{ Ahead = [int]$m.Groups[1].Value; Behind = [int]$m.Groups[2].Value }
}

function Get-ShortSha {
    param([string]$Ref)
    if (-not $Ref) { return '' }
    $r = Invoke-GitRead -GitArgs @('rev-parse', '--short', $Ref)
    if ($r.ExitCode -eq 0 -and $r.Text) { return $r.Text.Trim() }
    return ''
}

function New-AuditItem {
    param(
        [string]$Kind,
        [string]$Name,
        [string]$Path,
        [string]$Head,
        [string]$Classification,
        [string[]]$Reasons,
        [string[]]$SuggestedCommands = @()
    )
    return [ordered]@{
        kind              = $Kind
        name              = $Name
        path              = $Path
        head              = $Head
        classification    = $Classification
        reasons           = @($Reasons)
        suggestedCommands = @($SuggestedCommands)
    }
}

function ConvertTo-NativeLines {
    # A git invocation whose output is user text (e.g. log --oneline): keep it short.
    param($Result, [int]$Max = 10)
    return @($Result.Lines | Select-Object -First $Max)
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

$script:RepoRoot = $null
$exitCode = 0
$savedOptionalLocks = $env:GIT_OPTIONAL_LOCKS
$env:GIT_OPTIONAL_LOCKS = '0'
try {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        throw 'git not found on PATH'
    }

    $script:RepoRoot = Resolve-AuditRoot -Explicit $Root
    $topLevel = Invoke-GitRead -GitArgs @('rev-parse', '--show-toplevel') -WorkDir $script:RepoRoot
    if ($topLevel.ExitCode -eq 0 -and $topLevel.Text) {
        $script:RepoRoot = Normalize-FullPath $topLevel.Text.Trim()
    }
    $verifyRepo = Invoke-GitRead -GitArgs @('rev-parse', '--git-dir')
    if ($verifyRepo.ExitCode -ne 0) {
        throw "not a git repository: $script:RepoRoot"
    }
    $bareCheck = Invoke-GitRead -GitArgs @('rev-parse', '--is-bare-repository')
    $isBare = ($bareCheck.ExitCode -eq 0 -and $bareCheck.Text.Trim() -eq 'true')

    $gitVersion = 'unknown'
    $gv = Invoke-GitRead -GitArgs @('--version')
    if ($gv.ExitCode -eq 0 -and $gv.Text) { $gitVersion = $gv.Text.Trim() }

    # ---- primary branch and origin ref -------------------------------------
    $remotes = @()
    $rm = Invoke-GitRead -GitArgs @('remote')
    if ($rm.ExitCode -eq 0) { $remotes = @($rm.Lines) }
    $originName = 'origin'
    if ($remotes.Count -gt 0 -and $remotes -notcontains 'origin') { $originName = $remotes[0] }
    $hasOrigin = ($remotes -contains $originName)

    $primary = ''
    $originPrimaryRef = ''
    $sym = Invoke-GitRead -GitArgs @('symbolic-ref', '--quiet', "refs/remotes/$originName/HEAD")
    if ($sym.ExitCode -eq 0 -and $sym.Text) {
        $originPrimaryRef = $sym.Text.Trim()
        $primary = $originPrimaryRef -replace "^refs/remotes/$originName/", ''
    }
    if (-not $primary) {
        foreach ($candidate in @('main', 'master')) {
            if (Test-RefExists "refs/heads/$candidate") { $primary = $candidate; break }
        }
    }
    if (-not $primary) {
        $cur = Invoke-GitRead -GitArgs @('symbolic-ref', '--quiet', '--short', 'HEAD')
        if ($cur.ExitCode -eq 0 -and $cur.Text) { $primary = $cur.Text.Trim() }
    }
    if ($primary -and $hasOrigin -and (Test-RefExists "refs/remotes/$originName/$primary")) {
        $originPrimaryRef = "refs/remotes/$originName/$primary"
    }
    else {
        $originPrimaryRef = ''
    }

    # ---- local branches ----------------------------------------------------
    $branchInfos = @()
    $lb = Invoke-GitRead -GitArgs @('for-each-ref', '--format=%(refname:short)%09%(upstream:short)%09%(upstream:track)%09%(objectname)%09%(objectname:short)%09%(contents:subject)', 'refs/heads')
    foreach ($line in $lb.Lines) {
        $parts = $line -split "`t", 6
        $name = $parts[0]
        $upstream = ''
        if ($parts.Count -gt 1) { $upstream = $parts[1] }
        $track = ''
        if ($parts.Count -gt 2) { $track = $parts[2] }
        $headFull = ''
        if ($parts.Count -gt 3) { $headFull = $parts[3] }
        $headShort = ''
        if ($parts.Count -gt 4) { $headShort = $parts[4] }
        $subject = ''
        if ($parts.Count -gt 5) { $subject = $parts[5] }
        $upstreamGone = ($track -match 'gone')
        $ahead = 0
        $behind = 0
        if ($upstream -and -not $upstreamGone) {
            $ab = Get-AheadBehindCounts -Left $name -Right $upstream
            if ($null -ne $ab) { $ahead = $ab.Ahead; $behind = $ab.Behind }
        }
        $mergedIntoPrimary = $false
        if ($primary -and $primary -ne $name) { $mergedIntoPrimary = Test-CommitAncestor -Ancestor $name -Descendant $primary }
        $mergedIntoUpstream = $false
        if ($upstream -and -not $upstreamGone) { $mergedIntoUpstream = Test-CommitAncestor -Ancestor $name -Descendant $upstream }
        $branchInfos += [ordered]@{
            Name             = $name
            Upstream         = $upstream
            UpstreamGone     = $upstreamGone
            Head             = $headShort
            HeadFull         = $headFull
            Subject          = $subject
            Ahead            = $ahead
            Behind           = $behind
            MergedIntoPrimary  = $mergedIntoPrimary
            MergedIntoUpstream = $mergedIntoUpstream
        }
    }
    $branchInfoByName = @{}
    foreach ($bi in $branchInfos) { $branchInfoByName[$bi.Name] = $bi }

    # Branch names that exist on a remote (remote prefix stripped).
    $remoteBranchNames = @()
    $rb = Invoke-GitRead -GitArgs @('for-each-ref', '--format=%(refname:short)', 'refs/remotes')
    foreach ($r in $rb.Lines) {
        foreach ($remote in $remotes) {
            if ($r.StartsWith("$remote/", [System.StringComparison]::Ordinal)) {
                $shortName = $r.Substring($remote.Length + 1)
                if ($shortName -ne 'HEAD') { $remoteBranchNames += $shortName }
                break
            }
        }
    }

    # ---- worktrees ---------------------------------------------------------
    $worktrees = @()
    $wl = Invoke-GitRead -GitArgs @('worktree', 'list', '--porcelain')
    $current = $null
    foreach ($line in $wl.Lines) {
        $key = $line
        $value = ''
        $space = $line.IndexOf(' ')
        if ($space -ge 0) {
            $key = $line.Substring(0, $space)
            $value = $line.Substring($space + 1)
        }
        if ($key -eq 'worktree') {
            if ($null -ne $current) { $worktrees += $current }
            $current = [ordered]@{
                path = $value; head = ''; branch = ''; detached = $false
                bare = $false; locked = $false; lockReason = ''
                prunable = $false; pruneReason = ''
            }
        }
        elseif ($null -ne $current) {
            switch ($key) {
                'HEAD' { $current.head = $value }
                'branch' { $current.branch = ($value -replace '^refs/heads/', '') }
                'detached' { $current.detached = $true }
                'bare' { $current.bare = $true }
                'locked' { $current.locked = $true; $current.lockReason = $value }
                'prunable' { $current.prunable = $true; $current.pruneReason = $value }
            }
        }
    }
    if ($null -ne $current) { $worktrees += $current }

    $checkedOut = @{}
    foreach ($wt in $worktrees) {
        if ($wt.branch) { $checkedOut[$wt.branch] = (Normalize-FullPath $wt.path) }
    }

    # ---- classify worktrees ------------------------------------------------
    $worktreeItems = @()
    $wtIndex = 0
    foreach ($wt in $worktrees) {
        $wtIndex++
        $isPrimaryWorktree = ($wtIndex -eq 1)
        $wtPath = Normalize-FullPath $wt.path
        $exists = Test-Path -LiteralPath $wtPath -PathType Container
        $isCurrent = ($wtPath -eq $script:RepoRoot)
        $displayName = $wt.branch
        if (-not $displayName) {
            $short = $wt.head
            if ($short.Length -gt 8) { $short = $short.Substring(0, 8) }
            $displayName = "detached@$short"
        }
        $reasons = @()
        $commands = @()
        $classification = 'KEEP'

        if ($isPrimaryWorktree) {
            $classification = 'KEEP'
            $reasons += 'primary checkout (main working tree)'
        }
        elseif ($wt.bare) {
            $classification = 'KEEP'
            $reasons += 'bare repository entry'
        }
        elseif ($isCurrent) {
            $classification = 'KEEP'
            $reasons += 'audit target (in use by this session)'
            if ($wt.locked) { $reasons += "locked $(if ($wt.lockReason) { "($($wt.lockReason))" } else { '' })".Trim() }
        }
        elseif ($wt.prunable -or -not $exists) {
            $classification = 'CLEANABLE'
            $why = 'worktree directory is missing'
            if ($wt.pruneReason) { $why = $wt.pruneReason }
            $reasons += "prunable: $why"
            $commands += 'git worktree prune'
        }
        elseif ((-not $wt.head) -or ($wt.head -match '^0+$') -or ($wtPath -match '[\\/]\.git[\\/]worktrees[\\/]')) {
            $classification = 'CLEANABLE'
            if ($wtPath -match '[\\/]\.git[\\/]worktrees[\\/]') {
                $reasons += 'stale worktree entry: path is a .git/worktrees admin directory, not a working tree'
            }
            else {
                $reasons += 'stale worktree entry: no valid HEAD recorded'
            }
            $commands += 'git worktree prune'
        }
        elseif ($wt.locked) {
            $classification = 'REVIEW'
            $why = 'locked'
            if ($wt.lockReason) { $why = "locked: $($wt.lockReason)" }
            $reasons += "$why - confirm no agent/session is using it before unlocking"
            $commands += ('git worktree unlock "{0}"' -f $wtPath)
        }
        else {
            $dirty = @()
            $statusResult = Invoke-GitRead -GitArgs @('status', '--porcelain') -WorkDir $wtPath
            if ($statusResult.ExitCode -eq 0) { $dirty = @($statusResult.Lines) }
            Write-Verbose ("detail: worktree {0} HEAD={1} dirty={2}" -f $wtPath, $wt.head, $dirty.Count)
            if ($dirty.Count -gt 0) {
                $classification = 'REVIEW'
                $reasons += ('{0} uncommitted/untracked change(s) - committing or discarding is an owner decision' -f $dirty.Count)
                foreach ($d in @($dirty | Select-Object -First 5)) { Write-Verbose "detail:   $d" }
                $commands += ('git -C "{0}" status --short' -f $wtPath)
            }
            elseif ($wt.detached -or -not $wt.branch) {
                $containing = Invoke-GitRead -GitArgs @('branch', '-r', '--contains', $wt.head)
                $remoteContaining = @($containing.Lines | Where-Object {
                        $_ -notmatch 'HEAD detached' -and $_ -notmatch '^\s*(fatal|error|warning):' -and $_ -notmatch ' -> '
                    })
                if ($containing.ExitCode -eq 0 -and $remoteContaining.Count -gt 0) {
                    $classification = 'CLEANABLE'
                    $reasons += 'clean detached HEAD is contained in a remote-tracking branch'
                    $reasons += ('contained in: {0}' -f (($remoteContaining | Select-Object -First 3) -join ', '))
                    $commands += ('git worktree remove "{0}"' -f $wtPath)
                }
                else {
                    $classification = 'REVIEW'
                    $reasons += ('clean detached HEAD {0} is not contained in any remote-tracking branch' -f $wt.head)
                    $commands += ('git -C "{0}" log --oneline -10' -f $wtPath)
                }
            }
            else {
                $bi = $branchInfoByName[$wt.branch]
                if ($null -eq $bi) {
                    $classification = 'REVIEW'
                    $reasons += "branch '$($wt.branch)' is checked out here but was not listed"
                    $commands += ('git -C "{0}" status --short' -f $wtPath)
                }
                else {
                    $pushed = ($bi.Upstream -and -not $bi.UpstreamGone -and $bi.Ahead -eq 0)
                    $mergedIntoPrimary = $bi.MergedIntoPrimary
                    if ($wt.branch -eq $primary) {
                        $classification = 'REVIEW'
                        $reasons += "primary branch '$primary' is checked out in a secondary worktree"
                        $commands += ('git -C "{0}" status --short' -f $wtPath)
                    }
                    elseif ($bi.UpstreamGone) {
                        $classification = 'REVIEW'
                        $reasons += "upstream '$($bi.Upstream)' is gone (remote branch deleted)"
                        $commands += ('git -C "{0}" log --oneline -10' -f $wtPath)
                    }
                    elseif (-not $bi.Upstream) {
                        if ($mergedIntoPrimary) {
                            $classification = 'CLEANABLE'
                            $reasons += "clean; branch is merged into '$primary' (no remote counterpart needed)"
                            $commands += ('git worktree remove "{0}"' -f $wtPath)
                            $commands += ('git branch -d {0}' -f $wt.branch)
                        }
                        else {
                            $classification = 'REVIEW'
                            $reasons += "no upstream and not merged into '$primary' - unique work may be at risk"
                            $commands += ('git -C "{0}" log --oneline "{1}"..HEAD' -f $wtPath, $primary)
                        }
                    }
                    elseif ($bi.Ahead -gt 0) {
                        $classification = 'REVIEW'
                        $reasons += ('{0} unpushed commit(s) vs {1}' -f $bi.Ahead, $bi.Upstream)
                        $commands += ('git -C "{0}" log --oneline {1}..HEAD' -f $wtPath, $bi.Upstream)
                    }
                    elseif ($mergedIntoPrimary) {
                        $classification = 'CLEANABLE'
                        $reasons += "clean; branch is fully pushed and merged"
                        $commands += ('git worktree remove "{0}"' -f $wtPath)
                        $commands += ('git branch -d {0}' -f $wt.branch)
                    }
                    elseif ($pushed) {
                        $classification = 'CLEANABLE'
                        $reasons += "clean; branch is pushed to '$($bi.Upstream)' (unmerged - keep the branch)"
                        $commands += ('git worktree remove "{0}"' -f $wtPath)
                    }
                    else {
                        $classification = 'REVIEW'
                        $reasons += 'branch state needs a decision'
                        $commands += ('git -C "{0}" log --oneline -10' -f $wtPath)
                    }
                }
            }
        }

        $worktreeItems += New-AuditItem -Kind 'worktree' -Name $displayName -Path $wtPath -Head $wt.head -Classification $classification -Reasons $reasons -SuggestedCommands $commands
    }

    # ---- classify branches -------------------------------------------------
    $branchItems = @()
    foreach ($bi in $branchInfos) {
        $name = $bi.Name
        $reasons = @()
        $commands = @()
        $classification = 'KEEP'
        if ($name -eq $primary) {
            $classification = 'KEEP'
            $reasons += "primary branch (divergence reported in the 'primary' section)"
        }
        elseif ($checkedOut.ContainsKey($name)) {
            $classification = 'KEEP'
            $reasons += ('checked out at {0} (decide via that worktree)' -f $checkedOut[$name])
        }
        elseif ($bi.UpstreamGone) {
            $classification = 'REVIEW'
            $reasons += "upstream '$($bi.Upstream)' is gone (remote branch deleted)"
            $commands += ('git log --oneline {0} --not {1}' -f $name, $primary)
            if ($bi.MergedIntoPrimary) { $commands += ('git branch -d {0}' -f $name) }
            else { $commands += ('git push -u {0} {1}   # if the work should be kept' -f $originName, $name) }
        }
        elseif ($bi.Upstream) {
            if ($bi.Ahead -gt 0) {
                $classification = 'REVIEW'
                $reasons += ('{0} unpushed commit(s) vs {1}' -f $bi.Ahead, $bi.Upstream)
                $commands += ('git log --oneline {0}..{1}' -f $bi.Upstream, $name)
                $commands += ('git push {0}' -f $originName)
            }
            elseif ($bi.MergedIntoPrimary) {
                $classification = 'CLEANABLE'
                $reasons += 'merged into the primary branch and fully pushed'
                $commands += ('git branch -d {0}' -f $name)
            }
            else {
                $classification = 'REVIEW'
                $reasons += "pushed to '$($bi.Upstream)' but not merged into '$primary'"
                $commands += ('git log --oneline {0}..{1}' -f $primary, $name)
            }
        }
        else {
            if ($hasOrigin -and ($remoteBranchNames -contains $name)) {
                $classification = 'REVIEW'
                $reasons += "remote branch '$originName/$name' exists but no upstream is configured"
                $commands += ('git branch -u {0}/{1} {1}' -f $originName, $name)
            }
            elseif ($bi.MergedIntoPrimary) {
                $classification = 'CLEANABLE'
                $reasons += "merged into '$primary'; no remote counterpart needed"
                $commands += ('git branch -d {0}' -f $name)
            }
            else {
                $classification = 'REVIEW'
                $reasons += "no remote counterpart and not merged into '$primary'"
                $commands += ('git log --oneline {0}..{1}' -f $primary, $name)
                $commands += ('git push -u {0} {1}   # if the work should be kept' -f $originName, $name)
            }
        }
        Write-Verbose ("detail: branch {0} upstream={1} ahead={2} behind={3} merged={4}" -f $name, $bi.Upstream, $bi.Ahead, $bi.Behind, $bi.MergedIntoPrimary)
        $branchItems += New-AuditItem -Kind 'branch' -Name $name -Path $script:RepoRoot -Head $bi.Head -Classification $classification -Reasons $reasons -SuggestedCommands $commands
    }

    # ---- stashes -----------------------------------------------------------
    $stashItems = @()
    $stashIndex = 0
    $sl = Invoke-GitRead -GitArgs @('stash', 'list')
    foreach ($line in $sl.Lines) {
        $ref = "stash@{$stashIndex}"
        $message = $line -replace ('^stash@\{' + $stashIndex + '\}:\s*'), ''
        $stashHead = Get-ShortSha $ref
        $stashDate = ''
        $sd = Invoke-GitRead -GitArgs @('show', '-s', '--format=%ci', $ref)
        if ($sd.ExitCode -eq 0 -and $sd.Text) { $stashDate = $sd.Text.Trim() }
        Write-Verbose ("detail: stash {0} at {1} - {2}" -f $ref, $stashDate, $message)
        $stashItems += New-AuditItem -Kind 'stash' -Name $ref -Path $script:RepoRoot -Head $stashHead -Classification 'REVIEW' `
            -Reasons @("stash kept until reviewed (created $stashDate)", $message) `
            -SuggestedCommands @(('git stash show -p {0}' -f $ref), ('git stash branch <new-branch> {0}   # preserve stash before any cleanup' -f $ref))
        $stashIndex++
    }

    # ---- primary branch divergence ----------------------------------------
    $primaryItem = $null
    if ($primary) {
        $reasons = @()
        $commands = @()
        $classification = 'KEEP'
        $primaryHead = Get-ShortSha $primary
        if (-not (Test-RefExists $primary)) {
            $classification = 'REVIEW'
            $reasons += "primary branch '$primary' does not exist locally"
            $commands += ('git branch --track {0} {1}/{0}' -f $primary, $originName)
        }
        elseif (-not $originPrimaryRef) {
            $classification = 'REVIEW'
            $reasons += "no '$originName/$primary' remote-tracking ref - cannot measure divergence"
            $commands += 'git remote -v'
        }
        else {
            $ab = Get-AheadBehindCounts -Left $primary -Right $originPrimaryRef
            if ($null -eq $ab) {
                $classification = 'REVIEW'
                $reasons += "could not compare '$primary' with '$originName/$primary'"
            }
            elseif ($ab.Ahead -eq 0 -and $ab.Behind -eq 0) {
                $classification = 'KEEP'
                $reasons += "in sync with '$originName/$primary'"
            }
            elseif ($ab.Ahead -eq 0) {
                $classification = 'CLEANABLE'
                $reasons += ('{0} commit(s) behind {1}/{2}; fast-forward is safe' -f $ab.Behind, $originName, $primary)
                $commands += ('git merge --ff-only {0}/{1}' -f $originName, $primary)
            }
            elseif ($ab.Behind -eq 0) {
                $classification = 'REVIEW'
                $reasons += ('{0} local commit(s) not on {1}/{2}' -f $ab.Ahead, $originName, $primary)
                $commands += ('git log --oneline {0}/{1}..{1}' -f $originName, $primary)
                $commands += ('git push {0} {1}' -f $originName, $primary)
            }
            else {
                $classification = 'REVIEW'
                $reasons += ('diverged from {0}/{1}: {2} ahead / {3} behind' -f $originName, $primary, $ab.Ahead, $ab.Behind)
                $reasons += 'reconcile without discarding local commits; never reset --hard'
                $commands += ('git log --oneline --left-right {0}/{1}...{1}' -f $originName, $primary)
                $commands += ('git merge {0}/{1}' -f $originName, $primary)
                $commands += ('git rebase {0}/{1}   # alternative to merge' -f $originName, $primary)
            }
            if ($ab) {
                $aheadLog = Invoke-GitRead -GitArgs @('log', '--oneline', "$originPrimaryRef..$primary")
                foreach ($l in (ConvertTo-NativeLines $aheadLog 10)) { Write-Verbose "detail: local-only commit: $l" }
                $behindLog = Invoke-GitRead -GitArgs @('log', '--oneline', "$primary..$originPrimaryRef")
                foreach ($l in (ConvertTo-NativeLines $behindLog 10)) { Write-Verbose "detail: remote-only commit: $l" }
            }
            $reasons += 'based on local remote-tracking refs; no fetch was performed'
        }
        $primaryItem = New-AuditItem -Kind 'primary' -Name $primary -Path $script:RepoRoot -Head $primaryHead -Classification $classification -Reasons $reasons -SuggestedCommands $commands
    }

    # ---- summary -----------------------------------------------------------
    $allItems = @()
    $allItems += $worktreeItems
    $allItems += $branchItems
    $allItems += $stashItems
    if ($primaryItem) { $allItems += $primaryItem }
    $summary = [ordered]@{
        total     = $allItems.Count
        keep      = @($allItems | Where-Object { $_.classification -eq 'KEEP' }).Count
        review    = @($allItems | Where-Object { $_.classification -eq 'REVIEW' }).Count
        cleanable = @($allItems | Where-Object { $_.classification -eq 'CLEANABLE' }).Count
    }

    $result = [ordered]@{
        schemaVersion   = 1
        tool            = 'git-hygiene-audit'
        generatedAt     = (Get-Date).ToUniversalTime().ToString('o')
        root            = $script:RepoRoot
        gitVersion      = $gitVersion
        bare            = $isBare
        primaryBranch   = $primary
        originPrimaryRef = $originPrimaryRef
        fetchPerformed  = $false
        advisoryOnly    = $true
        summary         = $summary
        worktrees       = @($worktreeItems)
        branches        = @($branchItems)
        stashes         = @($stashItems)
        primary         = $primaryItem
    }

    if ($Json) {
        $result | ConvertTo-Json -Depth 10
    }
    else {
        'git-hygiene-audit (read-only)'
        ('  root: {0}' -f $script:RepoRoot)
        ('  git:  {0}' -f $gitVersion)
        ''
        foreach ($section in @(
                @{ Title = 'worktrees'; Items = $worktreeItems },
                @{ Title = 'branches'; Items = $branchItems },
                @{ Title = 'stashes'; Items = $stashItems },
                @{ Title = 'primary branch'; Items = @($primaryItem | Where-Object { $null -ne $_ }) }
            )) {
            ('[{0}]' -f $section.Title)
            if (@($section.Items).Count -eq 0) {
                '  (none)'
            }
            foreach ($item in @($section.Items)) {
                ('  [{0}] {1} - {2}' -f $item.classification, $item.name, ($item.reasons -join '; '))
                foreach ($cmd in @($item.suggestedCommands)) { ('        -> {0}' -f $cmd) }
            }
            ''
        }
        ('Summary: {0} item(s): {1} KEEP, {2} REVIEW, {3} CLEANABLE' -f $summary.total, $summary.keep, $summary.review, $summary.cleanable)
        'Suggested commands are advisory only and are never executed by this tool.'
        'Any destructive cleanup requires explicit owner authorization: see docs/workflow/git-hygiene.md.'
    }
}
catch {
    [Console]::Error.WriteLine("git-hygiene-audit: ERROR: $($_.Exception.Message)")
    $exitCode = 2
}
finally {
    if ($null -eq $savedOptionalLocks) {
        Remove-Item Env:GIT_OPTIONAL_LOCKS -ErrorAction SilentlyContinue
    }
    else {
        $env:GIT_OPTIONAL_LOCKS = $savedOptionalLocks
    }
}
exit $exitCode
