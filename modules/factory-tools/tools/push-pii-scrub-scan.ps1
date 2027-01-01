#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic pre-push diff scanner for secrets and PII shapes (T986 / #953).

.DESCRIPTION
    Scans the lines added by the commits/diff being pushed (plus commit messages)
    for secret material and PII / local-state shapes, and fails when any finding
    is not covered by the in-repo allowlist.

    Pattern classes:
      secret: private-key-block, github-token, api-key-sk, bearer-token, jwt,
              aws-access-key, slack-token, password-assignment,
              connection-string, url-userinfo, cli-secret-arg
      pii:    email, home-path-windows, home-path-unix, phone-number,
              machine-hostname, unc-host-path, local-state-path, private-name

    Allowlist (default <repo>/tools/push-pii-scrub-allowlist.json):
      { "schema": 1, "privateNames": [...],
        "allow": [ { "rule": "email", "path": "docs/**",
                     "contains": "public@example.com", "reason": "..." } ] }
      Every entry needs a non-empty "reason" and at least "path" or "contains".
      "rule" defaults to "*". "path" is a repo-relative glob (*, **, ?).
      Invalid allowlist content fails closed (exit 2).

    Modes (select exactly one):
      -Staged                  scan the staged diff (git diff --cached)
      -Range <a..b|a...b|rev>  scan commits in the range (or unique commits)
      -Base <a> -Head <b>      scan commits in a..b (zero base = unique commits)
      -RefsFile <path>         scan pre-push ref lines (stdin with -RefsFromStdin)

    Fail-closed: any git/scanner/allowlist error exits 2. Findings exit 1;
    clean or fully allowlisted exits 0.

    Override (recorded): -OverrideReason <text> or PUSH_PII_SCRUB_OVERRIDE with
    a reason of at least 8 characters suppresses findings, appends a record to
    <git-dir>/push-pii-scrub-override.log, and exits 0.

    Dot-source to reuse the exported functions; the CLI runs only when the
    script is invoked directly. Compatible with Windows PowerShell 5.1 and
    PowerShell 7. ASCII-only.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Range = '',
    [string]$Base = '',
    [string]$Head = 'HEAD',
    [switch]$Staged,
    [string]$RefsFile = '',
    [switch]$RefsFromStdin,
    [string]$AllowlistPath = '',
    [string]$OverrideReason = $env:PUSH_PII_SCRUB_OVERRIDE,
    [string[]]$PrivateName = @(),
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Get-PushScanRules {
    param([string[]]$PrivateName = @())
    $rules = @(
        [pscustomobject]@{ Id = 'private-key-block'; Category = 'secret'; Pattern = '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----' }
        [pscustomobject]@{ Id = 'github-token'; Category = 'secret'; Pattern = '\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b' }
        [pscustomobject]@{ Id = 'api-key-sk'; Category = 'secret'; Pattern = '(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{16,}' }
        [pscustomobject]@{ Id = 'bearer-token'; Category = 'secret'; Pattern = '\bBearer\s+[A-Za-z0-9._~+/=-]{12,}' }
        [pscustomobject]@{ Id = 'jwt'; Category = 'secret'; Pattern = '\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b' }
        [pscustomobject]@{ Id = 'aws-access-key'; Category = 'secret'; Pattern = '\bAKIA[0-9A-Z]{16}\b' }
        [pscustomobject]@{ Id = 'slack-token'; Category = 'secret'; Pattern = '\bxox[abprs]-[A-Za-z0-9-]{10,}' }
        [pscustomobject]@{ Id = 'password-assignment'; Category = 'secret'; Pattern = '\b(?:password|passwd|pwd|api[-_]?key|apikey|secret|token)\s*[:=]\s*["'']?(?!\()(?!(?:Get|Set|New|Read|Remove|Add|Invoke|Convert|Test|Find|Select|Export|Import|Join|Split|Format|Out|Write|Start|Stop|Restart|Expand|Resolve|Update|Enable|Disable|Assert|Show|Clear|Copy|Move|Rename|Open|Close|Wait|Send|Receive|Enter|Exit|Push|Pop)-[A-Za-z])[^\s"''<>${}*]{6,}' }
        [pscustomobject]@{ Id = 'connection-string'; Category = 'secret'; Pattern = '\b(?:Server|Data Source|Host)\s*=\s*[^;\s]+;\s*(?:Initial Catalog|Database|User Id|Uid|Username|Password|Pwd)\s*=' }
        [pscustomobject]@{ Id = 'url-userinfo'; Category = 'secret'; Pattern = '\b[a-z][a-z0-9+.\-]*://[^/\s@:]+:[^/\s@]+@' }
        [pscustomobject]@{ Id = 'cli-secret-arg'; Category = 'secret'; Pattern = '(?:--api[-_]?key|--password|--passwd|--token|--secret)\s*[= ]\s*[^\s"''<>*-]{6,}' }
        [pscustomobject]@{ Id = 'email'; Category = 'pii'; Pattern = '\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b' }
        [pscustomobject]@{ Id = 'home-path-windows'; Category = 'pii'; Pattern = '\b[A-Za-z]:\\Users\\[^\\\s"''<>]+' }
        [pscustomobject]@{ Id = 'home-path-unix'; Category = 'pii'; Pattern = '(?:^|[\s"''`(=])/(?:home|Users)/[A-Za-z0-9._-]+' }
        [pscustomobject]@{ Id = 'phone-number'; Category = 'pii'; Pattern = '(?<!\d)(?:\+?\d{1,3}[\s.-]?)?(?:\(\d{3}\)|\d{3})[\s.-]\d{3}[\s.-]\d{4}(?!\d)' }
        [pscustomobject]@{ Id = 'machine-hostname'; Category = 'pii'; Pattern = '\b(?:DESKTOP|LAPTOP)-[A-Z0-9]{5,}\b' }
        [pscustomobject]@{ Id = 'unc-host-path'; Category = 'pii'; Pattern = '\\\\[A-Za-z0-9][A-Za-z0-9._-]{1,}\\[A-Za-z0-9$_-]+' }
        [pscustomobject]@{ Id = 'local-state-path'; Category = 'pii'; Pattern = '(?:[A-Za-z]:[\\/][^\s"''<>|]*(?:\.harness[\\/]|evidence-t\d+|AppData[\\/]Local[\\/](?:opencode|Basalt-Ada)|\.local[\\/]share[\\/]opencode))|(?:\bevidence-t\d{3,}\b)' }
    )
    foreach ($pn in @($PrivateName)) {
        if ([string]::IsNullOrWhiteSpace($pn)) { continue }
        $rules += [pscustomobject]@{ Id = 'private-name'; Category = 'pii'; Pattern = ([regex]::Escape($pn.Trim())) }
    }
    return @($rules)
}

