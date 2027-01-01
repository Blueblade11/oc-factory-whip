#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic PR base-update guard (T1190): prevents concurrent
    base-update cascades across open PRs (the "13 PRs updated in one pass" bug).

.DESCRIPTION
    Preflight / single-action wrapper for `gh pr update-branch`. Given the open
    PR list (from -PrJson, or fetched through the injectable -GhExe):
      * fail-closed input handling (missing file / bad JSON / bad PR entry)
      * refuses (exit 4) when ANY open PR has head CI IN_PROGRESS/PENDING
      * permits at most ONE update-branch per pass:
          - explicit -Pr selects that open PR, else
          - the lowest-numbered open PR whose mergeStateStatus is BEHIND
            (or needsUpdate=true); remaining candidates are reported as
            deferred_prs and never updated in the same pass
      * emits the EXACT expected_head_sha for the chosen PR (the PR's
        headRefOid, passed through verbatim - no case normalization)
      * optional -PassStatePath/-PassId ledger: a second ALLOW in the same
        pass is refused (exit 6); each pass gets a single update permit
      * -Execute runs `gh pr update-branch <pr> --expected-head-sha <sha>`
        through -GhExe exactly once for the chosen PR; default is plan-only
        (no GitHub mutation)
      * output is one deterministic JSON object on stdout

    Exit codes:
      0  ALLOW (one update-branch permitted) or NO_ACTION (nothing behind)
      2  usage / input error (unreadable -PrJson, invalid JSON, bad PR entry)
      3  gh pr list failed or returned unparsable JSON
      4  REFUSE: head CI IN_PROGRESS/PENDING on at least one open PR
      5  REFUSE: target PR not open, or chosen PR has no usable head sha
      6  REFUSE: pass quota exhausted (one update already permitted this pass)
      7  ERROR: gh pr update-branch execution failed

    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$PrJson = '',
    [string]$GhExe = 'gh',
    [int]$Pr = 0,
    [string]$Repo = '',
    [string]$PassStatePath = '',
    [string]$PassId = 'default',
    [switch]$Execute
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:TaskId = 'T1190'
$script:PendingTokens = @('IN_PROGRESS', 'PENDING', 'QUEUED', 'WAITING')

