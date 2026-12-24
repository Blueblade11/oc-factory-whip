#Requires -Version 5.1
<#
.SYNOPSIS
    Board-vs-reality reconciliation (T464 / issue #589, Class 3). READ-ONLY.

.DESCRIPTION
    Read-only diagnostic: compares .harness/tasks.json against reality (linked
    GitHub issues, git remote heads, PR head commits, admission records, journal
    ordering) and reports findings. Writes NOTHING to tasks.json (or anywhere).

    Flags:
      - issue-still-open      : Completed/Verified task whose linked issue is still OPEN
      - branch-not-landed     : Completed/Verified task whose handoff branch is
                               absent from origin (git ls-remote --heads)
      - pr-not-merged        : Completed task whose PR is not merged
      - reverify-needed      : Verified task whose PR/branch head advanced past
                               the verified commit (handoff.commit)
      - admission-missing    : Completed task with no admission record
      - admission-reject     : Completed task whose admission record verdict is REJECT
      - merge-before-admission: merge/complete event journalled before admission ACCEPT
      - stale-checkout        : reconciliation attempted to read the stale main
                               checkout (warning)

    Hermetic testing: pass fixture paths (-RemoteHeadsFixture, -IssueStatesFixture,
    -PrStatesFixture) or -SkipRemote. Real runs use gh/git against -Repo.

.PARAMETER HarnessDir
    Project .harness directory (contains tasks.json, evidence/, journal.jsonl).

.PARAMETER TasksPath
    Explicit tasks.json path (overrides HarnessDir).

.PARAMETER Repo
    owner/repo for gh calls.

.PARAMETER RemoteHeadsFixture
    File or JSON fixture for remote heads. Lines "sha<TAB>refs/heads/branch" or
    branch names; or JSON object/array.

.PARAMETER IssueStatesFixture
    JSON object mapping issue number (string) -> state string or { state }.

.PARAMETER PrStatesFixture
    JSON object mapping branch -> { number, state, headOid/headRefOid/head }.

.PARAMETER GitRepoPath
    Local git repo path to run `git ls-remote` against (default: skip).

.PARAMETER SkipRemote
    Do not invoke gh/git network calls; rely on fixtures (or skip checks).

.PARAMETER FailOnFindings
    Exit 1 if any finding is reported (default: exit 0 on successful run).
#>
[CmdletBinding()]
param(
    [string]$HarnessDir = '',
    [string]$TasksPath = '',
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [string]$RemoteHeadsFixture = '',
    [string]$IssueStatesFixture = '',
    [string]$PrStatesFixture = '',
    [string]$GitRepoPath = '',
    [switch]$SkipRemote,
    [switch]$FailOnFindings
)

$ErrorActionPreference = 'Stop'

function Get-NowIso { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }

# Resolve tasks path
if (-not $TasksPath) {
    if (-not $HarnessDir) { $HarnessDir = Join-Path (Get-Location).Path '.harness' }
    $TasksPath = Join-Path $HarnessDir 'tasks.json'
}
if (-not $HarnessDir) {
    $HarnessDir = Split-Path -Parent $TasksPath
}

if (-not (Test-Path -LiteralPath $TasksPath -PathType Leaf)) {
    $ErrorActionPreference = 'Continue'
    Write-Error "tasks.json not found: $TasksPath"
    exit 2
}

$state = $null
try { $state = Get-Content -LiteralPath $TasksPath -Raw | ConvertFrom-Json }
catch {
    $ErrorActionPreference = 'Continue'
    Write-Error "tasks.json unreadable: $($_.Exception.Message)"
    exit 2
}
$tasks = @()
if ($state -and $state.tasks) { $tasks = @($state.tasks) }

# ---- remote heads ----
$remoteHeads = @{}   # branch -> sha (or '' if unknown)
$remoteHeadsAvailable = $false
if ($RemoteHeadsFixture) {
    $remoteHeadsAvailable = $true
    $raw = ''
    try { $raw = [System.IO.File]::ReadAllText($RemoteHeadsFixture) } catch { $raw = '' }
    $trimmed = $raw.Trim()
    if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
        try {
            $parsed = $trimmed | ConvertFrom-Json
            if ($parsed -is [System.Collections.IDictionary] -or $parsed.PSObject.Properties.Count -gt 0 -and -not ($parsed -is [array])) {
                # object map
                foreach ($p in $parsed.PSObject.Properties) {
                    $v = $p.Value
                    $sha = ''
                    if ($v -is [string]) { $sha = $v }
                    elseif ($null -ne $v) {
                        if ($v.PSObject.Properties['sha']) { $sha = [string]$v.sha }
                        elseif ($v.PSObject.Properties['commit']) { $sha = [string]$v.commit }
                        elseif ($v.PSObject.Properties['oid']) { $sha = [string]$v.oid }
                    }
                    $remoteHeads[[string]$p.Name] = $sha
                }
            } else {
                foreach ($item in @($parsed)) {
                    if ($item -is [string]) { $remoteHeads[$item] = '' }
                    elseif ($null -ne $item) {
                        $b = ''
                        if ($item.PSObject.Properties['branch']) { $b = [string]$item.branch }
                        elseif ($item.PSObject.Properties['name']) { $b = [string]$item.name }
                        elseif ($item.PSObject.Properties['ref']) { $b = ([string]$item.ref) -replace '^refs/heads/', '' }
                        $sha = ''
                        if ($item.PSObject.Properties['sha']) { $sha = [string]$item.sha }
                        elseif ($item.PSObject.Properties['oid']) { $sha = [string]$item.oid }
                        if ($b) { $remoteHeads[$b] = $sha }
                    }
                }
            }
        } catch {
            # fall through to line parsing
            $remoteHeadsAvailable = $true
        }
    }
    if ($remoteHeads.Count -eq 0 -and -not ($trimmed.StartsWith('{') -or $trimmed.StartsWith('['))) {
        foreach ($line in ($raw -split "`r?`n")) {
            $l = $line.Trim()
            if (-not $l) { continue }
            if ($l -match 'refs/heads/(.+)$') {
                $branchName = $Matches[1].Trim()
                $sha = ($l -split '\s+')[0].Trim()
                if ($sha -eq 'refs/heads/' + $branchName) { $sha = '' }
                if (-not $remoteHeads.ContainsKey($branchName)) { $remoteHeads[$branchName] = $sha }
            } else {
                # plain branch name
                if (-not $remoteHeads.ContainsKey($l)) { $remoteHeads[$l] = '' }
            }
        }
    }
} elseif (-not $SkipRemote -and $GitRepoPath) {
    try {
        $out = & git -C $GitRepoPath ls-remote --heads origin 2>&1
        if ($LASTEXITCODE -eq 0) {
            $remoteHeadsAvailable = $true
            foreach ($line in $out) {
                $l = "$line".Trim()
                if (-not $l) { continue }
                if ($l -match 'refs/heads/(.+)$') {
                    $branchName = $Matches[1].Trim()
                    $sha = ($l -split '\s+')[0].Trim()
                    if (-not $remoteHeads.ContainsKey($branchName)) { $remoteHeads[$branchName] = $sha }
                }
            }
        }
    } catch { }
} elseif (-not $SkipRemote) {
    # attempt network ls-remote against repo URL
    try {
        $url = "https://github.com/$Repo.git"
        $out = & git ls-remote --heads $url 2>&1
        if ($LASTEXITCODE -eq 0) {
            $remoteHeadsAvailable = $true
            foreach ($line in $out) {
                $l = "$line".Trim()
                if (-not $l) { continue }
                if ($l -match 'refs/heads/(.+)$') {
                    $branchName = $Matches[1].Trim()
                    $sha = ($l -split '\s+')[0].Trim()
                    if (-not $remoteHeads.ContainsKey($branchName)) { $remoteHeads[$branchName] = $sha }
                }
            }
        }
    } catch { }
}

