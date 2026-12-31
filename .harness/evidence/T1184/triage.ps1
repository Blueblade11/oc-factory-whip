#Requires -Version 5.1
<#
.SYNOPSIS
    T1184 deterministic open-PR triage queue (offline over a captured snapshot).

.DESCRIPTION
    Reads the captured snapshot in this directory:
      pr-list-raw.json            gh pr list --json (number, title, headRefOid,
                                  headRefName, mergeStateStatus, mergeable, ...)
      check-runs/<pr>-<sha8>.json gh api .../commits/<head>/check-runs per PR
      snapshot-meta.json          captured_at UTC, main_sha, protection facts
    and emits queue.md + queue.json. No network calls, no PR mutations.

    Exact-head selftest verdict = the check run named 'selftest' whose head_sha
    equals the PR headRefOid (filtered explicitly, not taken from the rollup).
    Required check on main is 'selftest' with strict=true (require branches up
    to date), so mergeStateStatus BEHIND blocks merge until the branch is
    updated and CI re-runs.

    Decision table (first match wins), one action per PR:
      mergeable CONFLICTING or mergeStateStatus DIRTY  -> resolve conflict
      selftest absent / not completed                  -> wait CI
      selftest conclusion != success                   -> fix red suite
      selftest success + mergeStateStatus CLEAN        -> merge
      selftest success + mergeStateStatus BEHIND       -> update branch -> wait CI
      selftest success + BLOCKED with pending checks   -> wait CI
      selftest success + BLOCKED, nothing pending      -> blocked: owner review
      anything else                                    -> review: <mergeStateStatus>
