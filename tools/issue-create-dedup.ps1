#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic issue-search-before-create dedup guard (T1138 / #1148).

.DESCRIPTION
    Pre-create wrapper around `gh issue create` extending the T449/#558
    issue-first policy: BEFORE a new issue is filed, search the repo's entire
    issue history for candidates that overlap the requested title, report them
    compactly, and refuse creation (exit 2) when any candidate matches.

    Contract:
      - zero candidates          -> exit 0; prints the exact `gh issue create`
                                    args to run (or runs it with -PassThru, ONLY
                                    after the search returned zero candidates).
      - >=1 candidate            -> prints a compact candidate list and exit 2
                                    (refuses to create) unless the caller
                                    explicitly overrides with
                                    `-ConfirmedNew -Reason <why>` (reason printed
                                    and appended to the journal log when
                                    -LogPath is set) or binds to a canonical
                                    issue with `-DuplicateOf <n>` (reports the
                                    canonical number and exit 2 - no create).
      - search failure           -> exit 3, fail closed (never fail open).

    Bounded output: the candidate list is capped at -MaxOutputLines lines and
    each title is truncated to -MaxTitleChars characters. No eval / dynamic
    execution: the create command is executed only with the fixed argument
    array (never a built shell string).

.PARAMETER Repo
    owner/repo to search and create in.

.PARAMETER Title
    Requested issue title. Also the default source for the search terms.

.PARAMETER BodyFile
    Optional path to a body file passed through to `gh issue create`.

.PARAMETER SearchTerms
    Optional explicit search terms (gh --search syntax). Default: derived from
    -Title (lowercased significant words, stop-words removed).

.PARAMETER Limit
    Max candidates requested from gh (default 50).

.PARAMETER ConfirmedNew
    Explicit override: proceed even though candidates matched. Requires -Reason.

.PARAMETER Reason
    Why the request is genuinely new despite the candidates.

.PARAMETER DuplicateOf
    Existing canonical issue number to bind to instead of creating.

.PARAMETER PassThru
    Execute `gh issue create` after the search returned zero candidates.

.PARAMETER SearchScript
    Test seam: a .ps1 implementing `gh issue list` instead of the gh CLI.

.PARAMETER GhExe
    gh executable (default 'gh'; test seam).

.PARAMETER LogPath
    Optional append-only log file for overrides/creates.

.PARAMETER MaxOutputLines
    Bound on printed candidate lines (default 10).

.PARAMETER MaxTitleChars
    Bound on each printed title (default 80).

.EXAMPLE
    tools\issue-create-dedup.ps1 -Repo Blueblade11/oc-factory-whip -Title "T1234: add foo"
#>
[CmdletBinding()]
param(
    # Not [Parameter(Mandatory)]: dot-sourcing must be able to load the helper
    # functions without supplying CLI arguments (the main block validates).
    [string]$Repo = '',
    [string]$Title = '',
    [string]$BodyFile = '',
    [string]$SearchTerms = '',
    [int]$Limit = 50,
    [switch]$ConfirmedNew,
    [string]$Reason = '',
    [int]$DuplicateOf = 0,
    [switch]$PassThru,
    [string]$SearchScript = '',
    [string]$GhExe = 'gh',
    [string]$LogPath = '',
    [int]$MaxOutputLines = 10,
    [int]$MaxTitleChars = 80
)
$ErrorActionPreference = 'Stop'

# ---- deterministic title -> search terms -----------------------------------
$script:StopWords = @(
    'the', 'and', 'for', 'with', 'that', 'this', 'from', 'into', 'onto', 'are',
    'was', 'were', 'has', 'have', 'had', 'not', 'but', 'all', 'any', 'can',
    'will', 'would', 'should', 'could', 'about', 'after', 'before', 'when',
    'then', 'than', 'them', 'they', 'there', 'here', 'also', 'only', 'just',
    'more', 'most', 'some', 'such', 'each', 'other', 'own', 'same', 'too',
    'very', 'via', 'per', 'use', 'using', 'add', 'fix', 'new', 'task', 'docs'
)

