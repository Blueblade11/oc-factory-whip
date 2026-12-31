#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic min_tests test-count floor guard (T1009 / #980; T1035 / #1005).

.DESCRIPTION
    Blocks "fixing" a failing build by deleting or quarantining test suites,
    or by lowering the declared floor. Compares the executed (or discovered
    active) test count against a declared floor in tools/min-tests.json, and
    compares that floor against the base ref (default origin/main, override
    with -BaseRef). Fails closed when any required number or declaration
    cannot be read or parsed.

    Count sources (first available wins):
      -Count <int>            explicit executed test count
      -CountFile <path>       file containing an integer or a check.ps1 / suite
                              summary line (last matching line wins)
      (default)               count active suites via tools/check.ps1 -List,
                              minus entries quarantined in check.ps1
                              (see $script:QuarantinedSuites / #703 / T537)

    Quarantine parsing requires the single canonical
    `$script:QuarantinedSuites = @(...)` declaration of string literals; any
    missing, reformatted, or unparseable declaration fails closed.

    A below-floor count, or a floor decrease versus the base ref, requires a
    recorded justification file (JSON) with exactly one entry per dropped suite
    (or a `tools/min-tests.json` / `floor:<scope>` entry for a floor decrease),
    each carrying suite, non-empty reason and a resolvable issue (#NNN or
    issues/NNN). Entries are unique per suite and each suite must be a suite
    that actually dropped (quarantined now, or a *-tests.ps1 existing at the
    base ref and gone now); suite entries are capped at the drop count. An
    empty/whitespace -BaseRef falls back to origin/main (never skips the floor
    comparison). Issue refs are verified with gh when online, or via
    -IssueStatesFixture / -Offline; when verification is impossible the guard
    fails closed unless -AllowUnverifiedIssueRef is combined with
    -AllowUnverifiedIssueRefReason.

    Dot-source for the functions without running the CLI:
        . ./tools/min-tests-guard.ps1

    Exit codes: 0 = count meets floor (or drop / decrease is justified), 1 = FAIL / fail-closed.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$Config = '',
    [string]$Scope = '',
    [AllowNull()][object]$Count = $null,
    [string]$CountFile = '',
    [string]$JustificationFile = '',
    [string]$BaseRef = 'origin/main',
    [string]$IssueStatesFixture = '',
    [string]$Repo = '',
    [switch]$Offline,
    [switch]$AllowUnverifiedIssueRef,
    [string]$AllowUnverifiedIssueRefReason = '',
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
}
$Root = [System.IO.Path]::GetFullPath($Root)