function Get-Prop {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Get-CiStateTokens {
    <#
        Flatten a head statusCheckRollup into uppercase state tokens.
        Accepts: GraphQL rollup object ({state, contexts{nodes[]}}), array of
        check objects ({status, conclusion, state}), a single check object, or
        a bare state string.
    #>
    param($Rollup)
    $tokens = @()
    if ($null -eq $Rollup) { return @() }
    if ($Rollup -is [string]) {
        $s = $Rollup.Trim()
        if ($s -ne '') { $tokens += $s.ToUpperInvariant() }
        return $tokens
    }
    $isDict = ($Rollup -is [System.Collections.IDictionary])
    $isPsObj = ($Rollup -is [System.Management.Automation.PSCustomObject])
    if (-not $isDict -and -not $isPsObj) {
        if ($Rollup -is [System.Collections.IEnumerable]) {
            foreach ($item in $Rollup) { $tokens += @(Get-CiStateTokens -Rollup $item) }
            return $tokens
        }
    }
    foreach ($name in @('state', 'status', 'conclusion')) {
        $v = Get-Prop -Obj $Rollup -Name $name
        if ($null -ne $v) {
            $s = ([string]$v).Trim()
            if ($s -ne '') { $tokens += $s.ToUpperInvariant() }
        }
    }
    foreach ($cname in @('contexts', 'nodes')) {
        $sub = Get-Prop -Obj $Rollup -Name $cname
        if ($null -ne $sub) {
            $nodes = Get-Prop -Obj $sub -Name 'nodes'
            if ($null -ne $nodes) { $tokens += @(Get-CiStateTokens -Rollup $nodes) }
            else { $tokens += @(Get-CiStateTokens -Rollup $sub) }
        }
    }
    return $tokens
}

function Get-HeadSha {
    param($PrObj)
    $sha = [string](Get-Prop -Obj $PrObj -Name 'headRefOid')
    if ($sha) { return $sha }
    $sha = [string](Get-Prop -Obj $PrObj -Name 'headOid')
    if ($sha) { return $sha }
    $head = Get-Prop -Obj $PrObj -Name 'head'
    if ($null -ne $head) {
        if ($head -is [string]) { return [string]$head }
        $sha = [string](Get-Prop -Obj $head -Name 'sha')
        if ($sha) { return $sha }
    }
    return ''
}

function Invoke-Gh {
    param([string]$Exe, [string[]]$Arguments)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $raw = @()
    $code = 1
    try {
        $raw = @(& $Exe @Arguments 2>&1)
        if ($null -ne $LASTEXITCODE) { $code = [int]$LASTEXITCODE }
    }
    catch {
        $raw = @($_.Exception.Message)
        $code = 1
    }
    finally { $ErrorActionPreference = $saved }
    $lines = @()
    foreach ($l in $raw) { $lines += [string]$l }
    return [pscustomobject]@{ ExitCode = $code; Out = ($lines -join "`n") }
}

function New-Result {
    param([string]$Verdict, [string]$Reason, [int]$ExitCode)
    $permit = ($Verdict -eq 'ALLOW')
    $action = 'none'
    if ($permit) { $action = 'update-branch' }
    $permitted = 0
    if ($permit) { $permitted = 1 }
    return [pscustomobject][ordered]@{
        task              = $script:TaskId
        verdict           = $Verdict
        reason            = $Reason
        exit_code         = $ExitCode
        permit            = $permit
        permitted_updates = $permitted
        action            = $action
        chosen_pr         = $null
        expected_head_sha = ''
        command           = @()
        open_prs          = @()
        ci_blockers       = @()
        deferred_prs      = @()
        pass_id           = $PassId
        executed          = $false
        execute_exit_code = $null
        detail            = ''
    }
}

function Write-Result {
    param($Result, [int]$ExitCode)
    Write-Output ($Result | ConvertTo-Json -Depth 8)
    exit $ExitCode
}

function Get-JsonArray {
    param($Parsed)
    if ($null -eq $Parsed) { return $null }
    foreach ($key in @('prs', 'pullRequests', 'items')) {
        $v = Get-Prop -Obj $Parsed -Name $key
        if ($null -ne $v) { return @($v) }
    }
    $data = Get-Prop -Obj $Parsed -Name 'data'
    if ($null -ne $data) {
        $repoObj = Get-Prop -Obj $data -Name 'repository'
        if ($null -ne $repoObj) {
            $prObj = Get-Prop -Obj $repoObj -Name 'pullRequests'
            if ($null -ne $prObj) {
                $nodes = Get-Prop -Obj $prObj -Name 'nodes'
                if ($null -ne $nodes) { return @($nodes) }
            }
        }
    }
    return @($Parsed)
}

function Read-PassLedger {
    param([string]$Path)
    $entries = @()
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ($raw.Trim() -eq '') { return @() }
    $parsed = $raw | ConvertFrom-Json
    $passes = Get-Prop -Obj $parsed -Name 'passes'
    if ($null -ne $passes) { $entries = @($passes) }
    return @($entries)
}

function Write-PassLedger {
    param([string]$Path, $Entries)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = ([ordered]@{ passes = @($Entries) } | ConvertTo-Json -Depth 8)
    $tmp = "$Path.tmp.$PID"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# --- 1. Load the PR list (injectable -PrJson / -GhExe) ---------------------------------
$rawItems = @()
if ($PrJson) {
    if (-not (Test-Path -LiteralPath $PrJson -PathType Leaf)) {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pr_json_not_found' -ExitCode 2
        $r.detail = "PR JSON not found: $PrJson"
        Write-Result -Result $r -ExitCode 2
    }
    $rawText = ''
    try { $rawText = [System.IO.File]::ReadAllText($PrJson) } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pr_json_unreadable' -ExitCode 2
        $r.detail = $_.Exception.Message
        Write-Result -Result $r -ExitCode 2
    }
    try { $parsed = $rawText | ConvertFrom-Json } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pr_json_invalid' -ExitCode 2
        $r.detail = $_.Exception.Message
        Write-Result -Result $r -ExitCode 2
    }
    $rawItems = @(Get-JsonArray -Parsed $parsed)
}
else {
    $ghArgs = @('pr', 'list', '--state', 'open', '--limit', '200', '--json',
        'number,state,headRefOid,headRefName,mergeStateStatus,statusCheckRollup')
    if ($Repo) { $ghArgs += @('--repo', $Repo) }
    $listRes = Invoke-Gh -Exe $GhExe -Arguments $ghArgs
    if ($listRes.ExitCode -ne 0) {
        $r = New-Result -Verdict 'REFUSE' -Reason 'gh_list_failed' -ExitCode 3
        $r.detail = $listRes.Out
        Write-Result -Result $r -ExitCode 3
    }
    try { $parsed = $listRes.Out | ConvertFrom-Json } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'gh_list_invalid_json' -ExitCode 3
        $r.detail = $_.Exception.Message
        Write-Result -Result $r -ExitCode 3
    }
    $rawItems = @(Get-JsonArray -Parsed $parsed)
}