# ---- issue states ----
$issueStates = @{}   # issue number (int) -> state string
$issueStatesAvailable = $false
if ($IssueStatesFixture) {
    $issueStatesAvailable = $true
    try {
        $parsed = Get-Content -LiteralPath $IssueStatesFixture -Raw | ConvertFrom-Json
        foreach ($p in $parsed.PSObject.Properties) {
            $v = $p.Value
            $st = ''
            if ($v -is [string]) { $st = $v }
            elseif ($null -ne $v) {
                if ($v.PSObject.Properties['state']) { $st = [string]$v.state }
                elseif ($v.PSObject.Properties['status']) { $st = [string]$v.status }
            }
            $issueStates[[int]$p.Name] = $st
        }
    } catch { }
} elseif (-not $SkipRemote) {
    # lazy: filled per-issue below; mark available attempt
    $issueStatesAvailable = $true
}

# ---- pr states ----
$prStates = @{}   # branch -> @{ number; state; headOid }
$prStatesAvailable = $false
if ($PrStatesFixture) {
    $prStatesAvailable = $true
    try {
        $parsed = Get-Content -LiteralPath $PrStatesFixture -Raw | ConvertFrom-Json
        foreach ($p in $parsed.PSObject.Properties) {
            $v = $p.Value
            $entry = @{ number = $null; state = ''; headOid = '' }
            if ($v -is [string]) {
                $entry.state = $v
            } elseif ($null -ne $v) {
                if ($v.PSObject.Properties['number']) { $entry.number = $v.number }
                if ($v.PSObject.Properties['state']) { $entry.state = [string]$v.state }
                if ($v.PSObject.Properties['headOid']) { $entry.headOid = [string]$v.headOid }
                elseif ($v.PSObject.Properties['headRefOid']) { $entry.headOid = [string]$v.headRefOid }
                elseif ($v.PSObject.Properties['head']) { $entry.headOid = [string]$v.head }
                elseif ($v.PSObject.Properties['commit']) { $entry.headOid = [string]$v.commit }
            }
            $prStates[[string]$p.Name] = $entry
        }
    } catch { }
} elseif (-not $SkipRemote) {
    $prStatesAvailable = $true
}