function Get-DedupSearchTerms {
    # Significant lowercase tokens from a title: strip the leading Tnnn id,
    # drop punctuation and stop-words, keep the first 6 distinct tokens,
    # bounded to 6 terms of max 24 chars each.
    param([string]$Text, [int]$MaxTerms = 6)
    $s = [string]$Text
    $s = [regex]::Replace($s, '(?i)\bT\d{2,5}\b', ' ')
    $s = [regex]::Replace($s, '#\d+', ' ')
    $s = $s.ToLowerInvariant()
    $tokens = @($s -split '[^a-z0-9.+#]+' | Where-Object { $_ -and $_.Length -ge 3 })
    $terms = @()
    foreach ($t in $tokens) {
        if ($script:StopWords -contains $t) { continue }
        if ($terms -contains $t) { continue }
        $terms += $t
        if ($terms.Count -ge $MaxTerms) { break }
    }
    return @($terms)
}

function Invoke-DedupGh {
    # Runs gh (or the injected -SearchScript) with the given args.
    # Returns @{ Exit; Out; Err }. Never throws on non-zero exit.
    param([string[]]$GhArgs, [string]$SearchScript, [string]$GhExe)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($SearchScript) {
            $result = & pwsh -NoProfile -File $SearchScript @GhArgs 2>&1
        }
        else {
            $result = & $GhExe @GhArgs 2>&1
        }
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 0 }
        $out = ($result | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
        $err = ($result | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
        if (-not $out -and $result) { $out = ($result | ForEach-Object { "$_" }) -join "`n" }
        return @{ Exit = [int]$code; Out = $out; Err = $err }
    }
    catch {
        return @{ Exit = 1; Out = ''; Err = $_.Exception.Message }
    }
    finally { $ErrorActionPreference = $prevEAP }
}

function Get-DedupCandidates {
    # Runs the issue search and returns @{ Candidates=@(...); Error='' }. A
    # search failure returns a non-empty Error (callers fail closed).
    param([string]$Repo, [string]$Terms, [int]$Limit, [string]$SearchScript, [string]$GhExe)
    $listArgs = @('issue', 'list', '--repo', $Repo, '--state', 'all', '--limit', [string]$Limit, '--json', 'number,title,state')
    if ($Terms) { $listArgs += @('--search', $Terms) }
    $r = Invoke-DedupGh -GhArgs $listArgs -SearchScript $SearchScript -GhExe $GhExe
    if ($r.Exit -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        return @{ Candidates = @(); Error = "gh issue list failed (exit $($r.Exit)): $msg" }
    }
    $raw = ([string]$r.Out).Trim()
    if (-not $raw) { return @{ Candidates = @(); Error = '' } }
    try { $items = @($raw | ConvertFrom-Json) }
    catch { return @{ Candidates = @(); Error = "gh issue list returned invalid JSON: $($_.Exception.Message)" } }
    $cands = @()
    foreach ($it in $items) {
        if ($null -eq $it) { continue }
        $num = 0
        if ($null -ne $it.PSObject.Properties['number']) { $num = [int]$it.number }
        $title = if ($null -ne $it.PSObject.Properties['title']) { [string]$it.title } else { '' }
        $state = if ($null -ne $it.PSObject.Properties['state']) { [string]$it.state } else { 'unknown' }
        $cands += @{ Number = $num; State = $state; Title = $title }
    }
    return @{ Candidates = $cands; Error = '' }
}

function Format-DedupCandidateLine {
    # Compact one-line candidate rendering with a bounded title.
    param([hashtable]$Candidate, [int]$MaxTitleChars)
    $t = [string]$Candidate.Title
    if ($t.Length -gt $MaxTitleChars) { $t = $t.Substring(0, $MaxTitleChars) + '...' }
    return "  #$($Candidate.Number) [$($Candidate.State)] $t"
}

function Add-DedupLog {
    param([string]$LogPath, [string]$Line)
    if (-not $LogPath) { return }
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $LogPath -Value $Line -Encoding UTF8
    }
    catch { }
}

function Get-DedupCreateArgs {
    param([string]$Repo, [string]$Title, [string]$BodyFile)
    $a = @('issue', 'create', '--repo', $Repo, '--title', $Title)
    if ($BodyFile) { $a += @('--body-file', $BodyFile) }
    return @($a)
}

# ---- main (CLI) -------------------------------------------------------------
# Dot-source exposes the helper functions only (suite tests load them without
# satisfying the mandatory -Repo/-Title parameters).
if ($MyInvocation.InvocationName -eq '.') { return }