function Get-MinTestsSuiteHost {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $cmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $winPs = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $winPs) { return $winPs }
    $cmd = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function Invoke-MinTestsExternal {
    param([string[]]$ExeArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $exe = $ExeArgs[0]
    $rest = @()
    if ($ExeArgs.Length -gt 1) { $rest = $ExeArgs[1..($ExeArgs.Length - 1)] }
    $prevEnc = [Console]::OutputEncoding
    try {
        # Native output is UTF-8; decode deterministically regardless of console codepage.
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $out = & $exe @rest 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    catch {
        throw "external command failed ($exe): $($_.Exception.Message)"
    }
    finally {
        [Console]::OutputEncoding = $prevEnc
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Code = $code; Out = $out }
}

function Get-MinTestsQuarantineEntries {
    param([string]$CheckScript)
    if (-not (Test-Path -LiteralPath $CheckScript -PathType Leaf)) {
        throw "check.ps1 not found for quarantine parsing: $CheckScript"
    }
    $text = [System.IO.File]::ReadAllText($CheckScript)

    # Fail closed on any bare/non-canonical quarantine variable or mutation.
    if ([regex]::IsMatch($text, '(?<![\w$])\$QuarantinedSuites\b')) {
        throw "cannot verify quarantine list in $CheckScript (unsupported bare `$QuarantinedSuites reference)"
    }
    $assignments = @([regex]::Matches($text, '(?<![\w$])\$script:QuarantinedSuites\s*(\+=|-=|=|\.[A-Za-z_]\w*\s*\()'))
    if ($assignments.Count -ne 1 -or $assignments[0].Groups[1].Value -ne '=') {
        throw "cannot verify quarantine list in $CheckScript (expected exactly one `$script:QuarantinedSuites = @(...) declaration; found $($assignments.Count) assignment/mutation(s))"
    }

    $start = $assignments[0].Index + $assignments[0].Length
    while ($start -lt $text.Length -and [char]::IsWhiteSpace($text[$start])) { $start++ }
    if ($start + 1 -ge $text.Length -or $text[$start] -ne '@' -or $text[$start + 1] -ne '(') {
        throw "cannot verify quarantine list in $CheckScript (declaration must be `$script:QuarantinedSuites = @(...))"
    }

    # Single quote/comment-aware pass: find the matching ')' then validate body.
    $depth = 0
    $end = -1
    $quote = [char]0
    for ($i = $start + 1; $i -lt $text.Length; $i++) {
        $ch = $text[$i]
        if ($quote -ne [char]0) {
            if ($quote -eq '"' -and $ch -eq '\' -and ($i + 1) -lt $text.Length) { $i++; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
            continue
        }
        if ($ch -eq '#' -and ($i -eq 0 -or $text[$i - 1] -eq "`n" -or $text[$i - 1] -eq "`r")) {
            while ($i -lt $text.Length -and $text[$i] -ne "`n") { $i++ }
            continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; continue }
        if ($ch -eq '(') { $depth++; continue }
        if ($ch -eq ')') {
            $depth--
            if ($depth -eq 0) { $end = $i; break }
        }
    }
    if ($end -lt 0 -or $quote -ne [char]0) {
        throw "unterminated quarantine declaration in $CheckScript"
    }

    $body = $text.Substring($start + 2, $end - ($start + 2))
    $entries = New-Object 'System.Collections.Generic.List[string]'
    $sb = New-Object System.Text.StringBuilder
    $quote = [char]0
    for ($i = 0; $i -lt $body.Length; $i++) {
        $ch = $body[$i]
        if ($quote -ne [char]0) {
            if ($quote -eq '"' -and $ch -eq '\' -and ($i + 1) -lt $body.Length) {
                [void]$sb.Append($body[$i + 1]); $i++; continue
            }
            if ($ch -eq $quote) {
                $val = $sb.ToString()
                if ([string]::IsNullOrWhiteSpace($val)) { throw "empty quarantine entry in $CheckScript" }
                $entries.Add($val)
                [void]$sb.Clear()
                $quote = [char]0
            }
            else { [void]$sb.Append($ch) }
            continue
        }
        if ($ch -eq '#' -and ($i -eq 0 -or $body[$i - 1] -eq "`n" -or $body[$i - 1] -eq "`r")) {
            while ($i -lt $body.Length -and $body[$i] -ne "`n") { $i++ }
            continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; continue }
        if ($ch -eq ',' -or [char]::IsWhiteSpace($ch)) { continue }
        throw "unparseable quarantine declaration in $CheckScript (unexpected character '$ch')"
    }
    if ($quote -ne [char]0) { throw "unterminated quarantine string in $CheckScript" }
    return @($entries.ToArray())
}

function Get-MinTestsQuarantinedCount {
    param([string]$CheckScript)
    $entries = @(Get-MinTestsQuarantineEntries -CheckScript $CheckScript)
    return $entries.Count
}

function Get-MinTestsCount {
    param(
        [string]$Root,
        [object]$Count,
        [string]$CountFile
    )

    if ($null -ne $Count) {
        if ($Count -is [int] -or $Count -is [long]) {
            if ([int]$Count -lt 0) { throw 'executed test count is negative' }
            return [int]$Count
        }
        if ($Count -is [string]) {
            $parsed = 0
            if (-not [int]::TryParse($Count.Trim(), [ref]$parsed) -or $parsed -lt 0) {
                throw 'executed test count is not a non-negative integer'
            }
            return $parsed
        }
        throw 'executed test count is not an integer'
    }

    if (-not [string]::IsNullOrWhiteSpace($CountFile)) {
        if (-not (Test-Path -LiteralPath $CountFile -PathType Leaf)) {
            throw "count file not found: $CountFile"
        }
        $lines = @(Get-Content -LiteralPath $CountFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $num = -1
        foreach ($line in $lines) {
            if ($line -match '^\s*(\d+)\s*$') { $num = [int]$Matches[1] }
            elseif ($line -match 'check:\s*(\d+)\s+suite\(s\)\s+selected') { $num = [int]$Matches[1] }
            elseif ($line -match 'PASS=(\d+)\s+FAIL=') { $num = [int]$Matches[1] }
            elseif ($line -match '(\d+)\s+passed,\s+\d+\s+failed') { $num = [int]$Matches[1] }
        }
        if ($num -lt 0) { throw "no parseable test count in $CountFile" }
        return $num
    }

    # Auto-discovery: same suite list as tools/check.ps1 -List, minus quarantine.
    $check = Join-Path $Root 'tools/check.ps1'
    if (-not (Test-Path -LiteralPath $check -PathType Leaf)) {
        throw "check.ps1 not found for suite discovery: $check"
    }
    $hostExe = Get-MinTestsSuiteHost
    if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'no PowerShell host for suite discovery' }
    $discovery = Invoke-MinTestsExternal -ExeArgs @($hostExe, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $check, '-List')
    $out = $discovery.Out
    $code = $discovery.Code
    if ($code -ne 0) { throw "check.ps1 -List failed (exit $code)" }
    $m = [regex]::Match($out, 'check:\s*(\d+)\s+suite\(s\)\s+selected')
    if (-not $m.Success) { throw 'no suite count in check.ps1 -List output' }
    $discovered = [int]$m.Groups[1].Value
    $quarantined = Get-MinTestsQuarantinedCount -CheckScript $check
    $active = $discovered - $quarantined
    if ($active -lt 0) { $active = 0 }
    return $active
}

function Get-MinTestsFloor {
    param(
        [string]$ConfigPath,
        [string]$Scope
    )
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "floor config not found: $ConfigPath"
    }
    $cfg = (Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8) | ConvertFrom-Json
    $floorObj = $null
    if ([string]::IsNullOrWhiteSpace($Scope)) {
        $floorObj = $cfg.floor
    }
    else {
        if ($null -ne $cfg.scopes -and $cfg.scopes.PSObject.Properties[$Scope]) {
            $floorObj = $cfg.scopes.$Scope
        }
        else { throw "no declared floor for scope '$Scope'" }
    }
    if ($null -eq $floorObj) { throw 'declared floor is missing' }
    $floor = 0
    if (-not [int]::TryParse([string]$floorObj, [ref]$floor) -or $floor -lt 1) {
        throw "declared floor is invalid: $floorObj"
    }
    return [pscustomobject]@{ Floor = $floor; Config = $cfg }
}

function Get-MinTestsRelativePath {
    param([string]$Base, [string]$Path)
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $b = [System.IO.Path]::GetFullPath($Base).TrimEnd($sep, [System.IO.Path]::AltDirectorySeparatorChar)
    $p = [System.IO.Path]::GetFullPath($Path)
    if ($p.StartsWith($b + $sep, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $p.Substring($b.Length + 1).Replace('\', '/')
    }
    return ''
}

function Get-MinTestsBaseFloor {
    param(
        [string]$Root,
        [string]$BaseRef,
        [string]$ConfigRel,
        [string]$Scope
    )
    if ([string]::IsNullOrWhiteSpace($BaseRef)) { throw 'base ref is empty' }
    $rev = Invoke-MinTestsExternal -ExeArgs @('git', '-C', $Root, 'rev-parse', '--verify', "$BaseRef^{commit}")
    if ($rev.Code -ne 0) { throw "base ref '$BaseRef' does not resolve in $Root" }
    $spec = "${BaseRef}:$ConfigRel"
    $r = Invoke-MinTestsExternal -ExeArgs @('git', '-C', $Root, 'show', $spec)
    if ($r.Code -ne 0) {
        # Bootstrap case: the floor guard config did not exist in the base ref.
        if ($r.Out -match 'does not exist|exists on disk, but not in|not in the repository') { return $null }
        throw "failed to read base floor from $spec : $($r.Out.Trim())"
    }
    $baseRaw = $r.Out.TrimStart([char]0xFEFF)
    try { $baseCfg = $baseRaw | ConvertFrom-Json }
    catch { throw "invalid base floor config in $spec : $($baseRaw.Trim())" }
    $floorObj = $null
    if ([string]::IsNullOrWhiteSpace($Scope)) {
        $floorObj = $baseCfg.floor
    }
    elseif ($null -ne $baseCfg.scopes -and $baseCfg.scopes.PSObject.Properties[$Scope]) {
        $floorObj = $baseCfg.scopes.$Scope
    }
    else { return $null }
    if ($null -eq $floorObj) { return $null }
    $floor = 0
    if (-not [int]::TryParse([string]$floorObj, [ref]$floor) -or $floor -lt 1) {
        throw "invalid base declared floor in $spec : $floorObj"
    }
    return $floor
}

function ConvertTo-MinTestsSuiteKey {
    param([string]$Suite)
    $s = $Suite.Trim().Replace('\', '/')
    while ($s.StartsWith('./')) { $s = $s.Substring(2) }
    return $s.ToLowerInvariant()
}

function Get-MinTestsDroppedSuites {
    param([string]$Root, [string]$BaseRef)
    $keys = New-Object 'System.Collections.Generic.HashSet[string]'
    $check = Join-Path $Root 'tools/check.ps1'
    if (Test-Path -LiteralPath $check -PathType Leaf) {
        foreach ($q in @(Get-MinTestsQuarantineEntries -CheckScript $check)) {
            [void]$keys.Add((ConvertTo-MinTestsSuiteKey -Suite $q))
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($BaseRef)) {
        $rev = Invoke-MinTestsExternal -ExeArgs @('git', '-C', $Root, 'rev-parse', '--verify', "$BaseRef^{commit}")
        if ($rev.Code -ne 0) { throw "base ref '$BaseRef' does not resolve in $Root" }
        $tree = Invoke-MinTestsExternal -ExeArgs @('git', '-C', $Root, 'ls-tree', '-r', '--name-only', $BaseRef)
        if ($tree.Code -ne 0) { throw "failed to list base ref tree '$BaseRef': $($tree.Out.Trim())" }
        foreach ($line in ($tree.Out -split "`r?`n")) {
            $p = $line.Trim()
            if ($p -notmatch '(?i)-tests\.ps1$') { continue }
            $full = Join-Path $Root ($p.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                [void]$keys.Add((ConvertTo-MinTestsSuiteKey -Suite $p))
            }
        }
    }
    return [pscustomobject]@{ Keys = $keys }
}

function Get-MinTestsRepo {
    param([string]$Root, [string]$Repo, $Config)
    if (-not [string]::IsNullOrWhiteSpace($Repo)) { return $Repo }
    if ($null -ne $Config -and $null -ne $Config.PSObject.Properties['repo'] -and -not [string]::IsNullOrWhiteSpace([string]$Config.repo)) {
        return [string]$Config.repo
    }
    $r = Invoke-MinTestsExternal -ExeArgs @('git', '-C', $Root, 'config', '--get', 'remote.origin.url')
    if ($r.Code -eq 0 -and $r.Out -match 'github\.com[:/]([^/]+)/([^/\s]+?)(?:\.git)?\s*$') {
        return "$($Matches[1])/$($Matches[2])"
    }
    return ''
}

function Test-MinTestsIssueInFixture {
    param([string]$Path, [int]$Number)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "issue states fixture not found: $Path"
    }
    try { $fx = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) | ConvertFrom-Json }
    catch { throw "invalid issue states fixture: $Path" }
    if ($null -eq $fx) { throw "empty issue states fixture: $Path" }
    $key = [string]$Number
    $state = $null
    if ($null -ne $fx.PSObject.Properties[$key]) {
        $state = [string]$fx.$key
    }
    elseif ($null -ne $fx.PSObject.Properties['issues']) {
        $issues = $fx.issues
        if ($issues -is [System.Array]) {
            foreach ($it in $issues) {
                if ([string]$it.number -eq $key) { $state = [string]$it.state; break }
            }
        }
        elseif ($null -ne $issues -and $null -ne $issues.PSObject.Properties[$key]) {
            $val = $issues.$key
            $state = if ($val -is [string]) { $val } else { [string]$val.state }
        }
    }
    if ([string]::IsNullOrWhiteSpace($state)) { return $false }
    return ($state.Trim() -imatch '^(OPEN|CLOSED)$')
}

function Test-MinTestsIssueRef {
    param(
        [string]$Issue,
        [string]$FixturePath,
        [string]$Repo,
        [bool]$Offline
    )
    $matches2 = @([regex]::Matches([string]$Issue, '(?i)(?:#|issues/)(\d+)'))
    if ($matches2.Count -ne 1) { return $false }
    $num = [int]$matches2[0].Groups[1].Value
    if (-not [string]::IsNullOrWhiteSpace($FixturePath)) {
        return Test-MinTestsIssueInFixture -Path $FixturePath -Number $num
    }
    if ($Offline -or [string]::IsNullOrWhiteSpace($Repo)) { return $false }
    try {
        $r = Invoke-MinTestsExternal -ExeArgs @('gh', 'issue', 'view', [string]$num, '--repo', $Repo, '--json', 'number,state')
    }
    catch { return $false }
    if ($r.Code -ne 0) { return $false }
    try { $issueObj = ($r.Out.TrimStart([char]0xFEFF)) | ConvertFrom-Json }
    catch { return $false }
    if ($null -eq $issueObj -or [int]$issueObj.number -ne $num) { return $false }
    return ([string]$issueObj.state -imatch '^(OPEN|CLOSED)$')
}

function Test-MinTestsJustification {
    param(
        [string]$Path,
        [int]$Drop,
        [bool]$FloorLowered,
        [string]$Scope,
        [string]$FixturePath,
        [string]$Repo,
        [bool]$Offline,
        [bool]$AllowUnverifiedIssueRef,
        [string]$Root,
        [string]$BaseRef
    )
    $invalid = [pscustomobject]@{ Valid = $false; Unverified = $false; Detail = '' }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $invalid.Detail = 'justification file not found'
        return $invalid
    }
    try { $j = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) | ConvertFrom-Json }
    catch { $invalid.Detail = 'justification file is not valid JSON'; return $invalid }
    if ($null -eq $j -or $null -eq $j.PSObject.Properties['entries']) {
        $invalid.Detail = 'justification entries missing'
        return $invalid
    }
    $entries = @($j.entries)
    if ($entries.Count -eq 0) { $invalid.Detail = 'justification entries empty'; return $invalid }

    $sentinel = if ([string]::IsNullOrWhiteSpace($Scope)) { 'tools/min-tests.json' } else { "floor:$Scope" }
    $seenSuites = New-Object 'System.Collections.Generic.HashSet[string]'
    $suiteEntries = 0
    $hasFloorEntry = $false
    $unverified = $false

    # Validate entry shape and suite uniqueness before touching git/check.ps1.
    $parsedEntries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($e in $entries) {
        $suite = [string]$e.suite
        $reason = [string]$e.reason
        if ([string]::IsNullOrWhiteSpace($suite) -or [string]::IsNullOrWhiteSpace($reason)) {
            $invalid.Detail = 'justification entry missing suite or non-empty reason'
            return $invalid
        }
        $isFloorEntry = ($suite.Trim() -eq $sentinel)
        $suiteKey = if ($isFloorEntry) { "`0sentinel:" + $sentinel.ToLowerInvariant() } else { ConvertTo-MinTestsSuiteKey -Suite $suite }
        if (-not $seenSuites.Add($suiteKey)) {
            $invalid.Detail = "duplicate justification entry for suite: $suite"
            return $invalid
        }
        if ($isFloorEntry) { $hasFloorEntry = $true }
        else { $suiteEntries++ }
        $parsedEntries.Add([pscustomobject]@{ Suite = $suite; Reason = $reason; Issue = [string]$e.issue; IsFloor = $isFloorEntry; Key = $suiteKey })
    }

    # Bind non-sentinel suite entries to suites that actually dropped
    # (quarantined now, or present as a *-tests.ps1 at the base ref and gone now).
    if ($suiteEntries -gt 0) {
        $dropped = Get-MinTestsDroppedSuites -Root $Root -BaseRef $BaseRef
        foreach ($pe in $parsedEntries) {
            if ($pe.IsFloor) { continue }
            if (-not $dropped.Keys.Contains($pe.Key)) {
                $invalid.Detail = "justification entry suite is not a dropped suite: $($pe.Suite)"
                return $invalid
            }
        }
    }

    foreach ($pe in $parsedEntries) {
        $verified = Test-MinTestsIssueRef -Issue $pe.Issue -FixturePath $FixturePath -Repo $Repo -Offline $Offline
        if (-not $verified) {
            if (-not $AllowUnverifiedIssueRef) {
                $invalid.Detail = "unverifiable issue reference in justification entry '$($pe.Suite)': $($pe.Issue)"
                return $invalid
            }
            $unverified = $true
        }
    }
    if ($FloorLowered -and -not $hasFloorEntry) {
        $invalid.Detail = "floor decrease requires a justification entry with suite '$sentinel'"
        return $invalid
    }
    if ($Drop -gt 0 -and $suiteEntries -lt $Drop) {
        $invalid.Detail = "at least $Drop suite justification entries required (found $suiteEntries)"
        return $invalid
    }
    if ($Drop -gt 0 -and $suiteEntries -gt $Drop) {
        $invalid.Detail = "more suite justification entries ($suiteEntries) than dropped suites ($Drop)"
        return $invalid
    }
    if ($Drop -le 0 -and $suiteEntries -gt 0) {
        $invalid.Detail = "suite justification entries present but no suites were dropped"
        return $invalid
    }
    return [pscustomobject]@{ Valid = $true; Unverified = $unverified; Detail = '' }
}

function Invoke-MinTestsGuard {
    param(
        [string]$Root,
        [string]$Config,
        [string]$Scope,
        [object]$Count,
        [string]$CountFile,
        [string]$JustificationFile,
        [string]$BaseRef,
        [string]$IssueStatesFixture,
        [string]$Repo,
        [bool]$Offline,
        [bool]$AllowUnverifiedIssueRef,
        [string]$AllowUnverifiedIssueRefReason
    )

    if ($AllowUnverifiedIssueRef -and [string]::IsNullOrWhiteSpace($AllowUnverifiedIssueRefReason)) {
        throw '-AllowUnverifiedIssueRef requires a documented -AllowUnverifiedIssueRefReason'
    }
    $configPath = $Config
    if ([string]::IsNullOrWhiteSpace($configPath)) {
        $configPath = Join-Path $Root 'tools/min-tests.json'
    }
    $declared = Get-MinTestsFloor -ConfigPath $configPath -Scope $Scope
    $floor = [int]$declared.Floor
    $count = [int](Get-MinTestsCount -Root $Root -Count $Count -CountFile $CountFile)
    $drop = $floor - $count

    # An empty/whitespace -BaseRef falls back to the default base so the floor
    # comparison can never be skipped with a blank argument (P3/P3b).
    $effectiveBaseRef = $BaseRef
    if ([string]::IsNullOrWhiteSpace($effectiveBaseRef)) { $effectiveBaseRef = 'origin/main' }

    $baseFloor = $null
    $relConfig = Get-MinTestsRelativePath -Base $Root -Path $configPath
    if (-not [string]::IsNullOrWhiteSpace($relConfig)) {
        $baseFloor = Get-MinTestsBaseFloor -Root $Root -BaseRef $effectiveBaseRef -ConfigRel $relConfig -Scope $Scope
    }
    $floorLowered = ($null -ne $baseFloor -and $floor -lt $baseFloor)

    $justPath = $JustificationFile
    if ([string]::IsNullOrWhiteSpace($justPath) -and $null -ne $declared.Config.PSObject.Properties['justification_file']) {
        $cfgJust = $declared.Config.justification_file
        if ($null -ne $cfgJust -and -not [string]::IsNullOrWhiteSpace([string]$cfgJust)) {
            $justPath = [string]$cfgJust
            if (-not [System.IO.Path]::IsPathRooted($justPath)) { $justPath = Join-Path $Root $justPath }
        }
    }
    $justResult = [pscustomobject]@{ Valid = $false; Unverified = $false; Detail = '' }
    if ($drop -gt 0 -or $floorLowered) {
        $repoName = Get-MinTestsRepo -Root $Root -Repo $Repo -Config $declared.Config
        $justResult = Test-MinTestsJustification -Path $justPath -Drop ([Math]::Max(0, $drop)) `
            -FloorLowered $floorLowered -Scope $Scope -FixturePath $IssueStatesFixture `
            -Repo $repoName -Offline $Offline -AllowUnverifiedIssueRef $AllowUnverifiedIssueRef `
            -Root $Root -BaseRef $effectiveBaseRef
    }
    $pass = (($drop -le 0) -and (-not $floorLowered)) -or $justResult.Valid
    $reason = if ($pass) {
        if ($drop -le 0 -and -not $floorLowered) { 'count meets declared floor' }
        elseif ($floorLowered) { 'floor decrease justified' }
        else { 'below-floor drop justified' }
    }
    else {
        if ($floorLowered -and $drop -gt 0) {
            'floor decreased and test count below declared floor without complete recorded justification'
        }
        elseif ($floorLowered) {
            "floor decreased below base ref without recorded justification: $($justResult.Detail)"
        }
        else { 'test count below declared floor without recorded justification' }
    }
    return [pscustomobject]@{
        verdict                       = if ($pass) { 'PASS' } else { 'FAIL' }
        count                         = $count
        floor                         = $floor
        base_floor                    = $baseFloor
        base_ref                      = if ([string]::IsNullOrWhiteSpace($relConfig)) { '' } else { $effectiveBaseRef }
        drop                          = [Math]::Max(0, $drop)
        floor_lowered                 = [bool]$floorLowered
        scope                         = if ([string]::IsNullOrWhiteSpace($Scope)) { 'repo' } else { $Scope }
        justification                 = if ($justResult.Valid) { $justPath } else { '' }
        unverified_issue_ref          = [bool]$justResult.Unverified
        unverified_issue_ref_reason   = if ($justResult.Unverified) { $AllowUnverifiedIssueRefReason } else { '' }
        reason                        = $reason
    }
}

# CLI entry point: dot-source exposes functions for hermetic tests.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Invoke-MinTestsGuard -Root $Root -Config $Config -Scope $Scope `
            -Count $Count -CountFile $CountFile -JustificationFile $JustificationFile `
            -BaseRef $BaseRef -IssueStatesFixture $IssueStatesFixture -Repo $Repo `
            -Offline ([bool]$Offline) -AllowUnverifiedIssueRef ([bool]$AllowUnverifiedIssueRef) `
            -AllowUnverifiedIssueRefReason $AllowUnverifiedIssueRefReason
        if ($Json) {
            Write-Host ($result | ConvertTo-Json -Compress)
        }
        else {
            Write-Host ("min-tests-guard: {0} (count={1}, floor={2}, scope={3}) - {4}" -f `
                $result.verdict, $result.count, $result.floor, $result.scope, $result.reason)
        }
        if ($result.verdict -eq 'PASS') { exit 0 }
        exit 1
    }
    catch {
        $msg = $_.Exception.Message
        if ($Json) {
            [pscustomobject]@{
                verdict = 'FAIL'; count = $null; floor = $null; drop = $null
                base_floor = $null; base_ref = $BaseRef; floor_lowered = $false
                scope = $(if ([string]::IsNullOrWhiteSpace($Scope)) { 'repo' } else { $Scope })
                justification = ''; unverified_issue_ref = $false
                unverified_issue_ref_reason = ''; reason = $msg
            } | ConvertTo-Json -Compress | Write-Host
        }
        else {
            Write-Host "min-tests-guard: FAIL (fail-closed) - $msg"
        }
        exit 1
    }
}