# --- 2. Normalize PR entries (fail closed on malformed entries) ------------------------
$all = @()
foreach ($item in @($rawItems)) {
    if ($null -eq $item) { continue }
    $numRaw = Get-Prop -Obj $item -Name 'number'
    if ($null -eq $numRaw) {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pr_entry_missing_number' -ExitCode 2
        $r.detail = 'one or more PR entries has no number field'
        Write-Result -Result $r -ExitCode 2
    }
    $num = 0
    try { $num = [int]$numRaw } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pr_entry_bad_number' -ExitCode 2
        $r.detail = "invalid PR number: $numRaw"
        Write-Result -Result $r -ExitCode 2
    }
    $state = [string](Get-Prop -Obj $item -Name 'state')
    if (-not $state) { $state = 'OPEN' }
    $mergeState = [string](Get-Prop -Obj $item -Name 'mergeStateStatus')
    if (-not $mergeState) { $mergeState = [string](Get-Prop -Obj $item -Name 'merge_state_status') }
    $rollup = Get-Prop -Obj $item -Name 'statusCheckRollup'
    if ($null -eq $rollup) { $rollup = Get-Prop -Obj $item -Name 'status_check_rollup' }
    $needsUpdateRaw = Get-Prop -Obj $item -Name 'needsUpdate'
    $needsUpdate = $false
    if ($needsUpdateRaw -is [bool]) { $needsUpdate = [bool]$needsUpdateRaw }
    elseif ([string]$needsUpdateRaw -ieq 'true') { $needsUpdate = $true }
    $all += [pscustomobject]@{
        number            = $num
        state             = $state
        headRefOid        = (Get-HeadSha -PrObj $item)
        mergeStateStatus  = $mergeState
        needsUpdate       = $needsUpdate
        statusCheckRollup = $rollup
    }
}

# Deterministic ordinal order by PR number.
$sorted = @($all | Sort-Object -Property @{ Expression = { $_.number } })
$openList = @($sorted | Where-Object { ([string]$_.state).ToUpperInvariant() -eq 'OPEN' })

# --- 3. Head CI gate: refuse when ANY open PR has IN_PROGRESS/PENDING CI --------------
$blockers = @()
$openSummary = @()
foreach ($p in @($openList)) {
    $tokens = @(Get-CiStateTokens -Rollup $p.statusCheckRollup)
    $pending = @($tokens | Where-Object { $script:PendingTokens -contains $_ } | Sort-Object -Unique)
    $entry = [ordered]@{
        pr            = $p.number
        head_sha      = $p.headRefOid
        merge_state   = $p.mergeStateStatus
        ci_pending    = ($pending.Count -gt 0)
        ci_states     = @($pending)
    }
    $openSummary += [pscustomobject]$entry
    if ($pending.Count -gt 0) {
        $blockers += [pscustomobject][ordered]@{
            pr       = $p.number
            head_sha = $p.headRefOid
            states   = @($pending)
        }
    }
}

if ($blockers.Count -gt 0) {
    $r = New-Result -Verdict 'REFUSE' -Reason 'ci_in_progress' -ExitCode 4
    $r.open_prs = @($openSummary)
    $r.ci_blockers = @($blockers)
    $r.detail = 'at least one open PR has head CI IN_PROGRESS/PENDING; no base update permitted'
    Write-Result -Result $r -ExitCode 4
}

# --- 4. Choose at most ONE PR to update this pass -------------------------------------
$target = $null
$deferred = @()
if ($Pr -gt 0) {
    $target = @($openList | Where-Object { $_.number -eq $Pr }) | Select-Object -First 1
    if ($null -eq $target) {
        $r = New-Result -Verdict 'REFUSE' -Reason 'target_not_open' -ExitCode 5
        $r.open_prs = @($openSummary)
        $r.detail = "requested PR #$Pr is not in the open PR list"
        Write-Result -Result $r -ExitCode 5
    }
}
else {
    $candidates = @($openList | Where-Object {
        ([string]$_.mergeStateStatus).ToUpperInvariant() -eq 'BEHIND' -or $_.needsUpdate
    })
    if ($candidates.Count -eq 0) {
        $r = New-Result -Verdict 'NO_ACTION' -Reason 'no_update_needed' -ExitCode 0
        $r.open_prs = @($openSummary)
        $r.detail = 'no open PR requires a base update'
        Write-Result -Result $r -ExitCode 0
    }
    $target = $candidates[0]
    $deferred = @($candidates | Select-Object -Skip 1 | ForEach-Object { $_.number })
}