#>
[CmdletBinding()]
param(
    [string]$Dir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

$prListPath = Join-Path $Dir 'pr-list-raw.json'
$crDir = Join-Path $Dir 'check-runs'
$metaPath = Join-Path $Dir 'snapshot-meta.json'
$queueMd = Join-Path $Dir 'queue.md'
$queueJson = Join-Path $Dir 'queue.json'

if (-not (Test-Path -LiteralPath $prListPath)) {
    Write-Host "FAIL  missing snapshot: $prListPath"; exit 1
}
$prs = @(Get-Content -LiteralPath $prListPath -Raw | ConvertFrom-Json)
$meta = $null
if (Test-Path -LiteralPath $metaPath) {
    $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
}

function Get-SelftestVerdict {
    param([int]$Number, [string]$HeadSha, [string]$CrDir)
    $file = Join-Path $CrDir ("{0}-{1}.json" -f $Number, $HeadSha.Substring(0, 8))
    if (-not (Test-Path -LiteralPath $file)) {
        return [pscustomobject]@{ Status = 'missing-snapshot'; Conclusion = ''; Runs = @(); Pending = @(); Red = @() }
    }
    $payload = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    $runs = @($payload.check_runs | Where-Object { $_.head_sha -eq $HeadSha })
    $st = @($runs | Where-Object { $_.name -eq 'selftest' })
    $pending = @($runs | Where-Object { $_.status -ne 'completed' } | ForEach-Object { $_.name })
    $red = @($runs | Where-Object {
            $_.name -ne 'selftest' -and $_.status -eq 'completed' -and
            $_.conclusion -notin @('success', 'skipped', 'neutral')
        } | ForEach-Object {
            $d = ''
            if ($_.started_at -and $_.completed_at) {
                try { $d = '@' + [int]([datetime]$_.completed_at - [datetime]$_.started_at).TotalSeconds + 's' } catch { $d = '' }
            }
            "{0}={1}{2}" -f $_.name, $_.conclusion, $d
        })
    if ($st.Count -eq 0) {
        return [pscustomobject]@{ Status = 'missing'; Conclusion = ''; Runs = $runs; Pending = $pending; Red = $red }
    }
    $r = $st[0]
    return [pscustomobject]@{
        Status = [string]$r.status; Conclusion = [string]$r.conclusion
        Runs = $runs; Pending = $pending; Red = $red
    }
}

$rows = @()
foreach ($p in ($prs | Sort-Object number)) {
    $head = [string]$p.headRefOid
    $ms = [string]$p.mergeStateStatus
    $mg = [string]$p.mergeable
    $sv = Get-SelftestVerdict -Number ([int]$p.number) -HeadSha $head -CrDir $crDir
    $stSelftest = if ($sv.Status -eq 'missing' -or $sv.Conclusion -eq '') { $sv.Status } else { "$($sv.Status)/$($sv.Conclusion)" }

    $conflict = if ($mg -eq 'CONFLICTING' -or $ms -eq 'DIRTY') { 'yes' }
        elseif ($mg -eq 'MERGEABLE') { 'no' }
        else { 'unknown' }

    $action = $null; $why = ''
    if ($conflict -eq 'yes') {
        $action = 'resolve conflict'; $why = "mergeable=$mg mergeStateStatus=$ms"
    }
    elseif ($sv.Status -ne 'completed') {
        $action = 'wait CI'
        $why = if ($sv.Pending.Count) { 'pending: ' + ($sv.Pending -join ', ') } else { 'selftest not reported yet' }
    }
    elseif ($sv.Conclusion -ne 'success') {
        $action = 'fix red suite'
        $why = if ($sv.Red.Count) { 'red: ' + ($sv.Red -join ', ') } else { 'selftest=' + $sv.Conclusion }
    }
    elseif ($ms -eq 'CLEAN') {
        $action = 'merge'; $why = 'selftest green, mergeStateStatus CLEAN'
    }
    elseif ($ms -eq 'BEHIND') {
        $action = 'update branch -> wait CI'
        $why = 'selftest green but branch behind main (strict required checks block merge)'
    }
    elseif ($ms -eq 'BLOCKED') {
        if ($sv.Pending.Count) { $action = 'wait CI'; $why = 'pending: ' + ($sv.Pending -join ', ') }
        else { $action = 'blocked: owner review'; $why = 'mergeStateStatus BLOCKED with green selftest, no pending checks' }
    }
    else {
        $action = "review: $ms"; $why = "mergeStateStatus=$ms"
    }

    $rows += [pscustomobject]@{
        pr = [int]$p.number
        head_sha = $head
        branch = [string]$p.headRefName
        title = [string]$p.title
        selftest_exact_head = $stSelftest
        mergeStateStatus = $ms
        mergeable = $mg
        conflict = $conflict
        action = $action
        detail = $why
        pending_checks = @($sv.Pending)
        red_checks = @($sv.Red)
    }
}

$summary = $rows | Group-Object action | Sort-Object Name | ForEach-Object {
    [pscustomobject]@{ action = $_.Name; count = $_.Count }
}

$capturedAt = $null
if ($meta -and $meta.captured_at) {
    $ca = $meta.captured_at
    if ($ca -is [datetime]) { $capturedAt = $ca.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    else { $capturedAt = [string]$ca }
}
$mainSha = if ($meta) { [string]$meta.main_sha } else { $null }

# --- queue.json -------------------------------------------------------------
$payload = [ordered]@{
    task = 'T1184'
    repo = 'Blueblade11/oc-factory-whip'
    captured_at = $capturedAt
    main_sha = $mainSha
    open_pr_count = $rows.Count
    summary = $summary
    rows = $rows
}
$payload | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $queueJson -Encoding utf8

# --- queue.md ---------------------------------------------------------------
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('# T1184 - open PR triage queue')
[void]$sb.AppendLine('')
[void]$sb.AppendLine("- Repo: ``Blueblade11/oc-factory-whip``")
[void]$sb.AppendLine("- Snapshot captured (UTC): ``$capturedAt``")
[void]$sb.AppendLine("- ``main`` at capture: ``$mainSha``")
[void]$sb.AppendLine("- Open PRs: **$($rows.Count)**")
[void]$sb.AppendLine('- Required check on `main`: `selftest` (strict branch protection: branches must be up to date)')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Summary')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| Next action | PRs |')
[void]$sb.AppendLine('|---|---|')
foreach ($s in $summary) { [void]$sb.AppendLine("| $($s.action) | $($s.count) |") }
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Queue (sorted by PR number)')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| PR | Branch / title | Head SHA | selftest @ head | mergeStateStatus | mergeable | Conflict | Next action | Detail |')
[void]$sb.AppendLine('|---|---|---|---|---|---|---|---|---|')
foreach ($r in $rows) {
    $t = $r.title -replace '\|', '/'
    if ($t.Length -gt 64) { $t = $t.Substring(0, 61) + '...' }
    [void]$sb.AppendLine("| #$($r.pr) | ``$($r.branch)`` - $t | ``$($r.head_sha)`` | $($r.selftest_exact_head) | $($r.mergeStateStatus) | $($r.mergeable) | $($r.conflict) | $($r.action) | $($r.detail) |")
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('Verdicts are read from the exact head SHA check-runs (`name=selftest`, `head_sha=headRefOid`).')
[void]$sb.AppendLine('`update branch -> wait CI` is the BEHIND variant of the CI path: with strict required checks the')
[void]$sb.AppendLine('branch must be brought up to date with `main` before `selftest` can pass on the merge commit.')
[void]$sb.AppendLine('Red check durations (`@Ns`) come from check-run started_at/completed_at; "Self-tests (PowerShell 7)=cancelled@~605s"')
[void]$sb.AppendLine('is the 10-minute job timeout.')
Set-Content -LiteralPath $queueMd -Value $sb.ToString() -Encoding utf8

Write-Host ("triage: {0} open PRs -> {1}" -f $rows.Count, $queueMd)
foreach ($s in $summary) { Write-Host ("  {0}: {1}" -f $s.action, $s.count) }