if ([string]::IsNullOrWhiteSpace($Repo) -or [string]::IsNullOrWhiteSpace($Title)) {
    Write-Output 'issue-create-dedup: -Repo and -Title are required'
    exit 4
}
if ([int]$Limit -le 0) { $Limit = 50 }
if ([int]$MaxOutputLines -le 0) { $MaxOutputLines = 10 }
if ([int]$MaxTitleChars -le 0) { $MaxTitleChars = 80 }
$EffectiveTerms = if ($SearchTerms) { $SearchTerms } else { (Get-DedupSearchTerms -Text $Title) -join ' ' }
if ($DuplicateOf -gt 0 -and $ConfirmedNew) {
    Write-Output 'issue-create-dedup: -DuplicateOf and -ConfirmedNew are mutually exclusive'
    exit 4
}
if ($ConfirmedNew -and [string]::IsNullOrWhiteSpace($Reason)) {
    Write-Output 'issue-create-dedup: -ConfirmedNew requires -Reason <why>'
    exit 4
}

$search = Get-DedupCandidates -Repo $Repo -Terms $EffectiveTerms -Limit $Limit -SearchScript $SearchScript -GhExe $GhExe
if ($search.Error) {
    Write-Output "issue-create-dedup: FAIL-CLOSED - $($search.Error)"
    exit 3
}
$candidates = @($search.Candidates)

if ($DuplicateOf -gt 0) {
    $canon = $null
    foreach ($c in $candidates) { if ([int]$c.Number -eq $DuplicateOf) { $canon = $c } }
    $label = if ($canon) { "Duplicate of canonical issue #$($DuplicateOf) [$($canon.State)] $($canon.Title)" } else { "Duplicate of canonical issue #$DuplicateOf (not in candidate list)" }
    Write-Output "issue-create-dedup: $label - no issue created"
    Add-DedupLog -LogPath $LogPath -Line ("{0} duplicate-of repo={1} canonical=#{2} title={3}" -f (Get-Date).ToUniversalTime().ToString('o'), $Repo, $DuplicateOf, $Title)
    exit 2
}

if ($candidates.Count -gt 0 -and -not $ConfirmedNew) {
    Write-Output "issue-create-dedup: REFUSED - $($candidates.Count) existing issue candidate(s) match '$EffectiveTerms' in $Repo (search: $($EffectiveTerms)):"
    $i = 0
    foreach ($c in $candidates) {
        if ($i -ge $MaxOutputLines) { break }
        Write-Output (Format-DedupCandidateLine -Candidate $c -MaxTitleChars $MaxTitleChars)
        $i++
    }
    if ($candidates.Count -gt $MaxOutputLines) { Write-Output "  (+$($candidates.Count - $MaxOutputLines) more)" }
    Write-Output 'issue-create-dedup: pass -ConfirmedNew -Reason <why> to file anyway, or -DuplicateOf <n> to bind an existing issue.'
    exit 2
}

if ($ConfirmedNew -and $candidates.Count -gt 0) {
    Write-Output "issue-create-dedup: OVERRIDE - $($candidates.Count) candidate(s) overridden with -ConfirmedNew reason: $Reason"
    Add-DedupLog -LogPath $LogPath -Line ("{0} override repo={1} candidates={2} reason={3} title={4}" -f (Get-Date).ToUniversalTime().ToString('o'), $Repo, $candidates.Count, $Reason, $Title)
}

$createArgs = @(Get-DedupCreateArgs -Repo $Repo -Title $Title -BodyFile $BodyFile)
$quoted = @($createArgs | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$cmdLine = "gh " + ($quoted -join ' ')

if ($PassThru) {
    $r = Invoke-DedupGh -GhArgs $createArgs -SearchScript '' -GhExe $GhExe
    if ($r.Out) { Write-Output $r.Out }
    if ($r.Err) { Write-Output $r.Err }
    if ($r.Exit -ne 0) { exit 1 }
    Add-DedupLog -LogPath $LogPath -Line ("{0} created repo={1} title={2}" -f (Get-Date).ToUniversalTime().ToString('o'), $Repo, $Title)
    exit 0
}

Write-Output "issue-create-dedup: OK - no candidate overlap for '$EffectiveTerms' in $Repo"
Write-Output $cmdLine
exit 0