function Test-PushScanText {
    # Scan text lines against the rule set. Returns finding objects with Path,
    # Line (1-based), Rule, Category, Match and LineText (internal only; the
    # report never prints Match/LineText).
    param(
        [AllowNull()][string]$Text,
        [string]$SourcePath = '<text>',
        [object[]]$Rules = @()
    )
    if ($null -eq $Text) { return @() }
    if (-not $Rules -or @($Rules).Count -eq 0) { $Rules = @(Get-PushScanRules) }
    $findings = @()
    $lines = @($Text -split "`r?`n")
    $opts = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ([string]::IsNullOrEmpty($line)) { continue }
        foreach ($rule in @($Rules)) {
            $m = [regex]::Match($line, $rule.Pattern, $opts)
            if ($m.Success) {
                $findings += [pscustomobject]@{
                    Rule = [string]$rule.Id
                    Category = [string]$rule.Category
                    Path = $SourcePath
                    Line = ($i + 1)
                    Match = $m.Value
                    LineText = $line
                }
            }
        }
    }
    return @($findings)
}

function Test-PushPathGlob {
    param([string]$Path, [string]$Glob)
    $p = ([string]$Path) -replace '\\', '/'
    $g = ([string]$Glob) -replace '\\', '/'
    $rx = [regex]::Escape($g)
    $rx = $rx.Replace('\*\*', '.*')
    $rx = $rx.Replace('\*', '[^/]*')
    $rx = $rx.Replace('\?', '[^/]')
    return [regex]::IsMatch($p, ('^' + $rx + '$'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Read-PushScanAllowlist {
    param([string]$Path)
    $result = [pscustomobject]@{ Allow = @(); PrivateNames = @(); Path = $Path; Loaded = $false }
    if ([string]::IsNullOrWhiteSpace($Path)) { return $result }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "allowlist not found: $Path" }
    $raw = [System.IO.File]::ReadAllText($Path)
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw ("allowlist is not valid JSON: {0} ({1})" -f $Path, $_.Exception.Message) }
    if ($null -eq $doc) { throw "allowlist is empty: $Path" }
    $schemaProp = $doc.PSObject.Properties['schema']
    if (-not $schemaProp -or [int]$schemaProp.Value -ne 1) { throw "allowlist schema must be 1: $Path" }
    $entries = @()
    $allowProp = $doc.PSObject.Properties['allow']
    if ($allowProp -and $null -ne $allowProp.Value) {
        foreach ($e in @($allowProp.Value)) {
            if ($null -eq $e) { throw 'allowlist entry is null' }
            $rule = '*'
            $pathGlob = ''
            $contains = ''
            $reason = ''
            if ($e.PSObject.Properties['rule'] -and $e.rule) { $rule = [string]$e.rule }
            if ($e.PSObject.Properties['path'] -and $e.path) { $pathGlob = [string]$e.path }
            if ($e.PSObject.Properties['contains'] -and $e.contains) { $contains = [string]$e.contains }
            if ($e.PSObject.Properties['reason'] -and $null -ne $e.reason) { $reason = [string]$e.reason }
            if ([string]::IsNullOrWhiteSpace($reason)) { throw ("allowlist entry missing reason (rule={0} path={1})" -f $rule, $pathGlob) }
            $hasPath = (-not [string]::IsNullOrWhiteSpace($pathGlob)) -and ($pathGlob -ne '*')
            $hasContains = -not [string]::IsNullOrWhiteSpace($contains)
            if (-not $hasPath -and -not $hasContains) { throw ("allowlist entry must set path or contains (rule={0})" -f $rule) }
            if ([string]::IsNullOrWhiteSpace($pathGlob)) { $pathGlob = '*' }
            $entries += [pscustomobject]@{ Rule = $rule; Path = $pathGlob; Contains = $contains; Reason = $reason }
        }
    }
    $privateNames = @()
    $pnProp = $doc.PSObject.Properties['privateNames']
    if ($pnProp -and $null -ne $pnProp.Value) {
        foreach ($x in @($pnProp.Value)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$x)) { $privateNames += [string]$x }
        }
    }
    $result.Allow = @($entries)
    $result.PrivateNames = @($privateNames)
    $result.Loaded = $true
    return $result
}

