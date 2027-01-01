#Requires -Version 5.1
<#
.SYNOPSIS
    Serialized PR merge driver (T1186; follow-up to the 405 merge diagnosis).

.DESCRIPTION
    Zero-inference, fail-closed driver for the GitHub PR merge API. It merges
    at most one eligible PR per pass and never batches base updates.

    Each pass:
      1. Re-read open PRs (gh pr list) and pick exactly one candidate with
         mergeStateStatus == CLEAN (not a draft) whose exact head commit has a
         'selftest' check-run from app 15368 with status completed and
         conclusion success.
      2. Merge that PR with PUT /pulls/<n>/merge (merge_method=merge). On a
         405 or 422 response the raw response body is logged and the run stops
         fail-closed (no retry loop, no --admin, no branch-protection change).
      3. After a successful merge, re-read all remaining open PRs. Only when
         -AllowUpdateBranch is given, update at most ONE BEHIND PR with
         PUT /pulls/<n>/update-branch -f expected_head_sha=<head>, then end the
         run so the updated branch's CI can settle. Bases are never batched.

    Unless -Once is given, the driver repeats passes (re-reading open PRs each
    iteration) until -MaxMerges successful merges are reached, no eligible
    candidate exists, or an update-branch / merge failure stops the run.

.PARAMETER Repo
    owner/repo to operate on (required).

.PARAMETER MaxMerges
    Maximum number of successful merges in this run (required, 1..100).

.PARAMETER DryRun
    Read-only: select and print the planned merge (and planned branch update
    when -AllowUpdateBranch is set) without calling the merge or update-branch
    API.

.PARAMETER Once
    Perform a single pass (at most one merge) and exit.

.PARAMETER AllowUpdateBranch
    After a successful merge and re-read, update at most one BEHIND PR via
    PUT /pulls/<n>/update-branch with expected_head_sha pinned to its current
    head, then stop the run so CI can settle.

.PARAMETER GhExe
    gh executable (test seam; default 'gh').

.EXAMPLE
    pwsh tools/merge-serialize.ps1 -Repo Blueblade11/oc-factory-whip -MaxMerges 1 -DryRun

.EXAMPLE
    pwsh tools/merge-serialize.ps1 -Repo Blueblade11/oc-factory-whip -MaxMerges 3 -AllowUpdateBranch

.OUTPUTS
    Human-readable log on stdout. Exit codes: 0 = run completed (merged,
    updated or nothing to do), 1 = merge/update API failure (fail-closed),
    2 = usage or read error.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Repo,
    [Parameter(Mandatory = $true)]
    [ValidateRange(1, 100)]
    [int]$MaxMerges,
    [switch]$DryRun,
    [switch]$Once,
    [switch]$AllowUpdateBranch,
    [string]$GhExe = 'gh'
)

$ErrorActionPreference = 'Stop'
$script:GhExePath = $GhExe
$script:SelftestAppId = 15368

function Get-ObjectProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $prop = $null
    try { $prop = $Object.PSObject.Properties[$Name] } catch { $prop = $null }
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function Invoke-GhNative {
    param([string[]]$Arguments)
    $lines = @()
    $code = -1
    try {
        $raw = & $script:GhExePath @Arguments 2>&1
        $code = $LASTEXITCODE
        foreach ($item in @($raw)) { $lines += [string]$item }
    } catch {
        $code = -1
        $lines += [string]$_.Exception.Message
    }
    return [pscustomobject]@{ ExitCode = $code; Lines = @($lines) }
}

function Get-HttpStatusFromLines {
    param([string[]]$Lines)
    foreach ($line in @($Lines)) {
        if ($line -match '^HTTP/\S+\s+(\d{3})') { return [int]$Matches[1] }
    }
    return 0
}

function Test-ApiResultSuccess {
    param($Result)
    $status = Get-HttpStatusFromLines -Lines $Result.Lines
    if ($status -gt 0) { return ($status -ge 200 -and $status -lt 300) }
    return ($Result.ExitCode -eq 0)
}

function Get-OpenPrs {
    $r = Invoke-GhNative -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'open', '--limit', '200', '--json', 'number,isDraft,headRefOid,mergeStateStatus')
    if ($r.ExitCode -ne 0) {
        throw ("gh pr list failed (exit {0}): {1}" -f $r.ExitCode, (($r.Lines -join ' ').Trim()))
    }
    $txt = ($r.Lines -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
    $parsed = $txt | ConvertFrom-Json
    $list = @()
    foreach ($p in @($parsed)) { if ($null -ne $p) { $list += $p } }
    return $list
}

