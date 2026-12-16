#Requires -Version 5.1
<#
.SYNOPSIS
    Merge-readiness checker for the autonomous merge policy
    (docs/workflow/autonomous-merge-policy.md). Mechanical GitHub-side gates
    only: G3 (diff scope), G4 (review state), G5 (base + mergeable/clean),
    G6-partial (status check rollup). G1/G2 (board + suite evidence), G7
    (path whitelist) and G8 (audit) are process gates — the operator/Oscar
    confirms them from the board, evidence archives, and the policy doc.

.DESCRIPTION
    One GraphQL query fetches everything needed. Exits 0 when all checked
    gates pass, 1 on any FAIL. Read-only: never merges, never mutates.

.EXAMPLE
    pwsh tools/merge-readiness.ps1 -Pr 33 -ExpectedBase main -ExpectedFiles "a.md,b.ps1"

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [int]$Pr,
    [string]$ExpectedBase,
    [string]$ExpectedFiles,
    [string]$Owner = 'Blueblade11',
    [string]$Repo = 'oc-factory-whip'
)

$ErrorActionPreference = 'Stop'
$fail = 0
function Gate { param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) { Write-Host "PASS  $Name — $Detail" }
    else { $script:fail++; Write-Host "FAIL  $Name — $Detail" -ForegroundColor Red }
}

$query = @'
query($owner:String!,$name:String!,$num:Int!){
  repository(owner:$owner,name:$name){
    pullRequest(number:$num){
      baseRefName
      mergeable
      mergeStateStatus
      reviewDecision
      state
      files(first:100){nodes{path}}
      reviewThreads(first:100){nodes{isResolved}}
      commits(last:1){nodes{commit{statusCheckRollup{state contexts(first:20){nodes{__typename ... on CheckRun { name } ... on StatusContext { context }} }}}}}
    }
  }
}
'@

$json = & gh api graphql -f query=$query -F owner=$Owner -F name=$Repo -F num=$Pr 2>&1
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL  query — gh api graphql failed: $json"; exit 1 }
$prData = ($json | ConvertFrom-Json).data.repository.pullRequest
if (-not $prData) { Write-Host "FAIL  query - PR #$Pr not found"; exit 1 }

# --- G5: base + mergeable/clean -------------------------------------------------------
if ($ExpectedBase) {
    Gate 'G5 base' ($prData.baseRefName -eq $ExpectedBase) "base=$($prData.baseRefName) expected=$ExpectedBase"
} else {
    Write-Host "WARN  G5 base — -ExpectedBase not given; skipped"
}
Gate 'G5 mergeable' ($prData.mergeable -eq 'MERGEABLE') "mergeable=$($prData.mergeable)"
Gate 'G5 clean' ($prData.mergeStateStatus -eq 'CLEAN') "mergeStateStatus=$($prData.mergeStateStatus)"
Gate 'G5 open' ($prData.state -eq 'OPEN') "state=$($prData.state)"

# --- G4: review state ------------------------------------------------------------------
$rd = $prData.reviewDecision
if (-not $rd) { $rd = 'NONE' }
Gate 'G4 no change-request' ($rd -ne 'CHANGES_REQUESTED') "reviewDecision=$rd"
$threads = @($prData.reviewThreads.nodes)
$unresolved = @($threads | Where-Object { -not $_.isResolved })
Gate 'G4 threads resolved' ($unresolved.Count -eq 0) "unresolved=$($unresolved.Count)/$($threads.Count)"

# --- G6-partial: status check rollup ----------------------------------------------------
$rollup = @($prData.commits.nodes | ForEach-Object { $_.commit.statusCheckRollup })
if ($rollup.Count -eq 0 -or -not $rollup[0]) {
    Write-Host 'WARN  G6 rollup — no status checks on head commit yet (CI may not have run)'
} else {
    $r = $rollup[0]
    $names = @($r.contexts.nodes | ForEach-Object { if ($_.name) { $_.name } elseif ($_.context) { $_.context } })
    $contexts = ($names | Where-Object { $_ }) -join ', '
    if ($r.state -in @('SUCCESS', 'SKIPPED', 'NEUTRAL') -or $null -eq $r.state) {
        Gate 'G6 checks green' $true "rollup=$($r.state) [$contexts]"
    } else {
        Gate 'G6 checks green' $false "rollup=$($r.state) [$contexts]"
    }
}

# --- G3: diff-scope containment ---------------------------------------------------------
$paths = @($prData.files.nodes | ForEach-Object { $_.path })
if ($prData.files.nodes.Count -ge 100) { Write-Host 'WARN  G3 — file list truncated at 100; manifest comparison incomplete' }
if ($ExpectedFiles) {
    $expected = @($ExpectedFiles -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $outside = @($paths | Where-Object { $expected -notcontains $_ })
    $missing = @($expected | Where-Object { $paths -notcontains $_ })
    Gate 'G3 scope' ($outside.Count -eq 0) "files=$($paths.Count) outside-scope=$($outside -join '; ')"
    if ($missing.Count) { Write-Host "INFO  expected-but-absent files: $($missing -join ', ')" }
} else {
    Write-Host "WARN  G3 — -ExpectedFiles not given; skipped (PR touches $($paths.Count) files: $($paths -join ', '))"
}

Write-Host ''
if ($fail -gt 0) { Write-Host "merge-readiness: FAIL ($fail gate(s)) — do NOT merge"; exit 1 }
Write-Host 'merge-readiness: all mechanical gates PASS (G1/G2/G7/G8 are process gates — confirm per policy)'
exit 0