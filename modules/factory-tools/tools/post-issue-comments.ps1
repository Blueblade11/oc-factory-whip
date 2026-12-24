# post-issue-comments.ps1 - post derived harness issue comments (T239/#331).
#
# Calls harness `issue-comments` (read-only, deterministic) and posts/updates
# the rendered comments to GitHub issues. The engine never calls gh/network;
# this helper is the opt-in posting side.
#
# Safety: -DryRun is ON by default. Pass -Execute to actually post.
# No hardcoded tokens/credentials; relies on the caller's gh auth.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Project,
    [string]$Id,
    [string]$Since,
    [string]$Repo,
    [string]$Harness,
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'

if (-not $Harness) {
    $Harness = Join-Path $PSScriptRoot '..\..\factory-core\engine\harness.ps1'
}
if (-not (Test-Path -LiteralPath $Harness)) {
    # fallback to repo orchestration path
    $fallback = Join-Path $PSScriptRoot '..\..\..\orchestration\harness\harness.ps1'
    if (Test-Path -LiteralPath $fallback) { $Harness = $fallback }
}
if (-not (Test-Path -LiteralPath $Harness)) { throw "Harness not found: $Harness" }

$argsList = @('-NoProfile', '-File', $Harness, 'issue-comments', '-Project', $Project, '-Json')
if ($Id) { $argsList += @('-Id', $Id) }
if ($Since) { $argsList += @('-Since', $Since) }

$json = & pwsh @argsList
if ($LASTEXITCODE -ne 0) { throw "issue-comments failed (exit $LASTEXITCODE)" }
$rows = @()
if ($json) {
    $raw = ($json | Out-String).Trim()
    if ($raw -and $raw -ne '[]') { $rows = @($raw | ConvertFrom-Json) }
}

if ($rows.Count -eq 0) {
    Write-Output 'No issue comments to post.'
    exit 0
}

if (-not $Execute) {
    Write-Output "DRY RUN (pass -Execute to post). $($rows.Count) comment(s):"
    foreach ($r in $rows) {
        $marker = "<!-- harness:issue-comment task=$($r.task) event=$($r.event) at=$($r.at) issue=$($r.issue) -->"
        Write-Output "  - issue=#$($r.issue) task=$($r.task) event=$($r.event) at=$($r.at) marker=$marker"
    }
    exit 0
}

if (-not $Repo) { throw 'Missing -Repo (required with -Execute).' }

$gh = Get-Command gh -ErrorAction SilentlyContinue
if (-not $gh) { throw 'gh CLI not found on PATH (required with -Execute).' }

foreach ($r in $rows) {
    $marker = "<!-- harness:issue-comment task=$($r.task) event=$($r.event) at=$($r.at) issue=$($r.issue) -->"
    $issueNum = [int]$r.issue
    $existingId = $null
    try {
        $commentsJson = & gh api "repos/$Repo/issues/$issueNum/comments" --paginate 2>$null
        if ($LASTEXITCODE -eq 0 -and $commentsJson) {
            $comments = @(($commentsJson | Out-String) | ConvertFrom-Json)
            foreach ($c in $comments) {
                if ($c.body -and $c.body.Contains($marker)) { $existingId = $c.id; break }
            }
        }
    } catch {
        $existingId = $null
    }

    if ($existingId) {
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            Set-Content -LiteralPath $tmp -Value $r.body -Encoding utf8
            & gh api -X PATCH "repos/$Repo/issues/comments/$existingId" -F "body=@$tmp" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "gh api PATCH failed for comment $existingId (issue #$issueNum)" }
            Write-Output "UPDATED issue=#$issueNum task=$($r.task) event=$($r.event) comment=$existingId"
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    } else {
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            Set-Content -LiteralPath $tmp -Value $r.body -Encoding utf8
            & gh issue comment $issueNum --repo $Repo --body-file $tmp | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "gh issue comment failed for issue #$issueNum" }
            Write-Output "POSTED issue=#$issueNum task=$($r.task) event=$($r.event)"
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}