function Get-IssueState {
    param([int]$IssueNum)
    if ($issueStates.ContainsKey($IssueNum)) { return $issueStates[$IssueNum] }
    if ($SkipRemote) { return $null }
    # real gh call
    try {
        $out = & gh issue view $IssueNum --repo $Repo --json state 2>&1
        if ($LASTEXITCODE -eq 0) {
            $j = ($out | Out-String) | ConvertFrom-Json
            $st = ''
            if ($j.PSObject.Properties['state']) { $st = [string]$j.state }
            $issueStates[$IssueNum] = $st
            return $st
        }
    } catch { }
    return $null
}

function Get-PrState {
    param([string]$Branch)
    if ($prStates.ContainsKey($Branch)) { return $prStates[$Branch] }
    if ($SkipRemote) { return $null }
    try {
        $out = & gh pr list --repo $Repo --head $Branch --state all --json number,state,headRefOid --limit 1 2>&1
        if ($LASTEXITCODE -eq 0) {
            $arr = ($out | Out-String) | ConvertFrom-Json
            if ($arr -and $arr.Count -gt 0) {
                $pr = $arr[0]
                $entry = @{ number = $pr.number; state = [string]$pr.state; headOid = [string]$pr.headRefOid }
                $prStates[$Branch] = $entry
                return $entry
            }
            $prStates[$Branch] = $null
            return $null
        }
    } catch { }
    return $null
}

# ---- admission records ----
$admissionRoot = Join-Path $HarnessDir 'evidence\admission'

function Get-AdmissionRecords {
    param([string]$TaskId)
    $records = @()
    if (-not (Test-Path -LiteralPath $admissionRoot -PathType Container)) { return $records }
    foreach ($dir in @(Get-ChildItem -LiteralPath $admissionRoot -Directory -ErrorAction SilentlyContinue)) {
        $name = $dir.Name
        if ($name -eq $TaskId -or $name.StartsWith("$TaskId-") -or $name.StartsWith("$TaskId`_")) {
            $recPath = Join-Path $dir.FullName 'record.json'
            if (Test-Path -LiteralPath $recPath -PathType Leaf) {
                try {
                    $rec = Get-Content -LiteralPath $recPath -Raw | ConvertFrom-Json
                    $records += $rec
                } catch { }
            }
        }
    }
    return $records
}

# ---- journal ----
$journalPath = Join-Path $HarnessDir 'journal.jsonl'
$journalEvents = @()
if (Test-Path -LiteralPath $journalPath -PathType Leaf) {
    foreach ($line in @(Get-Content -LiteralPath $journalPath -ErrorAction SilentlyContinue)) {
        $l = "$line".Trim()
        if (-not $l) { continue }
        try {
            $ev = $l | ConvertFrom-Json
            $journalEvents += $ev
        } catch { }
    }
}

