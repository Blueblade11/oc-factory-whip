#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic fail-closed fork-first remote checker (T1026 / #911; T1036 / #1006).

.DESCRIPTION
    Inspects a git repo's `origin` and `upstream` remotes and refuses public-repo
    development unless `origin` is a Blueblade11 fork distinct from `upstream`.
    Zero LLM tokens; no network calls; no mutations.

    Decision (exit 0 ALLOW, exit 2 DENY / fail-closed):
      - missing/unparseable origin                                  -> DENY
      - no upstream remote                                          -> ALLOW (not a fork setup)
      - upstream set but origin is not a Blueblade11 GitHub fork     -> DENY
      - upstream set and origin == upstream (by identity)           -> DENY
      - unparseable upstream remote                                 -> DENY
      - -PushRemote targets the upstream (by name, remote URL, or
        any URL alias of the upstream identity)                     -> DENY
      - -PushRemote is unparseable while upstream is set            -> DENY
      - origin, upstream, and -PushRemote are compared by normalized identity

    Remote URLs are normalized to a parsed (host, owner, repo) identity
    (percent-encoded host, owner, and repo segments decoded, lowercased,
    backslashes -> slashes, repeated .git suffixes and trailing slashes
    stripped, https/ssh/port normalized, and GitHub host aliases canonicalized
    to github.com: www., trailing dot, and *.github.com git hosts) before
    comparing origin, upstream, and -PushRemote. A host that does not decode
    to a plain hostname, or an owner/repo segment that does not decode to a
    plain path segment (malformed escapes, or decoded `/`, `\`, whitespace,
    control chars, or `%`) is unparseable (fail-closed).

    An explicit -ApprovedUpstreamReason (owner grant reference) overrides the
    denials above for approved upstream-facing work and logs [ALLOW-OVERRIDE].
    The override is stdout-only and is not bound to the owner-approval ledger
    (known risk; see docs/workflow/fork-first.md).

.PARAMETER Repo
    Repo path to inspect. Defaults to the current working directory.

.PARAMETER Owner
    Expected fork owner (default Blueblade11).

.PARAMETER PushRemote
    Optional remote name or URL about to receive a push; resolved to a remote
    URL when it names a configured remote, then compared by parsed repository
    identity against upstream (refused on any alias).

.PARAMETER ApprovedUpstreamReason
    Non-empty owner-approval reference for upstream-facing work (override).

.EXAMPLE
    pwsh tools/fork-first-guard.ps1 -Repo D:\pixel-mascots

.EXAMPLE
    pwsh tools/fork-first-guard.ps1 -PushRemote upstream
    # [DENY] ... exit 2

.EXAMPLE
    pwsh tools/fork-first-guard.ps1 -ApprovedUpstreamReason 'owner grant #911'
    # [ALLOW-OVERRIDE] ... exit 0
#>
[CmdletBinding()]
param(
    [string]$Repo = '',
    [string]$Owner = 'Blueblade11',
    [string]$PushRemote = '',
    [string]$ApprovedUpstreamReason = ''
)
$ErrorActionPreference = 'Stop'

function Write-Verdict {
    param([string]$Tag, [string]$Message, [int]$Code)
    Write-Output "[$Tag] fork-first $Message"
    exit $Code
}

function Get-RemoteUrl {
    param([string]$RepoPath, [string]$RemoteName)
    # Windows PowerShell 5.1 turns native stderr into a terminating error under
    # $ErrorActionPreference=Stop; keep a missing remote quiet on all hosts.
    $ErrorActionPreference = 'Continue'
    $out = & git -C $RepoPath remote get-url $RemoteName 2>$null
    $code = $LASTEXITCODE
    if ($code -ne 0) { return $null }
    $text = ($out | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return ($text -split "`r?`n")[0].Trim()
}

function Get-RemoteIdentity {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    $clean = $Url.Trim().Replace('\', '/')
    # Strip any number of trailing .git suffixes and slashes (e.g. repo.git.git/).
    while ($true) {
        $before = $clean
        $clean = $clean -replace '(?i)(?:\.git)+/?$', ''
        $clean = $clean -replace '/+$', ''
        if ($clean -eq $before) { break }
    }
    $m = [regex]::Match(
        $clean,
        '(?i)^(?:[a-z][a-z0-9+.-]*://)?(?:[^@/\s]+@)?([a-z0-9.%-]+)(?::\d+)?[:/]([^/\s]+)/([^/\s]+)$'
    )
    if (-not $m.Success) { return $null }
    # T1059 / #1030: percent-encoded host alias (e.g. %77%77%77.github.com)
    # must not slip past the host regex as a null identity (fail-open).
    # Decode the host, then require the decoded host to be a plain hostname;
    # anything that still carries '%' or other characters is unparseable (null).
    try {
        $decodedHost = [uri]::UnescapeDataString($m.Groups[1].Value)
    }
    catch {
        return $null
    }
    if ($decodedHost -notmatch '^[A-Za-z0-9.-]+$') { return $null }
    $parsedHost = $decodedHost.ToLowerInvariant().TrimEnd('.')
    if ([string]::IsNullOrEmpty($parsedHost)) { return $null }
    if ($parsedHost.StartsWith('www.')) { $parsedHost = $parsedHost.Substring(4) }
    # GitHub host aliases (www.github.com, github.com., ssh.github.com,
    # other *.github.com git endpoints) share one canonical identity.
    if ($parsedHost -eq 'github.com' -or $parsedHost.EndsWith('.github.com')) { $parsedHost = 'github.com' }

    # T1065 / #1039: percent-encoded owner/repo path segments (e.g.
    # %44umiFlex) must be decoded before identity comparison, and anything
    # that does not decode to a single plain path segment fails closed (null).
    # UnescapeDataString leaves malformed escapes (%zz, trailing %) intact, so
    # a residual '%' is rejected too; double-encoded values (%2544) therefore
    # also fail closed rather than matching after one decode.
    $parsedOwner = ''
    $parsedRepo = ''
    try {
        $parsedOwner = [uri]::UnescapeDataString($m.Groups[2].Value)
        $parsedRepo = [uri]::UnescapeDataString($m.Groups[3].Value)
    }
    catch {
        return $null
    }
    if ($parsedOwner -notmatch '^[^/\\%\s\x00-\x1f\x7f]+$') { return $null }
    if ($parsedRepo -notmatch '^[^/\\%\s\x00-\x1f\x7f]+$') { return $null }
    # Decoded repo may expose a .git / trailing-slash suffix (e.g. %2Egit),
    # which is not part of the repository identity.
    while ($true) {
        $beforeRepo = $parsedRepo
        $parsedRepo = $parsedRepo -replace '(?i)(?:\.git)+$', ''
        if ($parsedRepo -eq $beforeRepo) { break }
    }
    if ([string]::IsNullOrEmpty($parsedOwner) -or [string]::IsNullOrEmpty($parsedRepo)) { return $null }
    return [pscustomobject]@{
        Host  = $parsedHost
        Owner = $parsedOwner.ToLowerInvariant()
        Repo  = $parsedRepo.ToLowerInvariant()
    }
}

function Test-SameIdentity {
    param($Left, $Right)
    if ($null -eq $Left -or $null -eq $Right) { return $false }
    return ($Left.Host -eq $Right.Host -and
            $Left.Owner -eq $Right.Owner -and
            $Left.Repo -eq $Right.Repo)
}

function Test-GitHubIdentity {
    param($Identity)
    return ($null -ne $Identity -and $Identity.Host -eq 'github.com')
}

if ([string]::IsNullOrWhiteSpace($Repo)) { $Repo = (Get-Location).Path }
if (-not (Test-Path -LiteralPath $Repo -PathType Container)) {
    Write-Verdict 'DENY' "repo path missing: $Repo (fail-closed)" 2
}
try {
    $gitCmd = Get-Command git -ErrorAction Stop
    $null = $gitCmd
    $ErrorActionPreference = 'Continue'
    $inside = & git -C $Repo rev-parse --is-inside-work-tree 2>$null
    $insideCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($insideCode -ne 0 -or ([string]($inside | Out-String)).Trim() -ne 'true') {
        Write-Verdict 'DENY' "not a git work tree: $Repo (fail-closed)" 2
    }
}
catch {
    Write-Verdict 'DENY' "git unavailable or failed for '$Repo': $($_.Exception.Message) (fail-closed)" 2
}

$originUrl = Get-RemoteUrl -RepoPath $Repo -RemoteName 'origin'
$upstreamUrl = Get-RemoteUrl -RepoPath $Repo -RemoteName 'upstream'
$origin = Get-RemoteIdentity $originUrl
$upstream = Get-RemoteIdentity $upstreamUrl
$override = -not [string]::IsNullOrWhiteSpace($ApprovedUpstreamReason)

if ($null -eq $origin -or -not (Test-GitHubIdentity $origin)) {
    Write-Verdict 'DENY' "origin is missing or not a GitHub owner/repo: '$originUrl' in $Repo (fail-closed; clone the $Owner fork with origin=fork, upstream=parent)" 2
}

if ($null -eq $upstreamUrl) {
    Write-Verdict 'ALLOW' "no upstream remote in $Repo (origin=$($origin.Owner)/$($origin.Repo); fork-first check not applicable)" 0
}

$denyReason = ''
if (-not (Test-GitHubIdentity $upstream)) {
    $denyReason = "upstream remote is not a GitHub owner/repo: '$upstreamUrl' (fail-closed)"
}
elseif ($origin.Owner -ine $Owner) {
    $denyReason = "origin owner '$($origin.Owner)' != '$Owner' while upstream is set (origin=$originUrl, upstream=$upstreamUrl); issues/PRs/branches must go through a $Owner fork"
}
elseif (Test-SameIdentity $origin $upstream) {
    $denyReason = "origin and upstream point to the same repository ($($origin.Owner)/$($origin.Repo)); origin must be the fork, upstream the parent"
}

$pushIsUpstream = $false
$pushUnparseable = $false
if (-not [string]::IsNullOrWhiteSpace($PushRemote)) {
    if ($PushRemote -ieq 'upstream') {
        $pushIsUpstream = $true
    }
    else {
        $pushUrl = $PushRemote.Trim()
        $configuredUrl = Get-RemoteUrl -RepoPath $Repo -RemoteName $PushRemote
        if (-not [string]::IsNullOrWhiteSpace($configuredUrl)) { $pushUrl = $configuredUrl }
        $pushIdentity = Get-RemoteIdentity $pushUrl
        if ($null -eq $pushIdentity) {
            # T1059 / #1030: an unparseable push target cannot be proven to
            # differ from upstream, so fail closed while an upstream exists.
            $pushUnparseable = $true
        }
        elseif ((Test-SameIdentity $pushIdentity $upstream) -or
            (-not [string]::IsNullOrWhiteSpace($upstreamUrl) -and $pushUrl -ieq $upstreamUrl)) {
            $pushIsUpstream = $true
        }
    }
}
if ($pushIsUpstream -and [string]::IsNullOrEmpty($denyReason)) {
    $denyReason = "push target '$PushRemote' is the upstream parent; push verified work to the $Owner fork (origin) instead"
}
elseif ($pushUnparseable -and [string]::IsNullOrEmpty($denyReason)) {
    $denyReason = "push target '$PushRemote' is not a parseable remote URL/name (fail-closed while upstream is set)"
}

if (-not [string]::IsNullOrEmpty($denyReason)) {
    if ($override) {
        Write-Verdict 'ALLOW-OVERRIDE' "approved upstream-facing work ($ApprovedUpstreamReason): $denyReason" 0
    }
    Write-Verdict 'DENY' "$denyReason; see docs/workflow/fork-first.md (override: -ApprovedUpstreamReason '<owner grant>')" 2
}

if ($override) {
    Write-Verdict 'ALLOW-OVERRIDE' "approved upstream-facing work ($ApprovedUpstreamReason): origin=$($origin.Owner)/$($origin.Repo), upstream=$($upstream.Owner)/$($upstream.Repo)" 0
}
Write-Verdict 'ALLOW' "origin=$($origin.Owner)/$($origin.Repo) is a $Owner fork, upstream=$($upstream.Owner)/$($upstream.Repo)" 0
