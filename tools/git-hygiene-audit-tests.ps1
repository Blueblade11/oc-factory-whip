#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/git-hygiene-audit.ps1 (T338, #278).

.DESCRIPTION
    Builds disposable git fixtures under TEMP - never the real checkout - and
    exercises the audit as a child process of the current PowerShell host:

      A. clean repository: only KEEP items, no REVIEW/CLEANABLE noise
      B. rich repository (origin bare remote + worktrees + branches + stash):
           merged clean worktree      -> CLEANABLE (remove + branch -d)
           pushed unmerged worktree   -> CLEANABLE (remove only, branch kept)
           unpushed worktree          -> REVIEW
           locked worktree            -> REVIEW
           prunable worktree          -> CLEANABLE (git worktree prune)
           merged no-remote branch    -> CLEANABLE (git branch -d)
           unmerged no-remote branch  -> REVIEW
           remote branch, no upstream -> REVIEW
           primary diverged           -> REVIEW with reconciliation commands
      C. JSON validity and shape (arrays, summary counts, schema fields)
      D. zero mutations: refs, worktrees, stashes and status are byte-identical
         before/after the audit runs
      E. suggested commands never contain destructive flags (-D, reset --hard,
         clean -fd)
      F. text mode, -Verbose detail lines, -Root subdirectory normalization and
         usage errors (missing root / non-repo root -> exit 2)

    Run with either edition:
      pwsh tools/git-hygiene-audit-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/git-hygiene-audit-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$auditScript = Join-Path $PSScriptRoot 'git-hygiene-audit.ps1'
$hostExe = (Get-Process -Id $PID).Path
if (-not (Test-Path -LiteralPath $auditScript)) { throw "audit script not found: $auditScript" }

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++
        $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

function Invoke-FixtureGit {
    # Fixture setup/read helper. EAP is relaxed around the native call because
    # Windows PowerShell 5.1 turns redirected native stderr into a terminating
    # error under Stop; git routinely writes progress/hints to stderr.
    param([string]$Repo, [string[]]$GitArgs)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $Repo @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $saved }
    if ($code -ne 0) {
        throw ('git {0} failed in {1} (exit {2}): {3}' -f ($GitArgs -join ' '), $Repo, $code, ((@($out) | ForEach-Object { [string]$_ }) -join ' / '))
    }
    return @($out | ForEach-Object { [string]$_ })
}

function Invoke-Audit {
    param([string]$RepoRoot, [string[]]$AuditArgs = @())
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $auditScript, '-Root', $RepoRoot) + $AuditArgs
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe @allArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $saved }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}

function Invoke-AuditJson {
    param([string]$RepoRoot)
    $r = Invoke-Audit -RepoRoot $RepoRoot -AuditArgs @('-Json')
    $doc = $null
    try { $doc = $r.Text | ConvertFrom-Json } catch { $doc = $null }
    return [pscustomobject]@{ ExitCode = $r.ExitCode; Text = $r.Text; Json = $doc }
}

function Get-AuditItem {
    param($Document, [string]$Kind, [string]$Name)
    $list = @()
    switch ($Kind) {
        'worktree' { $list = @($Document.worktrees) }
        'branch' { $list = @($Document.branches) }
        'stash' { $list = @($Document.stashes) }
        'primary' { if ($null -ne $Document.primary) { $list = @($Document.primary) } }
    }
    return @($list | Where-Object { $_.name -eq $Name })[0]
}

function Test-CommandListed {
    param($Item, [string]$Pattern)
    if ($null -eq $Item) { return $false }
    return (@($Item.suggestedCommands) | Where-Object { $_ -match $Pattern }).Count -gt 0
}

function Get-FixtureState {
    # Everything a cleanup would change: refs, worktree registrations, stashes
    # and the working-tree status of every registered worktree.
    param([string]$Repo, [string[]]$WorktreePaths = @())
    $parts = @()
    $parts += (Invoke-FixtureGit $Repo @('for-each-ref', '--format=%(refname) %(objectname)'))
    $parts += (Invoke-FixtureGit $Repo @('worktree', 'list', '--porcelain'))
    $parts += (Invoke-FixtureGit $Repo @('stash', 'list'))
    $parts += (Invoke-FixtureGit $Repo @('status', '--porcelain'))
    foreach ($p in $WorktreePaths) {
        if (Test-Path -LiteralPath $p -PathType Container) {
            $parts += (Invoke-FixtureGit $p @('status', '--porcelain'))
        }
    }
    return ($parts -join "`n")
}

