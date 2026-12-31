#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic decision-ID citation guard (T1133 / #1140).

.DESCRIPTION
    Fail-closed check that every decision-ID citation (D-NNN, 3-4 digits) in
    the scanned files resolves to a real decision definition in a canonical
    log. This exists so an unverified D-NNN can never again throttle or drive
    dispatch from a stale summary (a summary that cites a decision which does
    not exist).

    Which forms count as a DEFINITION (a known id):
      - a markdown heading: '## D-NNN -' / '## D-NNN:' / '## D-NNN ('
      - a plain definition line: 'D-NNN: ...' or '[date] D-NNN: ...'
        (older entries in .harness/DECISIONS.md use this form)
      - a compacted-index entry: '- D-NNN  Title'
    A markdown heading line is never itself reported as a citation.

    Canonical logs:
      - .harness/DECISIONS.md   (live, gitignored operational log; absent on CI)
      - docs/DECISIONS.md       (owner-facing pointer log; tracked)
      - <IndexDir>/**           (optional archived decision files, e.g. .harness/archive)
      - tools/decision-citation-baseline.json  (additive known_ids: production-only
        ids invisible to a tracked checkout, plus absent_ids exemptions)

    Explicit-absence mentions are NOT citations:
      - a line that states the ID is absent, e.g. "no D-249 entry exists",
        "D-249 does not exist", "D-249 is not defined", "D-249 was never
        recorded", "D-249 is absent" ... is exempt by default;
      - any line containing an ID listed in -AllowAbsentIds is exempt;
      - a candidate additionally matching -AbsencePattern (overrides default);
      - a baseline absent_ids entry is exempt but is NOT promoted to known.
    Test-fixture files (*-tests.ps1 / *-tests.py) are skipped by the walk.

    Exit codes: 0 = all citations resolve, 1 = at least one missing /
    unresolved citation, 2 = usage / IO error.

    Dot-source to reuse Test-DecisionCitations without running the CLI:
        . ./tools/decision-citation-guard.ps1
        Test-DecisionCitations -RepoRoot C:\repo
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string[]]$Paths = @(),
    [string[]]$IndexDir = @(),
    [string]$BaselinePath = '',
    [string]$AllowAbsentIds = '',
    [string]$AbsencePattern = '',
    [int]$MaxFindings = 50,
    [int]$MaxLineLength = 240,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Canonical decision logs (relative to the repo root). Both exist in the repo;
# the guard resolves a citation if EITHER log defines the heading (duplicate
# D-ids across the two logs are allowed - see docs/DECISIONS.md header).
$script:DecisionLogRelPaths = @(
    '.harness/DECISIONS.md',
    'docs/DECISIONS.md'
)

# Archive lives next to the live log (.harness/archive/DECISIONS-<year>.md).
# On a CI checkout .harness/DECISIONS.md is gitignored and ABSENT, so the only
# tracked, in-repo evidence of older D-ids is docs/DECISIONS.md. The shipped
# tools/decision-citation-baseline.json records the production-known ids that a
# tracked checkout cannot see (and the deliberate absent_ids exemptions). The
# baseline is ADDITIVE only: it can never make a genuinely unknown id resolve.
$script:DefaultBaselineRelPath = 'tools/decision-citation-baseline.json'

# Files/globs the guard never scans when walking a directory (operational,
# machine-local or generated content; the canonical logs themselves are still
# scanned so a heading-less body is not silently ignored).
$script:ExcludedDirNames = @('.git', 'node_modules', '.venv', 'venv', '__pycache__', 'vendor', 'logs')

# Test fixtures legitimately contain synthetic D-NNN ids (e.g. a fake heading
# dated 2025-01-05 in a context-budget compact test) that must never be required
# to resolve in a decision log. Files whose base name ends with '-tests.ps1' /
# '-tests.py' are therefore skipped by the directory walk. An explicit -Paths
# entry overrides this (you can always scan a fixture directly).
$script:FixtureFilePattern = '(?i)-tests\.(ps1|py)$'

# Extensions the guard reads when walking a directory. Deliberately broad for
# text sources where decision IDs get cited.
$script:ScannedExtensions = @(
    '.md', '.ps1', '.psm1', '.psd1', '.py', '.json', '.jsonl', '.yml', '.yaml', '.txt', '.cfg', '.ini'
)

# The default explicit-absence pattern: the ID is the subject of an absence
# statement ("no D-249 entry exists", "D-249 does not exist", ...). Matched
# against the sentence when the ID is a candidate but unresolved.
# NOTE: keep this in sync with the default sentence window below.
$script:DefaultAbsencePattern = '(?i)(?:\bno\b[^.;\n]{0,40}\bD-###\b|\bD-###\b[^.;\n]{0,40}\b(?:does\s+not\s+exist|do\s+not\s+exist|is\s+not\s+defined|is\s+undefined|is\s+absent|was\s+never\s+recorded|was\s+never\s+written|not\s+found|is\s+missing|missing)\b|\babsent\b[^.;\n]{0,40}\bD-###\b|\bnever\s+(?:recorded|defined|written)\b[^.;\n]{0,40}\bD-###\b)'

<#
.SYNOPSIS
    Parse known decision IDs (the NNN part, 3-4 digits) from canonical logs
    and optional archive dirs, plus an optional additive baseline file.
#>
function Get-DecisionIdSet {
    param(
        [string]$RepoRoot = '',
        [string[]]$IndexDir = @(),
        [string[]]$LogPaths = @(),
        [string]$BaselinePath = ''
    )
    $ids = New-Object 'System.Collections.Generic.HashSet[string]'
    $logs = @()
    if ($LogPaths.Count -gt 0) {
        $logs = @($LogPaths)
    }
    else {
        foreach ($rel in $script:DecisionLogRelPaths) {
            $logs += (Join-Path $RepoRoot ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar))
        }
    }
    $allLogs = @()
    foreach ($p in $logs) { if (Test-Path -LiteralPath $p -PathType Leaf) { $allLogs += $p } }

    foreach ($dir in @($IndexDir)) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        if (Test-Path -LiteralPath $dir -PathType Leaf) {
            $allLogs += $dir
        }
        else {
            $allLogs += @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.md' -ErrorAction SilentlyContinue |
                ForEach-Object { $_.FullName })
        }
    }

    foreach ($log in @($allLogs | Select-Object -Unique)) {
        $lines = @()
        try { $lines = @(Get-Content -LiteralPath $log -ErrorAction Stop) } catch { continue }
        foreach ($line in $lines) {
            # Canonical form is '## D-NNN -' / '## D-NNN:' / '## D-NNN ('. Real
            # production logs also define older entries as a plain line
            # 'D-NNN: ...' or '[date] D-NNN: ...' (and the live log's compacted
            # index lists '- D-NNN  Title'). All of these are definitions, not
            # citations, so all are accepted as known IDs.
            if ($line -match '^\s*#{2,}\s*D-(\d{3,4})\b') {
                [void]$ids.Add($Matches[1])
            }
            elseif ($line -match '^\s*(?:\[[^\]]+\]\s*)?D-(\d{3,4})\s*[:(\u2013\u2014-]') {
                [void]$ids.Add($Matches[1])
            }
            elseif ($line -match '^\s*[-*]\s+D-(\d{3,4})\b') {
                [void]$ids.Add($Matches[1])
            }
        }
    }

    # Additive baseline: production-known ids invisible to a tracked checkout.
    # A baseline can only ADD resolvable ids, never mask a genuine unknown.
    $baselineFile = $BaselinePath
    if ([string]::IsNullOrWhiteSpace($baselineFile)) {
        $candidate = Join-Path $RepoRoot ($script:DefaultBaselineRelPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $baselineFile = $candidate }
    }
    if (-not [string]::IsNullOrWhiteSpace($baselineFile) -and (Test-Path -LiteralPath $baselineFile -PathType Leaf)) {
        try {
            $raw = Get-Content -LiteralPath $baselineFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $entries = @()
            if ($raw -is [array]) { $entries = @($raw) }
            elseif ($raw.PSObject.Properties['known_ids']) { $entries = @($raw.known_ids) }
            elseif ($raw.PSObject.Properties['ids']) { $entries = @($raw.ids) }
            foreach ($e in $entries) {
                $s = ([string]$e).Trim()
                if ($s -match '(?i)^D-(\d{3,4})$') { [void]$ids.Add($Matches[1]) }
                elseif ($s -match '^(\d{3,4})$') { [void]$ids.Add($s) }
            }
        }
        catch { }
    }

    return ,$ids
}

<#
.SYNOPSIS
    Read the additive baseline's explicit-absence exemptions (ids that are
    deliberately documented as absent, e.g. a phantom citation recorded in a
    historical survey). Independent from the resolvable-id set so an exemption
    never silently becomes a "known" decision.
#>
function Get-BaselineAbsentIds {
    param(
        [string]$RepoRoot = '',
        [string]$BaselinePath = ''
    )
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    $baselineFile = $BaselinePath
    if ([string]::IsNullOrWhiteSpace($baselineFile) -and -not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $candidate = Join-Path $RepoRoot ($script:DefaultBaselineRelPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $baselineFile = $candidate }
    }
    if ([string]::IsNullOrWhiteSpace($baselineFile) -or -not (Test-Path -LiteralPath $baselineFile -PathType Leaf)) { return ,$set }
    try {
        $raw = Get-Content -LiteralPath $baselineFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($raw.PSObject.Properties['absent_ids']) {
            foreach ($e in @($raw.absent_ids)) {
                $s = ([string]$e).Trim()
                if ($s -match '(?i)^D-(\d{3,4})$') { [void]$set.Add($Matches[1]) }
                elseif ($s -match '^(\d{3,4})$') { [void]$set.Add($s) }
            }
        }
    }
    catch { }
    return ,$set
}

<#
.SYNOPSIS
    Normalize a -AllowAbsentIds value into a set of numeric ID strings.
    Accepts "D-249", "249", comma/space separated lists, or arrays.
#>
function ConvertTo-AbsentIdSet {
    param([string]$AllowAbsentIds = '')
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    if ([string]::IsNullOrWhiteSpace($AllowAbsentIds)) { return ,$set }
    foreach ($token in ($AllowAbsentIds -split '[,\s]+')) {
        $t = $token.Trim()
        if (-not $t) { continue }
        if ($t -match '(?i)^D-(\d{3,4})$') { [void]$set.Add($Matches[1]) }
        elseif ($t -match '^(\d{3,4})$') { [void]$set.Add($Matches[1]) }
    }
    return ,$set
}

<#
.SYNOPSIS
    Collapse an ID-window sentence to a single line bounded for output.
#>
function Get-SentenceWindow {
    param([string]$Line, [int]$Index, [int]$IdLength)
    $start = 0
    $end = $Line.Length
    # Walk back to a sentence boundary or line start.
    for ($i = $Index - 1; $i -ge 0; $i--) {
        $c = $Line[$i]
        if ($c -eq '.' -or $c -eq ';' -or $c -eq '!') { $start = $i + 1; break }
    }
    for ($i = $Index + $IdLength; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($c -eq '.' -or $c -eq ';' -or $c -eq '!') { $end = $i; break }
    }
    if ($end -le $start) { $start = 0; $end = $Line.Length }
    $window = $Line.Substring($start, [Math]::Min($end - $start, $Line.Length - $start)).Trim()
    if ($window.Length -gt 160) { $window = $window.Substring(0, 160) + '...' }
    return $window
}

<#
.SYNOPSIS
    Resolve a single candidate ID against the absence-pattern exemptions.
#>
function Test-IdExempt {
    param(
        [string]$Id,
        [string]$Sentence,
        [string]$AbsencePattern,
        [object]$AllowAbsentSet
    )
    if ($AllowAbsentSet -and $AllowAbsentSet.Contains($Id)) { return $true }
    if ([string]::IsNullOrWhiteSpace($AbsencePattern)) { return $false }
    # Substitute this ID into every ### placeholder and test the sentence.
    $rx = $AbsencePattern.Replace('###', $Id)
    try { return ($Sentence -match $rx) }
    catch { return $false }
}

<#
.SYNOPSIS
    Core check: scan -Paths (or the repo tree) for D-NNN citations and resolve
    them against the canonical decision logs.
#>
function Test-DecisionCitations {
    param(
        [string]$RepoRoot = '',
        [string[]]$Paths = @(),
        [string[]]$IndexDir = @(),
        [string]$BaselinePath = '',
        [string]$AllowAbsentIds = '',
        [string]$AbsencePattern = '',
        [int]$MaxFindings = 50,
        [int]$MaxLineLength = 240,
        [string[]]$LogPaths = @()
    )

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = (Get-Location).Path }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

    $known = Get-DecisionIdSet -RepoRoot $RepoRoot -IndexDir $IndexDir -LogPaths $LogPaths -BaselinePath $BaselinePath
    $allowAbsent = ConvertTo-AbsentIdSet -AllowAbsentIds $AllowAbsentIds
    $baselineAbsent = Get-BaselineAbsentIds -RepoRoot $RepoRoot -BaselinePath $BaselinePath
    foreach ($id in $baselineAbsent) { [void]$allowAbsent.Add($id) }
    $pattern = if ([string]::IsNullOrWhiteSpace($AbsencePattern)) { $script:DefaultAbsencePattern } else { $AbsencePattern }

    $scanFiles = @()
    if ($Paths.Count -gt 0) {
        foreach ($p in $Paths) {
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            $candidate = if ([System.IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $RepoRoot $p }
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $scanFiles += (Resolve-Path -LiteralPath $candidate).Path
            }
            elseif (Test-Path -LiteralPath $candidate -PathType Container) {
                $scanFiles += @(Get-ChildItem -LiteralPath $candidate -Recurse -File -ErrorAction SilentlyContinue |
                    Where-Object {
                        $script:ScannedExtensions -contains $_.Extension.ToLowerInvariant() -and
                        $script:ExcludedDirNames -notcontains $_.Directory.Name -and
                        $_.Name -notmatch $script:FixtureFilePattern
                    } |
                    ForEach-Object { $_.FullName })
            }
        }
    }
    else {
        $scanFiles += @(Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object {
                $script:ScannedExtensions -contains $_.Extension.ToLowerInvariant() -and
                $_.Name -notmatch $script:FixtureFilePattern -and
                ($_.DirectoryName.Split([System.IO.Path]::DirectorySeparatorChar) | Where-Object { $script:ExcludedDirNames -contains $_ }).Count -eq 0
            } |
            ForEach-Object { $_.FullName })
    }
    $scanFiles = @($scanFiles | Select-Object -Unique | Sort-Object)

    $allFindings = @()
    $scanned = 0
    foreach ($file in $scanFiles) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        $scanned++
        $lines = @()
        try { $lines = @(Get-Content -LiteralPath $file -ErrorAction Stop) } catch { continue }
        $rel = $file
        if ($rel.Length -gt $RepoRoot.Length) {
            $rel = $rel.Substring($RepoRoot.Length).TrimStart([System.IO.Path]::DirectorySeparatorChar, '/')
        }
        for ($ln = 0; $ln -lt $lines.Count; $ln++) {
            $line = [string]$lines[$ln]
            if ($line -notmatch 'D-\d{3,4}') { continue }
            $matches = [regex]::Matches($line, '\bD-(\d{3,4})\b')
            if ($matches.Count -eq 0) { continue }
            foreach ($m in $matches) {
                # A markdown heading that names a D-NNN is a definition, not a
                # citation (a decision log defines the id that way). Skip it.
                if ($line -match '^\s*#{1,6}\s+D-\d{3,4}\b') { continue }
                $id = $m.Groups[1].Value
                if ($known.Contains($id)) { continue }
                $sentence = Get-SentenceWindow -Line $line -Index $m.Index -IdLength $m.Length
                if (Test-IdExempt -Id $id -Sentence $sentence -AbsencePattern $pattern -AllowAbsentSet $allowAbsent) { continue }
                $allFindings += [pscustomobject]@{
                    File    = $rel
                    Line    = $ln + 1
                    Id      = "D-$id"
                    Excerpt = $sentence
                }
            }
        }
    }

    $total = $allFindings.Count
    $truncated = $false
    if ($total -gt $MaxFindings) {
        $allFindings = @($allFindings | Select-Object -First $MaxFindings)
        $truncated = $true
    }

    $errors = @()
    foreach ($f in $allFindings) {
        $errors += ("{0}:{1}: unresolved decision citation {2} (no decision definition for {2} in docs/DECISIONS.md, .harness/DECISIONS.md, -IndexDir, or tools/decision-citation-baseline.json)" -f $f.File, $f.Line, $f.Id)
    }
    if ($truncated) {
        $errors += ("... {0} more unresolved citation(s) suppressed (raise -MaxFindings to see them)" -f ($total - $MaxFindings))
    }

    return [pscustomobject]@{
        Ok        = ($total -eq 0)
        Total     = $total
        Findings  = @($allFindings)
        Errors    = @($errors)
        Truncated = $truncated
        Scanned   = $scanned
        KnownIds  = @($known | Sort-Object)
        RepoRoot  = $RepoRoot
    }
}

# CLI entry point.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Test-DecisionCitations -RepoRoot $RepoRoot -Paths $Paths -IndexDir $IndexDir -BaselinePath $BaselinePath -AllowAbsentIds $AllowAbsentIds -AbsencePattern $AbsencePattern -MaxFindings $MaxFindings -MaxLineLength $MaxLineLength
        if ($Json) {
            Write-Output ($result | ConvertTo-Json -Depth 6)
        }
        else {
            if ($result.Ok) {
                Write-Host ("decision-citation-guard: OK ({0} file(s) scanned, {1} unresolved citation(s))" -f $result.Scanned, $result.Total)
            }
            else {
                Write-Host ("decision-citation-guard: FAIL ({0} unresolved citation(s))" -f $result.Total) -ForegroundColor Red
                foreach ($e in @($result.Errors)) { Write-Host "  $e" -ForegroundColor Red }
            }
        }
        if ($result.Ok) { exit 0 } else { exit 1 }
    }
    catch {
        Write-Host "decision-citation-guard: ERROR $($_.Exception.Message)" -ForegroundColor Red
        exit 2
    }
}
