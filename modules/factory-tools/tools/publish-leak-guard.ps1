#Requires -Version 7.0
<#
.SYNOPSIS
    publish-leak-guard.ps1 - fail-closed public-remote leak guard (T985, #952).

.DESCRIPTION
    Deterministic guard invoked by .githooks/pre-push and CI. Resolves the push
    destination, determines repository visibility (gh repo view with a
    deterministic URL heuristic fallback), and refuses a push to a PUBLIC or
    UNKNOWN-visibility remote unless a valid single-use human-auth grant or a
    journalled explicit override is presented.

    Also refuses known local-only paths and high-confidence secret patterns in
    supplied change/diff sets when the destination is public. Fail-closed on
    ambiguity: no remote, no visibility, corrupt grant, missing reason or a
    failed journal write all refuse with exit code 1 (or 2 on usage/IO error).

    Usage:
      pwsh tools/publish-leak-guard.ps1                         # pre-push hook mode
      pwsh tools/publish-leak-guard.ps1 -Changes @('a.ps1')     # CI diff mode
      pwsh tools/publish-leak-guard.ps1 -AuthId ha-...          # with human-auth grant

    Exit codes: 0 = allowed, 1 = refused (fail-closed), 2 = usage/internal error.
    PowerShell 7+ only; ASCII-only, UTF-8 BOM.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$RemoteName = 'origin',
    [string]$RemoteUrl = '',
    [string]$Target = '',
    [string[]]$Refs = @(),
    [string[]]$Changes = @(),
    [string]$ChangesFile = '',
    [string]$DiffFile = '',
    [ValidateSet('public', 'private', 'unknown')]
    [string]$Visibility = '',
    [string]$VisibilityJson = '',
    [string]$GhPath = '',
    [string]$AuthId = '',
    [string]$HumanAuthScript = '',
    [string]$StateDir = '',
    [string]$JournalPath = '',
    [switch]$AllowPublicPush,
    [string]$Reason = '',
    [string[]]$AllowPath = @(),
    [switch]$ConsumeAuth,
    [switch]$SkipRemoteCheck,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Write-GuardStderr {
    param([string]$Message)
    [Console]::Error.WriteLine("publish-leak-guard: $Message")
}

function Get-GuardRepoRoot {
    param([string]$Requested)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return [System.IO.Path]::GetFullPath($Requested) }
    $candidate = Split-Path -Parent $PSScriptRoot
    while ($candidate -and -not (Test-Path -LiteralPath (Join-Path $candidate '.git'))) {
        $parent = Split-Path -Parent $candidate
        if ($parent -eq $candidate) { break }
        $candidate = $parent
    }
    if ($candidate) { return $candidate }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
}

function Invoke-GitCapture {
    param([string]$Root, [string[]]$Arguments)
    try {
        $out = & git -C $Root @Arguments 2>$null
        return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Output = (($out | Out-String).Trim()) }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Output = '' }
    }
}

function Get-GuardRemoteUrl {
    param([string]$Root, [string]$Name)
    $res = Invoke-GitCapture -Root $Root -Arguments @('remote', 'get-url', '--push', $Name)
    if (-not $res.Ok -or [string]::IsNullOrWhiteSpace($res.Output)) { return '' }
    # Multiple lines -> ambiguous destination; fail closed by returning empty.
    $lines = @($res.Output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -ne 1) { return '' }
    return $lines[0].Trim()
}

function Get-GuardTargetFromUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $Url.Trim() -replace '\.git$', ''
    $u = $u.TrimEnd('/')
    # scp-like: git@host:owner/repo
    if ($u -match '^[^/:@\s]+@([^:/\s]+):([^/\s]+)/([^/\s]+)$') {
        return "$($Matches[2])/$($Matches[3])"
    }
    # URL-like: scheme://[user@]host/owner/repo
    if ($u -match '^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^/@\s]+@)?([^/\s]+)/([^/\s]+)/([^/\s]+)$') {
        return "$($Matches[2])/$($Matches[3])"
    }
    return ''
}