# ---- stale checkout detection ----
$staleCheckoutDetected = $false
$staleCheckoutBranch = $null
$staleCheckoutWarning = ''
try {
    $b = (& git rev-parse --abbrev-ref HEAD 2>&1)
    if ($LASTEXITCODE -eq 0) {
        $staleCheckoutBranch = ([string]$b).Trim()
        if ($staleCheckoutBranch -eq 'feat/T329-dispatch-gate') {
            $staleCheckoutDetected = $true
            $staleCheckoutWarning = 'Reconciliation is running from the stale main checkout on branch feat/T329-dispatch-gate. File content must be read from origin/main or explicit worktrees, never from this working tree.'
        }
    }
} catch { }

# ---- reconcile ----
$findings = New-Object System.Collections.Generic.List[object]

foreach ($t in $tasks) {
    $id = [string]$t.id
    $status = [string]$t.status
    if ($status -notin @('Completed', 'Verified')) { continue }

    # issue still open
    $issueNum = $null
    if ($t.PSObject.Properties['issue'] -and $null -ne $t.issue) {
        try { $issueNum = [int]$t.issue } catch { $issueNum = $null }
    }
    if ($null -ne $issueNum) {
        $st = Get-IssueState $issueNum
        if ($null -ne $st -and $st.ToString().ToUpperInvariant() -eq 'OPEN') {
            $findings.Add([ordered]@{
                task = $id; kind = 'issue-still-open'
                detail = "task $status but linked issue #$issueNum is still OPEN"
                evidence = [ordered]@{ issue = $issueNum; state = $st }
            })
        }
    }

    $handoff = $null
    if ($t.PSObject.Properties['handoff']) { $handoff = $t.handoff }
    $branch = ''
    $commit = ''
    if ($null -ne $handoff) {
        if ($handoff.PSObject.Properties['branch']) { $branch = [string]$handoff.branch }
        if ($handoff.PSObject.Properties['commit']) { $commit = [string]$handoff.commit }
    }

    # branch not landed
    if ($branch) {
        if ($remoteHeadsAvailable) {
            if (-not $remoteHeads.ContainsKey($branch)) {
                $findings.Add([ordered]@{
                    task = $id; kind = 'branch-not-landed'
                    detail = "handoff branch '$branch' not found in origin remote heads"
                    evidence = [ordered]@{ branch = $branch }
                })
            } else {
                # reverify-needed via remote head hash
                $remoteSha = $remoteHeads[$branch]
                if ($status -eq 'Verified' -and $commit -and $remoteSha -and $remoteSha -ne $commit) {
                    $findings.Add([ordered]@{
                        task = $id; kind = 'reverify-needed'
                        detail = "branch '$branch' head $remoteSha advanced past verified commit $commit"
                        evidence = [ordered]@{ branch = $branch; verified_commit = $commit; remote_head = $remoteSha }
                    })
                }
            }
        }
    }

    # PR checks
    if ($branch) {
        $pr = Get-PrState $branch
        if ($null -ne $pr) {
            if ($status -eq 'Completed') {
                $prState = [string]$pr.state
                if ($prState -and $prState.ToUpperInvariant() -notin @('MERGED', 'CLOSED')) {
                    $findings.Add([ordered]@{
                        task = $id; kind = 'pr-not-merged'
                        detail = "PR for branch '$branch' is $prState (not merged)"
                        evidence = [ordered]@{ branch = $branch; pr = $pr.number; state = $prState }
                    })
                }
            }
            if ($status -eq 'Verified' -and $commit -and $pr.headOid -and $pr.headOid -ne $commit) {
                $findings.Add([ordered]@{
                    task = $id; kind = 'reverify-needed'
                    detail = "PR head $($pr.headOid) advanced past verified commit $commit"
                    evidence = [ordered]@{ branch = $branch; verified_commit = $commit; pr_head = $pr.headOid }
                })
            }
        }
    }

    # admission records (completed tasks)
    if ($status -eq 'Completed') {
        $records = @(Get-AdmissionRecords $id)
        if ($records.Count -eq 0) {
            $findings.Add([ordered]@{
                task = $id; kind = 'admission-missing'
                detail = "no admission record found under .harness/evidence/admission/$id-*"
                evidence = [ordered]@{ }
            })
        } else {
            $rejects = @($records | Where-Object { [string]$_.verdict -eq 'REJECT' })
            if ($rejects.Count -gt 0) {
                $rs = @($rejects | ForEach-Object { (@($_.reasons) -join '; ') })
                $findings.Add([ordered]@{
                    task = $id; kind = 'admission-reject'
                    detail = "admission record verdict REJECT: $($rs -join ' | ')"
                    evidence = [ordered]@{ records = $rejects.Count; reasons = $rs }
                })
            }
            # merge-before-admission check using ACCEPT records
            $accepts = @($records | Where-Object { [string]$_.verdict -eq 'ACCEPT' })
            if ($accepts.Count -gt 0) {
                $acceptAts = @()
                foreach ($a in $accepts) {
                    if ($a.PSObject.Properties['generatedAt']) { $acceptAts += [string]$a.generatedAt }
                }
                $earliestAccept = $null
                foreach ($a in $acceptAts) {
                    try {
                        $dt = [DateTime]::Parse($a, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                        if ($null -eq $earliestAccept -or $dt -lt $earliestAccept) { $earliestAccept = $dt }
                    } catch { }
                }
                if ($null -ne $earliestAccept) {
                    # scan journal for complete/merge events earlier than accept
                    $earlyEvents = @()
                    foreach ($ev in $journalEvents) {
                        $evTask = ''
                        if ($ev.PSObject.Properties['task']) { $evTask = [string]$ev.task }
                        if ($evTask -ne $id) { continue }
                        $cmd = ''
                        if ($ev.PSObject.Properties['cmd']) { $cmd = [string]$ev.cmd }
                        $detail = ''
                        if ($ev.PSObject.Properties['detail']) { $detail = [string]$ev.detail }
                        $isMerge = $false
                        if ($cmd -in @('complete', 'merge')) { $isMerge = $true }
                        if ($cmd -eq 'event' -and $detail -match 'merge') { $isMerge = $true }
                        if (-not $isMerge) { continue }
                        $evAt = $null
                        if ($ev.PSObject.Properties['at']) {
                            try { $evAt = [DateTime]::Parse([string]$ev.at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } catch { $evAt = $null }
                        }
                        if ($null -ne $evAt -and $evAt -lt $earliestAccept) {
                            $earlyEvents += [ordered]@{ cmd = $cmd; at = [string]$ev.at }
                        }
                    }
                    if ($earlyEvents.Count -gt 0) {
                        $findings.Add([ordered]@{
                            task = $id; kind = 'merge-before-admission'
                            detail = "merge/complete event journalled before admission ACCEPT ($($earlyEvents.Count) event(s))"
                            evidence = [ordered]@{ events = $earlyEvents; admission_accept_at = $earliestAccept.ToString('o') }
                        })
                    }
                }
            }
        }
    }
}

# stale-checkout finding (meta)
if ($staleCheckoutDetected) {
    $findings.Add([ordered]@{
        task = $null; kind = 'stale-checkout'
        detail = $staleCheckoutWarning
        evidence = [ordered]@{ branch = $staleCheckoutBranch }
    })
}

# summary
$byKind = @{}
foreach ($f in $findings) {
    $k = [string]$f.kind
    if (-not $byKind.ContainsKey($k)) { $byKind[$k] = 0 }
    $byKind[$k] = $byKind[$k] + 1
}

$report = [ordered]@{
    harness_dir = $HarnessDir
    tasks_path = $TasksPath
    tasks_scanned = $tasks.Count
    findings = $findings.ToArray()
    summary = [ordered]@{
        total = $findings.Count
        by_kind = $byKind
    }
    remote_heads_available = $remoteHeadsAvailable
    issue_states_available = $issueStatesAvailable
    pr_states_available = $prStatesAvailable
    stale_checkout = [ordered]@{
        detected = $staleCheckoutDetected
        branch = $staleCheckoutBranch
        warning = $staleCheckoutWarning
    }
    checked_at = (Get-NowIso)
}

Write-Output ($report | ConvertTo-Json -Depth 20)

if ($FailOnFindings -and $findings.Count -gt 0) { exit 1 } else { exit 0 }