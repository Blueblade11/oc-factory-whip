#requires -Version 7
# T1180 deterministic audit: worktrees / worktree-* branches created during the swarm wave.
# Inputs are the captured read-only git outputs in this directory; nothing outside this
# worktree is touched (no deletion, no pruning, no push).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

function Read-Porcelain([string]$file) {
    $items = @()
    $cur = $null
    foreach ($line in Get-Content $file) {
        if ($line -eq '') {
            if ($cur) { $items += [pscustomobject]$cur; $cur = $null }
            continue
        }
        if ($line -match '^worktree (.+)$') { if ($cur) { $items += [pscustomobject]$cur }; $cur = [ordered]@{ path = $Matches[1]; head = $null; branch = $null; detached = $false; locked = $null; prunable = $false } }
        elseif ($line -match '^HEAD (.+)$') { $cur.head = $Matches[1] }
        elseif ($line -match '^branch refs/heads/(.+)$') { $cur.branch = $Matches[1] }
        elseif ($line -eq 'detached') { $cur.detached = $true }
        elseif ($line -match '^locked(?: (.+))?$') { $cur.locked = if ($Matches[1]) { $Matches[1] } else { 'locked' } }
        elseif ($line -match '^prunable') { $cur.prunable = $true }
    }
    if ($cur) { $items += [pscustomobject]$cur }
    return $items
}

$worktrees = Read-Porcelain (Join-Path $here 'worktrees.porcelain.txt')

$remoteWorktreeBranches = @()
foreach ($line in Get-Content (Join-Path $here 'origin-worktree-branches.txt')) {
    if ($line -match '^([0-9a-f]{40})\s+refs/heads/(.+)$') {
        $remoteWorktreeBranches += [pscustomobject]@{ sha = $Matches[1]; name = $Matches[2] }
    }
}

$localBranches = @{}
foreach ($line in Get-Content (Join-Path $here 'branches.txt')) {
    if ($line -match '^(refs/heads/\S+)\s+([0-9a-f]{40})(?:\s+(\S.*))?\s*$') {
        $localBranches[$Matches[1]] = [pscustomobject]@{ sha = $Matches[2]; worktreepath = if ($Matches[3]) { $Matches[3] } else { $null } }
    }
}

$refMain = (& git rev-parse refs/remotes/origin/main).Trim()

# Bulk ancestry: a commit is "merged into origin/main" iff it is reachable from origin/main.
$mergedSet = [System.Collections.Generic.HashSet[string]]::new()
foreach ($sha in (& git rev-list $refMain)) { [void]$mergedSet.Add($sha.Trim()) }

# Bulk object presence: one git cat-file --batch-check over every origin worktree-* sha.
$uniqueShas = @($remoteWorktreeBranches | ForEach-Object sha | Sort-Object -Unique)
$presentSet = [System.Collections.Generic.HashSet[string]]::new()
$batch = ($uniqueShas -join "`n") | & git cat-file --batch-check 2>$null
foreach ($l in $batch) {
    if ($l -match '^([0-9a-f]{40}) commit ') { [void]$presentSet.Add($Matches[1]) }
}

$wtByBranch = @{}
foreach ($w in $worktrees) {
    if ($w.branch) {
        if (-not $wtByBranch.ContainsKey($w.branch)) { $wtByBranch[$w.branch] = @() }
        $wtByBranch[$w.branch] += $w
    }
}

$rows = @()
foreach ($rb in ($remoteWorktreeBranches | Sort-Object name)) {
    $wtEntries = @()
    if ($wtByBranch.ContainsKey($rb.name)) { $wtEntries = @($wtByBranch[$rb.name]) }
    $local = $localBranches["refs/heads/$($rb.name)"]
    $hasLocal = $null -ne $local
    $localObject = $presentSet.Contains($rb.sha)
    $merged = $mergedSet.Contains($rb.sha)
    $isLocked = $false
    if ($wtEntries.Count -gt 0) { $isLocked = (@($wtEntries | Where-Object { $_.locked }).Count -gt 0) }
    $status = if ($wtEntries.Count -gt 0 -and $isLocked) { 'ACTIVE' } elseif ($wtEntries.Count -gt 0) { 'KEPT' } else { 'ORPHANED' }
    $rows += [pscustomobject]@{
        status          = $status
        name            = $rb.name
        origin_sha      = $rb.sha
        local_branch    = $hasLocal
        local_sha       = if ($hasLocal) { $local.sha } else { '' }
        sha_match       = if ($hasLocal) { $local.sha -eq $rb.sha } else { $false }
        merged_into_main = $merged
        local_object    = $localObject
        worktree_path   = if ($wtEntries.Count -gt 0) { ($wtEntries | ForEach-Object path) -join '; ' } else { '' }
        locked          = if ($wtEntries.Count -gt 0 -and $wtEntries[0].locked) { $wtEntries[0].locked } else { '' }
    }
}

$rows | Export-Csv -Path (Join-Path $here 'classification.csv') -NoTypeInformation -Encoding UTF8
$rows | Group-Object status | ForEach-Object { '{0}: {1}' -f $_.Name, $_.Count }

# Worktree-branch entries in porcelain that are NOT on origin under worktree-<x> (kept local-only worktrees)
$remoteNames = $remoteWorktreeBranches.name
$localOnly = @($worktrees | Where-Object { $_.branch -and ($_.branch -notmatch '^worktree-') })
$dupWorktrees = @($wtByBranch.Keys | Where-Object { @($wtByBranch[$_]).Count -gt 1 })
$weird = @($worktrees | Where-Object { ($_.head -eq '0000000000000000000000000000000000000000') -or ($_.detached -and -not $_.branch) -or ($_.path -match '/origin/') })
"`n-- local-only / non-worktree-* branch worktrees: $($localOnly.Count)"
$localOnly | ForEach-Object { '  {0} | {1}' -f $_.branch, $_.path }
"`n-- duplicate branch registrations: $($dupWorktrees.Count)"
"`n-- weird worktree metadata entries: $($weird.Count)"
$weird | ForEach-Object { '  {0} | head={1} | branch={2} | detached={3}' -f $_.path, $_.head, $_.branch, $_.detached }
"`n-- locked worktrees: $((@($worktrees | Where-Object locked)).Count)"
$worktrees | Where-Object locked | ForEach-Object { '  {0} | {1} | {2}' -f $_.branch, $_.locked, $_.path }
"`n-- other worktree-* branches on origin but missing local branch ref:"
($rows | Where-Object { -not $_.local_branch } | ForEach-Object name)
"`n-- origin branches whose local branch sha differs:"
($rows | Where-Object { $_.local_branch -and -not $_.sha_match } | ForEach-Object { '{0} origin={1} local={2}' -f $_.name, $_.origin_sha.Substring(0,7), $_.local_sha.Substring(0,7) })