function Get-GuardHostFromUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $Url.Trim()
    if ($u -match '^[^/:@\s]+@([^:/\s]+):') { return $Matches[1].ToLowerInvariant() }
    if ($u -match '^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^/@\s]+@)?([^/\s]+)') { return $Matches[1].ToLowerInvariant() }
    return ''
}

function Get-GuardHeuristicVisibility {
    param([string]$Url, [string]$HostName)
    # Deterministic offline fallback: well-known public code hosts are PUBLIC
    # (fail-closed), local/file/loopback hosts are PRIVATE, all others UNKNOWN.
    $publicHosts = @('github.com', 'www.github.com', 'gitlab.com', 'bitbucket.org', 'codeberg.org')
    if ($publicHosts -contains $HostName) { return 'public' }
    if ($Url -match '^(?:file://|\\\\|[a-zA-Z]:\\|/)' -or $HostName -in @('localhost', '127.0.0.1', '::1')) {
        return 'private'
    }
    return 'unknown'
}

function Get-GuardGhVisibility {
    param([string]$JsonText)
    if ([string]::IsNullOrWhiteSpace($JsonText)) { return 'unknown' }
    try {
        $parsed = $JsonText | ConvertFrom-Json -ErrorAction Stop
    }
    catch { return 'unknown' }
    if ($null -eq $parsed) { return 'unknown' }
    $isPrivate = $null
    $vis = $null
    if ($parsed.PSObject.Properties.Name -contains 'isPrivate') { $isPrivate = $parsed.isPrivate }
    if ($parsed.PSObject.Properties.Name -contains 'visibility') { $vis = [string]$parsed.visibility }
    if ($isPrivate -is [bool]) {
        if ($isPrivate) { return 'private' }
        return 'public'
    }
    if ($vis -ieq 'private' -or $vis -ieq 'internal') { return 'private' }
    if ($vis -ieq 'public') { return 'public' }
    return 'unknown'
}

function Resolve-GuardVisibility {
    param([string]$Override, [string]$Url, [string]$TargetSlug, [string]$InjectedJson, [string]$GhExecutable)
    if (-not [string]::IsNullOrWhiteSpace($Override)) {
        return [pscustomobject]@{ Visibility = $Override; Source = 'explicit' }
    }
    if (-not [string]::IsNullOrWhiteSpace($InjectedJson)) {
        return [pscustomobject]@{ Visibility = (Get-GuardGhVisibility -JsonText $InjectedJson); Source = 'gh-json' }
    }
    $hostName = Get-GuardHostFromUrl -Url $Url
    $heuristic = Get-GuardHeuristicVisibility -Url $Url -HostName $hostName
    # Only query gh for hosted remotes (never for local paths); gh returns a
    # deterministic visibility for owner/repo regardless of local URL form.
    if (-not [string]::IsNullOrWhiteSpace($TargetSlug) -and $hostName -notmatch '^(localhost|127\.0\.0\.1|::1)$' -and $Url -notmatch '^(file://|\\\\|[a-zA-Z]:\\|/)') {
        $gh = $GhExecutable
        if ([string]::IsNullOrWhiteSpace($gh)) {
            $cmd = Get-Command gh -ErrorAction SilentlyContinue
            if ($cmd) { $gh = $cmd.Source }
        }
        if (-not [string]::IsNullOrWhiteSpace($gh)) {
            try {
                $out = & $gh repo view --repo $TargetSlug --json visibility,isPrivate 2>$null
                if ($LASTEXITCODE -eq 0) {
                    $ghVis = Get-GuardGhVisibility -JsonText ($out | Out-String)
                    if ($ghVis -ne 'unknown') {
                        return [pscustomobject]@{ Visibility = $ghVis; Source = 'gh' }
                    }
                }
            }
            catch { }
        }
    }
    return [pscustomobject]@{ Visibility = $heuristic; Source = 'heuristic' }
}

function Get-GuardStdinRefs {
    $lines = @()
    try {
        if (-not [Console]::IsInputRedirected) { return @() }
        while (($line = [Console]::In.ReadLine()) -ne $null) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { $lines += $line.Trim() }
        }
    }
    catch { return @() }
    return $lines
}