function Get-CheckRuns {
    param([string]$Sha)
    $endpoint = ("repos/{0}/commits/{1}/check-runs?per_page=100" -f $Repo, $Sha)
    $r = Invoke-GhNative -Arguments @('api', $endpoint)
    if ($r.ExitCode -ne 0) {
        throw ("gh api check-runs failed for {0} (exit {1}): {2}" -f $Sha, $r.ExitCode, (($r.Lines -join ' ').Trim()))
    }
    $txt = ($r.Lines -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
    $parsed = $txt | ConvertFrom-Json
    $runs = Get-ObjectProperty -Object $parsed -Name 'check_runs' -Default @()
    $out = @()
    foreach ($cr in @($runs)) { if ($null -ne $cr) { $out += $cr } }
    return $out
}

function Test-SelftestSuccess {
    param([string]$Sha, [object[]]$CheckRuns)
    $exact = @()
    foreach ($cr in @($CheckRuns)) {
        if ($null -eq $cr) { continue }
        $name = [string](Get-ObjectProperty -Object $cr -Name 'name' -Default '')
        if ($name -ne 'selftest') { continue }
        $app = Get-ObjectProperty -Object $cr -Name 'app' -Default $null
        $appId = 0
        try { $appId = [int](Get-ObjectProperty -Object $app -Name 'id' -Default 0) } catch { $appId = 0 }
        if ($appId -ne $script:SelftestAppId) { continue }
        $headSha = [string](Get-ObjectProperty -Object $cr -Name 'head_sha' -Default '')
        if ($headSha -ne $Sha) { continue }
        $exact += $cr
    }
    if ($exact.Count -eq 0) { return $false }
    foreach ($cr in $exact) {
        $status = [string](Get-ObjectProperty -Object $cr -Name 'status' -Default '')
        $conclusion = [string](Get-ObjectProperty -Object $cr -Name 'conclusion' -Default '')
        if ($status -ne 'completed' -or $conclusion -ne 'success') { return $false }
    }
    return $true
}

function Select-MergeCandidate {
    param([object[]]$OpenPrs)
    $ordered = @($OpenPrs | Sort-Object number)
    foreach ($pr in $ordered) {
        if ($null -eq $pr) { continue }
        $num = 0
        try { $num = [int](Get-ObjectProperty -Object $pr -Name 'number' -Default 0) } catch { $num = 0 }
        if ($num -le 0) { continue }
        $isDraft = $false
        try { $isDraft = [bool](Get-ObjectProperty -Object $pr -Name 'isDraft' -Default $false) } catch { $isDraft = $false }
        if ($isDraft) {
            Write-Host ("  skip PR #{0}: draft" -f $num)
            continue
        }
        $ms = [string](Get-ObjectProperty -Object $pr -Name 'mergeStateStatus' -Default '')
        if ($ms -ne 'CLEAN') {
            Write-Host ("  skip PR #{0}: mergeStateStatus={1} (only CLEAN is mergeable)" -f $num, $ms)
            continue
        }
        $sha = [string](Get-ObjectProperty -Object $pr -Name 'headRefOid' -Default '')
        if ([string]::IsNullOrWhiteSpace($sha)) {
            Write-Host ("  skip PR #{0}: missing headRefOid" -f $num)
            continue
        }
        $checks = @()
        try {
            $checks = Get-CheckRuns -Sha $sha
        } catch {
            Write-Host ("  skip PR #{0}: check-runs read failed: {1}" -f $num, $_.Exception.Message)
            continue
        }
        if (Test-SelftestSuccess -Sha $sha -CheckRuns $checks) {
            Write-Host ("  candidate PR #{0} head={1} mergeStateStatus=CLEAN selftest=completed/success(app 15368)" -f $num, $sha)
            return $pr
        }
        Write-Host ("  skip PR #{0}: exact-head selftest check-run (app 15368) not completed/success" -f $num)
    }
    return $null
}

function Select-BehindPr {
    param([object[]]$OpenPrs)
    $ordered = @($OpenPrs | Sort-Object number)
    foreach ($pr in $ordered) {
        if ($null -eq $pr) { continue }
        $isDraft = $false
        try { $isDraft = [bool](Get-ObjectProperty -Object $pr -Name 'isDraft' -Default $false) } catch { $isDraft = $false }
        if ($isDraft) { continue }
        $ms = [string](Get-ObjectProperty -Object $pr -Name 'mergeStateStatus' -Default '')
        if ($ms -eq 'BEHIND') { return $pr }
    }
    return $null
}

function Invoke-MergePr {
    param([int]$Number)
    $endpoint = ("repos/{0}/pulls/{1}/merge" -f $Repo, $Number)
    return Invoke-GhNative -Arguments @('api', '--include', '--method', 'PUT', $endpoint, '-f', 'merge_method=merge')
}

function Invoke-UpdateBranch {
    param([int]$Number, [string]$ExpectedHeadSha)
    $endpoint = ("repos/{0}/pulls/{1}/update-branch" -f $Repo, $Number)
    return Invoke-GhNative -Arguments @('api', '--include', '--method', 'PUT', $endpoint, '-f', ("expected_head_sha={0}" -f $ExpectedHeadSha))
}

Write-Host ("merge-serialize: repo={0} maxMerges={1} dryRun={2} once={3} allowUpdateBranch={4}" -f $Repo, $MaxMerges, [bool]$DryRun, [bool]$Once, [bool]$AllowUpdateBranch)

$merged = 0
$iterations = 0
$exitCode = 0

while ($merged -lt $MaxMerges) {
    $iterations++
    Write-Host ("PASS {0}: reading open PRs" -f $iterations)
    try {
        $openPrs = Get-OpenPrs
    } catch {
        Write-Host ("ERROR: {0}" -f $_.Exception.Message)
        exit 2
    }
    Write-Host ("PASS {0}: open PRs = {1}" -f $iterations, @($openPrs).Count)

    $candidate = Select-MergeCandidate -OpenPrs $openPrs
    if ($null -eq $candidate) {
        Write-Host "NO-CANDIDATE: no CLEAN PR with exact-head selftest completed/success; stopping."
        break
    }
    $candNum = [int](Get-ObjectProperty -Object $candidate -Name 'number' -Default 0)
    $candSha = [string](Get-ObjectProperty -Object $candidate -Name 'headRefOid' -Default '')

    if ($DryRun) {
        Write-Host ("DRY-RUN: would merge PR #{0} head={1} via PUT /pulls/{0}/merge" -f $candNum, $candSha)
        if ($AllowUpdateBranch) {
            $remaining = @($openPrs | Where-Object { [int](Get-ObjectProperty -Object $_ -Name 'number' -Default 0) -ne $candNum })
            $dryBehind = Select-BehindPr -OpenPrs $remaining
            if ($null -ne $dryBehind) {
                $bNum = [int](Get-ObjectProperty -Object $dryBehind -Name 'number' -Default 0)
                $bSha = [string](Get-ObjectProperty -Object $dryBehind -Name 'headRefOid' -Default '')
                Write-Host ("DRY-RUN: would update-branch PR #{0} expected_head_sha={1} (single BEHIND PR only)" -f $bNum, $bSha)
            }
        }
        break
    }

    $mergeResult = Invoke-MergePr -Number $candNum
    $mergeStatus = Get-HttpStatusFromLines -Lines $mergeResult.Lines
    if (-not (Test-ApiResultSuccess -Result $mergeResult)) {
        $rawBody = ($mergeResult.Lines -join "`n")
        Write-Host ("MERGE-FAILED: PR #{0} http={1} exit={2} raw-body: {3}" -f $candNum, $mergeStatus, $mergeResult.ExitCode, $rawBody)
        if ($mergeStatus -eq 405 -or $mergeStatus -eq 422) {
            Write-Host ("MERGE-FAILED: HTTP {0} on PUT /pulls/{1}/merge; logging raw body and stopping iteration." -f $mergeStatus, $candNum)
        } else {
            Write-Host ("MERGE-FAILED: unexpected response on PUT /pulls/{0}/merge; stopping fail-closed." -f $candNum)
        }
        $exitCode = 1
        break
    }
    $merged++
    Write-Host ("MERGED: PR #{0} head={1} merge_method=merge (http={2}); mergedCount={3}" -f $candNum, $candSha, $mergeStatus, $merged)

    # Always re-read all remaining PRs after a successful merge; never batch base updates.
    try {
        $remainingPrs = Get-OpenPrs
    } catch {
        Write-Host ("ERROR: re-read after merge failed: {0}" -f $_.Exception.Message)
        exit 2
    }
    $remainingCount = @($remainingPrs).Count
    Write-Host ("RE-READ: open PRs after PR #{0} merge = {1}" -f $candNum, $remainingCount)

    if ($AllowUpdateBranch) {
        $behind = Select-BehindPr -OpenPrs $remainingPrs
        if ($null -ne $behind) {
            $bNum = [int](Get-ObjectProperty -Object $behind -Name 'number' -Default 0)
            $bSha = [string](Get-ObjectProperty -Object $behind -Name 'headRefOid' -Default '')
            if ($bNum -le 0 -or [string]::IsNullOrWhiteSpace($bSha)) {
                Write-Host "UPDATE-BRANCH: BEHIND PR missing number/head; skipping fail-closed."
            } else {
                $uResult = Invoke-UpdateBranch -Number $bNum -ExpectedHeadSha $bSha
                $uStatus = Get-HttpStatusFromLines -Lines $uResult.Lines
                if (-not (Test-ApiResultSuccess -Result $uResult)) {
                    $uRaw = ($uResult.Lines -join "`n")
                    Write-Host ("UPDATE-BRANCH-FAILED: PR #{0} http={1} exit={2} raw-body: {3}" -f $bNum, $uStatus, $uResult.ExitCode, $uRaw)
                    $exitCode = 1
                    break
                }
                Write-Host ("UPDATED-BRANCH: PR #{0} expected_head_sha={1} (http={2}); stopping run so its CI can settle." -f $bNum, $bSha, $uStatus)
                # Never update more than one branch per pass; stop so CI can settle.
                break
            }
        } else {
            Write-Host "NO-BEHIND: no BEHIND PR to update."
        }
    }

    if ($Once) { break }
}

Write-Host ("SUMMARY: merged={0} maxMerges={1} iterations={2} exit={3}" -f $merged, $MaxMerges, $iterations, $exitCode)
exit $exitCode
