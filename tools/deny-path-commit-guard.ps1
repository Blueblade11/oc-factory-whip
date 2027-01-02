#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic 0-inference commit guard for edit-denied paths (T1163 / #1305).

.DESCRIPTION
    The edit deny rules in opencode.json gate the edit tool only; a scripted
    shell write bypasses them (T1008 incident). This guard makes the policy
    boundary deterministic and fail-closed in CI: it scans the commits of a
    commit range (the PR diff / push range) and fails when a commit touches an
    edit-denied path unless the commit carries an owner-approval trailer:

        Owner-Approved: <YYYY-MM-DD> <evidence>

    The evidence string must be non-empty and reference the owner authorisation
    (human-auth ledger entry / approval text); the ledger itself is verified by
    the human-auth gate (reviewer/owner per AGENTS.md), not here. The date must
    be a real calendar date. Legacy history is grandfathered because
    only commits inside the audited range are scanned, never the whole history.

    Denied paths are read at runtime from the repository opencode.json
    (permissions[] entries with action=edit and effect=deny), so the guard
    stays in sync with the live deny list. Resource values are repo-relative
    globs (*, **, ?) matched against the paths each commit changes.

    Evasion resistance: the deny list is the UNION of the head's list and the
    BASE side's list (opencode.json at the base ref: the merge-base for a...b
    ranges, the left side for a..b ranges and -Base, nothing for head-only).
    A pull request that clears permissions in opencode.json cannot therefore
    un-deny a path for its own commits. If the resolved union has zero
    edit-deny entries the guard fails closed (exit 2).

    Commit enumeration:
      git rev-list <spec> lists the commits; per commit,
      git diff-tree --root --no-commit-id --name-only -r lists the changed
      paths. Merge commits contribute no paths (their content is attributed to
      the commits they join); conflict resolutions made inside a merge commit
      are not attributed, so keep PR branches linear.

    Modes (select exactly one):
      -Range <a..b|a...b|rev>   audit the commits git rev-list <spec> lists
                                (use a range spec to audit only new commits;
                                a bare rev audits every reachable commit)
      -Base <a> -Head <b>       audit commits in a..b
      -Head <b>                 audit only the head commit
      (neither)                 default: origin/main...HEAD when origin/main
                                resolves, otherwise exit 2 (fail closed)

    Fail-closed: any git/IO/JSON error exits 2. Findings exit 1; clean exits 0.

    Policy note: docs/workflow/edit-deny-policy.md.

    Dot-source to reuse the exported functions; the CLI runs only when the
    script is invoked directly. Compatible with Windows PowerShell 5.1 and
    PowerShell 7. ASCII-only.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Range = '',
    [string]$Base = '',
    [string]$Head = '',
    [string]$ConfigPath = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Invoke-DenyPathGit {
    <#
    .SYNOPSIS
        Runs git in the repository root; returns ExitCode + non-empty Lines.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Arguments
    )
    $out = @(& git -C $RepoRoot @Arguments 2>&1)
    $code = $LASTEXITCODE
    $lines = @($out | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    return [pscustomobject]@{ ExitCode = $code; Lines = $lines }
}

function Get-DenyPathEditResourcesFromText {
    <#
    .SYNOPSIS
        Parses opencode.json content and returns the resources of
        permissions[] entries with action=edit and effect=deny.
        Invalid JSON throws (fail closed). $Source is only used in errors.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][string]$Source
    )
    $cfg = $null
    try { $cfg = $Text | ConvertFrom-Json }
    catch { throw ("config is not valid JSON {0}: {1}" -f $Source, $_.Exception.Message) }
    $resources = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in @($cfg.permissions)) {
        if ($null -eq $p) { continue }
        $action = ''
        $effect = ''
        $resource = ''
        if ($p.PSObject.Properties['action']) { $action = [string]$p.action }
        if ($p.PSObject.Properties['effect']) { $effect = [string]$p.effect }
        if ($p.PSObject.Properties['resource']) { $resource = [string]$p.resource }
        if ($action -ne 'edit') { continue }
        if ($effect -ne 'deny') { continue }
        if ([string]::IsNullOrWhiteSpace($resource)) { continue }
        $resources.Add([pscustomobject]@{ Resource = $resource.Trim().Replace('\', '/') })
    }
    return @($resources.ToArray())
}

function Get-DenyPathEditResources {
    <#
    .SYNOPSIS
        Reads the edit deny list from an opencode.json config file.
        Missing/unreadable/invalid files throw (fail closed).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw ("config not found: {0}" -f $ConfigPath)
    }
    $raw = ''
    try { $raw = [System.IO.File]::ReadAllText($ConfigPath) }
    catch { throw ("cannot read config {0}: {1}" -f $ConfigPath, $_.Exception.Message) }
    return @(Get-DenyPathEditResourcesFromText -Text $raw -Source $ConfigPath)
}

function Get-DenyPathEditResourcesFromRef {
    <#
    .SYNOPSIS
        Reads the edit deny list from opencode.json as committed at a git ref
        (the BASE side of the audit range). Throws when the ref does not
        resolve to a commit; returns an empty list when opencode.json is not
        present at that ref (the file did not exist yet there).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Ref
    )
    $rv = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', ($Ref + '^{commit}'))
    if ($rv.ExitCode -ne 0 -or @($rv.Lines).Count -eq 0) {
        throw ("base ref does not resolve to a commit: {0}" -f $Ref)
    }
    $show = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('show', ($Ref + ':opencode.json'))
    if ($show.ExitCode -ne 0) {
        return @()
    }
    $source = ('git ' + $Ref + ':opencode.json')
    return @(Get-DenyPathEditResourcesFromText -Text ($show.Lines -join "`n") -Source $source)
}