function Test-PushFindingAllowed {
    # Returns the matching allowlist entry, or $null when not allowed.
    param([object]$Finding, [object]$Allowlist)
    if ($null -eq $Finding -or $null -eq $Allowlist) { return $null }
    foreach ($e in @($Allowlist.Allow)) {
        if ($null -eq $e) { continue }
        if ($e.Rule -and $e.Rule -ne '*' -and $e.Rule -ne $Finding.Rule) { continue }
        if ($e.Path -and $e.Path -ne '*') {
            if (-not (Test-PushPathGlob -Path ([string]$Finding.Path) -Glob ([string]$e.Path))) { continue }
        }
        if (-not [string]::IsNullOrWhiteSpace($e.Contains)) {
            if (([string]$Finding.LineText).IndexOf([string]$e.Contains, [System.StringComparison]::Ordinal) -lt 0) { continue }
        }
        return $e
    }
    return $null
}

function Invoke-PushGit {
    param([string]$RepoRoot, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& git -C $RepoRoot @Arguments 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $lines = @()
    foreach ($o in $out) {
        if ($null -ne $o) { $lines += [string]$o }
    }
    return [pscustomobject]@{ ExitCode = $code; Lines = $lines }
}

function Get-PushDiffEntries {
    # Parse unified-diff lines into added-line entries with 1-based new-file line numbers.
    param([string[]]$Lines)
    $entries = @()
    $curPath = $null
    $newLine = 0
    $inHunk = $false
    foreach ($raw in @($Lines)) {
        $line = [string]$raw
        if ($line.StartsWith('diff --git ')) { $curPath = $null; $inHunk = $false; continue }
        if ($line.StartsWith('+++ ')) {
            $p = $line.Substring(4)
            $p = $p -replace "`t", ''
            if ($p -eq '/dev/null') { $curPath = $null; $inHunk = $false; continue }
            if ($p.StartsWith('b/')) { $p = $p.Substring(2) }
            $curPath = $p.Trim()
            continue
        }
        if ($line.StartsWith('@@ ')) {
            $m = [regex]::Match($line, '^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@')
            if ($m.Success) {
                $newLine = [int]$m.Groups[1].Value
                $inHunk = $true
            }
            else { $inHunk = $false }
            continue
        }
        if (-not $inHunk -or $null -eq $curPath) { continue }
        if ($line.StartsWith('+') -and -not $line.StartsWith('+++')) {
            $entries += [pscustomobject]@{ Path = $curPath; Line = $newLine; Text = $line.Substring(1) }
            $newLine++
            continue
        }
        if ($line.StartsWith('-') -and -not $line.StartsWith('---')) { continue }
        if ($line.StartsWith('\')) { continue }
        $newLine++
    }
    return @($entries)
}

function Get-PushDiffEntriesForArgs {
    param([string]$RepoRoot, [string[]]$DiffArgs)
    $all = @('-c', 'core.quotepath=false') + @($DiffArgs)
    $r = Invoke-PushGit -RepoRoot $RepoRoot -Arguments $all
    if ($r.ExitCode -ne 0) { throw ("git diff failed (exit {0}): {1}" -f $r.ExitCode, ($r.Lines -join ' ')) }
    return @(Get-PushDiffEntries -Lines $r.Lines)
}

function Get-PushCommitList {
    param([string]$RepoRoot, [string[]]$RevArgs)
    $r = Invoke-PushGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + @($RevArgs))
    if ($r.ExitCode -ne 0) { throw ("git rev-list failed (exit {0}): {1}" -f $r.ExitCode, ($r.Lines -join ' ')) }
    return @($r.Lines | Where-Object { $_ -match '^[0-9a-fA-F]{7,40}$' })
}

function Get-PushRefsFromText {
    param([string]$Text)
    $refs = @()
    foreach ($line in @(([string]$Text) -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $parts = @($t -split '\s+')
        if ($parts.Count -lt 4) { throw ("invalid pre-push ref line: {0}" -f $t) }
        $refs += [pscustomobject]@{ LocalRef = $parts[0]; LocalSha = $parts[1]; RemoteRef = $parts[2]; RemoteSha = $parts[3] }
    }
    return @($refs)
}

function Invoke-PushPiiScrubScan {
    param(
        [string]$RepoRoot = '',
        [string]$Range = '',
        [string]$Base = '',
        [string]$Head = 'HEAD',
        [switch]$Staged,
        [string]$RefsFile = '',
        [switch]$RefsFromStdin,
        [string]$AllowlistPath = '',
        [string]$OverrideReason = '',
        [string[]]$PrivateName = @()
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $top = Invoke-PushGit -RepoRoot '.' -Arguments @('rev-parse', '--show-toplevel')
        if ($top.ExitCode -ne 0 -or @($top.Lines).Count -eq 0) { throw 'not inside a git repository' }
        $RepoRoot = [string]$top.Lines[0]
    }
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) { throw ("repo root not found: {0}" -f $RepoRoot) }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

    $inside = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--is-inside-work-tree')
    if ($inside.ExitCode -ne 0 -or @($inside.Lines).Count -eq 0 -or $inside.Lines[0].Trim() -ne 'true') {
        throw ("not a git work tree: {0}" -f $RepoRoot)
    }

    $hasRange = -not [string]::IsNullOrWhiteSpace($Range)
    $hasBase = -not [string]::IsNullOrWhiteSpace($Base)
    $hasRefs = (-not [string]::IsNullOrWhiteSpace($RefsFile)) -or [bool]$RefsFromStdin
    $modeCount = 0
    if ($Staged) { $modeCount++ }
    if ($hasRange) { $modeCount++ }
    if ($hasBase) { $modeCount++ }
    if ($hasRefs) { $modeCount++ }
    if ($modeCount -eq 0) { throw 'no scan mode selected: use -Staged, -Range, -Base/-Head, or -RefsFile/-RefsFromStdin' }
    if ($modeCount -gt 1) { throw 'select exactly one scan mode' }

    # Allowlist: explicit path must exist (fail closed); default path is optional.
    $explicitAllowlist = -not [string]::IsNullOrWhiteSpace($AllowlistPath)
    if (-not $explicitAllowlist) { $AllowlistPath = Join-Path $RepoRoot 'tools/push-pii-scrub-allowlist.json' }
    $allowlist = [pscustomobject]@{ Allow = @(); PrivateNames = @(); Path = $AllowlistPath; Loaded = $false }
    if ($explicitAllowlist -or (Test-Path -LiteralPath $AllowlistPath -PathType Leaf)) {
        $allowlist = Read-PushScanAllowlist -Path $AllowlistPath
    }

    $privateNames = @()
    foreach ($pn in @($allowlist.PrivateNames)) { $privateNames += $pn }
    foreach ($pn in @($PrivateName)) { $privateNames += $pn }
    $privateNames = @($privateNames | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    $rules = @(Get-PushScanRules -PrivateName $privateNames)

    $mode = ''
    $diffEntries = @()
    $commitList = @()
    $commitMessageScans = @()

    if ($Staged) {
        $mode = 'staged'
        $diffEntries = @(Get-PushDiffEntriesForArgs -RepoRoot $RepoRoot -DiffArgs @('diff', '--cached', '--unified=0', '--no-color', '--no-ext-diff', '--find-renames'))
    }
    elseif ($hasRange) {
        $mode = 'range'
        $rng = $Range.Trim()
        $revArgs = $null
        if ($rng.Contains('...')) {
            $idx = $rng.IndexOf('...')
            $left = $rng.Substring(0, $idx)
            $right = $rng.Substring($idx + 3)
            $mb = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('merge-base', $left, $right)
            if ($mb.ExitCode -ne 0 -or @($mb.Lines).Count -eq 0) { throw ("cannot resolve merge-base for range: {0}" -f $rng) }
            $revArgs = @(($mb.Lines[0].Trim() + '..' + $right))
        }
        elseif ($rng.Contains('..')) {
            $revArgs = @($rng)
        }
        else {
            $revArgs = @($rng, '--not', '--remotes')
            $tmp = Invoke-PushGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + $revArgs)
            if ($tmp.ExitCode -ne 0) { $revArgs = @($rng) }
        }
        $commitList = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs $revArgs)
    }
    elseif ($hasBase) {
        $mode = 'base-head'
        if ($Base.Trim() -match '^0+$') {
            $tmpArgs = @($Head, '--not', '--remotes')
            $tmp = Invoke-PushGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + $tmpArgs)
            if ($tmp.ExitCode -ne 0) { $tmpArgs = @($Head) }
            $commitList = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs $tmpArgs)
        }
        else {
            $commitList = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs @(($Base + '..' + $Head)))
        }
    }
    else {
        $mode = 'refs'
        $refText = ''
        if ($RefsFile) {
            if (-not (Test-Path -LiteralPath $RefsFile -PathType Leaf)) { throw ("refs file not found: {0}" -f $RefsFile) }
            $refText = [System.IO.File]::ReadAllText($RefsFile)
        }
        else {
            $refText = [Console]::In.ReadToEnd()
        }
        $refs = @(Get-PushRefsFromText -Text $refText)
        $seen = @{}
        foreach ($ref in $refs) {
            if ([string]$ref.LocalSha -match '^0+$') { continue }
            $list = @()
            if ([string]::IsNullOrWhiteSpace($ref.RemoteSha) -or ([string]$ref.RemoteSha -match '^0+$')) {
                $tmpArgs = @($ref.LocalSha, '--not', '--remotes')
                $tmp = Invoke-PushGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + $tmpArgs)
                if ($tmp.ExitCode -ne 0) { $tmpArgs = @($ref.LocalSha) }
                $list = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs $tmpArgs)
            }
            else {
                $exists = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('cat-file', '-e', ($ref.RemoteSha + '^{commit}'))
                if ($exists.ExitCode -eq 0) {
                    $list = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs @(($ref.RemoteSha + '..' + $ref.LocalSha)))
                }
                else {
                    $tmpArgs = @($ref.LocalSha, '--not', '--remotes')
                    $tmp = Invoke-PushGit -RepoRoot $RepoRoot -Arguments (@('rev-list') + $tmpArgs)
                    if ($tmp.ExitCode -ne 0) { $tmpArgs = @($ref.LocalSha) }
                    $list = @(Get-PushCommitList -RepoRoot $RepoRoot -RevArgs $tmpArgs)
                }
            }
            foreach ($sha in $list) { if (-not $seen.ContainsKey($sha)) { $seen[$sha] = $true; $commitList += $sha } }
        }
    }

    $scannedLines = 0
    $scannedMessageLines = 0
    $allFindings = New-Object System.Collections.ArrayList
    $seenFinding = @{}

    $scanLine = {
        param([string]$Path, [int]$Line, [string]$Text)
        foreach ($f in @(Test-PushScanText -Text $Text -SourcePath $Path -Rules $rules)) {
            $key = ('{0}|{1}|{2}' -f $Path, $Line, $f.Rule)
            if ($seenFinding.ContainsKey($key)) { continue }
            $seenFinding[$key] = $true
            $null = $allFindings.Add([pscustomobject]@{
                Rule = $f.Rule; Category = $f.Category; Path = $Path; Line = $Line
                Match = $f.Match; LineText = $Text
            })
        }
    }

    foreach ($entry in @($diffEntries)) {
        $scannedLines++
        & $scanLine $entry.Path ([int]$entry.Line) ([string]$entry.Text)
    }

    foreach ($sha in @($commitList)) {
        $shortSha = ([string]$sha).Substring(0, [Math]::Min(12, ([string]$sha).Length))
        $msg = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('log', '-1', '--format=%B', $sha)
        if ($msg.ExitCode -ne 0) { throw ("git log failed for commit {0}" -f $sha) }
        $msgText = (@($msg.Lines) -join "`n").TrimEnd()
        if ($msgText.Length -gt 0) {
            $msgLines = @($msgText -split "`r?`n")
            $scannedMessageLines += $msgLines.Count
            for ($li = 0; $li -lt $msgLines.Count; $li++) {
                & $scanLine ('commit:' + $shortSha) ($li + 1) ([string]$msgLines[$li])
            }
        }
        $parent = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', ($sha + '^1'))
        $entries = @()
        if ($parent.ExitCode -eq 0 -and @($parent.Lines).Count -gt 0) {
            $p = $parent.Lines[0].Trim()
            $entries = @(Get-PushDiffEntriesForArgs -RepoRoot $RepoRoot -DiffArgs @('diff', '--unified=0', '--no-color', '--no-ext-diff', '--find-renames', $p, $sha))
        }
        else {
            $dt = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('-c', 'core.quotepath=false', 'diff-tree', '--root', '--no-commit-id', '-p', '--unified=0', '--no-color', '--no-ext-diff', $sha)
            if ($dt.ExitCode -ne 0) { throw ("git diff-tree failed for root commit {0}" -f $sha) }
            $entries = @(Get-PushDiffEntries -Lines $dt.Lines)
        }
        foreach ($entry in @($entries)) {
            $scannedLines++
            & $scanLine $entry.Path ([int]$entry.Line) ([string]$entry.Text)
        }
    }

    $annotated = @()
    foreach ($f in @($allFindings)) {
        $entry = Test-PushFindingAllowed -Finding $f -Allowlist $allowlist
        $allowed = ($null -ne $entry)
        $reason = ''
        if ($allowed) { $reason = [string]$entry.Reason }
        $annotated += [pscustomobject]@{
            Rule = $f.Rule; Category = $f.Category; Path = $f.Path; Line = $f.Line
            Allowed = $allowed; Reason = $reason
        }
    }
    $unallowlisted = @($annotated | Where-Object { -not $_.Allowed })
    $allowedCount = @($annotated | Where-Object { $_.Allowed }).Count

    $overrideApplied = $false
    $overrideLog = ''
    if ($unallowlisted.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($OverrideReason) -and $OverrideReason.Trim().Length -ge 8) {
        $gd = Invoke-PushGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--absolute-git-dir')
        if ($gd.ExitCode -ne 0 -or @($gd.Lines).Count -eq 0) { throw 'cannot resolve git dir for override record' }
        $gitDir = ([string]$gd.Lines[0]).Trim()
        $overrideLog = Join-Path $gitDir 'push-pii-scrub-override.log'
        $reasonLine = ($OverrideReason -replace '[\r\n]+', ' ').Trim()
        $stamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $summaryParts = @()
        foreach ($u in @($unallowlisted | Select-Object -First 50)) {
            $summaryParts += ('{0}:{1}:{2}' -f $u.Rule, $u.Path, $u.Line)
        }
        $record = ('{0} | reason={1} | findings={2} | {3}' -f $stamp, $reasonLine, $unallowlisted.Count, ($summaryParts -join ','))
        try { Add-Content -LiteralPath $overrideLog -Value $record -Encoding UTF8 }
        catch { throw ("override failed to record: {0}" -f $_.Exception.Message) }
        $overrideApplied = $true
    }

    $exitCode = 0
    if ($unallowlisted.Count -gt 0 -and -not $overrideApplied) { $exitCode = 1 }

    return [pscustomobject]@{
        Ok = ($exitCode -eq 0)
        ExitCode = $exitCode
        Mode = $mode
        RepoRoot = $RepoRoot
        AllowlistPath = $AllowlistPath
        Findings = @($annotated)
        FindingCount = $unallowlisted.Count
        AllowedCount = $allowedCount
        ScannedLines = $scannedLines
        ScannedMessageLines = $scannedMessageLines
        OverrideApplied = $overrideApplied
        OverrideLog = $overrideLog
    }
}