function Get-GuardAuthScript {
    param([string]$Requested)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return $Requested }
    $repo = Get-GuardRepoRoot -Requested ''
    $candidates = @(
        (Join-Path $repo 'skills\human-auth\human-auth.ps1'),
        (Join-Path $repo 'modules\factory-skills\skills\human-auth\human-auth.ps1')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return ''
}

function Test-GuardAuthGrant {
    param([string]$AuthScript, [string]$Auth, [string]$TargetSlug, [string]$AuthStateDir, [switch]$DoConsume)
    if ([string]::IsNullOrWhiteSpace($Auth)) { return [pscustomobject]@{ Ok = $false; Reason = 'NoAuthId' } }
    if ([string]::IsNullOrWhiteSpace($AuthScript) -or -not (Test-Path -LiteralPath $AuthScript -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'HumanAuthHelperMissing' }
    }
    $verb = if ($DoConsume) { 'consume' } else { 'check' }
    $call = @{
        Verb = $verb
        Id = $Auth
        Operation = 'github.push'
        Target = $TargetSlug
        Scope = [string[]]@('push', 'public-remote')
    }
    if (-not [string]::IsNullOrWhiteSpace($AuthStateDir)) { $call['StateDir'] = $AuthStateDir }
    $out = & $AuthScript @call 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $detail = (($out | Out-String).Trim() -replace "`r?`n", ' | ')
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
        return [pscustomobject]@{ Ok = $false; Reason = "HumanAuth$verb Refused (exit $code): $detail" }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "HumanAuth$verb OK" }
}

function Get-GuardDefaultJournal {
    $base = Join-Path $env:USERPROFILE '.config\opencode\state\publish-leak-guard'
    return (Join-Path $base 'override.jsonl')
}