function Convert-DenyPathGlobToRegex {
    <#
    .SYNOPSIS
        Converts a repo-relative glob (*, **, ?) to a full-match regex.
        ** matches any path text, * matches within one path segment,
        ? matches one non-separator character. Everything else is literal.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Glob)
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Glob.Length) {
        $c = $Glob[$i]
        if ($c -eq '*') {
            if (($i + 1) -lt $Glob.Length -and $Glob[$i + 1] -eq '*') {
                [void]$sb.Append('.*')
                $i += 2
                continue
            }
            [void]$sb.Append('[^/]*')
            $i++
            continue
        }
        if ($c -eq '?') {
            [void]$sb.Append('[^/]')
            $i++
            continue
        }
        [void]$sb.Append([regex]::Escape([string]$c))
        $i++
    }
    return $sb.ToString()
}

function Test-DenyPathOwnerApproved {
    <#
    .SYNOPSIS
        Validates the Owner-Approved trailer in a commit message.
        Valid form: a line 'Owner-Approved: <YYYY-MM-DD> <evidence>' with a
        non-empty evidence string and a real calendar date (impossible dates
        like 2026-99-99 are rejected). The key match is case-insensitive
        (PowerShell -match default); the date and evidence checks are exact.
        Returns HasTrailer/Valid/Date/Evidence/Detail.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Message)
    $hasTrailer = $false
    $valid = $false
    $date = ''
    $evidence = ''
    $detail = ''
    foreach ($line in @([string]$Message -split "`r?`n")) {
        if ($line -notmatch '^\s*owner-approved\s*:\s*(.*)$') { continue }
        $hasTrailer = $true
        $value = ([string]$Matches[1]).Trim()
        if ([string]::IsNullOrWhiteSpace($value)) {
            $detail = 'trailer value is empty; expected "Owner-Approved: <YYYY-MM-DD> <evidence>"'
            continue
        }
        if ($value -match '^(\d{4}-\d{2}-\d{2})\s+(\S.*)$') {
            $candidateDate = $Matches[1]
            $parsedDate = [datetime]::MinValue
            $isRealDate = [datetime]::TryParseExact(
                $candidateDate, 'yyyy-MM-dd',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None, [ref]$parsedDate)
            if ($isRealDate) {
                $valid = $true
                $date = $candidateDate
                $evidence = ([string]$Matches[2]).Trim()
                break
            }
            $detail = ('trailer date is not a real calendar date: ' + $candidateDate)
            continue
        }
        if ($value -match '^(\d{4}-\d{2}-\d{2})\s*$') {
            $detail = 'trailer has a date but no evidence string; expected "Owner-Approved: <YYYY-MM-DD> <evidence>"'
            continue
        }
        $detail = 'trailer value must start with a YYYY-MM-DD date followed by a non-empty evidence string'
    }
    return [pscustomobject]@{ HasTrailer = $hasTrailer; Valid = $valid; Date = $date; Evidence = $evidence; Detail = $detail }
}

