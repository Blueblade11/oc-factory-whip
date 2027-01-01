#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, zero-inference README drift check (T1137 / #1035).

.DESCRIPTION
    Fails closed when the root README.md asserts repository paths or directories
    that do not exist, or omits `modules/` as the active factory layout. Pure
    PowerShell; no inference, no network, no state mutation.

    What is checked against the live tree (relative to -Root):
      1. active-path   every repo-relative path backticked in README.md that
                       names a top-level root (modules/, tools/, config/, docs/,
                       skills/, tests/, orchestration/, .github/, .harness/) must
                       exist on disk, OR be explicitly marked historical/retired
                       on that line (historical-path). Fail: file:line + path.
      2. root-agents   the retired root-level `agents/` directory must not be
                       asserted as an active directory. Any line that names
                       `agents/` as a standalone root path (not under
                       modules/factory-agents/) and does not mark it as
                       non-existent/retired fails with file:line.
      3. modules-layout README must reference `modules/` as the active factory
                       layout (must mention `modules/` and an existing
                       modules/<name>/ directory). Fail with file:line of the
                       layout heading when absent.

    Output is bounded: at most -MaxFindings diagnostics (default 25) plus a
    summary line; remaining findings are counted, not printed.

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER MaxFindings
    Maximum diagnostic lines printed (default 25). Exit code is unaffected.

.PARAMETER Json
    Emit a machine-readable JSON report instead of text lines.

.OUTPUTS
    Exit 0 = clean, 1 = drift found, 2 = usage / IO error (missing README.md).

    Dot-source to reuse Test-ReadmeDrift without running the CLI:
        . ./tools/readme-drift-check.ps1
        Test-ReadmeDrift -RepoRoot C:\repo
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [int]$MaxFindings = 25,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output "readme-drift-check: ERROR: root not found: $Root"
    exit 2
}
$Root = (Resolve-Path -LiteralPath $Root).Path

# Path roots that are asserted as ACTIVE repository locations when backticked in
# README.md. Deliberately excludes plain filename/extension mentions.
$script:ActiveRoots = @(
    'modules/', 'tools/', 'config/', 'docs/', 'skills/', 'tests/',
    'orchestration/', '.github/', '.harness/'
)

# Markers on a line that mean a path is described as historical/retired/absent
# rather than asserted as an active location. Deliberately narrow: only strong
# retirement wording, never generic words like "removed" that could hide drift.
$script:HistoricalMarkers = '(?i)\b(no\s+root|does not exist|non-existent|nonexistent|retired|immutable history|do not use|re-point)'

