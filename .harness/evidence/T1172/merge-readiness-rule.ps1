# T1172 evidence: deterministic pre-merge gate for the required check `selftest`.
#
# WHY THIS EXISTS
#   Branch protection on `main` requires the status check `selftest` from app id
#   15368 AND `strict = true` (require branches to be up to date). GitHub's merge
#   API reports HTTP 405 `Required status check "selftest" is expected.` for a
#   BEHIND head even when a green `selftest` check-run exists on the exact head
#   SHA (see REPORT.md). `gh pr checks` / `statusCheckRollup` only reads check
#   runs on the head commit, so it prints `selftest pass` and hides BEHIND.
#
# RULE (zero-inference, fail-closed, re-evaluated immediately before merge,
# never from cached values):
#   1. Read the PR fresh: headRefOid H, mergeable, mergeStateStatus, state.
#      Require state=OPEN, mergeable=MERGEABLE, mergeStateStatus=CLEAN.
#      BEHIND (or anything else) -> do NOT call the merge API; update the branch
#      (merge origin/main into the PR head), wait for the NEW head SHA to get
#      its own `selftest` run, then re-evaluate.
#   2. List check-runs for the exact head SHA H
#      (GET /repos/{owner}/{repo}/commits/{H}/check-runs?filter=all&per_page=100).
#      Keep runs where name -eq 'selftest' AND app.id -eq 15368. Require >= 1,
#      take the newest, require head_sha -eq H, status -eq 'completed',
#      conclusion -eq 'success'.
#   3. The combined commit-status list is allowed to be empty/pending
#      (total_count 0 is normal for GitHub Actions check-runs) and is NOT a
#      blocker. A same-named commit status WOULD also have to pass.
#   4. Re-read headRefOid and require it still equals H (head may have moved);
#      if not, restart at 1.
#   5. Only then call PUT /repos/{owner}/{repo}/pulls/{n}/merge.
#   6. If the merge API nevertheless returns 405: classify deterministically
#      (Resolve-Merge405Reason) - for a BEHIND head the message is the misleading
#      "Required status check ... is expected"; treat as UPDATE_REQUIRED, not as
#      a CI failure and do not retry the merge.
#
# Usage (live):
#   pwsh .harness/evidence/T1172/merge-readiness-rule.ps1 -Pr 1156
#   exit 0 = PASS (safe to attempt merge), 1 = FAIL, 2 = UPDATE_REQUIRED (behind)
#
# Usage (offline proof of the rule):
#   pwsh .harness/evidence/T1172/merge-readiness-rule.ps1 -SelfTest
#
# Scope note: T1172 writes only .harness/evidence/T1172/. Wiring this gate into
# tools/merge-readiness.ps1 / merge-proof.ps1 is a follow-up task.
[CmdletBinding(DefaultParameterSetName = 'Live')]
param(
    [Parameter(ParameterSetName = 'Live', Mandatory)][int]$Pr,
    [Parameter(ParameterSetName = 'Live')][string]$Repo = 'Blueblade11/oc-factory-whip',
    [Parameter(ParameterSetName = 'SelfTest', Mandatory)][switch]$SelfTest,
    [string]$RequiredContext = 'selftest',
    [long]$RequiredAppId = 15368,
    [switch]$Json
)