function Get-DenyPathCommitFiles {
    <#
    .SYNOPSIS
        Changed paths of one commit (repo-relative, forward slashes).
        Merge commits return an empty list (their content is attributed to the
        commits they join; see the guard header).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Sha
    )
    $r = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('-c', 'core.quotepath=false', 'diff-tree', '--root', '--no-commit-id', '--name-only', '-r', $Sha)
    if ($r.ExitCode -ne 0) { throw ("git diff-tree failed for commit {0}" -f $Sha) }
    return @($r.Lines | ForEach-Object { $_.Replace('\', '/') })
}

function Test-DenyPathCommitGuard {
    <#
    .SYNOPSIS
        Audits the commits of a range for edit-denied path touches without a
        valid Owner-Approved trailer. The deny list is the union of the head's
        opencode.json list and the base side's committed list (fail closed on
        an empty union). Returns Ok/Spec/BaseRef/CommitsAudited/
        DeniedResources/HeadDeniedResources/BaseDeniedResources/Approved/
        Violations. Throws on git/IO/JSON errors.
    #>
    [CmdletBinding()]
    param(
        [string]$RepoRoot = '',
        [string]$Range = '',
        [string]$Base = '',
        [string]$Head = '',
        [string]$ConfigPath = ''
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
    }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
        throw ("repo root not found: {0}" -f $RepoRoot)
    }
    $inside = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--is-inside-work-tree')
    if ($inside.ExitCode -ne 0 -or (($inside.Lines -join ' ') -notmatch 'true')) {
        throw ("not a git work tree: {0}" -f $RepoRoot)
    }

    if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $RepoRoot 'opencode.json' }
    $resources = @(Get-DenyPathEditResources -ConfigPath $ConfigPath)

    # Commit spec: exactly one of -Range / -Base+-Head / -Head / default.
    # $baseRefForConfig names the ref whose committed opencode.json supplies the
    # BASE half of the deny-list union ('' = no base side: head-only audits).
    $revArgs = @()
    $specText = ''
    $baseRefForConfig = ''
    if (-not [string]::IsNullOrWhiteSpace($Range)) {
        $revArgs = @($Range)
        $specText = ('-Range ' + $Range)
        if ($Range -match '^\s*(.+?)\s*\.\.\.\s*(.+?)\s*$') {
            $rangeLeft = [string]$Matches[1]
            $rangeRight = [string]$Matches[2]
            $mb = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('merge-base', $rangeLeft, $rangeRight)
            if ($mb.ExitCode -eq 0 -and @($mb.Lines).Count -gt 0) { $baseRefForConfig = [string]$mb.Lines[0] }
            else { $baseRefForConfig = $rangeLeft }
        }
        elseif ($Range -match '^\s*(.+?)\s*\.\.\s*(.+?)\s*$') {
            $baseRefForConfig = [string]$Matches[1]
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Head)) {
        if (-not [string]::IsNullOrWhiteSpace($Base) -and ($Base -notmatch '^0+$')) {
            $revArgs = @($Base + '..' + $Head)
            $specText = ($Base + '..' + $Head)
            $baseRefForConfig = $Base
        }
        else {
            $revArgs = @('-1', $Head)
            $specText = ('head only: ' + $Head)
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Base)) {
        $revArgs = @($Base + '..HEAD')
        $specText = ($Base + '..HEAD')
        $baseRefForConfig = $Base
    }
    else {
        $om = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', 'origin/main')
        if ($om.ExitCode -eq 0 -and @($om.Lines).Count -gt 0) {
            $revArgs = @('origin/main...HEAD')
            $specText = 'origin/main...HEAD (default)'
            $baseRefForConfig = 'origin/main'
        }
        else {
            throw 'no audit range: pass -Range <spec> or -Base/-Head (origin/main does not resolve here)'
        }
    }

    # Deny-list union: the head's list plus the base side's committed list, so a
    # PR cannot clear permissions in opencode.json to un-deny paths for itself.
    $baseResources = @()
    if (-not [string]::IsNullOrWhiteSpace($baseRefForConfig)) {
        $baseResources = @(Get-DenyPathEditResourcesFromRef -RepoRoot $RepoRoot -Ref $baseRefForConfig)
    }
    $seenResources = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $unionResources = New-Object 'System.Collections.Generic.List[string]'
    foreach ($res in @($resources) + @($baseResources)) {
        if ($seenResources.Add([string]$res.Resource)) { $unionResources.Add([string]$res.Resource) }
    }
    if ($unionResources.Count -eq 0) {
        throw 'resolved edit-deny union is empty: neither the head nor the base opencode.json declares an edit-deny permission; restore the deny list (fail closed)'
    }
    $patterns = New-Object 'System.Collections.Generic.List[object]'
    foreach ($res in $unionResources) {
        $patterns.Add([pscustomobject]@{ Resource = $res; Regex = (Convert-DenyPathGlobToRegex -Glob $res) })
    }

    $rl = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + $revArgs)
    if ($rl.ExitCode -ne 0) {
        throw ("git rev-list failed for '{0}': {1}" -f ($revArgs -join ' '), ($rl.Lines -join ' '))
    }
    $shas = @($rl.Lines)

    $violations = New-Object 'System.Collections.Generic.List[object]'
    $approved = New-Object 'System.Collections.Generic.List[object]'
    foreach ($sha in $shas) {
        $files = @(Get-DenyPathCommitFiles -RepoRoot $RepoRoot -Sha $sha)
        $denied = New-Object 'System.Collections.Generic.List[string]'
        foreach ($f in $files) {
            foreach ($p in @($patterns.ToArray())) {
                if ($f -match ('^' + $p.Regex + '$')) { $denied.Add($f); break }
            }
        }
        if ($denied.Count -eq 0) { continue }
        $msg = Invoke-DenyPathGit -RepoRoot $RepoRoot -Arguments @('log', '-1', '--format=%B', $sha)
        if ($msg.ExitCode -ne 0) { throw ("git log failed for commit {0}" -f $sha) }
        $messageLines = @($msg.Lines)
        $subject = ''
        if ($messageLines.Count -gt 0) { $subject = [string]$messageLines[0] }
        $tr = Test-DenyPathOwnerApproved -Message ($messageLines -join "`n")
        $short = $sha
        if ($short.Length -gt 12) { $short = $short.Substring(0, 12) }
        if ($tr.Valid) {
            $approved.Add([pscustomobject]@{ Sha = $sha; Subject = $subject; Paths = @($denied.ToArray()); Date = $tr.Date; Evidence = $tr.Evidence })
        }
        else {
            $trailerState = 'missing'
            if ($tr.HasTrailer) { $trailerState = 'malformed' }
            $violations.Add([pscustomobject]@{
                Sha       = $sha
                Short     = $short
                Subject   = $subject
                Paths     = @($denied.ToArray())
                Trailer   = $trailerState
                Detail    = $tr.Detail
            })
        }
    }

    return [pscustomobject]@{
        Ok                  = ($violations.Count -eq 0)
        RepoRoot            = $RepoRoot
        Spec                = $specText
        BaseRef             = $baseRefForConfig
        CommitsAudited      = $shas.Count
        DeniedResources     = @($unionResources)
        HeadDeniedResources = @($resources | ForEach-Object { [string]$_.Resource })
        BaseDeniedResources = @($baseResources | ForEach-Object { [string]$_.Resource })
        Approved            = @($approved.ToArray())
        Violations          = @($violations.ToArray())
    }
}

