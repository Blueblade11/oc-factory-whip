#Requires -Version 7.0
<#
.SYNOPSIS
    Merge-readiness checker for the autonomous merge policy
    (docs/workflow/autonomous-merge-policy.md). Mechanical gates: the REQUIRED
    admission-record gate (I85C, issue #85 work order 2 - a persisted
    `harness.ps1 merge-admission` record with verdict ACCEPT; fail closed when
    absent), then GitHub-side gates G3 (diff scope), G4 (review state),
    G5 (base + mergeable/clean), G6 (branch-protection readback on the base,
    exact-head `selftest` success, status check rollup), and G7 (changed-path
    whitelist against g7-paths.json with recorded human approval, T1084 /
    issue #1060). G1/G2 (board + suite evidence) and G8 (audit) remain process
    gates - the operator/Oscar confirms them from the board, evidence archives,
    and the policy doc.

.DESCRIPTION
    The admission gate runs FIRST (local evidence fails fast, no network call):
    missing/unreadable/non-ACCEPT record = FAIL (missing evidence is rejection,
    never a skip). The context-budget gate (T312, issue #355) and the docs
    hygiene gate (T302, issue #346) then run the read-only linters against the
    repo: non-blocking when clean, they only FAIL readiness when a linter FAILs
    (over-budget context files, duplicate decision ids, or stale/oversized docs).
    One GraphQL query fetches the PR data, then one read-only REST call reads
    back branch protection (G6, fail closed when unverifiable). G7 classifies
    every changed path against the machine-readable list beside this script
    (g7-paths.json, mirrored by docs/workflow/autonomous-merge-policy.md) and
    prints a per-path verdict; any human-approval-required path fails closed
    unless -G7ApprovalRef names a recorded Approved human-auth ledger grant bound
    to this PR (missing/unreadable list, missing/invalid grant, or a truncated
    changed-file list all FAIL closed). Exits 0 when all checked gates pass, 1 on
    any FAIL. Read-only: never merges, never mutates (T1376 exception: the
    cooperative .harness\board-global.lock metadata file, see below).

    Board-global mutex (T1376, issue #1376): merge-readiness is a board-GLOBAL
    verb and is mutually exclusive across sessions with harness.ps1
    merge-admission, sync-from-github and any other merge-readiness run. The
    lock file <Project>\.harness\board-global.lock is held open with
    FileShare.None for the run's duration (same semantics as the engine's
    Enter-BoardGlobalLock); a second session fails closed BOARD-GLOBAL-BUSY.
    The lock is taken only when <Project>\.harness exists, and is released on
    every exit path (success, FAIL, terminating error).

.EXAMPLE
    pwsh tools/merge-readiness.ps1 -Pr 33 -ExpectedBase main -ExpectedFiles "a.md,b.ps1" `
        -Project D:\repo -AdmissionTask T001 -AdmissionRef feat-branch

.NOTES
    Compatibility: PowerShell 7 (pwsh) only (T400/#492).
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
    [switch]$SkipDocsLint,      # tolerate an unavailable repo path / older install
    # T1084 (issue #1060): mechanical G7 changed-path whitelist + recorded approval
    [string]$G7ApprovalRef,     # human-auth authorization id approving G7 paths for this PR
    [string]$HumanAuthStateDir  # human-auth ledger dir (default ~/.config/opencode/state/human-auth)
)

$ErrorActionPreference = 'Stop'
$fail = 0
function Gate { param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) { Write-Output "PASS  $Name - $Detail" }
    else { $script:fail++; Write-Output "FAIL  $Name - $Detail" }
}

# --- G7 changed-path whitelist helpers (T1084 / issue #1060) ---------------------------
# Machine-readable list lives beside this script (g7-paths.json); missing/empty/unreadable
# list = FAIL closed in the G7 section below.
$script:G7ListPath = Join-Path $PSScriptRoot 'g7-paths.json'
function Read-G7PathPatterns {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "G7 path list not found: $Path" }
    $doc = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $patterns = @()
    if ($doc -and $doc.PSObject.Properties['paths']) {
        $patterns = @($doc.paths | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    }
    if ($patterns.Count -eq 0) { throw "G7 path list is empty: $Path" }
    return @($patterns)
}
function Test-G7ProtectedPath {
    param([string]$Path, [string[]]$Patterns)
    $norm = ([string]$Path).Trim() -replace '\\', '/'
    while ($norm.StartsWith('./')) { $norm = $norm.Substring(2) }
    foreach ($rawPat in @($Patterns)) {
        $pat = ([string]$rawPat).Trim() -replace '\\', '/'
        if (-not $pat) { continue }
        if ($pat.EndsWith('/**')) {
            $prefix = $pat.Substring(0, $pat.Length - 3)
            if ($norm.StartsWith($prefix + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        elseif ([string]::Equals($norm, $pat, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}
function Get-G7Approval {
    param([string]$Ref, [string]$StateDir, [string]$Owner, [string]$Repo, [int]$Pr)
    $res = [pscustomobject]@{ Ok = $false; By = $null; Detail = '' }
    if ([string]::IsNullOrWhiteSpace($Ref)) {
        $res.Detail = 'no recorded owner approval: pass -G7ApprovalRef <human-auth id>'
        return $res
    }
    if ([string]::IsNullOrWhiteSpace($StateDir)) {
        $base = $env:USERPROFILE
        if ([string]::IsNullOrWhiteSpace($base)) { $base = $HOME }
        if ([string]::IsNullOrWhiteSpace($base)) {
            $res.Detail = "approval ref '$Ref' unverifiable: human-auth state dir unresolved (fail closed)"
            return $res
        }
        $StateDir = Join-Path $base '.config\opencode\state\human-auth'
    }
    $ledgerPath = Join-Path $StateDir 'ledger.json'
    if (-not (Test-Path -LiteralPath $ledgerPath -PathType Leaf)) {
        $res.Detail = "approval ref '$Ref' unverifiable: human-auth ledger not found at '$ledgerPath' (fail closed)"
        return $res
    }
    try { $ledger = Get-Content -LiteralPath $ledgerPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { $res.Detail = "approval ref '$Ref' unverifiable: human-auth ledger unreadable (fail closed)"; return $res }
    $rec = $null
    if ($ledger -and $ledger.PSObject.Properties['authorizations'] -and $ledger.authorizations) {
        foreach ($prop in $ledger.authorizations.PSObject.Properties) {
            if ([string]::Equals($prop.Name, $Ref, [System.StringComparison]::OrdinalIgnoreCase)) { $rec = $prop.Value; break }
        }
    }
    if ($null -eq $rec) { $res.Detail = "approval ref '$Ref' not found in human-auth ledger (fail closed)"; return $res }
    $status = [string]$rec.status
    if ($status -notin @('Approved', 'Consumed', 'Completed')) {
        $res.Detail = "approval ref '$Ref' status=$status (must be Approved/Consumed/Completed; fail closed)"
        return $res
    }
    $decision = $rec.decision
    if ($null -eq $decision -or ([string]$decision.decision) -ne 'approved') {
        $res.Detail = "approval ref '$Ref' has no recorded approved decision (fail closed)"
        return $res
    }
    $by = [string]$decision.by
    if ([string]::IsNullOrWhiteSpace($by) -or -not [string]::Equals($by.Trim(), $Owner, [System.StringComparison]::OrdinalIgnoreCase)) {
        $res.Detail = "approval ref '$Ref' approved by '$by' (expected owner '$Owner'; fail closed)"
        return $res
    }
    $expectedTarget = "$Owner/$Repo#$Pr"
    $actualTarget = ([string]$rec.target).Trim()
    if (-not [string]::Equals($actualTarget, $expectedTarget, [System.StringComparison]::OrdinalIgnoreCase)) {
        $res.Detail = "approval ref '$Ref' target='$actualTarget' (expected '$expectedTarget'; fail closed)"
        return $res
    }
    if ($status -eq 'Approved') {
        $exp = $null
        if ($rec.expiresAt -is [DateTime]) { $exp = $rec.expiresAt.ToUniversalTime() }
        elseif ($rec.expiresAt) {
            try { $exp = [DateTime]::Parse([string]$rec.expiresAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
            catch { $exp = $null }
        }
        if ($null -eq $exp -or $exp -lt [DateTime]::UtcNow) {   # T1158: tz-immune UTC comparison
            $res.Detail = "approval ref '$Ref' has expired or has no valid expiry (fail closed)"
            return $res
        }
    }
    $res.Ok = $true
    $res.By = $by
    $res.Detail = "approved ref=$Ref by=$by"
    return $res
}

# --- T1376 (#1376): board-global cooperative cross-session lock -------------------------
# merge-readiness is a board-GLOBAL verb: mutually exclusive across sessions with
# harness.ps1 merge-admission, sync-from-github and other merge-readiness runs.
# Same lock file and semantics as the engine's Enter-BoardGlobalLock: the file is
# held open with FileShare.None for the run's duration; a second session fails
# closed BOARD-GLOBAL-BUSY while a live holder keeps it open. A crashed holder's
# OS handle is released automatically (the leftover metadata file is overwritten
# on next open). Locking only happens when the project's .harness dir exists, so
# arbitrary/absent project paths stay untouched (read-only).
function Enter-MergeReadinessLock {
    param([string]$ProjectRoot, [string]$Operation = 'merge-readiness')
    if ([string]::IsNullOrWhiteSpace($ProjectRoot)) { return $null }
    $harnessDir = Join-Path $ProjectRoot '.harness'
    if (-not (Test-Path -LiteralPath $harnessDir -PathType Container)) { return $null }
    $lockPath = Join-Path $harnessDir 'board-global.lock'
    try {
        $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    }
    catch [System.IO.IOException] {
        throw "BOARD-GLOBAL-BUSY: cannot ${Operation}: another session holds the board-global lock ($lockPath). merge-admission, merge-readiness and sync-from-github are mutually exclusive across sessions; retry after the holder finishes. Caller sessionID='$($env:OPENCODE_SESSION_ID)'."
    }
    $stamp = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ', [System.Globalization.CultureInfo]::InvariantCulture)   # T1158: true UTC, 'Z'-suffixed
    $meta = [ordered]@{ operation = $Operation; sessionID = [string]$env:OPENCODE_SESSION_ID; pid = $PID; acquiredAt = $stamp } | ConvertTo-Json -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($meta)
    $stream.SetLength(0)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    return $stream
}
function Exit-MergeReadinessLock {
    param($Stream)
    if ($null -ne $Stream) { try { $Stream.Dispose() } catch { } }
}
$boardLockStream = Enter-MergeReadinessLock -ProjectRoot $Project
try {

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
if ($fail -gt 0) { Write-Output ''; Write-Output "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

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
    Write-Output 'SKIP  context budget - -SkipContextBudget given'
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
            Write-Output $cbOut
        }
    }
}
if ($fail -gt 0) { Write-Output ''; Write-Output "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

# --- Docs hygiene gate (T302, issue #346) --------------------------------------------
# Runs the read-only docs-size / historical-narration linter against the repo.
# Non-blocking when clean: only a linter FAIL fails readiness. Canonical records
# (.harness/evidence/**, .harness/DECISIONS.md, journal, G8 audits, decision
# records) are excluded by the linter and never modified. -SkipDocsLint tolerates
# an unavailable repo path (or an older install without the linter).
if ($SkipDocsLint) {
    Write-Output 'SKIP  docs hygiene - -SkipDocsLint given'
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
            Write-Output $docsOut
        }
    }
}
if ($fail -gt 0) { Write-Output ''; Write-Output "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }

$query = @'
query($owner:String!,$name:String!,$num:Int!){
  repository(owner:$owner,name:$name){
    pullRequest(number:$num){
      baseRefName
      headRefOid
      mergeable
      mergeStateStatus
      reviewDecision
      state
      files(first:100){totalCount nodes{path}}
      reviewThreads(first:100){totalCount nodes{isResolved}}
      commits(last:1){
        nodes{
          commit{
            oid
            statusCheckRollup{
              state
              contexts(first:100){
                totalCount
                nodes{
                  __typename
                  ... on CheckRun { name status conclusion }
                  ... on StatusContext { context state }
                }
              }
            }
          }
        }
      }
    }
  }
}
'@

$json = & gh api graphql -f query=$query -F owner=$Owner -F name=$Repo -F num=$Pr 2>&1
if ($LASTEXITCODE -ne 0) { Write-Output "FAIL  query - gh api graphql failed: $json"; exit 1 }
$prData = ($json | ConvertFrom-Json).data.repository.pullRequest
if (-not $prData) { Write-Output "FAIL  query - PR #$Pr not found"; exit 1 }

# --- G5: base + mergeable/clean -------------------------------------------------------
if (-not $ExpectedBase) {
    $ExpectedBase = 'main'
    Write-Output 'WARN  G5 base - -ExpectedBase not given; defaulting to main (non-main targets must be explicit)'
}
Gate 'G5 base' ($prData.baseRefName -eq $ExpectedBase) "base=$($prData.baseRefName) expected=$ExpectedBase"
Gate 'G5 mergeable' ($prData.mergeable -eq 'MERGEABLE') "mergeable=$($prData.mergeable)"
Gate 'G5 clean' ($prData.mergeStateStatus -eq 'CLEAN') "mergeStateStatus=$($prData.mergeStateStatus)"
Gate 'G5 open' ($prData.state -eq 'OPEN') "state=$($prData.state)"

# --- G4: review state ------------------------------------------------------------------
$rd = $prData.reviewDecision
if (-not $rd) { $rd = 'NONE' }
Gate 'G4 no change-request' ($rd -ne 'CHANGES_REQUESTED') "reviewDecision=$rd"
$threadNodes = @($prData.reviewThreads.nodes | Where-Object { $_ })
$threadsTotal = $threadNodes.Count
if ($prData.reviewThreads -and $prData.reviewThreads.PSObject.Properties['totalCount'] -and $null -ne $prData.reviewThreads.totalCount) {
    $threadsTotal = [int]$prData.reviewThreads.totalCount
}
$unresolved = @($threadNodes | Where-Object { -not $_.isResolved })
$threadsTruncated = ($threadsTotal -gt $threadNodes.Count)
Gate 'G4 threads resolved' (($unresolved.Count -eq 0) -and (-not $threadsTruncated)) "unresolved=$($unresolved.Count)/$threadsTotal truncated=$threadsTruncated"

# --- G6: exact-head selftest + rollup + branch protection (fail closed) ------------------
$commitNodes = @($prData.commits.nodes | Where-Object { $_ })
$lastCommit = $null
if ($commitNodes.Count -gt 0) { $lastCommit = $commitNodes[0].commit }
$headOid = ''
if ($lastCommit -and $lastCommit.PSObject.Properties['oid']) { $headOid = [string]$lastCommit.oid }
$headRefOid = ''
if ($prData.PSObject.Properties['headRefOid']) { $headRefOid = [string]$prData.headRefOid }
Gate 'G6 head' (($headOid.Length -eq 40) -and ($headOid -eq $headRefOid)) "commit=$headOid headRefOid=$headRefOid"

$rollup = $null
if ($lastCommit -and $lastCommit.PSObject.Properties['statusCheckRollup']) { $rollup = $lastCommit.statusCheckRollup }
$rollupState = ''
if ($rollup -and $rollup.PSObject.Properties['state']) { $rollupState = [string]$rollup.state }
Gate 'G6 checks green' (($null -ne $rollup) -and ($rollupState -eq 'SUCCESS')) "rollup=$(if ($rollupState) { $rollupState } else { '<none>' })"

$ctxNodes = @()
$ctxTotal = 0
if ($rollup -and $rollup.PSObject.Properties['contexts'] -and $rollup.contexts) {
    $ctxNodes = @($rollup.contexts.nodes | Where-Object { $_ })
    $ctxTotal = $ctxNodes.Count
    if ($rollup.contexts.PSObject.Properties['totalCount'] -and $null -ne $rollup.contexts.totalCount) {
        $ctxTotal = [int]$rollup.contexts.totalCount
    }
}
$selftestOk = $false
$selftestDetail = 'selftest check not found on head commit'
foreach ($c in $ctxNodes) {
    $isCheckRun = ($c.PSObject.Properties['name'] -and $null -ne $c.name -and ([string]$c.name) -eq 'selftest')
    $isStatusCtx = ($c.PSObject.Properties['context'] -and $null -ne $c.context -and ([string]$c.context) -eq 'selftest')
    if ($isCheckRun) {
        $st = ''
        if ($c.PSObject.Properties['status']) { $st = [string]$c.status }
        $co = ''
        if ($c.PSObject.Properties['conclusion']) { $co = [string]$c.conclusion }
        if ($st -eq 'COMPLETED' -and $co -eq 'SUCCESS') {
            $selftestOk = $true
            $selftestDetail = "CheckRun selftest status=$st conclusion=$co"
        }
        elseif (-not $selftestOk) {
            $selftestDetail = "CheckRun selftest status=$st conclusion=$co (need COMPLETED/SUCCESS)"
        }
    }
    if ($isStatusCtx) {
        $scState = ''
        if ($c.PSObject.Properties['state']) { $scState = [string]$c.state }
        if ($scState -eq 'SUCCESS') {
            $selftestOk = $true
            $selftestDetail = "StatusContext selftest state=$scState"
        }
        elseif (-not $selftestOk) {
            $selftestDetail = "StatusContext selftest state=$scState (need SUCCESS)"
        }
    }
}
if (-not $selftestOk -and $ctxTotal -gt $ctxNodes.Count) {
    $selftestDetail = "contexts truncated ($($ctxNodes.Count)/$ctxTotal): selftest success on head not proven"
}
Gate 'G6 selftest' $selftestOk $selftestDetail

# G6 branch-protection readback: base branch must have strict required checks,
# `selftest` required, conversation resolution on, enforce_admins on, require-PR
# on and no bypass restrictions. Unreadable/unparseable = FAIL (fail closed).
$protBranch = $ExpectedBase
$protCode = 0
$protRaw = ''
try {
    $protRaw = & gh api "repos/$Owner/$Repo/branches/$protBranch/protection" 2>&1
    $protCode = $LASTEXITCODE
}
catch {
    $protRaw = $_.Exception.Message
    $protCode = 1
}
$protOk = $false
$protDetail = ''
if ($protCode -ne 0) {
    $protDetail = "protection read failed (exit $protCode): $(($protRaw | Out-String).Trim())"
}
else {
    $prot = $null
    try { $prot = (($protRaw | Out-String).Trim() | ConvertFrom-Json) } catch { $prot = $null }
    if ($null -eq $prot) {
        $protDetail = 'protection JSON unparseable (fail closed)'
    }
    else {
        $strictOk = $false
        $selftestRequired = $false
        $convOk = $false
        $enfOk = $false
        $prOk = $false
        $restrOk = $false
        if ($prot.PSObject.Properties['required_status_checks'] -and $prot.required_status_checks) {
            $rsc = $prot.required_status_checks
            if ($rsc.PSObject.Properties['strict'] -and ($rsc.strict -eq $true)) { $strictOk = $true }
            $reqCtx = @()
            if ($rsc.PSObject.Properties['contexts'] -and $rsc.contexts) {
                foreach ($cx in @($rsc.contexts)) { if ($cx) { $reqCtx += [string]$cx } }
            }
            if ($rsc.PSObject.Properties['checks'] -and $rsc.checks) {
                foreach ($chk in @($rsc.checks)) {
                    if ($chk -and $chk.PSObject.Properties['context'] -and $chk.context) { $reqCtx += [string]$chk.context }
                }
            }
            $selftestRequired = ($reqCtx -contains 'selftest')
        }
        if ($prot.PSObject.Properties['required_conversation_resolution'] -and $prot.required_conversation_resolution -and
            $prot.required_conversation_resolution.PSObject.Properties['enabled'] -and ($prot.required_conversation_resolution.enabled -eq $true)) { $convOk = $true }
        if ($prot.PSObject.Properties['enforce_admins'] -and $prot.enforce_admins -and
            $prot.enforce_admins.PSObject.Properties['enabled'] -and ($prot.enforce_admins.enabled -eq $true)) { $enfOk = $true }
        if ($prot.PSObject.Properties['required_pull_request_reviews'] -and $null -ne $prot.required_pull_request_reviews) { $prOk = $true }
        if ($prot.PSObject.Properties['restrictions'] -and $null -eq $prot.restrictions) { $restrOk = $true }
        $protOk = ($strictOk -and $selftestRequired -and $convOk -and $enfOk -and $prOk -and $restrOk)
        $protDetail = "branch=$protBranch strict=$strictOk selftest-required=$selftestRequired conversation-resolution=$convOk enforce-admins=$enfOk require-pr=$prOk restrictions-null=$restrOk"
    }
}
Gate 'G6 protection' $protOk $protDetail

# --- G3/G7: diff-scope containment + human-approval path whitelist ----------------------
$paths = @($prData.files.nodes | ForEach-Object { $_.path } | Where-Object { $_ })
$filesTotal = $paths.Count
$filesHasTotal = ($prData.files -and $prData.files.PSObject.Properties['totalCount'] -and $null -ne $prData.files.totalCount)
if ($filesHasTotal) {
    $filesTotal = [int]$prData.files.totalCount
}
# Fail closed on truncation: prefer totalCount (live GitHub GraphQL always returns it);
# when totalCount is absent (older/partial responses), keep the T1084 heuristic that a
# full first page of 100 nodes means the list may be truncated.
$filesTruncated = ($filesTotal -gt $paths.Count) -or ((-not $filesHasTotal) -and ($paths.Count -ge 100))
if ($filesTruncated) { Write-Output "WARN  G3/G7 - file list truncated ($($paths.Count)/$filesTotal)" }

if ($ExpectedFiles) {
    $expected = @($ExpectedFiles -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $outside = @($paths | Where-Object { $expected -notcontains $_ })
    $missing = @($expected | Where-Object { $paths -notcontains $_ })
    if ($filesTruncated) {
        Gate 'G3 scope' $false "file list truncated ($($paths.Count)/$filesTotal): manifest comparison incomplete"
    }
    else {
        Gate 'G3 scope' ($outside.Count -eq 0) "files=$($paths.Count) outside-scope=$($outside -join '; ')"
    }
    if ($missing.Count) { Write-Output "INFO  expected-but-absent files: $($missing -join ', ')" }
}
else {
    Write-Output "WARN  G3 - -ExpectedFiles not given; skipped (PR touches $($paths.Count) files: $($paths -join ', '))"
}

# --- G7: changed-path whitelist + recorded approval (T1084 / issue #1060) ---------------
$g7PatternsOk = $true
try { $g7Patterns = @(Read-G7PathPatterns -Path $script:G7ListPath) }
catch {
    $g7PatternsOk = $false
    Gate 'G7 path list' $false "$($_.Exception.Message) (fail closed)"
}
if ($g7PatternsOk) {
    $g7Paths = @($paths | Where-Object { Test-G7ProtectedPath -Path $_ -Patterns $g7Patterns })
    $approval = $null
    if ($g7Paths.Count -gt 0) {
        $approval = Get-G7Approval -Ref $G7ApprovalRef -StateDir $HumanAuthStateDir -Owner $Owner -Repo $Repo -Pr $Pr
    }
    foreach ($p in $paths) {
        if (Test-G7ProtectedPath -Path $p -Patterns $g7Patterns) {
            $approvedOk = ($null -ne $approval -and [bool]$approval.Ok)
            $approvalDetail = $(if ($approval) { $approval.Detail } else { 'no recorded owner approval' })
            Gate "G7 path $p" $approvedOk "human-approval-required; $approvalDetail"
        }
        else {
            Gate "G7 path $p" $true 'autonomous scope'
        }
    }
    if ($filesTruncated) {
        Gate 'G7 path list' $false 'PR file list truncated at 100; cannot verify all changed paths against the G7 whitelist (fail closed)'
    }
}

Write-Output ''
if ($fail -gt 0) { Write-Output "merge-readiness: FAIL ($fail gate(s)) - do NOT merge"; exit 1 }
Write-Output 'merge-readiness: all mechanical gates PASS (G1/G2/G8 are process gates - confirm per policy)'
exit 0
}
finally {
    Exit-MergeReadinessLock -Stream $boardLockStream
}