function Format-PushScanReport {
    param([object]$Result)
    $lines = @()
    if ($Result.OverrideApplied) {
        $lines += ('push-pii-scrub-scan: OVERRIDE ({0} finding(s) suppressed; reason recorded in {1})' -f $Result.FindingCount, $Result.OverrideLog)
    }
    elseif ($Result.Ok) {
        $lines += ('push-pii-scrub-scan: PASS ({0} added line(s), {1} commit message line(s) scanned, {2} finding(s), {3} allowlisted)' -f $Result.ScannedLines, $Result.ScannedMessageLines, $Result.FindingCount, $Result.AllowedCount)
    }
    else {
        $lines += ('push-pii-scrub-scan: FAIL ({0} finding(s), {1} allowlisted; {2} added line(s), {3} commit message line(s) scanned)' -f $Result.FindingCount, $Result.AllowedCount, $Result.ScannedLines, $Result.ScannedMessageLines)
    }
    foreach ($f in @($Result.Findings)) {
        if (-not $f.Allowed) {
            $lines += ('  {0}:{1} [{2}] ({3}) - matched value redacted' -f $f.Path, $f.Line, $f.Rule, $f.Category)
        }
    }
    if (-not $Result.Ok) {
        $lines += '  Fix: remove or replace the value, or add a reasoned entry to tools/push-pii-scrub-allowlist.json.'
        $lines += '  Override (recorded): set PUSH_PII_SCRUB_OVERRIDE=<reason (8+ chars)> for one push.'
    }
    return @($lines)
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Invoke-PushPiiScrubScan -RepoRoot $RepoRoot -Range $Range -Base $Base -Head $Head -Staged:$Staged `
            -RefsFile $RefsFile -RefsFromStdin:$RefsFromStdin -AllowlistPath $AllowlistPath `
            -OverrideReason $OverrideReason -PrivateName $PrivateName
        if ($Json) {
            $jsonFindings = @()
            foreach ($f in @($result.Findings)) {
                $jsonFindings += [pscustomobject]@{
                    rule = $f.Rule; category = $f.Category; path = $f.Path; line = $f.Line
                    allowlisted = $f.Allowed; reason = $f.Reason
                }
            }
            $out = [pscustomobject]@{
                ok = $result.Ok
                exit_code = $result.ExitCode
                mode = $result.Mode
                finding_count = $result.FindingCount
                allowed_count = $result.AllowedCount
                scanned_lines = $result.ScannedLines
                scanned_message_lines = $result.ScannedMessageLines
                override_applied = $result.OverrideApplied
                override_log = $result.OverrideLog
                findings = @($jsonFindings)
            }
            Write-Output ($out | ConvertTo-Json -Depth 6)
        }
        else {
            foreach ($l in (Format-PushScanReport -Result $result)) { Write-Host $l }
        }
        exit $result.ExitCode
    }
    catch {
        if ($Json) {
            Write-Output ([pscustomobject]@{ ok = $false; exit_code = 2; error = $_.Exception.Message } | ConvertTo-Json -Depth 4)
        }
        else {
            Write-Host ('push-pii-scrub-scan: ERROR {0}' -f $_.Exception.Message)
        }
        exit 2
    }
}
