#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only stale open-PR watchdog (T925, issue #847).

.DESCRIPTION
    Lists, without mutating anything:
      - Completed board tasks that still have an open PR (drift class #586/#858)
      - Open PRs older than -Days days
      - Open PRs whose mergeStateStatus is BEHIND or DIRTY

    Uses gh (optional). If gh is missing or fails, the PR sections are skipped
    with a warning and the script still exits 0 (read-only, fail-soft on gh).

.PARAMETER Root
    Repository root (default: repo containing this script).

.PARAMETER Project
    Harness project root (default: -Root). Used to locate tasks.json.

.PARAMETER TasksPath
    Explicit tasks.json path (overrides -Project/.harness/tasks.json).

.PARAMETER Days
    Age threshold in days for "open PRs older than N days" (default 7).

.PARAMETER Repo
    owner/repo for gh (optional; gh infers from git remote when omitted).

.PARAMETER GhExe
    gh executable (test seam; default 'gh').

.PARAMETER Json
    Emit a single JSON document instead of the human report.

.EXAMPLE
    pwsh tools/stale-open-pr-watchdog.ps1
    pwsh tools/stale-open-pr-watchdog.ps1 -Days 14 -Json
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$Project = '',
    [string]$TasksPath = '',
    [int]$Days = 7,
    [string]$Repo = '',
    [string]$GhExe = 'gh',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..'))
} else {
    $Root = [System.IO.Path]::GetFullPath($Root)
}
if ([string]::IsNullOrWhiteSpace($Project)) { $Project = $Root }
else { $Project = [System.IO.Path]::GetFullPath($Project) }
if ([string]::IsNullOrWhiteSpace($TasksPath)) {
    $TasksPath = Join-Path $Project (Join-Path '.harness' 'tasks.json')
}

# --- load completed tasks ---
$completedTasks = @()
$completedTaskIds = @()
$issueToTask = @{}
if (Test-Path -LiteralPath $TasksPath) {
    try {
        $state = Get-Content -LiteralPath $TasksPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $tasks = @()
        if ($null -ne $state -and $state.PSObject.Properties['tasks']) { $tasks = @($state.tasks) }
        foreach ($t in $tasks) {
            $st = ''
            if ($null -ne $t -and $t.PSObject.Properties['status']) { $st = [string]$t.status }
            if ($st -ne 'Completed') { continue }
            $tid = ''
            if ($t.PSObject.Properties['id']) { $tid = [string]$t.id }
            if ($tid) { $completedTaskIds += $tid }
            $iss = 0
            if ($t.PSObject.Properties['issue'] -and $null -ne $t.issue) {
                $rawIss = [string]$t.issue
                if ($rawIss -match '(\d+)') { $iss = [int]$Matches[1] } else { $iss = 0 }
            }
            if ($iss -gt 0 -and $tid) { $issueToTask[$iss] = $tid }
            $completedTasks += [pscustomobject]@{ id = $tid; issue = $iss; title = $(if ($t.PSObject.Properties['title']) { [string]$t.title } else { '' }) }
        }
    } catch {
        Write-Warning "could not parse tasks.json ($TasksPath): $($_.Exception.Message)"
    }
}

# --- gh availability ---
$ghAvailable = $false
try {
    $null = & $GhExe --version 2>&1
    if ($LASTEXITCODE -eq 0) { $ghAvailable = $true }
} catch { $ghAvailable = $false }

$openPrs = @()
$ghError = $null
if ($ghAvailable) {
    try {
        $ghArgs = @('pr', 'list', '--state', 'open', '--limit', '200', '--json', 'number,title,body,headRefName,createdAt,mergeStateStatus')
        if (-not [string]::IsNullOrWhiteSpace($Repo)) { $ghArgs += @('--repo', $Repo) }
        $raw = & $GhExe @ghArgs 2>&1
        if ($LASTEXITCODE -ne 0) {
            $ghError = ($raw -join ' ').Trim()
        } else {
            $txt = ($raw -join "`n").Trim()
            if ($txt) { $openPrs = @($txt | ConvertFrom-Json) }
        }
    } catch {
        $ghError = $_.Exception.Message
    }
}

$now = [DateTime]::UtcNow   # T1158: tz-immune UTC (Get-Date shifts on corrupt tzdata)

