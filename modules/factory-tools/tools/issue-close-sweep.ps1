#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic batch sweep that closes GitHub issues whose linked harness
    tasks are ALL terminal-done (Completed/Verified). T1193 / issue #1349.

.DESCRIPTION
    harness.ps1 `complete` closes the linked issue fail-soft; this tool is the
    batch/backfill path for misses and for issues linked to tasks that reached
    Verified/Completed through other flows. For every OPEN issue in the tracker
    repo it loads the board mirror (.harness\tasks.json) and closes the issue
    ONLY when EVERY linked board task (task.issue == <number>) is Completed or
    Verified. Issues with mixed/missing task status, or no linked task at all,
    are reported as skipped - never closed.

    Hermetic seam: -GhExe accepts a mock gh script (a .ps1 runs via pwsh -File,
    same contract as harness.ps1's Invoke-HarnessGh; mock state file via
    $env:GH_MOCK_STATE). gh calls are paced ~MinCallGapSec apart and retried on
    the "was submitted too quickly" rate-limit message.

    Listing cap: open issues are listed with --limit 1000, so a sweep only sees
    the first 1000 open issues per run. A larger backlog is reported truncated
    (stderr warning) and the remainder is picked up by subsequent runs - the
    sweep is idempotent, so rerun until clean.

.PARAMETER Project
    Project root containing .harness\tasks.json (default: current directory).

.PARAMETER Repo
    Tracker repo slug owner/repo. Default: the 'Repo:' line the engine writes
    into .harness\PROJECT.md ('## Issue Tracker' section).

.PARAMETER DryRun
    Report what would close without calling gh issue close.

.PARAMETER Json
    Machine-readable JSON verdict on stdout.

.PARAMETER GhExe
    gh executable or mock .ps1 path (default: gh on PATH).

.PARAMETER MinCallGapSec
    Minimum seconds between consecutive gh calls (default 1.2).

.PARAMETER MaxRetries
    Retries for rate-limited ("was submitted too quickly") calls (default 3).

.EXAMPLE
    pwsh issue-close-sweep.ps1 -Project F:\proj -DryRun

.EXAMPLE
    pwsh issue-close-sweep.ps1 -Project F:\proj -Json

.NOTES
    Exit 0 = clean sweep (every open issue closed or legitimately skipped);
    exit 1 = unexpected problem (gh missing, board/tracker unreadable, list
    failure, close failure after retries). Idempotent: a second run sees the
    issues already closed and reports nothing to do.
#>
[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$Repo = '',
    [switch]$DryRun,
    [switch]$Json,
    [string]$GhExe = 'gh',
    [double]$MinCallGapSec = 1.2,
    [int]$MaxRetries = 3
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Project)) { $Project = (Get-Location).Path }
$Project = [System.IO.Path]::GetFullPath($Project)

$script:SweepLastGhCall = $null
$script:SweepCallGapSec = [Math]::Max(0.0, $MinCallGapSec)