function Get-ReadmeDriftFindings {
    param(
        [string]$RepoRoot,
        [string]$ReadmePath
    )

    $findings = New-Object System.Collections.Generic.List[object]
    function Add-Finding {
        param([string]$Kind, [string]$Path, [int]$Line, [string]$Message)
        $findings.Add([pscustomobject]@{
            kind    = $Kind
            path    = $Path
            line    = $Line
            message = $Message
        })
    }

    $text = [System.IO.File]::ReadAllText($ReadmePath)
    $lines = @($text -split "`r?`n")

    # --- 1. active-path: backticked repo-relative paths must exist ----------
    # Match backticked spans that start with one of the active roots.
    $rootAlt = ($script:ActiveRoots | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $pathPattern = '`((?:' + $rootAlt + ')[^`\s]*?)`'

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $lineNo = $i + 1
        foreach ($m in [regex]::Matches($line, $pathPattern)) {
            $rel = $m.Groups[1].Value.TrimEnd('/', '.', ',', ';', ':')
            if ($rel -match '<' -or $rel -match '>' -or $rel -match '\*') { continue }
            $full = Join-Path $RepoRoot ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
            if (-not (Test-Path -LiteralPath $full)) {
                # Historical/retired mention on the same line is allowed.
                if ($line -match $script:HistoricalMarkers) { continue }
                # Runtime/operational state trees live in a deployed checkout, not
                # in a tracked source tree; `.harness/` contents and
                # `orchestration/state/` are gitignored by design. Only the
                # directory itself is claimed as an active layout path.
                $isRuntimeState = ($rel -match '^(\.harness|orchestration/state)(/.*)?$')
                if ($isRuntimeState) { continue }
                Add-Finding 'active-path' 'README.md' $lineNo "README asserts missing path '$rel'"
            }
        }
    }

    # --- 2. root-agents: the retired root-level agents/ dir ----------------
    # A bare `agents/` claim (NOT part of modules/factory-agents/...) that is
    # not explicitly marked non-existent/retired.
    $bareAgents = '`agents/?`|\bagents/[A-Za-z0-9_.-]+'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $lineNo = $i + 1
        if ($line -notmatch $bareAgents) { continue }
        # Allow mentions that are the modules/factory-agents/ path or marked
        # historical/absent on the same line.
        $withoutModular = [regex]::Replace($line, 'modules/factory-agents/[^`\s]*', '')
        if ($withoutModular -notmatch $bareAgents) { continue }
        if ($line -match $script:HistoricalMarkers) { continue }
        Add-Finding 'root-agents' 'README.md' $lineNo "README asserts the retired root-level 'agents/' directory as active"
    }

    # --- 3. modules-layout: README must name modules/ as the layout --------
    $modulesDir = Join-Path $RepoRoot 'modules'
    $hasModulesDir = (Test-Path -LiteralPath $modulesDir -PathType Container)
    $moduleNames = @()
    if ($hasModulesDir) {
        $moduleNames = @(Get-ChildItem -LiteralPath $modulesDir -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Name })
    }
    $mentionsModules = [regex]::IsMatch($text, '(?i)modules/')
    $namesExistingModule = $false
    foreach ($n in $moduleNames) {
        if ($text -match ('modules/' + [regex]::Escape($n))) { $namesExistingModule = $true; break }
    }
    if ($hasModulesDir -and ((-not $mentionsModules) -or (-not $namesExistingModule))) {
        $layoutLine = 1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '(?i)^\s*#+\s*.*layout') { $layoutLine = $i + 1; break }
        }
        Add-Finding 'modules-layout' 'README.md' $layoutLine "README omits 'modules/' as the active factory layout"
    }

    return $findings.ToArray()
}

function Test-ReadmeDrift {
    param([string]$RepoRoot)
    $readme = Join-Path $RepoRoot 'README.md'
    if (-not (Test-Path -LiteralPath $readme -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Error = "missing $readme"; Findings = @() }
    }
    $f = @(Get-ReadmeDriftFindings -RepoRoot $RepoRoot -ReadmePath $readme)
    return [pscustomobject]@{ Ok = ($f.Count -eq 0); Error = $null; Findings = $f }
}

# Run the CLI only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    $readmePath = Join-Path $Root 'README.md'
    if (-not (Test-Path -LiteralPath $readmePath -PathType Leaf)) {
        if ($Json) {
            [pscustomobject]@{ ok = $false; error = "missing $readmePath"; findings = @() } | ConvertTo-Json -Depth 5
        }
        else {
            Write-Output "readme-drift-check: ERROR: missing $readmePath"
        }
        exit 2
    }

    $findings = @(Get-ReadmeDriftFindings -RepoRoot $Root -ReadmePath $readmePath)
    $total = $findings.Count
    $limited = @($findings | Select-Object -First ([Math]::Max(0, $MaxFindings)))
    $truncated = $total - $limited.Count

    if ($Json) {
        [pscustomobject]@{
            ok          = ($total -eq 0)
            root        = $Root
            total       = $total
            truncated   = $truncated
            findings    = @($limited | ForEach-Object {
                [pscustomobject]@{ kind = $_.kind; file = $_.path; line = $_.line; message = $_.message }
            })
        } | ConvertTo-Json -Depth 6
    }
    else {
        foreach ($f in $limited) {
            Write-Output ("{0}:{1}: [{2}] {3}" -f $f.path, $f.line, $f.kind, $f.message)
        }
        if ($truncated -gt 0) {
            Write-Output ("readme-drift-check: ... {0} more finding(s) suppressed (raise -MaxFindings)" -f $truncated)
        }
        if ($total -gt 0) {
            Write-Output ("readme-drift-check: FAIL - {0} finding(s)" -f $total)
            exit 1
        }
        Write-Output 'readme-drift-check: PASS'
    }

    if ($total -gt 0) { exit 1 }
    exit 0
}