function Write-GuardOverrideJournal {
    param([string]$Path, [string]$TargetSlug, [string]$ReasonText, [string[]]$PushRefs, [string[]]$ChangedPaths, [string]$VisibilitySource)
    try {
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $entry = [ordered]@{
            at        = [DateTime]::UtcNow.ToString('o')
            operation = 'github.push'
            target    = $TargetSlug
            visibility = 'public'
            visibilitySource = $VisibilitySource
            override  = 'AllowPublicPush'
            reason    = $ReasonText
            refs      = @($PushRefs)
            changes   = @($ChangedPaths)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($Path, (($entry | ConvertTo-Json -Depth 6 -Compress) + [Environment]::NewLine), $utf8NoBom)
        return [pscustomobject]@{ Ok = $true; Error = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message }
    }
}

# Local-only path blacklist (repo-relative, '/' separators). Allowlisted via
# -AllowPath (glob/wildcard match). Documented in docs/workflow/publish-leak-guard.md.
$script:LocalOnlyPatterns = @(
    '(^|/)\.env(\.|$)',
    '(^|/)api-key[^/]*\.txt$',
    '(^|/)[^/]*api[-_]?key[^/]*\.txt$',
    '\.(pem|key|pfx|p12|secret|token|credential)$',
    '(^|/)state/human-auth/',
    '(^|/)\.config/',
    '(^|/)\.harness/evidence/[^/]+/raw-',
    '(^|/)secrets?\.(json|ya?ml|txt|env)$',
    '(^|/)[^/]*\.local\.(json|ya?ml)$'
)

# High-confidence secret/PII markers in diff content (never matches ordinary code).
$script:SecretContentPatterns = @(
    '-----BEGIN [A-Z ]*PRIVATE KEY-----',
    '\bghp_[A-Za-z0-9]{20,}\b',
    '\bgithub_pat_[A-Za-z0-9_]{20,}\b',
    '\bgho_[A-Za-z0-9]{20,}\b',
    '\bsk-[A-Za-z0-9]{20,}\b',
    '\bBearer\s+[A-Za-z0-9._-]{24,}\b'
)

function Test-GuardAllowPath {
    param([string]$Rel, [string[]]$AllowList)
    foreach ($a in @($AllowList)) {
        if ([string]::IsNullOrWhiteSpace($a)) { continue }
        $pattern = ($a.Trim() -replace '\\', '/').TrimStart('/')
        if ($Rel -like $pattern) { return $true }
    }
    return $false
}

function Get-GuardBlockedPaths {
    param([string[]]$Paths, [string[]]$AllowList)
    $blocked = @()
    foreach ($raw in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        $rel = ($raw.Trim() -replace '\\', '/').TrimStart('/')
        if (Test-GuardAllowPath -Rel $rel -AllowList $AllowList) { continue }
        foreach ($p in $script:LocalOnlyPatterns) {
            if ($rel -match $p) { $blocked += $rel; break }
        }
    }
    return @($blocked | Select-Object -Unique)
}

function Get-GuardSecretMatches {
    param([string[]]$Lines, [string[]]$AllowList)
    $found = @()
    foreach ($line in @($Lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        # Only inspect added lines in unified diffs.
        if ($line.StartsWith('+++') -or $line.StartsWith('diff --git')) { continue }
        $content = if ($line.StartsWith('+')) { $line.Substring(1) } else { $line }
        if ($content -match '^@@') { continue }
        foreach ($p in $script:SecretContentPatterns) {
            if ($content -match $p) { $found += $p; break }
        }
    }
    return @($found | Select-Object -Unique)
}

function Get-GuardPushedPaths {
    param([string]$Root, [string[]]$PushRefs)
    $paths = @()
    $seen = @{}
    foreach ($line in @($PushRefs)) {
        $parts = ($line -split '\s+') | Where-Object { $_ }
        if ($parts.Count -lt 4) { continue }
        $localRefName = [string]$parts[0]
        $localSha = [string]$parts[1]
        $remoteRefName = [string]$parts[2]
        $remoteSha = [string]$parts[3]
        $zero = '0000000000000000000000000000000000000000'
        $delete = ($localSha -eq $zero) -or ($localRefName -eq '(delete)')
        if ($delete) { continue }
        if ($remoteRefName -notmatch '^refs/heads/' -and $localRefName -notmatch '^refs/heads/') { continue }
        $localRefShort = if ($localRefName -match '^refs/heads/') { $localRefName -replace '^refs/heads/', '' } else { $localRefName }
        $remoteRefShort = if ($remoteRefName -match '^refs/heads/') { $remoteRefName -replace '^refs/heads/', '' } else { '' }

        $res = $null
        # Existing remote ref: prefer explicit SHA range (works for new local branch names/worktrees).
        if ($remoteSha -ne $zero) {
            $res = Invoke-GitCapture -Root $Root -Arguments @('diff', '--name-only', "$remoteSha..$localSha")
            if (-not $res.Ok -and $remoteRefShort) {
                # Shallow/local-missing remoteSha fallback: use remote-tracking name when resolvable.
                $res = Invoke-GitCapture -Root $Root -Arguments @('diff', '--name-only', "origin/$remoteRefShort..$localSha")
            }
        }
        else {
            # New branch (remote sha all zeros): diff against merge-base with origin/main.
            $baseRes = Invoke-GitCapture -Root $Root -Arguments @('merge-base', 'origin/main', $localSha)
            if ($baseRes.Ok -and -not [string]::IsNullOrWhiteSpace($baseRes.Output)) {
                $res = Invoke-GitCapture -Root $Root -Arguments @('diff', '--name-only', "$($baseRes.Output.Trim())..$localSha")
            }
            else {
                # Local-only fallback (no network): diff against git empty tree; still fail-closed if it fails.
                $emptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
                $res = Invoke-GitCapture -Root $Root -Arguments @('diff', '--name-only', "$emptyTree..$localSha")
            }
        }

        # Keep legacy main/master behavior as a last local fallback when SHA/name resolution failed.
        if ((-not $res) -or (-not $res.Ok)) {
            if ($remoteRefName -eq 'refs/heads/main' -or $remoteRefName -eq 'refs/heads/master') {
                $res = Invoke-GitCapture -Root $Root -Arguments @('diff', '--name-only', "FETCH_HEAD..$localRefShort")
            }
        }

        if (-not $res -or -not $res.Ok) {
            $label = if ($remoteRefName) { $remoteRefName } else { $localRefName }
            throw "GitDiffFailed (fail-closed): git diff failed for $label"
        }
        if (-not [string]::IsNullOrWhiteSpace($res.Output)) {
            foreach ($p in @($res.Output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
                $key = $p.Trim()
                if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $paths += $key }
            }
        }
    }
    return @($paths)
}

function New-GuardResult {
    param([bool]$Allowed, [string]$Reason, [hashtable]$Details = @{})
    $obj = [ordered]@{
        allowed    = $Allowed
        reason     = $Reason
        target     = $Details['target']
        visibility = $Details['visibility']
        visibilitySource = $Details['visibilitySource']
        remoteUrl  = $Details['remoteUrl']
        authId     = $Details['authId']
        blockedPaths = $Details['blockedPaths']
        secretMatches = $Details['secretMatches']
        journalPath = $Details['journalPath']
    }
    return $obj
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$repo = Get-GuardRepoRoot -Requested $RepoRoot
if (-not [string]::IsNullOrWhiteSpace($ChangesFile)) {
    if (-not (Test-Path -LiteralPath $ChangesFile -PathType Leaf)) {
        Complete-Guard -Allowed $false -Reason 'ChangesFileNotFound (fail-closed)'
    }
    $Changes = @($Changes) + @(Get-Content -LiteralPath $ChangesFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}
$pushRefs = @($Refs)
if ($pushRefs.Count -eq 0) { $pushRefs = @(Get-GuardStdinRefs) }
$details = @{ target = ''; visibility = ''; visibilitySource = ''; remoteUrl = ''; authId = ''; blockedPaths = @(); secretMatches = @(); journalPath = '' }

function Complete-Guard {
    param([bool]$Allowed, [string]$Reason)
    $result = New-GuardResult -Allowed $Allowed -Reason $Reason -Details $details
    if ($Json) {
        Write-Output ($result | ConvertTo-Json -Depth 6 -Compress)
    }
    elseif ($Allowed) {
        Write-Output ("publish-leak-guard: ALLOW target={0} visibility={1} ({2}) reason={3}" -f $details['target'], $details['visibility'], $details['visibilitySource'], $Reason)
    }
    else {
        Write-GuardStderr ("REFUSED: $Reason (target=$($details['target']) visibility=$($details['visibility']))")
        Write-GuardStderr 'Publish gate requires an explicit single-use human-auth grant (see docs/workflow/human-auth.md) or a journalled -AllowPublicPush -Reason override.'
    }
    if ($Allowed) { exit 0 } else { exit 1 }
}

if ($SkipRemoteCheck) {
    # CI mirror mode: only local-only path / secret content checks apply.
    $details['visibility'] = 'public'
    $details['visibilitySource'] = 'ci-mirror'
    $details['target'] = if ($Target) { $Target } else { 'ci-mirror' }
}
else {
    $url = if ($RemoteUrl) { $RemoteUrl.Trim() } else { Get-GuardRemoteUrl -Root $repo -Name $RemoteName }
    $details['remoteUrl'] = $url
    if ([string]::IsNullOrWhiteSpace($url)) {
        Complete-Guard -Allowed $false -Reason 'RemoteUnknown (fail-closed: cannot resolve push destination)'
    }
    $slug = if ($Target) { $Target.Trim() } else { Get-GuardTargetFromUrl -Url $url }
    $details['target'] = $slug
    $vis = Resolve-GuardVisibility -Override $Visibility -Url $url -TargetSlug $slug -InjectedJson $VisibilityJson -GhExecutable $GhPath
    $details['visibility'] = $vis.Visibility
    $details['visibilitySource'] = $vis.Source

    if ($vis.Visibility -eq 'private') {
        Complete-Guard -Allowed $true -Reason 'PrivateRemote'
    }
    if ($vis.Visibility -ne 'public') {
        Complete-Guard -Allowed $false -Reason 'VisibilityUnknown (fail-closed: public/private cannot be determined)'
    }
    $details['authId'] = $AuthId
    $granted = $false
    $grantReason = ''
    # Owner carve-out (owner directive 2026-12-29): pushes to repos owned by
    # Blueblade11 need no human-auth grant and no approval prompt. Audit note
    # is carried in the reason string and the ALLOW line.
    $ownerSegment = ''
    if (-not [string]::IsNullOrWhiteSpace($slug)) { $ownerSegment = ($slug -split '/')[0] }
    $isBluebladeOwner = ($ownerSegment -ieq 'Blueblade11')
    if ($isBluebladeOwner) {
        $granted = $true
        $grantReason = 'Blueblade11OwnerCarveout (audit: public push to Blueblade11-owned repo exempt from human-auth grant per owner 2026-12-29 carve-out)'
    }
    if (-not $granted -and -not [string]::IsNullOrWhiteSpace($AuthId)) {
        $check = Test-GuardAuthGrant -AuthScript (Get-GuardAuthScript -Requested $HumanAuthScript) -Auth $AuthId -TargetSlug $slug -AuthStateDir $StateDir -DoConsume:$ConsumeAuth
        if ($check.Ok) {
            $granted = $true
            $grantReason = $check.Reason
        }
        else {
            Complete-Guard -Allowed $false -Reason $check.Reason
        }
    }
    if (-not $granted) {
        if (-not $AllowPublicPush) {
            Complete-Guard -Allowed $false -Reason 'PublicRemoteWithoutGrant (fail-closed)'
        }
        if ([string]::IsNullOrWhiteSpace($Reason) -or $Reason.Trim().Length -lt 10) {
            Complete-Guard -Allowed $false -Reason 'OverrideReasonMissingOrTooShort (require -Reason >= 10 chars)'
        }
        $journal = if ($JournalPath) { $JournalPath } else { Get-GuardDefaultJournal }
        $details['journalPath'] = $journal
        $pathsForJournal = @($Changes)
        if ($pathsForJournal.Count -eq 0 -and $pushRefs.Count -gt 0) {
            try { $pathsForJournal = @(Get-GuardPushedPaths -Root $repo -PushRefs $pushRefs) }
            catch {
                $msg = $_.Exception.Message
                if ([string]::IsNullOrWhiteSpace($msg)) { $msg = $_.ToString() }
                Complete-Guard -Allowed $false -Reason "GitDiffFailed (fail-closed): $msg"
            }
        }
        $j = Write-GuardOverrideJournal -Path $journal -TargetSlug $slug -ReasonText $Reason.Trim() -PushRefs $pushRefs -ChangedPaths $pathsForJournal -VisibilitySource $vis.Source
        if (-not $j.Ok) {
            Complete-Guard -Allowed $false -Reason "JournalWriteFailed (fail-closed): $($j.Error)"
        }
        $grantReason = 'JournalledExplicitOverride'
    }
}

# Public / CI-mirror path + content checks.
$changed = @($Changes)
if ($changed.Count -eq 0 -and $pushRefs.Count -gt 0) {
    try { $changed = @(Get-GuardPushedPaths -Root $repo -PushRefs $pushRefs) }
    catch {
        $msg = $_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = $_.ToString() }
        Complete-Guard -Allowed $false -Reason "GitDiffFailed (fail-closed): $msg"
    }
}
$blocked = @(Get-GuardBlockedPaths -Paths $changed -AllowList $AllowPath)
$details['blockedPaths'] = $blocked
if ($blocked.Count -gt 0) {
    Complete-Guard -Allowed $false -Reason ("LocalOnlyPathsBlocked: " + ($blocked -join ', '))
}

$diffLines = @()
if (-not [string]::IsNullOrWhiteSpace($DiffFile)) {
    if (-not (Test-Path -LiteralPath $DiffFile -PathType Leaf)) {
        Complete-Guard -Allowed $false -Reason 'DiffFileNotFound (fail-closed)'
    }
    $diffLines = @(Get-Content -LiteralPath $DiffFile)
}
$secrets = @(Get-GuardSecretMatches -Lines $diffLines -AllowList $AllowPath)
$details['secretMatches'] = $secrets
if ($secrets.Count -gt 0) {
    Complete-Guard -Allowed $false -Reason ("SecretPatternDetected: " + ($secrets -join ', '))
}

Complete-Guard -Allowed $true -Reason $grantReason
