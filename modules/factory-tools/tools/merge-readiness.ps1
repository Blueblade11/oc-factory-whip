#Requires -Version 5.1
<#
.SYNOPSIS
    Merge-readiness checker for the autonomous merge policy
    (docs/workflow/autonomous-merge-policy.md). Mechanical gates: the REQUIRED
    admission-record gate (I85C, issue #85 work order 2 - a persisted
    `harness.ps1 merge-admission` record with verdict ACCEPT; fail closed when
    absent), then GitHub-side gates G3 (diff scope), G4 (review state),
    G5 (base + mergeable/clean), G6-partial (status check rollup). G1/G2
    (board + suite evidence), G7 (path whitelist) and G8 (audit) are process
    gates - the operator/Oscar confirms them from the board, evidence archives,
    and the policy doc.

.DESCRIPTION
    The admission gate runs FIRST (local evidence fails fast, no network call):
    missing/unreadable/non-ACCEPT record = FAIL (missing evidence is rejection,
    never a skip). The context-budget gate (T312, issue #355) and the docs
    hygiene gate (T302, issue #346) then run the read-only linters against the
    repo: non-blocking when clean, they only FAIL readiness when a linter FAILs
    (over-budget context files, duplicate decision ids, or stale/oversized docs).
    One GraphQL query then fetches everything for the GitHub-side gates. Exits
    0 when all checked gates pass, 1 on any FAIL. Read-only: never merges, never
    mutates.

.EXAMPLE
    pwsh tools/merge-readiness.ps1 -Pr 33 -ExpectedBase main -ExpectedFiles "a.md,b.ps1" `
        -Project D:\repo -AdmissionTask T001 -AdmissionRef feat-branch

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [int]$Pr,
    [string]$ExpectedBase,
    [string]$ExpectedFiles,
    [string]$Owner = 'Blueblade11',
    [string]$Repo = 'oc-factory-whip',
    # I85C (issue #85 batch 2): required admission-record gate parameters
    [string]$Project,          # project root whose .harness\evidence\admission\ holds the record
    [string]$AdmissionTask,    # owning board task id (record dir <task>-<ref>)
    [string]$AdmissionRef,     # diff reference the admission record was produced for
    # T312 (issue #355): context-budget gate (runs the read-only linter)
    [string]$ContextBudgetRoot, # repo root to lint (default: -Project, else discovered from this script)
    [switch]$SkipContextBudget, # tolerate an unavailable repo path / older install
    # T302 (issue #346): docs-size / historical-narration gate
    [string]$DocsRoot,          # repo root to lint (default: -ContextBudgetRoot, -Project, or discovered)
    [switch]$SkipDocsLint       # tolerate an unavailable repo path / older install
)

$ErrorActionPreference = 'Stop'
$fail = 0
function Gate { param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) { Write-Host "PASS  $Name - $Detail" }
    else { $script:fail++; Write-Host "FAIL  $Name - $Detail" -ForegroundColor Red }
}

# --- Admission record gate (I85C, issue #85 work order 2) - REQUIRED, fail closed.
# A persisted `harness.ps1 merge-admission` record with verdict ACCEPT must exist
# at the conventional path <Project>\.harness\evidence\admission\<task>-<ref>\record.json.
# Missing / unreadable / non-ACCEPT = FAIL: missing evidence is rejection, never a
# skip. Runs BEFORE the GitHub query so a local evidence gap fails fast (and can be
# checked without a PR/network).
function Get-AdmissionDirName { param([string]$TaskId, [string]$Ref)
    # Must stay in sync with harness.ps1 Get-AdmissionRefDirName.
    return "$TaskId-$Ref" -replace '[^A-Za-z0-9._-]', '-'
}
$admOk = $false
$admDetail = '-Project/-AdmissionTask/-AdmissionRef not supplied (fail closed)'
if ($Project -and $AdmissionTask -and $AdmissionRef) {
    $admPath = Join-Path (Join-Path $Project '.harness\evidence\admission') `
        (Join-Path (Get-AdmissionDirName $AdmissionTask $AdmissionRef) 'record.json')
    if (-not (Test-Path -LiteralPath $admPath)) {
        $admDetail = "no admission record at '$admPath' (fail closed)"
    }
    else {
        try {
            $rec = Get-Content -LiteralPath $admPath -Raw | ConvertFrom-Json
            if ($rec.verdict -eq 'ACCEPT') { $admOk = $true; $admDetail = "verdict=ACCEPT task=$AdmissionTask ref=$AdmissionRef" }
            else { $admDetail = "verdict=$($rec.verdict) reasons=$(@($rec.reasons) -join '; ')" }
        }
        catch { $admDetail = "admission record unreadable: $($_.Exception.Message)" }
    }
}
Gate 'Admission record' $admOk $admDetail
if ($fail -gt 0) { Write-Host ''; Write-Host "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

# --- Context budget gate (T312, issue #355) -------------------------------------------
# Runs the read-only context-budget linter against the repo. Non-blocking when
# clean: only a linter FAIL (over-budget context files or duplicate decision
# ids) fails readiness. The linter's machine-level global instruction-file
# target is skipped here: a PR is gated on repo content, not on the reviewing
# machine's configuration. -SkipContextBudget tolerates an unavailable repo
# path (or an older install without the linter).
function Resolve-ContextBudgetRoot { param([string]$StartDir)
    if (-not $StartDir) { return $null }
    $candidate = [System.IO.Path]::GetFullPath($StartDir)
    while ($candidate) {
        if (Test-Path -LiteralPath (Join-Path $candidate '.git')) { return $candidate }
        $parent = Split-Path -Parent $candidate
        if (-not $parent -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
    return $null
}
if ($SkipContextBudget) {
    Write-Host 'SKIP  context budget - -SkipContextBudget given'
}
else {
    $lint = Join-Path $PSScriptRoot 'context-budget-lint.ps1'
    $cbRoot = $ContextBudgetRoot
    if (-not $cbRoot) { $cbRoot = $Project }
    if (-not $cbRoot) { $cbRoot = Resolve-ContextBudgetRoot -StartDir $PSScriptRoot }
    if (-not (Test-Path -LiteralPath $lint)) {
        Gate 'Context budget' $false "linter not found: $lint (pass -SkipContextBudget to tolerate)"
    }
    elseif (-not $cbRoot -or -not (Test-Path -LiteralPath $cbRoot -PathType Container)) {
        Gate 'Context budget' $false "repo path unavailable: '$cbRoot' (pass -SkipContextBudget to tolerate)"
    }
    else {
        $cbOut = & $lint -Root $cbRoot -SkipGlobalAgents 2>&1 | Out-String
        $cbCode = $LASTEXITCODE
        if ($cbCode -eq 0) { Gate 'Context budget' $true "clean (root $cbRoot)" }
        else {
            Gate 'Context budget' $false "lint exit $cbCode - run context-budget-lint.ps1 -Root '$cbRoot' (compact .harness/DECISIONS.md with context-budget-compact.ps1 -Apply); pass -SkipContextBudget to tolerate"
            Write-Host $cbOut
        }
    }
}
if ($fail -gt 0) { Write-Host ''; Write-Host "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

# --- Docs hygiene gate (T302, issue #346) --------------------------------------------
# Runs the read-only docs-size / historical-narration linter against the repo.
# Non-blocking when clean: only a linter FAIL fails readiness. Canonical records
# (.harness/evidence/**, .harness/DECISIONS.md, journal, G8 audits, decision
# records) are excluded by the linter and never modified. -SkipDocsLint tolerates
# an unavailable repo path (or an older install without the linter).
if ($SkipDocsLint) {
    Write-Host 'SKIP  docs hygiene - -SkipDocsLint given'
}
else {
    $docsLint = Join-Path $PSScriptRoot 'docs-linter.ps1'
    $docsRootPath = $DocsRoot
    if (-not $docsRootPath) { $docsRootPath = $ContextBudgetRoot }
    if (-not $docsRootPath) { $docsRootPath = $Project }
    if (-not $docsRootPath) { $docsRootPath = Resolve-ContextBudgetRoot -StartDir $PSScriptRoot }
    if (-not (Test-Path -LiteralPath $docsLint)) {
        Gate 'Docs hygiene' $false "linter not found: $docsLint (pass -SkipDocsLint to tolerate)"
    }
    elseif (-not $docsRootPath -or -not (Test-Path -LiteralPath $docsRootPath -PathType Container)) {
        Gate 'Docs hygiene' $false "repo path unavailable: '$docsRootPath' (pass -SkipDocsLint to tolerate)"
    }
    else {
        $docsOut = & $docsLint -Root $docsRootPath 2>&1 | Out-String
        $docsCode = $LASTEXITCODE
        if ($docsCode -eq 0) { Gate 'Docs hygiene' $true "clean (root $docsRootPath)" }
        else {
            Gate 'Docs hygiene' $false "lint exit $docsCode - run docs-linter.ps1 -Root '$docsRootPath'; pass -SkipDocsLint to tolerate"
            Write-Host $docsOut
        }
    }
}
if ($fail -gt 0) { Write-Host ''; Write-Host "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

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
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL  query - gh api graphql failed: $json"; exit 1 }
$prData = ($json | ConvertFrom-Json).data.repository.pullRequest
if (-not $prData) { Write-Host "FAIL  query - PR #$Pr not found"; exit 1 }

# --- G5: base + mergeable/clean -------------------------------------------------------
if ($ExpectedBase) {
    Gate 'G5 base' ($prData.baseRefName -eq $ExpectedBase) "base=$($prData.baseRefName) expected=$ExpectedBase"
} else {
    Write-Host "WARN  G5 base - -ExpectedBase not given; skipped"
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
    Write-Host 'WARN  G6 rollup - no status checks on head commit yet (CI may not have run)'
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
if ($prData.files.nodes.Count -ge 100) { Write-Host 'WARN  G3 - file list truncated at 100; manifest comparison incomplete' }
if ($ExpectedFiles) {
    $expected = @($ExpectedFiles -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $outside = @($paths | Where-Object { $expected -notcontains $_ })
    $missing = @($expected | Where-Object { $paths -notcontains $_ })
    Gate 'G3 scope' ($outside.Count -eq 0) "files=$($paths.Count) outside-scope=$($outside -join '; ')"
    if ($missing.Count) { Write-Host "INFO  expected-but-absent files: $($missing -join ', ')" }
} else {
    Write-Host "WARN  G3 - -ExpectedFiles not given; skipped (PR touches $($paths.Count) files: $($paths -join ', '))"
}

Write-Host ''
if ($fail -gt 0) { Write-Host "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }
Write-Host 'merge-readiness: all mechanical gates PASS (G1/G2/G7/G8 are process gates - confirm per policy)'
exit 0