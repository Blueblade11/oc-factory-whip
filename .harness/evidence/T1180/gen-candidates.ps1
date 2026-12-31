#requires -Version 7
# T1180: emit cleanup candidate lists and owner-authorised-only command sheet.
# Read-only: only reads classification.csv / worktrees.porcelain.txt captured in this dir.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$rows = Import-Csv (Join-Path $here 'classification.csv')

function Write-List([string]$name, [object[]]$items, [string[]]$props) {
    $items | Select-Object $props | Export-Csv -Path (Join-Path $here $name) -NoTypeInformation -Encoding UTF8
}

$active = @($rows | Where-Object status -eq 'ACTIVE')
$keptMerged = @($rows | Where-Object { $_.status -eq 'KEPT' -and $_.merged_into_main -eq 'True' })
$keptUnmerged = @($rows | Where-Object { $_.status -eq 'KEPT' -and $_.merged_into_main -eq 'False' })
$orphMerged = @($rows | Where-Object { $_.status -eq 'ORPHANED' -and $_.merged_into_main -eq 'True' })
$orphUnmerged = @($rows | Where-Object { $_.status -eq 'ORPHANED' -and $_.merged_into_main -eq 'False' })

$props = @('status','name','origin_sha','local_branch','sha_match','merged_into_main','local_object','locked','worktree_path')
Write-List 'candidates-active.csv' $active $props
Write-List 'candidates-kept-merged.csv' $keptMerged $props
Write-List 'candidates-kept-unmerged.csv' $keptUnmerged $props
Write-List 'candidates-orphaned-merged.csv' $orphMerged $props
Write-List 'candidates-orphaned-unmerged.csv' $orphUnmerged $props

$cmd = [System.Collections.Generic.List[string]]::new()
$cmd.Add('# T1180 cleanup command sheet — OWNER-AUTHORISED ONLY. Nothing here has been executed.')
$cmd.Add('# Generated from snapshot ' + (Get-Content (Join-Path $here 'snapshot-timestamp.txt')) + ' (base origin/main ' + (Get-Content (Join-Path $here 'origin-main.sha')) + ').')
$cmd.Add('# Re-check each path/ref with git worktree list / git ls-remote before running: the swarm is live and the snapshot is a moving target.')
$cmd.Add('')

$cmd.Add('# === A. ACTIVE worktrees (locked by a live opencode-worktrees session) — DO NOT TOUCH (' + $active.Count + ') ===')
foreach ($r in ($active | Sort-Object name)) { $cmd.Add('#   ' + $r.name + ' -> ' + $r.worktree_path + '  locked=' + $r.locked) }
$cmd.Add('')

$cmd.Add('# === B1. KEPT worktrees whose branch is already contained in origin/main — candidate removal (' + $keptMerged.Count + ') ===')
foreach ($r in ($keptMerged | Sort-Object name)) {
    $cmd.Add('# ' + $r.name + ' merged into origin/main')
    $cmd.Add('git worktree remove "' + $r.worktree_path + '"')
    $cmd.Add('git branch -D ' + $r.name)
    $cmd.Add('git push origin --delete ' + $r.name)
}
$cmd.Add('')

$cmd.Add('# === B2. KEPT worktrees with UNMERGED work — REVIEW ONLY, no deletion command emitted (' + $keptUnmerged.Count + ') ===')
foreach ($r in ($keptUnmerged | Sort-Object name)) {
    $note = if ($r.sha_match -eq 'False') { '  [local branch sha != origin sha]' } else { '' }
    $cmd.Add('#   ' + $r.name + ' -> ' + $r.worktree_path + ' origin=' + $r.origin_sha.Substring(0,12) + $note)
}
$cmd.Add('')

$cmd.Add('# === C1. ORPHANED worktree-* branches (no registered worktree; .git metadata gone) already contained in origin/main — safe delete candidate (' + $orphMerged.Count + ') ===')
foreach ($r in ($orphMerged | Sort-Object name)) {
    $cmd.Add('git push origin --delete ' + $r.name)
}
$cmd.Add('')

$cmd.Add('# === C2. ORPHANED worktree-* branches with UNMERGED work — REVIEW ONLY, no deletion command emitted (' + $orphUnmerged.Count + ') ===')
foreach ($r in ($orphUnmerged | Sort-Object name)) {
    $localNote = if ($r.local_branch -eq 'True' -and $r.sha_match -eq 'True') { 'local branch matches origin' } elseif ($r.local_branch -eq 'True') { 'local branch sha != origin' } else { 'no local branch ref' }
    $cmd.Add('#   ' + $r.name + ' origin=' + $r.origin_sha.Substring(0,12) + ' (' + $localNote + ')')
}
$cmd.Add('')
$cmd.Add('# === D. Broken / detached worktree metadata entries — owner review ===')
$cmd.Add('# t242-merge: worktree registered at F:/Opencode Projects/oc-factory-whip/.git/worktrees/t242-merge with HEAD 0000000000000000000000000000000000000000')
$cmd.Add('#   Inspect the admin entry; git worktree prune --dry-run reported nothing to prune from the audit snapshot.')
$cmd.Add('#   Candidate only after owner inspection: git worktree remove --force "F:/Opencode Projects/oc-factory-whip/.git/worktrees/t242-merge"')
$cmd.Add('# Detached worktrees (no branch): origin-main, origin-main/origin/worktree-implementer-abzyb0 (nested), verifier-t1130, C:/Users/Blu/AppData/Local/Temp/t986-verify-scratch')
$cmd.Add('#   Nested origin-main/origin/worktree-implementer-abzyb0: inspect; candidate `git worktree remove "F:/Opencode Projects/oc-factory-whip.worktrees/origin-main/origin/worktree-implementer-abzyb0"` (owner-authorised).')
$cmd.Add('#   Temp scratch: candidate `git worktree remove "C:/Users/Blu/AppData/Local/Temp/t986-verify-scratch"` (owner-authorised).')

$cmd | Set-Content -Path (Join-Path $here 'cleanup-commands.txt') -Encoding UTF8

"ACTIVE={0} KEPT_MERGED={1} KEPT_UNMERGED={2} ORPHANED_MERGED={3} ORPHANED_UNMERGED={4}" -f $active.Count, $keptMerged.Count, $keptUnmerged.Count, $orphMerged.Count, $orphUnmerged.Count