function Get-PrAgeDays {
    param($pr)
    try {
        $raw = $pr.createdAt
        if ($null -eq $raw) { return -1 }
        # PS7 ConvertFrom-Json materialises ISO timestamps as DateTime; PS5.1 keeps
        # the raw string - handle both so age is never culture-dependent or -1.
        if ($raw -is [DateTime]) {
            $created = $raw.ToUniversalTime()
        } else {
            $created = [DateTime]::Parse([string]$raw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }
        return [int][Math]::Floor(($now - $created).TotalDays)
    } catch { return -1 }
}

$completedWithOpenPr = @()
$staleOpenPrs = @()
$behindOrDirty = @()

foreach ($pr in $openPrs) {
    $age = Get-PrAgeDays $pr
    $title = [string]$pr.title
    $body = ''
    if ($pr.PSObject.Properties['body'] -and $null -ne $pr.body) { $body = [string]$pr.body }
    $branch = [string]$pr.headRefName
    $linked = @()
    foreach ($tid in $completedTaskIds) {
        $tidPattern = '(^|[^A-Za-z0-9])' + [regex]::Escape($tid) + '([^0-9]|$)'
        if ([regex]::IsMatch($title, $tidPattern) -or [regex]::IsMatch($branch, $tidPattern)) { $linked += $tid }
    }
    foreach ($text in @($title, $body)) {
        foreach ($m in [regex]::Matches([string]$text, '#(\d+)')) {
            $num = [int]$m.Groups[1].Value
            if ($issueToTask.ContainsKey($num)) { $linked += $issueToTask[$num] }
        }
    }
    $linked = @($linked | Select-Object -Unique)
    if ($linked.Count -gt 0) {
        $completedWithOpenPr += [pscustomobject]@{ pr = $pr.number; title = $title; branch = $branch; ageDays = $age; tasks = ($linked -join ',') }
    }
    if ($age -ge $Days) {
        $staleOpenPrs += [pscustomobject]@{ pr = $pr.number; title = $title; branch = $branch; ageDays = $age }
    }
    $ms = ''
    if ($pr.PSObject.Properties['mergeStateStatus']) { $ms = [string]$pr.mergeStateStatus }
    if ($ms -in @('BEHIND', 'DIRTY')) {
        $behindOrDirty += [pscustomobject]@{ pr = $pr.number; title = $title; branch = $branch; mergeStateStatus = $ms }
    }
}

if ($Json) {
    [pscustomobject]@{
        root = $Root
        project = $Project
        tasksPath = $TasksPath
        days = $Days
        ghAvailable = $ghAvailable
        ghError = $ghError
        completedTasks = $completedTasks
        openPrCount = $openPrs.Count
        completedWithOpenPr = $completedWithOpenPr
        staleOpenPrs = $staleOpenPrs
        behindOrDirty = $behindOrDirty
    } | ConvertTo-Json -Depth 6
    exit 0
}

Write-Host "stale-open-pr-watchdog (read-only) - root=$Root project=$Project days=$Days"
Write-Host ""
if (-not $ghAvailable) {
    Write-Host "WARNING: gh CLI unavailable; PR sections skipped." -ForegroundColor Yellow
} elseif ($ghError) {
    Write-Host "WARNING: gh pr list failed: $ghError" -ForegroundColor Yellow
}
Write-Host "Completed tasks on board: $($completedTasks.Count); open PRs seen: $($openPrs.Count)"
Write-Host ""

Write-Host "=== Completed tasks with open PRs ($($completedWithOpenPr.Count)) ==="
foreach ($x in $completedWithOpenPr) {
    Write-Host "  PR #$($x.pr) (age $($x.ageDays)d) tasks=$($x.tasks) :: $($x.title) [$($x.branch)]"
}
if ($completedWithOpenPr.Count -eq 0) { Write-Host "  (none)" }

Write-Host ""
Write-Host "=== Open PRs older than $Days days ($($staleOpenPrs.Count)) ==="
foreach ($x in $staleOpenPrs) {
    Write-Host "  PR #$($x.pr) (age $($x.ageDays)d) :: $($x.title) [$($x.branch)]"
}
if ($staleOpenPrs.Count -eq 0) { Write-Host "  (none)" }

Write-Host ""
Write-Host "=== Open PRs BEHIND/DIRTY ($($behindOrDirty.Count)) ==="
foreach ($x in $behindOrDirty) {
    Write-Host "  PR #$($x.pr) $($x.mergeStateStatus) :: $($x.title) [$($x.branch)]"
}
if ($behindOrDirty.Count -eq 0) { Write-Host "  (none)" }

exit 0