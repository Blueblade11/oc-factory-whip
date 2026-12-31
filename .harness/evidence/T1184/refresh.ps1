#Requires -Version 5.1
<#
.SYNOPSIS
    T1184 read-only snapshot refresh: re-capture open PRs, main SHA, protection
    facts and any missing exact-head check-runs, then re-run triage.ps1.

.DESCRIPTION
    Read-only gh queries only (pr list, git ref, branch protection, commit
    check-runs). Never mutates PRs or branches. Existing check-run snapshots
    whose file name matches <pr>-<head8>.json are reused (per-head-SHA check
    results are immutable once complete); a new head SHA pulls a fresh file.
#>
[CmdletBinding()]
param(
    [string]$Dir = $PSScriptRoot,
    [string]$Repo = 'Blueblade11/oc-factory-whip'
)

$ErrorActionPreference = 'Stop'
$crDir = Join-Path $Dir 'check-runs'
if (-not (Test-Path -LiteralPath $crDir)) { New-Item -ItemType Directory -Path $crDir | Out-Null }

$ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$prListPath = Join-Path $Dir 'pr-list-raw.json'
& gh pr list --repo $Repo --state open --limit 200 --json number,title,headRefName,headRefOid,baseRefName,mergeStateStatus,mergeable,isDraft,updatedAt,createdAt,author,statusCheckRollup |
    Set-Content -LiteralPath $prListPath -Encoding utf8
if ($LASTEXITCODE -ne 0) { Write-Host 'FAIL  gh pr list'; exit 1 }

$prs = @(Get-Content -LiteralPath $prListPath -Raw | ConvertFrom-Json)

$main = & gh api "repos/$Repo/git/ref/heads/main" --jq '.object.sha'
$protJson = & gh api "repos/$Repo/branches/main/protection" --jq '{strict:.required_status_checks.strict,contexts:.required_status_checks.contexts}'
$protection = if ($protJson) { $protJson | ConvertFrom-Json } else { $null }
[ordered]@{ captured_at = $ts; main_sha = [string]$main; protection = $protection } |
    ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $Dir 'snapshot-meta.json') -Encoding utf8

foreach ($p in $prs) {
    $sha = [string]$p.headRefOid
    $out = Join-Path $crDir ("{0}-{1}.json" -f $p.number, $sha.Substring(0, 8))
    if (Test-Path -LiteralPath $out) {
        try {
            $prev = Get-Content -LiteralPath $out -Raw | ConvertFrom-Json
            $done = @($prev.check_runs | Where-Object { $_.name -eq 'selftest' -and $_.head_sha -eq $sha -and $_.status -eq 'completed' })
            if ($done.Count -gt 0) { continue }
        }
        catch { }
    }
    $raw = & gh api "repos/$Repo/commits/$sha/check-runs?per_page=100"
    if ($LASTEXITCODE -ne 0) { Write-Host "FAIL  check-runs #$($p.number) $sha"; exit 1 }
    $j = $raw | ConvertFrom-Json
    $trim = [ordered]@{
        total_count = $j.total_count
        check_runs = @($j.check_runs | ForEach-Object {
            [ordered]@{
                name = $_.name; head_sha = $_.head_sha; status = $_.status; conclusion = $_.conclusion
                started_at = $_.started_at; completed_at = $_.completed_at; html_url = $_.html_url
            }
        })
    }
    $trim | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $out -Encoding utf8
}

& (Join-Path $Dir 'triage.ps1') -Dir $Dir