# CLI entry point: run only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Test-DenyPathCommitGuard -RepoRoot $RepoRoot -Range $Range -Base $Base -Head $Head -ConfigPath $ConfigPath
    }
    catch {
        [Console]::Error.WriteLine('deny-path-commit-guard: ERROR ' + $_.Exception.Message)
        exit 2
    }

    if ($Json) {
        $payload = [pscustomobject]@{
            ok                  = $result.Ok
            repo_root           = $result.RepoRoot
            spec                = $result.Spec
            base_ref            = $result.BaseRef
            commits_audited     = $result.CommitsAudited
            denied_resources    = @($result.DeniedResources)
            head_denied         = @($result.HeadDeniedResources)
            base_denied         = @($result.BaseDeniedResources)
            approved            = @($result.Approved)
            violations          = @($result.Violations)
        }
        Write-Output ($payload | ConvertTo-Json -Depth 6)
        if ($result.Ok) { exit 0 } else { exit 1 }
    }

    Write-Output ('deny-path-commit-guard: auditing {0} ({1} commit(s))' -f $result.Spec, $result.CommitsAudited)
    Write-Output ('deny-path-commit-guard: edit-denied paths: {0}' -f (@($result.DeniedResources) -join ', '))
    foreach ($v in @($result.Violations)) {
        Write-Output ('  FAIL  {0} {1}' -f $v.Short, $v.Subject)
        Write-Output ('        denied path(s): {0}' -f (@($v.Paths) -join ', '))
        Write-Output ('        reason: {0} Owner-Approved trailer ({1})' -f $v.Trailer, $v.Detail)
        Write-Output '        ACTION: this path is edit-denied in opencode.json. Commit only with an owner-approval trailer:'
        Write-Output '            Owner-Approved: <YYYY-MM-DD> <evidence: human-auth ledger id / approval text>'
        Write-Output '          or stage the change and escalate to the owner (docs/workflow/edit-deny-policy.md).'
    }
    foreach ($a in @($result.Approved)) {
        Write-Output ('  OK    {0} {1} (Owner-Approved {2}: {3})' -f $a.Sha.Substring(0, [Math]::Min(12, $a.Sha.Length)), $a.Subject, $a.Date, $a.Evidence)
    }
    Write-Output ('deny-path-commit-guard: {0} commit(s) audited, {1} violation(s), {2} approved' -f $result.CommitsAudited, @($result.Violations).Count, @($result.Approved).Count)
    if ($result.Ok) { exit 0 } else { exit 1 }
}