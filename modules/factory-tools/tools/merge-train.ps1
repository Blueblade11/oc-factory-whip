#Requires -Version 5.1
<#
.SYNOPSIS
    Local merge train: batched drain driver over shadow-merge-queue with
    bisect-split (T1146 / issue #1250).

.DESCRIPTION
    Zero-inference, fail-closed, Windows-native driver for the local merge
    train (the GitHub-native merge queue is unavailable on a user-owned repo).

    With -Fetch (the registered cron invocation passes it), the run first
    refreshes refs: `git fetch origin main` (integration base currency) then
    `git fetch origin --prune` (every branch ref, so PR head commits resolve
    locally). shadow-merge-queue.ps1 never fetches and the origin-main mirror
    refreshes only 05:15Z daily, so without this every candidate skips
    "head not present" (T1155 / #1291). Fetch failures are logged and the run
    continues: merge decisions are gated by GitHub-side truth (CLEAN state,
    exact-head selftest, pre-merge recheck), so stale refs can only cause
    skips, never a bad merge; selection still fails closed per candidate.

    Each train pass:
      1. Re-reads open PRs (gh pr list) and selects the next batch of at most
         -MaxBatch (1..3) mergeable candidates: not a draft, target branch
         matches -BaseBranch, mergeStateStatus == CLEAN, the exact head commit
         has a 'selftest' check-run from app 15368 completed/success, the PR
         diff touches no G7 approval-required path, and the exact head commit
         resolves in the local -RepoPath. Deterministic order: -PriorityOrder
         first, then ascending PR number.
      2. Pre-flights the batch through shadow-merge-queue.ps1 (local throwaway
         integration of the exact head commits, optionally with
         -CheckCommand) before spending any real merge.
      3. On a do-not-merge pre-flight (conflict or failing check) bisect-splits
         the batch with prefix pre-flight tests to isolate the first bad PR,
         ejects it into the persisted state, and re-pre-flights the remaining
         PRs.
      4. Merges each accepted PR in order via the PR merge API only
         (PUT /repos/{owner}/{repo}/pulls/<n>/merge, merge_method=merge) and
         only after re-verifying immediately before the merge that the PR is
         still CLEAN with exact-head selftest completed/success. No direct
         push to main, no --admin/bypass flag, no branch-protection change.
      5. Persists crash-recovery state under -StatePath (default
         <RepoPath>/.harness/merge-train-state.json): merged PRs, ejected PRs
         (keyed by head so a rebased PR is retried), and a pending-merge record
         written before each merge API call and reconciled on the next run.
      6. Waits with exponential backoff (-PollInitialSeconds doubling up to
         -PollMaxSeconds, capped by -WaitTimeoutSeconds) instead of busy
         polling when a candidate is transiently not ready.

    Exit codes: 0 = run completed (merged, dry-run, nothing to do, or wait
    timeout with state saved), 1 = merge API failure (fail-closed), 2 = usage,
    state, gh read or shadow-queue infrastructure error.

.PARAMETER Repo
    owner/repo to operate on (required).

.PARAMETER RepoPath
    Local git clone used by shadow-merge-queue pre-flight. Default: current
    directory. Refs must already be fetched (the shadow queue never fetches).

.PARAMETER BaseRef
    Integration base commit-ish for the shadow pre-flight. Default origin/main.

.PARAMETER BaseBranch
    PR base branch name candidates must target. Default main.

.PARAMETER MaxBatch
    Maximum PRs per batch (1..3). Default 3.

.PARAMETER MaxMerges
    Maximum successful merges in this run; 0 = until no ready candidate
    (1..100 otherwise). Default 0.

.PARAMETER StatePath
    Crash-recovery state JSON. Default <RepoPath>/.harness/merge-train-state.json.

.PARAMETER ShadowQueueScript
    Path to shadow-merge-queue.ps1. Default: sibling or module tree copy.

.PARAMETER CheckCommand
    Optional check command passed to shadow-merge-queue.ps1 for the batch.

.PARAMETER G7Patterns
    Override the G7 approval-required path wildcard list. Defaults to the
    autonomous-merge-policy G7 paths plus their module-tree mirrors.

.PARAMETER PriorityOrder
    Optional PR numbers in priority order (highest first); remaining PRs are
    ordered by ascending PR number.

.PARAMETER PollInitialSeconds
    First backoff sleep between readiness probes (default 2).

.PARAMETER PollMaxSeconds
    Maximum backoff sleep (default 30).

.PARAMETER WaitTimeoutSeconds
    Maximum wait for transient readiness per wait (default 600; 0 = no wait).

.PARAMETER DryRun
    Select and pre-flight only; perform no merge API call and no state write.

.PARAMETER Once
    Stop after one outer batch iteration.

.PARAMETER ResetState
    Discard any existing state file before starting.

.PARAMETER Fetch
    Refresh refs before the first pass: `git fetch origin <base branch>` then
    `git fetch origin --prune` (T1155 / #1291). The registered cron invocation
    passes this switch. Fetch failures are logged and the run continues with
    current refs.

.PARAMETER GhExe
    gh executable (test seam; default gh).

.EXAMPLE
    pwsh tools/merge-train.ps1 -Repo Blueblade11/oc-factory-whip -RepoPath . -MaxBatch 3 -DryRun
.EXAMPLE
    pwsh tools/merge-train.ps1 -Repo Blueblade11/oc-factory-whip -RepoPath . -Fetch -MaxMerge 10
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Repo,
    [string]$RepoPath = '.',
    [string]$BaseRef = 'origin/main',
    [string]$BaseBranch = 'main',
    [ValidateRange(1, 3)]
    [int]$MaxBatch = 3,
    [ValidateRange(0, 100)]
    [int]$MaxMerges = 0,
    [string]$StatePath = '',
    [string]$ShadowQueueScript = '',
    [string]$CheckCommand = '',
    [string[]]$G7Patterns = @(),
    [int[]]$PriorityOrder = @(),
    [double]$PollInitialSeconds = 2,
    [double]$PollMaxSeconds = 30,
    [double]$WaitTimeoutSeconds = 600,
    [switch]$DryRun,
    [switch]$Once,
    [switch]$ResetState,
    [switch]$Fetch,
    [string]$GhExe = 'gh'
)

$ErrorActionPreference = 'Stop'
$script:GhExePath = $GhExe
$script:SelftestAppId = 15368
$script:Repo = $Repo
$script:BaseRef = $BaseRef
$script:BaseBranch = $BaseBranch
$script:MaxBatch = $MaxBatch
$script:MaxMerges = $MaxMerges
$script:CheckCommand = $CheckCommand
$script:PriorityOrder = @($PriorityOrder)
$script:PollInitialSeconds = $PollInitialSeconds
$script:PollMaxSeconds = $PollMaxSeconds
$script:WaitTimeoutSeconds = $WaitTimeoutSeconds
$script:MergedThisRun = 0
$script:HostExe = (Get-Process -Id $PID).Path
$script:Fetch = $Fetch

$script:DefaultG7Patterns = @(
    '.github/*',
    'tools/bootstrap.ps1',
    'tools/backup.ps1',
    'tools/restore.ps1',
    'tools/doctor.ps1',
    'config/opencode.json.template',
    'agents/*',
    'modules/factory-tools/tools/bootstrap.ps1',
    'modules/factory-tools/tools/backup.ps1',
    'modules/factory-tools/tools/restore.ps1',
    'modules/factory-tools/tools/doctor.ps1',
    'modules/factory-config/template/opencode.json.template',
    'modules/factory-agents/agents/*'
)
if (@($G7Patterns).Count -gt 0) { $script:G7Patterns = @($G7Patterns) } else { $script:G7Patterns = @($script:DefaultG7Patterns) }

function Invoke-PreRunFetch {
    # -Fetch (T1155 / #1291): refresh refs before the first pass.
    # shadow-merge-queue.ps1 never fetches and the origin-main mirror refreshes
    # only 05:15Z daily, so stale refs make every candidate skip "head not
    # present". Fetch failures are logged and the run continues with current
    # refs: merge decisions are gated by GitHub-side truth (CLEAN state,
    # exact-head selftest, pre-merge recheck), so stale refs can only cause
    # skips, never a bad merge.
    if (-not $script:Fetch) { return }
    Write-Host ('FETCH: refreshing refs (git fetch origin {0}; git fetch origin --prune)' -f $script:BaseBranch)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        foreach ($fetchArgs in @(
            @('fetch', 'origin', $script:BaseBranch),
            @('fetch', 'origin', '--prune')
        )) {
            $out = & git -C $RepoPath @fetchArgs 2>&1
            $code = $LASTEXITCODE
            foreach ($item in @($out)) { Write-Host ('[merge-train] git: {0}' -f $item) }
            if ($code -ne 0) {
                Write-Warning ("[merge-train] fetch failed (exit {0}); continuing with current refs." -f $code)
            }
        }
    }
    catch {
        Write-Warning ("[merge-train] fetch failed: {0}; continuing with current refs." -f $_.Exception.Message)
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
}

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
    }
    catch {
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

function Invoke-TrainGit {
    param([string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $script:RepoPath @GitArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Output = ([string]$out).Trim(); ExitCode = $code }
}

function Resolve-Commit {
    param([string]$Ref)
    if ([string]::IsNullOrWhiteSpace($Ref)) { return $null }
    $r = Invoke-TrainGit -GitArgs @('rev-parse', '--verify', '--quiet', ($Ref + '^{commit}'))
    if ($r.ExitCode -ne 0) { return $null }
    $sha = ([string]$r.Output).Trim().ToLowerInvariant()
    if ($sha -match '^[0-9a-f]{40}$') { return $sha }
    return $null
}

function Get-OpenPrs {
    $r = Invoke-GhNative -Arguments @('pr', 'list', '--repo', $script:Repo, '--state', 'open', '--limit', '200', '--json', 'number,isDraft,headRefOid,headRefName,baseRefName,mergeStateStatus,title')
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
    $endpoint = ("repos/{0}/commits/{1}/check-runs?per_page=100" -f $script:Repo, $Sha)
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

function Get-SelftestVerdict {
    # success | pending | failed | missing for exact-head selftest (app 15368)
    param([string]$Sha, [object[]]$CheckRuns)
    $exact = @()
    foreach ($cr in @($CheckRuns)) {
        if ($null -eq $cr) { continue }
        $name = [string](Get-ObjectProperty -Object $cr -Name 'name' -Default '')
        if ($name -ne 'selftest') { continue }
        $appId = 0
        try { $appId = [int](Get-ObjectProperty -Object (Get-ObjectProperty -Object $cr -Name 'app' -Default $null) -Name 'id' -Default 0) } catch { $appId = 0 }
        if ($appId -ne $script:SelftestAppId) { continue }
        $headSha = [string](Get-ObjectProperty -Object $cr -Name 'head_sha' -Default '')
        if ($headSha -ne $Sha) { continue }
        $exact += $cr
    }
    if ($exact.Count -eq 0) { return 'missing' }
    $pending = $false
    foreach ($cr in $exact) {
        $status = [string](Get-ObjectProperty -Object $cr -Name 'status' -Default '')
        $conclusion = [string](Get-ObjectProperty -Object $cr -Name 'conclusion' -Default '')
        if ($status -ne 'completed') { $pending = $true; continue }
        if ($conclusion -ne 'success') { return 'failed' }
    }
    if ($pending) { return 'pending' }
    return 'success'
}

function Get-PrChangedFiles {
    param([int]$Number)
    $r = Invoke-GhNative -Arguments @('pr', 'diff', [string]$Number, '--repo', $script:Repo, '--name-only')
    if ($r.ExitCode -ne 0) { return $null }
    $out = @()
    foreach ($line in @($r.Lines)) {
        $t = ([string]$line).Trim()
        if ($t) { $out += $t }
    }
    return $out
}

function Get-G7Violations {
    param([string[]]$Files, [string[]]$Patterns)
    $bad = @()
    foreach ($f in @($Files)) {
        $norm = ([string]$f) -replace '\\', '/'
        while ($norm.StartsWith('./')) { $norm = $norm.Substring(2) }
        foreach ($p in @($Patterns)) {
            $pat = ([string]$p) -replace '\\', '/'
            if ($norm -like $pat) { $bad += $norm; break }
        }
    }
    return $bad
}
function New-EmptyState {
    return [ordered]@{
        schema      = 1
        repo        = $script:Repo
        base_branch = $script:BaseBranch
        updated_at  = ''
        merged      = @()
        ejected     = @()
        pending     = $null
    }
}

function Read-TrainState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return (New-EmptyState) }
    $rawText = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($rawText)) { throw ("state file is empty: {0}" -f $Path) }
    try { $raw = $rawText | ConvertFrom-Json } catch { throw ("state file is malformed JSON: {0}" -f $Path) }
    $state = New-EmptyState
    foreach ($m in @(Get-ObjectProperty -Object $raw -Name 'merged' -Default @())) {
        if ($null -eq $m) { continue }
        $state.merged = @($state.merged) + @([ordered]@{
            number = [int](Get-ObjectProperty -Object $m -Name 'number' -Default 0)
            head   = [string](Get-ObjectProperty -Object $m -Name 'head' -Default '')
            at     = [string](Get-ObjectProperty -Object $m -Name 'at' -Default '')
        })
    }
    foreach ($e in @(Get-ObjectProperty -Object $raw -Name 'ejected' -Default @())) {
        if ($null -eq $e) { continue }
        $state.ejected = @($state.ejected) + @([ordered]@{
            number = [int](Get-ObjectProperty -Object $e -Name 'number' -Default 0)
            head   = [string](Get-ObjectProperty -Object $e -Name 'head' -Default '')
            branch = [string](Get-ObjectProperty -Object $e -Name 'branch' -Default '')
            reason = [string](Get-ObjectProperty -Object $e -Name 'reason' -Default '')
            at     = [string](Get-ObjectProperty -Object $e -Name 'at' -Default '')
        })
    }
    $p = Get-ObjectProperty -Object $raw -Name 'pending' -Default $null
    if ($null -ne $p) {
        $state.pending = [ordered]@{
            number     = [int](Get-ObjectProperty -Object $p -Name 'number' -Default 0)
            head       = [string](Get-ObjectProperty -Object $p -Name 'head' -Default '')
            branch     = [string](Get-ObjectProperty -Object $p -Name 'branch' -Default '')
            phase      = [string](Get-ObjectProperty -Object $p -Name 'phase' -Default '')
            started_at = [string](Get-ObjectProperty -Object $p -Name 'started_at' -Default '')
        }
    }
    return $state
}

function Save-TrainState {
    param($State, [string]$Path)
    $State.updated_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = ($State | ConvertTo-Json -Depth 10)
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Test-PrMerged {
    param($State, [int]$Number)
    foreach ($m in @($State.merged)) {
        if ($null -eq $m) { continue }
        if ([int](Get-ObjectProperty -Object $m -Name 'number' -Default 0) -eq $Number) { return $true }
    }
    return $false
}

function Test-EjectedSameHead {
    param($State, [int]$Number, [string]$Head)
    foreach ($e in @($State.ejected)) {
        if ($null -eq $e) { continue }
        if ([int](Get-ObjectProperty -Object $e -Name 'number' -Default 0) -eq $Number -and
            [string](Get-ObjectProperty -Object $e -Name 'head' -Default '') -eq $Head) { return $true }
    }
    return $false
}

function Get-PrDetail {
    param([int]$Number)
    $endpoint = ("repos/{0}/pulls/{1}" -f $script:Repo, $Number)
    $r = Invoke-GhNative -Arguments @('api', $endpoint)
    if ($r.ExitCode -ne 0) { return $null }
    $txt = ($r.Lines -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
    try { return ($txt | ConvertFrom-Json) } catch { return $null }
}

function Invoke-MergePr {
    param([int]$Number)
    $endpoint = ("repos/{0}/pulls/{1}/merge" -f $script:Repo, $Number)
    return Invoke-GhNative -Arguments @('api', '--include', '--method', 'PUT', $endpoint, '-f', 'merge_method=merge')
}

function Get-TrainSelection {
    param([object[]]$OpenPrs, $State)
    $rank = @{}
    $prio = @($script:PriorityOrder)
    for ($i = 0; $i -lt $prio.Count; $i++) {
        $pn = [int]$prio[$i]
        if (-not $rank.ContainsKey($pn)) { $rank[$pn] = $i }
    }
    $ordered = @($OpenPrs | Where-Object { $null -ne $_ } | Sort-Object `
        @{ Expression = { $n = 0; try { $n = [int](Get-ObjectProperty -Object $_ -Name 'number' -Default 0) } catch { $n = 0 }; if ($rank.ContainsKey($n)) { return $rank[$n] }; return (100000 + $n) } }, `
        @{ Expression = { $n = 0; try { $n = [int](Get-ObjectProperty -Object $_ -Name 'number' -Default 0) } catch { $n = 0 }; return $n } })
    $eligible = @()
    $transient = $false
    foreach ($pr in $ordered) {
        $num = 0
        try { $num = [int](Get-ObjectProperty -Object $pr -Name 'number' -Default 0) } catch { $num = 0 }
        if ($num -le 0) { continue }
        if (Test-PrMerged -State $State -Number $num) {
            Write-Host ("  skip PR #{0}: already merged (state)" -f $num)
            continue
        }
        $isDraft = $false
        try { $isDraft = [bool](Get-ObjectProperty -Object $pr -Name 'isDraft' -Default $false) } catch { $isDraft = $false }
        if ($isDraft) { Write-Host ("  skip PR #{0}: draft" -f $num); continue }
        $baseName = [string](Get-ObjectProperty -Object $pr -Name 'baseRefName' -Default '')
        if ([string]::IsNullOrWhiteSpace($baseName)) { Write-Host ("  skip PR #{0}: missing baseRefName" -f $num); continue }
        if ($baseName -ne $script:BaseBranch) {
            Write-Host ("  skip PR #{0}: baseRefName={1} (expected {2})" -f $num, $baseName, $script:BaseBranch)
            continue
        }
        $sha = [string](Get-ObjectProperty -Object $pr -Name 'headRefOid' -Default '')
        if ([string]::IsNullOrWhiteSpace($sha)) { Write-Host ("  skip PR #{0}: missing headRefOid" -f $num); continue }
        $shaLower = $sha.ToLowerInvariant()
        if (Test-EjectedSameHead -State $State -Number $num -Head $shaLower) {
            Write-Host ("  skip PR #{0}: ejected by pre-flight for head {1}" -f $num, $shaLower)
            continue
        }
        $ms = [string](Get-ObjectProperty -Object $pr -Name 'mergeStateStatus' -Default '')
        if ($ms -ne 'CLEAN') {
            Write-Host ("  skip PR #{0}: mergeStateStatus={1} (only CLEAN is mergeable)" -f $num, $ms)
            if (@('BEHIND', 'BLOCKED', 'UNSTABLE', 'UNKNOWN') -contains $ms) { $transient = $true }
            continue
        }
        $checks = @()
        try { $checks = @(Get-CheckRuns -Sha $sha) }
        catch {
            Write-Host ("  skip PR #{0}: check-runs read failed: {1}" -f $num, $_.Exception.Message)
            $transient = $true
            continue
        }
        $verdict = Get-SelftestVerdict -Sha $sha -CheckRuns $checks
        if ($verdict -ne 'success') {
            Write-Host ("  skip PR #{0}: exact-head selftest check-run (app 15368) verdict={1}" -f $num, $verdict)
            if ($verdict -eq 'pending') { $transient = $true }
            continue
        }
        $files = Get-PrChangedFiles -Number $num
        if ($null -eq $files) {
            Write-Host ("  skip PR #{0}: changed-files read failed (fail-closed)" -f $num)
            continue
        }
        $viol = @(Get-G7Violations -Files $files -Patterns $script:G7Patterns)
        if ($viol.Count -gt 0) {
            Write-Host ("  skip PR #{0}: G7 approval-required path(s): {1}" -f $num, ($viol -join ', '))
            continue
        }
        $branch = [string](Get-ObjectProperty -Object $pr -Name 'headRefName' -Default '')
        if ([string]::IsNullOrWhiteSpace($branch)) { Write-Host ("  skip PR #{0}: missing headRefName" -f $num); continue }
        $headCommit = Resolve-Commit -Ref $sha
        if (-not $headCommit) {
            Write-Host ("  skip PR #{0}: head {1} not present in local repo {2} (fetch first)" -f $num, $sha, $script:RepoPath)
            continue
        }
        $branchCommit = Resolve-Commit -Ref $branch
        $shadowRef = $shaLower
        if ($branchCommit -and $branchCommit -eq $headCommit) { $shadowRef = $branch }
        $cand = [ordered]@{ number = $num; head = $shaLower; branch = $branch; shadow_ref = $shadowRef; title = [string](Get-ObjectProperty -Object $pr -Name 'title' -Default '') }
        Write-Host ("  candidate PR #{0} branch={1} head={2} mergeStateStatus=CLEAN selftest=completed/success(app 15368)" -f $num, $branch, $shaLower)
        $eligible += $cand
        if ($eligible.Count -ge $script:MaxBatch) { break }
    }
    return @{ Eligible = @($eligible); Transient = $transient }
}
function Invoke-ShadowPreflight {
    param([string[]]$Refs)
    $cliArgs = @('-NoProfile', '-File', $script:ShadowScript, '-Branches', ($Refs -join ','), '-BaseRef', $script:BaseRef, '-RepoPath', $script:RepoPath, '-Json')
    if ($script:CheckCommand) { $cliArgs += @('-CheckCommand', $script:CheckCommand) }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $script:HostExe @cliArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $report = $null
    $txt = ([string]$raw).Trim()
    if ($txt) {
        try { $report = $txt | ConvertFrom-Json }
        catch {
            $i = $txt.IndexOf('{'); $j = $txt.LastIndexOf('}')
            if ($i -ge 0 -and $j -gt $i) {
                try { $report = $txt.Substring($i, $j - $i + 1) | ConvertFrom-Json } catch { $report = $null }
            }
        }
    }
    return @{ ExitCode = [int]$code; Report = $report; Raw = $txt }
}

function Test-ShadowPass {
    param($Result)
    if ($Result.ExitCode -ne 0) { return $false }
    if ($null -eq $Result.Report) { return $false }
    return ([string](Get-ObjectProperty -Object $Result.Report -Name 'recommendation' -Default '') -eq 'merge')
}

function Test-ShadowInfraError {
    param($Result)
    if ($Result.ExitCode -eq 2) { return $true }
    if ($null -eq $Result.Report) { return $true }
    return $false
}

function Get-PreflightReason {
    param($Report)
    if ($null -eq $Report) { return 'no report' }
    $parts = @()
    foreach ($c in @(Get-ObjectProperty -Object $Report -Name 'conflicts' -Default @())) {
        if ($null -eq $c) { continue }
        $b = [string](Get-ObjectProperty -Object $c -Name 'branch' -Default '')
        $paths = @(Get-ObjectProperty -Object $c -Name 'paths' -Default @())
        if ($paths.Count -gt 0) { $parts += ("conflict:{0}[{1}]" -f $b, ($paths -join ',')) }
        else { $parts += ("conflict:{0}" -f $b) }
    }
    $check = Get-ObjectProperty -Object $Report -Name 'check' -Default $null
    if ($null -ne $check) {
        $ran = $false
        try { $ran = [bool](Get-ObjectProperty -Object $check -Name 'ran' -Default $false) } catch { $ran = $false }
        $ccode = 0
        try { $ccode = [int](Get-ObjectProperty -Object $check -Name 'exit_code' -Default 0) } catch { $ccode = 0 }
        if ($ran -and $ccode -ne 0) { $parts += ("check-failed:exit={0}" -f $ccode) }
    }
    $reason = [string](Get-ObjectProperty -Object $Report -Name 'reason' -Default '')
    if ($parts.Count -eq 0 -and $reason) { $parts += $reason }
    if ($parts.Count -eq 0) { return 'do-not-merge' }
    return ($parts -join '; ')
}

function Resolve-PreflightBatch {
    param([object[]]$Candidates)
    $remaining = @($Candidates)
    $ejected = @()
    $runs = 0
    while ($remaining.Count -gt 0) {
        $label = (@($remaining | ForEach-Object { '#' + $_.number }) -join ',')
        $refs = @($remaining | ForEach-Object { $_.shadow_ref })
        $r = Invoke-ShadowPreflight -Refs $refs
        $runs++
        if (Test-ShadowInfraError -Result $r) {
            throw ("shadow-merge-queue infrastructure error (exit {0}): {1}" -f $r.ExitCode, $r.Raw)
        }
        if (Test-ShadowPass -Result $r) {
            Write-Host ("PREFLIGHT: batch=[{0}] recommendation=merge" -f $label)
            return @{ Accepted = @($remaining); Ejected = @($ejected); Runs = $runs }
        }
        Write-Host ("PREFLIGHT: batch=[{0}] recommendation=do-not-merge reason={1}" -f $label, (Get-PreflightReason -Report $r.Report))
        $lo = 0
        $hi = $remaining.Count
        $failReport = $r.Report
        while (($hi - $lo) -gt 1) {
            $mid = [int][math]::Floor(($lo + $hi) / 2)
            $prefix = @()
            for ($k = 0; $k -lt $mid; $k++) { $prefix += $remaining[$k] }
            $plabel = (@($prefix | ForEach-Object { '#' + $_.number }) -join ',')
            $prefs = @($prefix | ForEach-Object { $_.shadow_ref })
            $pr = Invoke-ShadowPreflight -Refs $prefs
            $runs++
            if (Test-ShadowInfraError -Result $pr) {
                throw ("shadow-merge-queue infrastructure error (exit {0}): {1}" -f $pr.ExitCode, $pr.Raw)
            }
            if (Test-ShadowPass -Result $pr) {
                Write-Host ("BISECT: prefix=[{0}] result=pass" -f $plabel)
                $lo = $mid
            }
            else {
                Write-Host ("BISECT: prefix=[{0}] result=fail reason={1}" -f $plabel, (Get-PreflightReason -Report $pr.Report))
                $hi = $mid
                $failReport = $pr.Report
            }
        }
        $badIdx = $hi - 1
        $bad = $remaining[$badIdx]
        $reason = Get-PreflightReason -Report $failReport
        Write-Host ("EJECT: PR #{0} branch={1} head={2} reason={3}" -f $bad.number, $bad.branch, $bad.head, $reason)
        $ejected += [ordered]@{
            number = [int]$bad.number; head = [string]$bad.head; branch = [string]$bad.branch
            reason = $reason; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        $next = @()
        for ($k = 0; $k -lt $remaining.Count; $k++) { if ($k -ne $badIdx) { $next += $remaining[$k] } }
        $remaining = $next
    }
    return @{ Accepted = @(); Ejected = @($ejected); Runs = $runs }
}

function Test-PrForMerge {
    param($Pr, [string]$ExpectedHead, [int]$Number)
    if ($null -eq $Pr) { return @{ Ready = $false; Kind = 'not-open'; Reason = 'PR not open'; Head = '' } }
    $isDraft = $false
    try { $isDraft = [bool](Get-ObjectProperty -Object $Pr -Name 'isDraft' -Default $false) } catch { $isDraft = $false }
    if ($isDraft) { return @{ Ready = $false; Kind = 'blocked'; Reason = 'draft'; Head = '' } }
    $baseName = [string](Get-ObjectProperty -Object $Pr -Name 'baseRefName' -Default '')
    if ($baseName -and $baseName -ne $script:BaseBranch) { return @{ Ready = $false; Kind = 'blocked'; Reason = ("base={0}" -f $baseName); Head = '' } }
    $sha = [string](Get-ObjectProperty -Object $Pr -Name 'headRefOid' -Default '')
    if ([string]::IsNullOrWhiteSpace($sha)) { return @{ Ready = $false; Kind = 'blocked'; Reason = 'missing headRefOid'; Head = '' } }
    if ($ExpectedHead -and $sha.ToLowerInvariant() -ne $ExpectedHead.ToLowerInvariant()) {
        return @{ Ready = $false; Kind = 'head-changed'; Reason = ("head changed {0} -> {1}" -f $ExpectedHead, $sha); Head = $sha.ToLowerInvariant() }
    }
    $ms = [string](Get-ObjectProperty -Object $Pr -Name 'mergeStateStatus' -Default '')
    if ($ms -ne 'CLEAN') {
        $kind = 'transient'
        if (@('DIRTY') -contains $ms) { $kind = 'blocked' }
        return @{ Ready = $false; Kind = $kind; Reason = ("mergeStateStatus={0}" -f $ms); Head = $sha.ToLowerInvariant() }
    }
    $checks = @()
    try { $checks = @(Get-CheckRuns -Sha $sha) }
    catch { return @{ Ready = $false; Kind = 'transient'; Reason = ("check-runs read failed: {0}" -f $_.Exception.Message); Head = $sha.ToLowerInvariant() } }
    $verdict = Get-SelftestVerdict -Sha $sha -CheckRuns $checks
    if ($verdict -ne 'success') {
        $kind = 'blocked'
        if ($verdict -eq 'pending') { $kind = 'transient' }
        return @{ Ready = $false; Kind = $kind; Reason = ("selftest verdict={0}" -f $verdict); Head = $sha.ToLowerInvariant() }
    }
    return @{ Ready = $true; Kind = 'ready'; Reason = ''; Head = $sha.ToLowerInvariant() }
}

function Wait-ForMergeReady {
    param([object]$Candidate, [double]$Timeout)
    $delay = $script:PollInitialSeconds
    if ($delay -le 0) { $delay = 0.001 }
    $deadline = (Get-Date).AddSeconds($Timeout)
    while ($true) {
        $open = @()
        try { $open = @(Get-OpenPrs) }
        catch { return @{ Status = 'error'; Head = ''; Reason = $_.Exception.Message } }
        $pr = $null
        foreach ($p in $open) {
            if ($null -ne $p -and [int](Get-ObjectProperty -Object $p -Name 'number' -Default 0) -eq [int]$Candidate.number) { $pr = $p; break }
        }
        $v = Test-PrForMerge -Pr $pr -ExpectedHead ([string]$Candidate.head) -Number ([int]$Candidate.number)
        if ($v.Ready) { return @{ Status = 'ready'; Head = [string]$v.Head; Reason = '' } }
        if ($v.Kind -ne 'transient') { return @{ Status = 'blocked'; Head = [string]$v.Head; Reason = [string]$v.Reason } }
        $now = Get-Date
        if ($now -ge $deadline) { return @{ Status = 'timeout'; Head = [string]$v.Head; Reason = [string]$v.Reason } }
        $remaining = ($deadline - $now).TotalSeconds
        $sleep = [math]::Min($delay, $remaining)
        if ($sleep -le 0) { return @{ Status = 'timeout'; Head = [string]$v.Head; Reason = [string]$v.Reason } }
        Write-Host ("WAIT: PR #{0} not ready ({1}); backoff sleep={2:0.###}s" -f $Candidate.number, $v.Reason, $sleep)
        Start-Sleep -Milliseconds ([int][math]::Round($sleep * 1000))
        $delay = [math]::Min($script:PollMaxSeconds, $delay * 2)
    }
}
function Resolve-TrainPaths {
    if ([string]::IsNullOrWhiteSpace($script:RepoPath)) { throw 'RepoPath is empty' }
    if (-not (Test-Path -LiteralPath $script:RepoPath -PathType Container)) { throw ("RepoPath not found: {0}" -f $script:RepoPath) }
    $script:RepoPath = (Resolve-Path -LiteralPath $script:RepoPath).Path
    if ([string]::IsNullOrWhiteSpace($script:StatePath)) {
        $script:StatePath = Join-Path $script:RepoPath '.harness\merge-train-state.json'
    }
    elseif (-not [System.IO.Path]::IsPathRooted($script:StatePath)) {
        $script:StatePath = Join-Path $script:RepoPath $script:StatePath
    }
    if ([string]::IsNullOrWhiteSpace($script:ShadowScript)) {
        $candidates = @(
            (Join-Path $PSScriptRoot 'shadow-merge-queue.ps1'),
            (Join-Path $PSScriptRoot '..\modules\factory-tools\tools\shadow-merge-queue.ps1'),
            (Join-Path $PSScriptRoot '..\..\..\modules\factory-tools\tools\shadow-merge-queue.ps1'),
            (Join-Path $script:RepoPath 'tools\shadow-merge-queue.ps1'),
            (Join-Path $script:RepoPath 'modules\factory-tools\tools\shadow-merge-queue.ps1')
        )
        foreach ($c in $candidates) {
            if (Test-Path -LiteralPath $c -PathType Leaf) { $script:ShadowScript = (Resolve-Path -LiteralPath $c).Path; break }
        }
    }
    elseif (Test-Path -LiteralPath $script:ShadowScript -PathType Leaf) {
        $script:ShadowScript = (Resolve-Path -LiteralPath $script:ShadowScript).Path
    }
    if ([string]::IsNullOrWhiteSpace($script:ShadowScript) -or -not (Test-Path -LiteralPath $script:ShadowScript -PathType Leaf)) {
        throw ("shadow-merge-queue.ps1 not found (pass -ShadowQueueScript): {0}" -f $script:ShadowScript)
    }
}

function Resolve-PendingState {
    param($State)
    if ($null -eq $State.pending) { return }
    $p = $State.pending
    $pNum = 0
    try { $pNum = [int](Get-ObjectProperty -Object $p -Name 'number' -Default 0) } catch { $pNum = 0 }
    $pHead = [string](Get-ObjectProperty -Object $p -Name 'head' -Default '')
    if ($pNum -le 0) { throw ("state pending record is malformed (number={0})" -f $pNum) }
    Write-Host ("RECOVER: pending merge PR #{0} head={1} phase={2}; reconciling with GitHub" -f $pNum, $pHead, [string](Get-ObjectProperty -Object $p -Name 'phase' -Default ''))
    $detail = Get-PrDetail -Number $pNum
    if ($null -eq $detail) { throw ("pending merge reconcile failed for PR #{0}: gh api returned no detail" -f $pNum) }
    $mergedFlag = $false
    try { $mergedFlag = [bool](Get-ObjectProperty -Object $detail -Name 'merged' -Default $false) } catch { $mergedFlag = $false }
    if ($mergedFlag) {
        if (-not (Test-PrMerged -State $State -Number $pNum)) {
            $State.merged = @($State.merged) + @([ordered]@{ number = $pNum; head = $pHead; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') })
        }
        Write-Host ("RECOVER: PR #{0} was already merged; recorded in state" -f $pNum)
    }
    else {
        Write-Host ("RECOVER: PR #{0} was not merged; clearing pending (will re-evaluate)" -f $pNum)
    }
    $State.pending = $null
    Save-TrainState -State $State -Path $script:StatePath
}

try {
    Resolve-TrainPaths
}
catch {
    Write-Host ("ERROR: {0}" -f $_.Exception.Message)
    exit 2
}

Write-Host ("merge-train: repo={0} repoPath={1} baseRef={2} maxBatch={3} maxMerges={4} dryRun={5} once={6}" -f $script:Repo, $script:RepoPath, $script:BaseRef, $script:MaxBatch, $script:MaxMerges, [bool]$DryRun, [bool]$Once)

$State = $null
try {
    if ($ResetState) {
        $State = New-EmptyState
        Save-TrainState -State $State -Path $script:StatePath
        Write-Host ("STATE: reset {0}" -f $script:StatePath)
    }
    else {
        $State = Read-TrainState -Path $script:StatePath
        Write-Host ("STATE: loaded {0} (merged={1} ejected={2} pending={3})" -f $script:StatePath, @($State.merged).Count, @($State.ejected).Count, [bool]($null -ne $State.pending))
    }
    Resolve-PendingState -State $State
}
catch {
    Write-Host ("ERROR: {0}" -f $_.Exception.Message)
    exit 2
}

$batches = 0
$iterations = 0
$exitCode = 0

Invoke-PreRunFetch

while ($true) {
    if ($script:MaxMerges -gt 0 -and $script:MergedThisRun -ge $script:MaxMerges) { break }
    $iterations++
    if ($iterations -gt 100) {
        Write-Host 'ERROR: iteration guard reached (100); stopping fail-closed.'
        $exitCode = 1
        break
    }
    $openPrs = @()
    try { $openPrs = @(Get-OpenPrs) }
    catch {
        Write-Host ("ERROR: {0}" -f $_.Exception.Message)
        $exitCode = 2
        break
    }
    Write-Host ("PASS {0}: open PRs = {1}" -f $iterations, $openPrs.Count)
    $sel = Get-TrainSelection -OpenPrs $openPrs -State $State
    $eligible = @($sel.Eligible)
    if ($eligible.Count -eq 0) {
        if ($sel.Transient -and $script:WaitTimeoutSeconds -gt 0 -and -not $DryRun -and -not $Once) {
            $deadline = (Get-Date).AddSeconds($script:WaitTimeoutSeconds)
            $delay = $script:PollInitialSeconds
            if ($delay -le 0) { $delay = 0.001 }
            while ($true) {
                $now = Get-Date
                if ($now -ge $deadline) { break }
                $remaining = ($deadline - $now).TotalSeconds
                $sleep = [math]::Min($delay, $remaining)
                if ($sleep -le 0) { break }
                Write-Host ("WAIT: no ready candidate (transient PR pending); backoff sleep={0:0.###}s" -f $sleep)
                Start-Sleep -Milliseconds ([int][math]::Round($sleep * 1000))
                $delay = [math]::Min($script:PollMaxSeconds, $delay * 2)
                try { $openPrs = @(Get-OpenPrs) }
                catch { Write-Host ("ERROR: {0}" -f $_.Exception.Message); $exitCode = 2; break }
                if ($exitCode -ne 0) { break }
                $sel2 = Get-TrainSelection -OpenPrs $openPrs -State $State
                $eligible = @($sel2.Eligible)
                if ($eligible.Count -gt 0) { break }
                if (-not $sel2.Transient) { break }
            }
            if ($exitCode -ne 0) { break }
            if ($eligible.Count -eq 0) {
                Write-Host 'WAIT-TIMEOUT: no ready candidate after backoff wait; state saved.'
                break
            }
        }
        else {
            Write-Host 'NO-CANDIDATE: no CLEAN PR with exact-head selftest success; stopping.'
            break
        }
    }

    $pm = $null
    try { $pm = Resolve-PreflightBatch -Candidates $eligible }
    catch {
        Write-Host ("ERROR: {0}" -f $_.Exception.Message)
        $exitCode = 2
        break
    }
    if (-not $DryRun) {
        $changed = $false
        foreach ($e in @($pm.Ejected)) {
            if (-not (Test-EjectedSameHead -State $State -Number ([int]$e.number) -Head ([string]$e.head))) {
                $State.ejected = @($State.ejected) + @([ordered]@{
                    number = [int]$e.number; head = [string]$e.head; branch = [string]$e.branch
                    reason = [string]$e.reason; at = [string]$e.at
                })
                $changed = $true
            }
        }
        if ($changed) { Save-TrainState -State $State -Path $script:StatePath }
    }
    $accepted = @($pm.Accepted)
    if ($accepted.Count -eq 0) {
        Write-Host 'PREFLIGHT: no branch in batch passed pre-flight; re-selecting.'
        if ($Once) { break }
        continue
    }
    if ($DryRun) {
        $nums = (@($accepted | ForEach-Object { '#' + $_.number }) -join ',')
        Write-Host ("DRY-RUN: would merge batch [{0}] via PR merge API in order" -f $nums)
        break
    }
    $batches++
    $batchNums = (@($accepted | ForEach-Object { '#' + $_.number }) -join ',')
    Write-Host ("BATCH {0}: pre-flighted [{1}] - merging in order" -f $batches, $batchNums)
    $stopBatch = $false
    foreach ($cand in $accepted) {
        if ($script:MaxMerges -gt 0 -and $script:MergedThisRun -ge $script:MaxMerges) { break }
        $wr = Wait-ForMergeReady -Candidate $cand -Timeout $script:WaitTimeoutSeconds
        if ($wr.Status -ne 'ready') {
            Write-Host ("MERGE-SKIP: PR #{0} status={1} reason={2}" -f $cand.number, $wr.Status, $wr.Reason)
            if ($wr.Status -eq 'error') { $exitCode = 2 }
            $stopBatch = $true
            break
        }
        $headNow = [string]$wr.Head
        $State.pending = [ordered]@{
            number = [int]$cand.number; head = $headNow; branch = [string]$cand.branch
            phase = 'merging'; started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        Save-TrainState -State $State -Path $script:StatePath
        $mr = Invoke-MergePr -Number ([int]$cand.number)
        $status = Get-HttpStatusFromLines -Lines $mr.Lines
        if (-not (Test-ApiResultSuccess -Result $mr)) {
            $rawBody = ($mr.Lines -join "`n")
            Write-Host ("MERGE-FAILED: PR #{0} http={1} exit={2} raw-body: {3}" -f $cand.number, $status, $mr.ExitCode, $rawBody)
            $State.pending = $null
            Save-TrainState -State $State -Path $script:StatePath
            $exitCode = 1
            $stopBatch = $true
            break
        }
        $script:MergedThisRun++
        $State.merged = @($State.merged) + @([ordered]@{
            number = [int]$cand.number; head = $headNow; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        })
        $State.pending = $null
        Save-TrainState -State $State -Path $script:StatePath
        Write-Host ("MERGED: PR #{0} head={1} merge_method=merge (http={2}); mergedThisRun={3}" -f $cand.number, $headNow, $status, $script:MergedThisRun)
    }
    if ($exitCode -ne 0) { break }
    if ($Once) { break }
    if ($stopBatch) { continue }
}

Write-Host ("SUMMARY: merged={0} ejected={1} batches={2} exit={3}" -f $script:MergedThisRun, @($State.ejected).Count, $batches, $exitCode)
exit $exitCode