$work = Join-Path $env:TEMP ('git-hygiene-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
    # ========================================================================
    Write-Host 'A. clean repository'
    $clean = Join-Path $work 'clean-repo'
    New-Item -ItemType Directory -Force -Path $clean | Out-Null
    Invoke-FixtureGit $clean @('init', '-q') | Out-Null
    Invoke-FixtureGit $clean @('config', 'user.email', 'hygiene@test.local') | Out-Null
    Invoke-FixtureGit $clean @('config', 'user.name', 'Hygiene Test') | Out-Null
    Invoke-FixtureGit $clean @('checkout', '-q', '-b', 'main') | Out-Null
    Set-Content -LiteralPath (Join-Path $clean 'readme.txt') -Value 'clean fixture'
    Invoke-FixtureGit $clean @('add', 'readme.txt') | Out-Null
    Invoke-FixtureGit $clean @('commit', '-q', '-m', 'initial commit') | Out-Null
    $cleanRemote = Join-Path $work 'clean-origin.git'
    Invoke-FixtureGit $work @('init', '-q', '--bare', 'clean-origin.git') | Out-Null
    Invoke-FixtureGit $cleanRemote @('symbolic-ref', 'HEAD', 'refs/heads/main') | Out-Null
    Invoke-FixtureGit $clean @('remote', 'add', 'origin', $cleanRemote) | Out-Null
    Invoke-FixtureGit $clean @('push', '-q', '-u', 'origin', 'main') | Out-Null

    $rClean = Invoke-AuditJson $clean
    Assert 'A1 clean repo: exit 0' ($rClean.ExitCode -eq 0) "exit=$($rClean.ExitCode) text=$($rClean.Text)"
    Assert 'A2 clean repo: JSON parses' ($null -ne $rClean.Json) $rClean.Text
    Assert 'A3 clean repo: no REVIEW items' ($null -ne $rClean.Json -and $rClean.Json.summary.review -eq 0) ('review=' + $rClean.Json.summary.review)
    Assert 'A4 clean repo: no CLEANABLE items' ($null -ne $rClean.Json -and $rClean.Json.summary.cleanable -eq 0) ('cleanable=' + $rClean.Json.summary.cleanable)
    Assert 'A5 clean repo: primary branch is KEEP/in sync' ($null -ne $rClean.Json -and $rClean.Json.primary.classification -eq 'KEEP') ('primary=' + $rClean.Json.primary.classification)
    Assert 'A6 clean repo: exactly one worktree' ($null -ne $rClean.Json -and @($rClean.Json.worktrees).Count -eq 1) ('worktrees=' + @($rClean.Json.worktrees).Count)

    # ========================================================================
    Write-Host 'B. rich repository (worktrees, branches, stash, diverged main)'
    $rich = Join-Path $work 'rich-repo'
    New-Item -ItemType Directory -Force -Path $rich | Out-Null
    Invoke-FixtureGit $rich @('init', '-q') | Out-Null
    Invoke-FixtureGit $rich @('config', 'user.email', 'hygiene@test.local') | Out-Null
    Invoke-FixtureGit $rich @('config', 'user.name', 'Hygiene Test') | Out-Null
    Invoke-FixtureGit $rich @('checkout', '-q', '-b', 'main') | Out-Null
    Set-Content -LiteralPath (Join-Path $rich 'readme.txt') -Value 'rich fixture'
    Invoke-FixtureGit $rich @('add', 'readme.txt') | Out-Null
    Invoke-FixtureGit $rich @('commit', '-q', '-m', 'initial commit') | Out-Null
    $richRemote = Join-Path $work 'rich-origin.git'
    Invoke-FixtureGit $work @('init', '-q', '--bare', 'rich-origin.git') | Out-Null
    Invoke-FixtureGit $richRemote @('symbolic-ref', 'HEAD', 'refs/heads/main') | Out-Null
    Invoke-FixtureGit $rich @('remote', 'add', 'origin', $richRemote) | Out-Null
    Invoke-FixtureGit $rich @('push', '-q', '-u', 'origin', 'main') | Out-Null

    $wtMerged = Join-Path $work 'wt-merged'
    Invoke-FixtureGit $rich @('worktree', 'add', '-q', '-b', 'wt-merged', $wtMerged) | Out-Null
    $wtUnpushed = Join-Path $work 'wt-unpushed'
    Invoke-FixtureGit $rich @('worktree', 'add', '-q', '-b', 'wt-unpushed', $wtUnpushed) | Out-Null
    Invoke-FixtureGit $wtUnpushed @('push', '-q', '-u', 'origin', 'wt-unpushed') | Out-Null
    Set-Content -LiteralPath (Join-Path $wtUnpushed 'unpushed.txt') -Value 'unique unpushed work'
    Invoke-FixtureGit $wtUnpushed @('add', 'unpushed.txt') | Out-Null
    Invoke-FixtureGit $wtUnpushed @('commit', '-q', '-m', 'unpushed work') | Out-Null

    $wtPushed = Join-Path $work 'wt-pushed'
    Invoke-FixtureGit $rich @('worktree', 'add', '-q', '-b', 'wt-pushed', $wtPushed) | Out-Null
    Set-Content -LiteralPath (Join-Path $wtPushed 'pushed.txt') -Value 'pushed work'
    Invoke-FixtureGit $wtPushed @('add', 'pushed.txt') | Out-Null
    Invoke-FixtureGit $wtPushed @('commit', '-q', '-m', 'pushed work') | Out-Null
    Invoke-FixtureGit $wtPushed @('push', '-q', '-u', 'origin', 'wt-pushed') | Out-Null

    $wtLocked = Join-Path $work 'wt-locked'
    Invoke-FixtureGit $rich @('worktree', 'add', '-q', '-b', 'wt-locked', $wtLocked) | Out-Null
    Invoke-FixtureGit $rich @('worktree', 'lock', '--reason', 'held by test', $wtLocked) | Out-Null

    $wtGone = Join-Path $work 'wt-gone'
    Invoke-FixtureGit $rich @('worktree', 'add', '-q', '-b', 'wt-gone', $wtGone) | Out-Null
    Remove-Item -LiteralPath $wtGone -Recurse -Force

    Add-Content -LiteralPath (Join-Path $rich 'readme.txt') -Value 'stashed change'
    Invoke-FixtureGit $rich @('stash', 'push', '-q', '-m', 'hygiene test stash') | Out-Null

    Invoke-FixtureGit $rich @('branch', 'local-merged') | Out-Null
    Invoke-FixtureGit $rich @('checkout', '-q', '-b', 'local-unmerged') | Out-Null
    Set-Content -LiteralPath (Join-Path $rich 'unmerged.txt') -Value 'unmerged work'
    Invoke-FixtureGit $rich @('add', 'unmerged.txt') | Out-Null
    Invoke-FixtureGit $rich @('commit', '-q', '-m', 'unmerged work') | Out-Null
    Invoke-FixtureGit $rich @('checkout', '-q', 'main') | Out-Null

    Invoke-FixtureGit $rich @('branch', 'remote-counterpart') | Out-Null
    Invoke-FixtureGit $rich @('push', '-q', 'origin', 'remote-counterpart') | Out-Null

    # local main commit (ahead), remote main commit (behind) -> diverged
    Set-Content -LiteralPath (Join-Path $rich 'local-main.txt') -Value 'local main work'
    Invoke-FixtureGit $rich @('add', 'local-main.txt') | Out-Null
    Invoke-FixtureGit $rich @('commit', '-q', '-m', 'local main work') | Out-Null
    $other = Join-Path $work 'other-clone'
    Invoke-FixtureGit $work @('clone', '-q', $richRemote, $other) | Out-Null
    Invoke-FixtureGit $other @('config', 'user.email', 'hygiene@test.local') | Out-Null
    Invoke-FixtureGit $other @('config', 'user.name', 'Hygiene Test') | Out-Null
    Set-Content -LiteralPath (Join-Path $other 'remote-main.txt') -Value 'remote main work'
    Invoke-FixtureGit $other @('add', 'remote-main.txt') | Out-Null
    Invoke-FixtureGit $other @('commit', '-q', '-m', 'remote main work') | Out-Null
    Invoke-FixtureGit $other @('push', '-q', 'origin', 'main') | Out-Null
    Invoke-FixtureGit $rich @('fetch', '-q', 'origin') | Out-Null

    $worktreePaths = @($wtMerged, $wtUnpushed, $wtPushed, $wtLocked)

    # ========================================================================
    Write-Host 'C. classifications (JSON)'
    $stateBefore = Get-FixtureState $rich $worktreePaths
    $rRich = Invoke-AuditJson $rich
    $rText = Invoke-Audit -RepoRoot $rich
    $rVerbose = Invoke-Audit -RepoRoot $rich -AuditArgs @('-Verbose')
    $stateAfter = Get-FixtureState $rich $worktreePaths

    Assert 'C1 rich repo: exit 0' ($rRich.ExitCode -eq 0) "exit=$($rRich.ExitCode) text=$($rRich.Text)"
    Assert 'C2 rich repo: JSON parses' ($null -ne $rRich.Json) $rRich.Text
    $doc = $rRich.Json

    $wtMergedItem = Get-AuditItem $doc 'worktree' 'wt-merged'
    Assert 'C3 merged clean worktree -> CLEANABLE' ($null -ne $wtMergedItem -and $wtMergedItem.classification -eq 'CLEANABLE') ('cls=' + $wtMergedItem.classification)
    Assert 'C4 merged clean worktree suggests worktree remove' (Test-CommandListed $wtMergedItem 'worktree remove')
    Assert 'C5 merged clean worktree suggests branch -d' (Test-CommandListed $wtMergedItem 'branch -d')

    $wtPushedItem = Get-AuditItem $doc 'worktree' 'wt-pushed'
    Assert 'C6 pushed unmerged worktree -> CLEANABLE' ($null -ne $wtPushedItem -and $wtPushedItem.classification -eq 'CLEANABLE') ('cls=' + $wtPushedItem.classification)
    Assert 'C7 pushed unmerged worktree keeps the branch (no -d)' (-not (Test-CommandListed $wtPushedItem 'branch -d'))

    $wtUnpushedItem = Get-AuditItem $doc 'worktree' 'wt-unpushed'
    Assert 'C8 unpushed worktree -> REVIEW' ($null -ne $wtUnpushedItem -and $wtUnpushedItem.classification -eq 'REVIEW') ('cls=' + $wtUnpushedItem.classification)
    Assert 'C9 unpushed worktree reason mentions unpushed commits' ($null -ne $wtUnpushedItem -and (($wtUnpushedItem.reasons -join ' ') -match 'unpushed'))

    $wtLockedItem = Get-AuditItem $doc 'worktree' 'wt-locked'
    Assert 'C10 locked worktree -> REVIEW' ($null -ne $wtLockedItem -and $wtLockedItem.classification -eq 'REVIEW') ('cls=' + $wtLockedItem.classification)
    Assert 'C11 locked worktree reason mentions the lock' ($null -ne $wtLockedItem -and (($wtLockedItem.reasons -join ' ') -match 'locked'))

    $wtGoneItem = Get-AuditItem $doc 'worktree' 'wt-gone'
    Assert 'C12 prunable worktree -> CLEANABLE' ($null -ne $wtGoneItem -and $wtGoneItem.classification -eq 'CLEANABLE') ('cls=' + $wtGoneItem.classification)
    Assert 'C13 prunable worktree suggests git worktree prune' (Test-CommandListed $wtGoneItem 'worktree prune')

    $bMerged = Get-AuditItem $doc 'branch' 'local-merged'
    Assert 'C14 merged no-remote branch -> CLEANABLE' ($null -ne $bMerged -and $bMerged.classification -eq 'CLEANABLE') ('cls=' + $bMerged.classification)
    Assert 'C15 merged no-remote branch suggests branch -d' (Test-CommandListed $bMerged 'branch -d')

    $bUnmerged = Get-AuditItem $doc 'branch' 'local-unmerged'
    Assert 'C16 unmerged no-remote branch -> REVIEW' ($null -ne $bUnmerged -and $bUnmerged.classification -eq 'REVIEW') ('cls=' + $bUnmerged.classification)

    $bRemote = Get-AuditItem $doc 'branch' 'remote-counterpart'
    Assert 'C17 remote branch without upstream -> REVIEW' ($null -ne $bRemote -and $bRemote.classification -eq 'REVIEW') ('cls=' + $bRemote.classification)
    Assert 'C18 remote branch without upstream reason mentions upstream' ($null -ne $bRemote -and (($bRemote.reasons -join ' ') -match 'upstream'))

    $stash = @($doc.stashes)[0]
    Assert 'C19 stash listed -> REVIEW (keep until reviewed)' ($null -ne $stash -and $stash.classification -eq 'REVIEW') ('cls=' + $stash.classification)
    Assert 'C20 stash suggests show before drop' (Test-CommandListed $stash 'stash show')

    Assert 'C21 primary branch diverged -> REVIEW' ($null -ne $doc.primary -and $doc.primary.classification -eq 'REVIEW') ('cls=' + $doc.primary.classification)
    Assert 'C22 primary branch reason reports divergence' ($null -ne $doc.primary -and (($doc.primary.reasons -join ' ') -match 'diverged'))
    Assert 'C23 primary branch suggests merge (non-destructive reconcile)' (Test-CommandListed $doc.primary 'git merge origin')

    # ========================================================================
    Write-Host 'D. JSON shape and summary'
    Assert 'D1 schema fields present' ($doc.schemaVersion -eq 1 -and $doc.tool -eq 'git-hygiene-audit' -and $doc.advisoryOnly -eq $true -and $doc.fetchPerformed -eq $false)
    Assert 'D2 root is the fixture repository' ($doc.root -eq [System.IO.Path]::GetFullPath($rich))
    Assert 'D3 summary total equals the item count' ($doc.summary.total -eq (@($doc.worktrees).Count + @($doc.branches).Count + @($doc.stashes).Count + @($doc.primary | Where-Object { $null -ne $_ }).Count)) ('total=' + $doc.summary.total)
    Assert 'D4 summary classifies every item' (($doc.summary.keep + $doc.summary.review + $doc.summary.cleanable) -eq $doc.summary.total)
    Assert 'D5 summary has REVIEW and CLEANABLE items' ($doc.summary.review -ge 4 -and $doc.summary.cleanable -ge 3) ('review=' + $doc.summary.review + ' cleanable=' + $doc.summary.cleanable)
    $validClasses = @($doc.worktrees) + @($doc.branches) + @($doc.stashes) + @($doc.primary | Where-Object { $null -ne $_ })
    Assert 'D6 every classification is KEEP/REVIEW/CLEANABLE' (@($validClasses | Where-Object { @('KEEP', 'REVIEW', 'CLEANABLE') -notcontains $_.classification }).Count -eq 0)

    # ========================================================================
    Write-Host 'E. safety: advisory commands only, no destructive flags'
    $allSuggested = @()
    foreach ($item in $validClasses) { $allSuggested += @($item.suggestedCommands) }
    Assert 'E1 never suggests git branch -D' (@($allSuggested | Where-Object { $_ -cmatch 'branch\s+-D' }).Count -eq 0)
    Assert 'E2 never suggests git reset --hard' (@($allSuggested | Where-Object { $_ -match 'reset\s+--hard' }).Count -eq 0)
    Assert 'E3 never suggests git clean -fd' (@($allSuggested | Where-Object { $_ -match 'clean\s+-[a-z]*f' }).Count -eq 0)
    Assert 'E5 never suggests git stash drop' (@($allSuggested | Where-Object { $_ -match 'stash\s+drop' }).Count -eq 0)
Assert 'E4 every CLEANABLE item carries at least one suggested command' (@($validClasses | Where-Object { $_.classification -eq 'CLEANABLE' -and @($_.suggestedCommands).Count -eq 0 }).Count -eq 0)

    # ========================================================================
    Write-Host 'F. read-only: zero mutations'
    Assert 'F1 refs/worktrees/stashes/status unchanged by the audit runs' ($stateBefore -eq $stateAfter)

    # ========================================================================
    Write-Host 'G. text mode, verbose, root handling and errors'
    Assert 'G1 text mode prints a summary' ($rText.Text -match 'Summary:')
    Assert 'G2 text mode prints classifications' ($rText.Text -match '\[REVIEW\]' -and $rText.Text -match '\[CLEANABLE\]')
    Assert 'G3 -Verbose adds detail lines' ($rVerbose.Text -match 'detail:')
    $sub = Join-Path $rich 'sub'
    New-Item -ItemType Directory -Force -Path $sub | Out-Null
    $rSub = Invoke-AuditJson $sub
    Assert 'G4 -Root subdirectory normalizes to the repository root' ($null -ne $rSub.Json -and $rSub.Json.root -eq [System.IO.Path]::GetFullPath($rich)) ('root=' + $rSub.Json.root)

    $rMissing = Invoke-Audit -RepoRoot (Join-Path $work 'missing-repo')
    Assert 'G5 missing root: exit 2' ($rMissing.ExitCode -eq 2) ('exit=' + $rMissing.ExitCode)
    $notRepo = Join-Path $work 'not-a-repo'
    New-Item -ItemType Directory -Force -Path $notRepo | Out-Null
    $rNotRepo = Invoke-Audit -RepoRoot $notRepo
    Assert 'G6 non-repository root: exit 2' ($rNotRepo.ExitCode -eq 2) ('exit=' + $rNotRepo.ExitCode)
    Assert 'G7 non-repository root: explicit error message' ($rNotRepo.Text -match 'git-hygiene-audit: ERROR')
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('git-hygiene-audit-tests: {0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    foreach ($f in $script:Failures) { Write-Host "  failed: $f" -ForegroundColor Red }
    exit 1
}
exit 0
