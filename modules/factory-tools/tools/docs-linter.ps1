#Requires -Version 5.1
<#
.SYNOPSIS
    Docs-size / historical-narration linter (T302, issue #346).

.DESCRIPTION
    Deterministic, read-only linter for repo Markdown that is loaded into agent
    context. It enforces the condensation policy from issue #346: long historical
    narrations must be short summaries that link to canonical records
    (decisions/evidence/issues/PRs); canonical records themselves are never
    scanned and are never modified by this tool.

    In scope (relative to -Root):
      docs/**/*.md          (all Markdown under docs/, recursively)
      *.md                  (top-level status/briefing docs)

    Canonical exclusions (always skipped, byte-identical by policy):
      .harness/**           (evidence/**, DECISIONS.md, journal.jsonl, G8 audits)
      docs/DECISIONS.md     (canonical decision record)
      docs/investigation/**/DECISIONS.md (canonical investigation decision record)
      orchestration/harness/HARNESS_AUDIT_REPORT.md (canonical audit report)
      Additional paths may be skipped with -ExcludePath (repo-relative, '/' separators).
      Retired-stack identifiers are supplied with -StaleModelPatterns (regex strings, case-insensitive);
      the shipped default names none (host identity enters via a host profile or caller).

    Per-file checks:
      size             bytes <= MaxBytes (24576) AND lines <= MaxLines (300)
      stale-refs       retired-stack identifier count <= MaxStaleRefs (3)
                       (patterns supplied via -StaleModelPatterns; default none)
      snapshot-markers dated snapshot/queue/frozen markers <= MaxSnapshotMarkers (1)
      canonical-link   when stale-refs + snapshot-markers > 0, the doc must link
                       to a canonical record (issue/PR, .harness/evidence/, or
                       DECISIONS.md)

    Output is one line per in-scope file plus a summary. Exit codes:
      0 = PASS (no violations), 1 = violation, 2 = usage/IO error.

.EXAMPLE
    pwsh tools/docs-linter.ps1 -Root .

.EXAMPLE
    pwsh tools/docs-linter.ps1 -Root D:\repo -Json

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Read-only.
#>
[CmdletBinding()]
param(
    [string]$Root = '.',
    [int]$MaxBytes = 24576,
    [int]$MaxLines = 300,
    [int]$MaxStaleRefs = 3,
    [int]$MaxSnapshotMarkers = 1,
    [string[]]$ExcludePath = @(),
    [Alias('StalePatterns', 'StalePattern', 'StaleModelPattern', 'StaleRefsPattern', 'StaleRefsPatterns', 'StaleModels', 'RetiredPatterns', 'RetiredModelPatterns', 'StaleIdentifiers', 'StaleRegex')]
    [string[]]$StaleModelPatterns = @(),
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output "docs-linter: ERROR: root not found: $Root"
    exit 2
}
if ($MaxBytes -le 0 -or $MaxLines -le 0 -or $MaxStaleRefs -lt 0 -or $MaxSnapshotMarkers -lt 0) {
    Write-Output 'docs-linter: ERROR: thresholds must be positive (or zero for counts)'
    exit 2
}

# Compile the caller-supplied stale model patterns into one case-insensitive regex.
# A shipped default deliberately names NO provider/model/endpoint (T340/FU-13):
# host-specific retired identifiers enter only via this parameter (or a host
# profile / rules file). An empty list disables the stale-refs check.
$stalePatterns = @($StaleModelPatterns | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$stalePattern = $null
if ($stalePatterns.Count -gt 0) {
    try {
        $stalePattern = '(?i)(?:' + ($stalePatterns -join ')|(?:') + ')'
        [void][regex]::new($stalePattern)
    }
    catch {
        Write-Output ("docs-linter: ERROR: invalid stale model pattern: {0}" -f $_.Exception.Message)
        exit 2
    }
}

$rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')

function Get-RelPath {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($rootFull.Length)
    }
    else { $rel = $full }
    return (($rel -replace '^[\\/]+', '') -replace '\\', '/')
}

$canonicalExclusions = @(
    '.harness/',
    'docs/DECISIONS.md',
    'docs/investigation/oc-factory-restructure-investigation/DECISIONS.md',
    'orchestration/harness/HARNESS_AUDIT_REPORT.md'
)
# Match any docs/investigation/**/DECISIONS.md canonical record too.
$canonicalDecisionPattern = '^docs/investigation/.+/DECISIONS\.md$'

function Test-Excluded {
    param([string]$Rel)
    $r = $Rel -replace '\\', '/'
    foreach ($prefix in $canonicalExclusions) {
        if ($r.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -and $prefix.EndsWith('/')) { return $true }
        if ($r.Equals($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    if ($r -match $canonicalDecisionPattern) { return $true }
    foreach ($x in $ExcludePath) {
        $nx = ($x -replace '\\', '/').TrimStart('/')
        if ($r.Equals($nx, [System.StringComparison]::OrdinalIgnoreCase) -or
            ($nx.EndsWith('/') -and $r.StartsWith($nx, [System.StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    return $false
}

$snapshotPattern = '(?m)(?i)^\s*(?:[-*>]\s*)?(?:#{1,4}\s*)?(?:historical snapshot|audit snapshot|historical baseline snapshot|merged this cycle|queue status|frozen\b|status:\s*rejected)'
$canonicalLinkPattern = '(?i)(github\.com/Blueblade11/oc-factory-whip/(?:issues|pull)/\d+|\.harness/evidence/|docs/DECISIONS\.md|\.harness/DECISIONS\.md|#\d+\b)'

$files = @()
$docsDir = Join-Path $rootFull 'docs'
if (Test-Path -LiteralPath $docsDir -PathType Container) {
    $files += @(Get-ChildItem -LiteralPath $docsDir -Recurse -File -Filter '*.md' -ErrorAction Stop)
}
$files += @(Get-ChildItem -LiteralPath $rootFull -File -Filter '*.md' -ErrorAction Stop)

$results = @()
foreach ($file in ($files | Sort-Object FullName)) {
    $rel = Get-RelPath $file.FullName
    if (Test-Excluded $rel) { continue }
    $bytes = [long]$file.Length
    $text = [System.IO.File]::ReadAllText($file.FullName)
    $lines = (@($text -split "`r?`n")).Count
    if ($text.EndsWith("`n")) { $lines-- }
    if ($stalePattern) {
        $staleCount = @([regex]::Matches($text, $stalePattern)).Count
    }
    else {
        $staleCount = 0
    }
    $snapCount = @([regex]::Matches($text, $snapshotPattern)).Count
    $hasLink = [regex]::IsMatch($text, $canonicalLinkPattern)

    $violations = @()
    if ($bytes -gt $MaxBytes) { $violations += "size ${bytes}B > ${MaxBytes}B" }
    if ($lines -gt $MaxLines) { $violations += "lines $lines > $MaxLines" }
    if ($staleCount -gt $MaxStaleRefs) { $violations += "stale-refs $staleCount > $MaxStaleRefs" }
    if ($snapCount -gt $MaxSnapshotMarkers) { $violations += "snapshot-markers $snapCount > $MaxSnapshotMarkers" }
    if (($staleCount + $snapCount) -gt 0 -and -not $hasLink) {
        $violations += 'historical narration without canonical link'
    }

    $results += [pscustomobject]@{
        Path             = $rel
        Bytes            = $bytes
        Lines            = $lines
        StaleRefs        = $staleCount
        SnapshotMarkers  = $snapCount
        CanonicalLink    = $hasLink
        Status           = $(if ($violations.Count -eq 0) { 'PASS' } else { 'FAIL' })
        Violations       = $violations
    }
}

$failed = @($results | Where-Object { $_.Status -eq 'FAIL' })
if ($Json) {
    [pscustomobject]@{
        Thresholds = [ordered]@{
            MaxBytes = $MaxBytes; MaxLines = $MaxLines
            MaxStaleRefs = $MaxStaleRefs; MaxSnapshotMarkers = $MaxSnapshotMarkers
        }
        Checked = $results.Count
        Failed = $failed.Count
        Files = $results
    } | ConvertTo-Json -Depth 6
}
else {
    foreach ($r in $results) {
        if ($r.Status -eq 'PASS') {
            Write-Output ("PASS  {0} ({1}B, {2} lines, stale={3}, snap={4})" -f $r.Path, $r.Bytes, $r.Lines, $r.StaleRefs, $r.SnapshotMarkers)
        }
        else {
            Write-Output ("FAIL  {0} ({1}B, {2} lines) - {3}" -f $r.Path, $r.Bytes, $r.Lines, ($r.Violations -join '; '))
        }
    }
    Write-Output ("docs-linter: {0} passed, {1} failed ({2} checked)" -f ($results.Count - $failed.Count), $failed.Count, $results.Count)
}

if ($failed.Count -gt 0) { exit 1 }
exit 0