function Get-CheckRunVerdict {
    param(
        [string]$State,
        [string]$Mergeable,
        [string]$MergeStateStatus,
        [string]$HeadRefOid,
        [string]$Context = 'selftest',
        [long]$AppId = 15368,
        [object[]]$CheckRuns = @()
    )
    $reasons = @()
    $decision = 'PASS'

    if ($State -and $State -ne 'OPEN') { $reasons += "pr-state=$State (expected OPEN)"; $decision = 'FAIL' }
    if ($Mergeable -ne 'MERGEABLE') { $reasons += "mergeable=$Mergeable (expected MERGEABLE)"; $decision = 'FAIL' }
    if ($MergeStateStatus -ne 'CLEAN') {
        if ($MergeStateStatus -eq 'BEHIND') {
            $reasons += 'mergeStateStatus=BEHIND: head is behind base under strict required checks; gh pr merge would return HTTP 405 "Required status check is expected"; update branch and wait for new selftest run'
            if ($decision -ne 'FAIL') { $decision = 'UPDATE_REQUIRED' }
        }
        else {
            $reasons += "mergeStateStatus=$MergeStateStatus (expected CLEAN)"
            $decision = 'FAIL'
        }
    }

    $matching = @($CheckRuns | Where-Object {
            $_.name -eq $Context -and $_.app -and ([long]$_.app.id -eq $AppId)
        })
    if ($matching.Count -eq 0) {
        $totalForName = @($CheckRuns | Where-Object { $_.name -eq $Context }).Count
        if ($totalForName -gt 0) {
            $apps = (@($CheckRuns | Where-Object { $_.name -eq $Context } | ForEach-Object { $_.app.id }) -join ',')
            $reasons += "required check '$Context' has no run from app_id=$AppId (runs from app ids: $apps)"
        }
        else {
            $reasons += "required check '$Context' has no check-run on head SHA $HeadRefOid (still expected/pending)"
        }
        $decision = 'FAIL'
    }
    else {
        $latest = @($matching | Sort-Object -Property @{ Expression = { if ($_.completed_at) { $_.completed_at } else { '' } } }, @{ Expression = { if ($_.started_at) { $_.started_at } else { '' } } }, id | Select-Object -Last 1)[0]
        if ($latest.head_sha -ne $HeadRefOid) {
            $reasons += "stale selftest: check-run head_sha=$($latest.head_sha) != PR headRefOid=$HeadRefOid"
            $decision = 'FAIL'
        }
        if ($latest.status -ne 'completed') {
            $reasons += "selftest status=$($latest.status) (expected completed)"
            $decision = 'FAIL'
        }
        if ($latest.conclusion -ne 'success') {
            $reasons += "selftest conclusion=$($latest.conclusion) (expected success)"
            $decision = 'FAIL'
        }
    }

    if ($reasons.Count -eq 0) { $reasons = @("mergeStateStatus=CLEAN; headRefOid=$HeadRefOid; selftest completed/success (app_id=$AppId) on exact head SHA") }
    [ordered]@{ decision = $decision; reasons = $reasons; headRefOid = $HeadRefOid; mergeStateStatus = $MergeStateStatus }
}

function Resolve-Merge405Reason {
    param([string]$ErrorMessage, [string]$MergeStateStatus)
    if ($ErrorMessage -match 'Required status check\s+"([^"]+)"\s+is expected') {
        if ($MergeStateStatus -eq 'BEHIND') { return [ordered]@{ cause = 'BEHIND'; required_check = $Matches[1]; rule = 'head behind base under strict required checks; update branch then re-run the exact-head selftest gate' } }
        return [ordered]@{ cause = 'CHECK_NOT_REPORTED_ON_HEAD'; required_check = $Matches[1]; rule = 'required check has not reported on the exact head SHA; wait for it' }
    }
    if ($ErrorMessage -match '(?i)not up to date|out of date|behind') { return [ordered]@{ cause = 'BEHIND'; required_check = $null; rule = 'update branch' } }
    return [ordered]@{ cause = 'UNKNOWN'; required_check = $null; rule = 'inspect raw merge API output; do not retry blindly' }
}