function Invoke-SweepGh {
    # Single gh seam (same contract as harness.ps1's Invoke-HarnessGh): a .ps1
    # "gh" runs via pwsh -File. Paces consecutive calls MinCallGapSec apart and
    # retries rate-limited calls ("was submitted too quickly"). Never throws on
    # non-zero exit; returns @{ Exit; Out; Err; NotFound }.
    param([string[]]$GhArgs, [string]$Context = '')
    $attempt = 0
    while ($true) {
        if ($null -ne $script:SweepLastGhCall) {
            $delta = ([DateTimeOffset]::UtcNow - $script:SweepLastGhCall).TotalSeconds
            if ($delta -lt $script:SweepCallGapSec) {
                Start-Sleep -Milliseconds ([int](($script:SweepCallGapSec - $delta) * 1000))
            }
        }
        $script:SweepLastGhCall = [DateTimeOffset]::UtcNow
        $exit = 1; $out = ''; $err = ''; $threw = $false
        try {
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                if ($GhExe -match '(?i)\.ps1$') { $result = & pwsh -NoProfile -File $GhExe @GhArgs 2>&1 }
                else { $result = & $GhExe @GhArgs 2>&1 }
                $exit = $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $prevEAP }
            $out = ($result | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
            $err = ($result | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
            if (-not $out -and $result) { $out = ($result | ForEach-Object { "$_" }) -join "`n" }
        }
        catch {
            $threw = $true
            $exit = if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { $LASTEXITCODE } else { 1 }
            $err = $_.Exception.Message
        }
        $combined = "$out $err"
        # Missing executable (CommandNotFoundException renders as an error record
        # or a thrown term under either EAP): classify as not-available, never as
        # a gh failure with a stale exit code.
        if ($combined -match 'is not recognized|CommandNotFoundException') {
            return @{ Exit = 127; Out = ''; Err = "gh executable not available ($Context): $(($err -replace '\s+', ' ').Trim())"; NotFound = $true }
        }
        if ($exit -ne 0 -and $combined -match 'was submitted too quickly' -and $attempt -lt $MaxRetries) {
            $attempt++
            Start-Sleep -Seconds (3 * $attempt)
            continue
        }
        return @{ Exit = $exit; Out = $out; Err = $err; NotFound = $false }
    }
}

function Get-SweepTaskField {
    # Read a task field from BOTH dictionary keys (OrderedHashtable, PS7+ Read-State)
    # and PSObject properties (PSCustomObject), mirroring harness.ps1 Get-TaskField.
    param([object]$Task, [string]$Name)
    if ($null -eq $Task) { return $null }
    if ($Task -is [System.Collections.IDictionary]) {
        if ($Task.Contains($Name)) { return $Task[$Name] }
        return $null
    }
    $p = $Task.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Get-SweepIssueNumber {
    # Positive int issue number for a task record, or 0.
    param([object]$Task)
    $iv = Get-SweepTaskField -Task $Task -Name 'issue'
    if ($null -ne $iv -and [string]$iv -ne '') {
        $n = 0
        try { $n = [int]$iv } catch {
            $m = [regex]::Match([string]$iv, '(\d+)')
            if ($m.Success) { $n = [int]$m.Groups[1].Value }
        }
        if ($n -gt 0) { return $n }
    }
    return 0
}

function Resolve-SweepRepo {
    # Tracker repo slug: explicit -Repo, else the engine-written 'Repo:' line in
    # .harness\PROJECT.md (same regex family as harness.ps1 Read-IssueTrackerConfig).
    param([string]$ProjectPath, [string]$ExplicitRepo)
    if ($ExplicitRepo) {
        $slug = ([string]$ExplicitRepo).Trim()
        if ($slug -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*/[A-Za-z0-9_.-]+$') {
            throw "Invalid -Repo '$ExplicitRepo' (expected owner/repo)."
        }
        return $slug
    }
    $doc = Join-Path $ProjectPath '.harness\PROJECT.md'
    if (-not (Test-Path -LiteralPath $doc -PathType Leaf)) { return $null }
    $raw = Get-Content -LiteralPath $doc -Raw -Encoding UTF8
    $mRepo = [regex]::Match($raw, '(?im)^\s*-?\s*Repo\s*:\s*([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+)\s*$')
    if ($mRepo.Success) { return $mRepo.Groups[1].Value.Trim() }
    return $null
}

function Read-SweepBoard {
    # Board mirror tasks array; throws with an actionable message when unreadable.
    param([string]$ProjectPath)
    $tasksPath = Join-Path $ProjectPath '.harness\tasks.json'
    if (-not (Test-Path -LiteralPath $tasksPath -PathType Leaf)) {
        throw "board mirror not found: $tasksPath"
    }
    $raw = Get-Content -LiteralPath $tasksPath -Raw -Encoding UTF8
    try { $st = $raw | ConvertFrom-Json } catch { throw "board mirror unparseable ($tasksPath): $_" }
    if (-not $st.PSObject.Properties['tasks'] -or $null -eq $st.tasks) {
        throw "board mirror has no tasks array: $tasksPath"
    }
    return @($st.tasks)
}

function Write-SweepFailure {
    param([string]$Message)
    if ($Json) {
        Write-Output (@{ ok = $false; errors = @($Message) } | ConvertTo-Json -Depth 4)
    }
    else {
        [Console]::Error.WriteLine("issue-close-sweep: $Message")
    }
    exit 1
}

# ---- resolve inputs (fail fast) ----
$repo = $null
$tasks = @()
try {
    $repo = Resolve-SweepRepo -ProjectPath $Project -ExplicitRepo $Repo
    if (-not $repo) {
        throw "no issue tracker repo resolved (pass -Repo owner/repo, or configure 'Repo: owner/repo' under '## Issue Tracker' in .harness\PROJECT.md)"
    }
    $tasks = Read-SweepBoard -ProjectPath $Project
}
catch {
    Write-SweepFailure -Message $_.Exception.Message
}

# ---- map board tasks to their linked issues ----
$linked = @{}
foreach ($t in $tasks) {
    $n = Get-SweepIssueNumber -Task $t
    if ($n -le 0) { continue }
    $tid = [string](Get-SweepTaskField -Task $t -Name 'id')
    $tstatus = [string](Get-SweepTaskField -Task $t -Name 'status')
    if (-not $linked.ContainsKey($n)) { $linked[$n] = @() }
    $linked[$n] += @(@{ id = $tid; status = $tstatus })
}

# ---- list open issues ----
$listResult = Invoke-SweepGh -GhArgs @('issue', 'list', '--repo', $repo, '--state', 'open', '--limit', '1000', '--json', 'number,title') -Context 'issue list'
if ($listResult.Exit -ne 0) {
    $msg = if ($listResult.Err) { $listResult.Err } else { $listResult.Out }
    Write-SweepFailure -Message "gh issue list failed (exit $($listResult.Exit)): $(($msg -replace '\s+', ' ').Trim())"
}
$openIssues = @()
$rawList = [string]$listResult.Out
if ($rawList.Trim()) {
    try { $openIssues = @($rawList | ConvertFrom-Json) }
    catch { Write-SweepFailure -Message "gh issue list output unparseable: $($_.Exception.Message)" }
}
if (@($openIssues).Count -ge 1000) {
    # gh issue list is capped at --limit 1000: surface truncation so the
    # operator reruns until the backlog drains (the sweep is idempotent).
    # stderr only - stdout stays a clean verdict (JSON or report).
    [Console]::Error.WriteLine('issue-close-sweep: WARNING: open-issue list hit the 1000-item cap; remaining open issues were not swept - rerun until clean.')
}

# ---- sweep: close only when EVERY linked task is terminal-done ----
$closed = @()
$skipped = @()
$errors = @()
foreach ($iss in $openIssues) {
    if ($null -eq $iss) { continue }
    $num = 0
    try { $num = [int]$iss.number } catch { $num = 0 }
    if ($num -le 0) { continue }
    $links = @()
    if ($linked.ContainsKey($num)) { $links = @($linked[$num]) }
    if ($links.Count -eq 0) {
        $skipped += @{ issue = $num; reason = 'unlinked'; detail = 'no board task links this issue' }
        continue
    }
    $linkSummary = ($links | ForEach-Object { "$($_.id)=$($_.status)" }) -join ','
    $notDone = @($links | Where-Object { $_.status -notin @('Completed', 'Verified') })
    if ($notDone.Count -gt 0) {
        $reason = if ($notDone.Count -eq $links.Count) { 'not-done' } else { 'mixed-status' }
        $skipped += @{ issue = $num; reason = $reason; detail = $linkSummary }
        continue
    }
    if ($DryRun) {
        $closed += @{ issue = $num; dryRun = $true; tasks = $linkSummary }
        continue
    }
    $ts = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ')
    $body = @(
        "<!-- harness-sweep:$num -->"
        "## Issue close sweep (T1193/#1349)"
        "- issue: #$num"
        "- closed by: issue-close-sweep.ps1"
        "- linked tasks: $linkSummary"
        "- timestamp: $ts"
        ''
        '_Every linked board task is terminal-done (Completed/Verified); swept by issue-close-sweep.ps1 (T1193/#1349)._'
    ) -join "`n"
    $r = Invoke-SweepGh -GhArgs @('issue', 'close', "$num", '--repo', $repo, '--reason', 'completed', '--comment', $body) -Context "issue close #$num"
    if ($r.Exit -ne 0) {
        $errMsg = if ($r.Err) { $r.Err } else { $r.Out }
        $errMsg = ($errMsg -replace '\s+', ' ').Trim()
        if ($errMsg -match '(?i)already closed') {
            $closed += @{ issue = $num; dryRun = $false; alreadyClosed = $true; tasks = $linkSummary }
        }
        else {
            $errors += @{ issue = $num; error = $errMsg }
        }
        continue
    }
    $closed += @{ issue = $num; dryRun = $false; tasks = $linkSummary }
}

# ---- report ----
if ($Json) {
    Write-Output (@{
        ok         = ($errors.Count -eq 0)
        dryRun     = [bool]$DryRun
        repo       = $repo
        openCount  = @($openIssues).Count
        taskCount  = $tasks.Count
        closed     = @($closed)
        skipped    = @($skipped)
        errors     = @($errors)
    } | ConvertTo-Json -Depth 6)
}
else {
    $verb = if ($DryRun) { 'WOULD CLOSE' } else { 'CLOSED' }
    Write-Host "issue-close-sweep: repo=$repo open=$(@($openIssues).Count) boardTasks=$($tasks.Count)$(if ($DryRun) { ' [dry-run]' })"
    foreach ($c in $closed) {
        Write-Host ("  {0}  #{1}  ({2})" -f $verb, $c.issue, $c.tasks)
    }
    foreach ($s in $skipped) {
        Write-Host ("  SKIP      #{0}  {1}: {2}" -f $s.issue, $s.reason, $s.detail)
    }
    foreach ($e in $errors) {
        Write-Host ("  ERROR     #{0}  {1}" -f $e.issue, $e.error)
    }
    Write-Host "issue-close-sweep: closed=$(@($closed).Count) skipped=$(@($skipped).Count) errors=$(@($errors).Count)"
}
if ($errors.Count -gt 0) { exit 1 }
exit 0