$sha = [string]$target.headRefOid
if ([string]::IsNullOrWhiteSpace($sha) -or ($sha -match '\s')) {
    $r = New-Result -Verdict 'REFUSE' -Reason 'missing_expected_head_sha' -ExitCode 5
    $r.open_prs = @($openSummary)
    $r.chosen_pr = $target.number
    $r.detail = "PR #$($target.number) has no usable head sha (headRefOid)"
    Write-Result -Result $r -ExitCode 5
}

# --- 5. Pass quota ledger: at most ONE update-branch per pass -------------------------
$ledger = @()
if ($PassStatePath) {
    try { $ledger = @(Read-PassLedger -Path $PassStatePath) } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pass_ledger_unreadable' -ExitCode 2
        $r.detail = $_.Exception.Message
        Write-Result -Result $r -ExitCode 2
    }
    $used = @($ledger | Where-Object { ([string](Get-Prop -Obj $_ -Name 'passId')) -eq $PassId })
    if ($used.Count -gt 0) {
        $usedEntry = $used[0]
        $r = New-Result -Verdict 'REFUSE' -Reason 'pass_quota_exhausted' -ExitCode 6
        $r.open_prs = @($openSummary)
        $r.chosen_pr = $target.number
        $r.expected_head_sha = $sha
        $r.detail = ("pass '{0}' already permitted an update-branch for PR #{1}" -f $PassId, [string](Get-Prop -Obj $usedEntry -Name 'pr'))
        Write-Result -Result $r -ExitCode 6
    }
}

# --- 6. Build the single update-branch command with the exact head sha ----------------
$cmd = @('pr', 'update-branch', [string]$target.number, '--expected-head-sha', $sha)
if ($Repo) { $cmd += @('--repo', $Repo) }

# --- 7. Optional single execution (plan-only by default) ------------------------------
$executed = $false
$execCode = $null
if ($Execute) {
    $execRes = Invoke-Gh -Exe $GhExe -Arguments $cmd
    $executed = $true
    $execCode = $execRes.ExitCode
    if ($execRes.ExitCode -ne 0) {
        $r = New-Result -Verdict 'ERROR' -Reason 'execute_failed' -ExitCode 7
        $r.open_prs = @($openSummary)
        $r.chosen_pr = $target.number
        $r.expected_head_sha = $sha
        $r.command = @($cmd)
        $r.deferred_prs = @($deferred)
        $r.executed = $true
        $r.execute_exit_code = $execCode
        $r.detail = $execRes.Out
        Write-Result -Result $r -ExitCode 7
    }
}

# --- 8. Consume the pass quota and emit the ALLOW permit ------------------------------
if ($PassStatePath) {
    $entry = [pscustomobject][ordered]@{
        passId            = $PassId
        pr                = $target.number
        expected_head_sha = $sha
        executed          = $executed
        timestamp         = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $newLedger = @($ledger) + @($entry)
    try { Write-PassLedger -Path $PassStatePath -Entries $newLedger } catch {
        $r = New-Result -Verdict 'REFUSE' -Reason 'pass_ledger_write_failed' -ExitCode 2
        $r.detail = $_.Exception.Message
        Write-Result -Result $r -ExitCode 2
    }
}

$r = New-Result -Verdict 'ALLOW' -Reason 'single_update_permitted' -ExitCode 0
$r.open_prs = @($openSummary)
$r.chosen_pr = $target.number
$r.expected_head_sha = $sha
$r.command = @($cmd)
$r.deferred_prs = @($deferred)
$r.executed = $executed
$r.execute_exit_code = $execCode
if ($deferred.Count -gt 0) {
    $r.detail = ("1 of {0} base-update candidate(s) permitted this pass; deferred: {1}" -f ($deferred.Count + 1), (@($deferred) -join ','))
}
else {
    $r.detail = 'single base update permitted'
}
Write-Result -Result $r -ExitCode 0