if ($SelfTest) {
    $fail = 0
    function Assert-True {
        param([string]$Name, [bool]$Condition, [string]$Detail)
        if ($Condition) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name :: $Detail"; $script:fail++ }
    }
    $head = '081f6b8f843d379f36774980aaa197c9516e544c'
    $green = @{ id = 1; name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = $head; app = @{ id = 15368; slug = 'github-actions' }; completed_at = '2026-12-31T13:05:25Z'; started_at = '2026-12-31T13:05:22Z' }

    $v1 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @($green)
    Assert-True 'CLEAN + green exact-head selftest (app 15368) => PASS' ($v1.decision -eq 'PASS') ($v1.reasons -join '; ')

    $v2 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'BEHIND' -HeadRefOid $head -CheckRuns @($green)
    Assert-True 'BEHIND + green exact-head selftest => UPDATE_REQUIRED (the T1172 incident shape)' ($v2.decision -eq 'UPDATE_REQUIRED') ($v2.reasons -join '; ')

    $c1 = Resolve-Merge405Reason -ErrorMessage 'gh: Required status check "selftest" is expected. (HTTP 405)' -MergeStateStatus 'BEHIND'
    Assert-True '405 "is expected" + BEHIND => cause BEHIND' ($c1.cause -eq 'BEHIND') ($c1 | ConvertTo-Json -Compress)

    $c2 = Resolve-Merge405Reason -ErrorMessage 'gh: Required status check "selftest" is expected. (HTTP 405)' -MergeStateStatus 'CLEAN'
    Assert-True '405 "is expected" + CLEAN => CHECK_NOT_REPORTED_ON_HEAD' ($c2.cause -eq 'CHECK_NOT_REPORTED_ON_HEAD') ($c2 | ConvertTo-Json -Compress)

    $staleRun = @{ id = 2; name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = 'd6bbd2dbf734b087740efe50a941e38c03ab3f6a'; app = @{ id = 15368 } }
    $v3 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @($staleRun)
    Assert-True 'CLEAN + selftest green on OLD sha only => FAIL (stale output rejected)' ($v3.decision -eq 'FAIL') ($v3.reasons -join '; ')

    $wrongApp = @{ id = 3; name = 'selftest'; status = 'completed'; conclusion = 'success'; head_sha = $head; app = @{ id = 99999 } }
    $v4 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @($wrongApp)
    Assert-True 'CLEAN + selftest from wrong app => FAIL (app_id 15368 pinned)' ($v4.decision -eq 'FAIL') ($v4.reasons -join '; ')

    $red = @{ id = 4; name = 'selftest'; status = 'completed'; conclusion = 'failure'; head_sha = $head; app = @{ id = 15368 } }
    $v5 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @($red)
    Assert-True 'CLEAN + selftest failure => FAIL' ($v5.decision -eq 'FAIL') ($v5.reasons -join '; ')

    $v6 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @()
    Assert-True 'CLEAN + no selftest run on head => FAIL' ($v6.decision -eq 'FAIL') ($v6.reasons -join '; ')

    $queued = @{ id = 5; name = 'selftest'; status = 'in_progress'; conclusion = $null; head_sha = $head; app = @{ id = 15368 } }
    $v7 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'MERGEABLE' -MergeStateStatus 'CLEAN' -HeadRefOid $head -CheckRuns @($queued)
    Assert-True 'CLEAN + selftest in_progress => FAIL' ($v7.decision -eq 'FAIL') ($v7.reasons -join '; ')

    $v8 = Get-CheckRunVerdict -State 'OPEN' -Mergeable 'CONFLICTING' -MergeStateStatus 'DIRTY' -HeadRefOid $head -CheckRuns @($green)
    Assert-True 'DIRTY/CONFLICTING => FAIL' ($v8.decision -eq 'FAIL') ($v8.reasons -join '; ')

    if ($fail -gt 0) { Write-Host "selftest: FAIL ($fail)"; exit 1 }
    Write-Host 'selftest: all merge-readiness rule assertions PASS'
    exit 0
}

if ($PSCmdlet.ParameterSetName -ne 'Live') { Write-Error 'specify -Pr or -SelfTest'; exit 1 }

$q = @'
query($owner:String!,$name:String!,$num:Int!){
  repository(owner:$owner,name:$name){
    pullRequest(number:$num){
      state mergeable mergeStateStatus headRefOid
    }
  }
}
'@
$owner, $name = $Repo -split '/', 2
$raw = & gh api graphql -f query=$q -F owner=$owner -F name=$name -F num=$Pr 2>&1
if ($LASTEXITCODE -ne 0) { Write-Error "gh graphql failed: $raw"; exit 1 }
$p = ($raw | ConvertFrom-Json).data.repository.pullRequest
if (-not $p) { Write-Error "PR #$Pr not found in $Repo"; exit 1 }
$runsRaw = & gh api "repos/$Repo/commits/$($p.headRefOid)/check-runs?filter=all&per_page=100" 2>&1
if ($LASTEXITCODE -ne 0) { Write-Error "gh check-runs failed: $runsRaw"; exit 1 }
$checkRuns = @((($runsRaw | ConvertFrom-Json).check_runs))

$verdict = Get-CheckRunVerdict -State ([string]$p.state) -Mergeable ([string]$p.mergeable) -MergeStateStatus ([string]$p.mergeStateStatus) -HeadRefOid ([string]$p.headRefOid) -Context $RequiredContext -AppId $RequiredAppId -CheckRuns $checkRuns
$out = [ordered]@{ pr = $Pr; repo = $Repo; required = [ordered]@{ context = $RequiredContext; app_id = $RequiredAppId }; verdict = $verdict }
if ($Json) { $out | ConvertTo-Json -Depth 8 } else { Write-Host ("{0}: PR #{1} - {2}" -f $verdict.decision, $Pr, ($verdict.reasons -join ' | ')) }
switch ($verdict.decision) {
    'PASS' { exit 0 }
    'UPDATE_REQUIRED' { exit 2 }
    default { exit 1 }
}
