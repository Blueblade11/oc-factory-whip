#Requires -Version 5.1
<#
.SYNOPSIS
    Context-budget linter (T312, issue #355): deterministic, read-only size
    gate for the files that are loaded into agent context.

.DESCRIPTION
    Checks the byte size of the context-bearing files against fixed budgets:

      global AGENTS.md        8000 bytes   (only when present)
      .harness/DECISIONS.md  65536 bytes
      .harness/PROJECT_STATE.md 12288 bytes
      docs/**/*.md (each)    40960 bytes

    The global AGENTS.md is the machine instruction file
    ($env:USERPROFILE\.config\opencode\AGENTS.md by default); it is skipped
    when absent and can be overridden with -GlobalAgentsPath (tests) or
    skipped entirely with -SkipGlobalAgents.

    Excluded from scanning: .git/, .harness/evidence/**, .harness/journal.jsonl,
    .harness/tasks.json, .harness/TASKS.md and .harness/DELIVERABLES.md (the last
    four are rendered artifacts handled separately, not context input).

    Decision-id check: entry ids (D-<n>) are extracted from the ENTRY START
    lines (top-level headings and dated one-liners) of .harness/DECISIONS.md and
    docs/DECISIONS.md. An id whose entry appears in BOTH files is a WARNING
    (the same decision recorded twice), and an id that appears twice in the
    SAME file is a FAILURE (a true duplicate entry). Ids mentioned in prose
    (cross-references such as "supersedes D-010") are not entries and do not
    count.

    Missing targets are SKIPPED, never failed. Output is one line per target.

    Exit codes: 0 = PASS (warnings allowed), 1 = violation, 2 = usage/IO error.

.EXAMPLE
    pwsh tools/context-budget-lint.ps1 -Root .

.EXAMPLE
    pwsh tools/context-budget-lint.ps1 -Root D:\repo -Json

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Read-only: never
    writes or deletes anything.
#>
[CmdletBinding()]
param(
    [string]$Root = '.',
    # Global instruction file: default resolved below (only checked if present).
    [string]$GlobalAgentsPath,
    [int]$GlobalAgentsMaxBytes = 8000,
    [int]$DecisionsMaxBytes = 65536,
    [int]$ProjectStateMaxBytes = 12288,
    [int]$DocMaxBytes = 40960,
    [switch]$SkipGlobalAgents,
    [switch]$Json,
    # T1020/#992: report token delta for changed *.md vs a base ref (zero-token).
    # When set, only changed markdown files are delta-reported; budget status is
    # still evaluated (FAIL on always-loaded breach, WARN on on-demand docs).
    [switch]$ChangedOnly,
    [string]$BaseRef = ''
)

$ErrorActionPreference = 'Stop'

# --- helpers ---------------------------------------------------------------------

function Get-NormalizedRelativePath {
    param([string]$Path, [string]$RootFull)
    $full = [System.IO.Path]::GetFullPath($Path)
    $rootNorm = $RootFull.TrimEnd('\', '/')
    $rel = $full
    if ($full.StartsWith($rootNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($rootNorm.Length)
    }
    $rel = $rel -replace '^[\\/]+', ''
    return ($rel -replace '\\', '/')
}

function Test-ExcludedRelativePath {
    # Rendered artifacts and VCS metadata are excluded from context budgeting.
    param([string]$RelativePath)
    $rel = $RelativePath -replace '\\', '/'
    foreach ($prefix in @('.git/', '.harness/evidence/')) {
        if ($rel.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($name in @('.harness/journal.jsonl', '.harness/tasks.json', '.harness/TASKS.md', '.harness/DELIVERABLES.md')) {
        if ($rel.Equals($name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function New-TargetResult {
    param([string]$Name, [string]$Path)
    return [pscustomobject]@{
        Name       = $Name
        Path       = $Path
        Status     = 'SKIP'
        Limit      = 0
        Checked    = 0
        Passed     = 0
        Violations = @()
        Detail     = 'not found'
    }
}

function Add-FileCheck {
    # Adds one file to a target result (missing file leaves the target SKIP).
    param($Target, [string]$File, [int]$Limit)
    if (-not $Target.Limit) { $Target.Limit = $Limit }
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return }
    $size = 0
    try { $size = (Get-Item -LiteralPath $File -ErrorAction Stop).Length }
    catch { throw "cannot read '$File': $($_.Exception.Message)" }
    $Target.Checked++
    if ($size -le $Limit) { $Target.Passed++ }
    else { $Target.Violations += [pscustomobject]@{ Path = $File; Bytes = [long]$size; Limit = $Limit } }
    if ($Target.Status -eq 'SKIP') { $Target.Status = 'PASS' }
    if ($Target.Violations.Count -gt 0) { $Target.Status = 'FAIL' }
    $Target.Detail = ''
}

function Add-DocsTarget {
    # docs/**/*.md (each file, recursively), exclusions applied.
    param($Target, [string]$RootFull, [int]$Limit)
    $docsDir = Join-Path $RootFull 'docs'
    $Target.Limit = $Limit
    if (-not (Test-Path -LiteralPath $docsDir -PathType Container)) { return }
    $files = @()
    try { $files = @(Get-ChildItem -LiteralPath $docsDir -Recurse -File -Filter '*.md' -ErrorAction Stop | Sort-Object FullName) }
    catch { throw "cannot enumerate '$docsDir': $($_.Exception.Message)" }
    $Target.Status = 'PASS'
    $Target.Detail = ''
    foreach ($f in $files) {
        $rel = 'docs/' + (Get-NormalizedRelativePath -Path $f.FullName -RootFull $docsDir)
        if (Test-ExcludedRelativePath -RelativePath $rel) { continue }
        $Target.Checked++
        if ($f.Length -le $Limit) { $Target.Passed++ }
        else { $Target.Violations += [pscustomobject]@{ Path = $f.FullName; Bytes = [long]$f.Length; Limit = $Limit } }
    }
    if ($Target.Violations.Count -gt 0) { $Target.Status = 'FAIL' }
    if ($Target.Checked -eq 0) { $Target.Status = 'SKIP'; $Target.Detail = 'no Markdown files' }
}

function Get-DecisionEntryIds {
    # Entry ids from entry START lines only (headings and dated one-liners),
    # so prose cross-references are not mistaken for duplicate entries.
    param([string]$Path)
    $ids = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $ids }
    try { $lines = [System.IO.File]::ReadAllLines($Path) }
    catch { throw "cannot read '$Path': $($_.Exception.Message)" }
    foreach ($line in $lines) {
        $isStart = ($line -match '^##\s') -or ($line -match '^\[\d{4}-\d{2}-\d{2}\]')
        if (-not $isStart) { continue }
        $m = [regex]::Matches($line, '(?i)\bD-?\d+')
        if ($m.Count -gt 0) { $ids.Add($m[0].Value.ToUpperInvariant()) }
    }
    return $ids
}

function Get-ShortPath {
    param([string]$Path, [string]$RootFull)
    $rel = Get-NormalizedRelativePath -Path $Path -RootFull $RootFull
    if ($rel -and -not $rel.StartsWith('..')) { return $rel }
    return $Path
}

function Get-MdTokenCount {
    param([string]$Text)
    if ($null -eq $Text) { return 0 }
    return [int][math]::Round(([double]$Text.Length) / 4.0)
}

function Get-GitTextAtRef {
    param([string]$RootFull, [string]$Ref, [string]$RelPath)
    # Returns $null when file did not exist at ref.
    $rel = ($RelPath -replace '\\', '/')
    $spec = "${Ref}:$rel"
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $RootFull show $spec 2>$null
        $gitExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($gitExit -ne 0) { return $null }
    # git show returns lines; rejoin preserving content
    if ($null -eq $out) { return '' }
    if ($out -is [string]) { return $out }
    return ($out -join "`n")
}

function Resolve-EffectiveBase {
    # Prefer the merge-base so a base branch that advanced does not add
    # unrelated files; fall back to the given ref (e.g. an empty tree object).
    param([string]$RootFull, [string]$BaseRef)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $RootFull merge-base $BaseRef HEAD 2>$null
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($code -eq 0 -and $out) {
        $sha = ('' + @($out)[0]).Trim()
        if ($sha) { return $sha }
    }
    return $BaseRef
}

function Get-ChangedMdFiles {
    param([string]$RootFull, [string]$BaseRef)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $RootFull diff --name-only --diff-filter=ACMR $BaseRef -- '*.md' 2>$null
        $gitExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($gitExit -ne 0) { throw "git diff failed for base ref '$BaseRef' (exit $gitExit)" }
    $files = @()
    foreach ($line in @($out)) {
        $p = ('' + $line).Trim()
        if ($p) { $files += ($p -replace '\\', '/') }
    }
    return @($files | Sort-Object -Unique)
}

function Test-AlwaysLoadedMd {
    param([string]$RelPath)
    $rel = ($RelPath -replace '\\', '/')
    $name = [System.IO.Path]::GetFileName($rel)
    if ($name -ieq 'AGENTS.md') { return $true }
    if ($rel -ieq '.harness/DECISIONS.md') { return $true }
    if ($rel -ieq '.harness/PROJECT_STATE.md') { return $true }
    if ($rel -ieq 'skills/harness-rules/SKILL.md') { return $true }
    # config AGENTS and harness-rules event chunks are instruction-bearing / near-always-loaded
    if ($rel -match '(?i)(^|/)config/AGENTS\.md$') { return $true }
    if ($rel -match '(?i)^skills/harness-rules/') { return $true }
    return $false
}

# --- validation ------------------------------------------------------------------

foreach ($t in @(
        @{ Name = 'GlobalAgentsMaxBytes'; Value = $GlobalAgentsMaxBytes },
        @{ Name = 'DecisionsMaxBytes'; Value = $DecisionsMaxBytes },
        @{ Name = 'ProjectStateMaxBytes'; Value = $ProjectStateMaxBytes },
        @{ Name = 'DocMaxBytes'; Value = $DocMaxBytes })) {
    if ($t.Value -lt 1) {
        Write-Host "context-budget-lint: ERROR: -$($t.Name) must be a positive byte count (got $($t.Value))"
        exit 2
    }
}

$rootFull = $null
try { $rootFull = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath }
catch {
    Write-Host "context-budget-lint: ERROR: root not found: $Root"
    exit 2
}
if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) {
    Write-Host "context-budget-lint: ERROR: root is not a directory: $rootFull"
    exit 2
}

# --- targets ---------------------------------------------------------------------

$targets = New-Object System.Collections.Generic.List[object]
$warnings = New-Object System.Collections.Generic.List[string]

# 1. global instruction file (machine-level, outside the repo root)
$globalTarget = New-TargetResult -Name 'global AGENTS.md' -Path ''
if (-not $SkipGlobalAgents) {
    $globalPath = $GlobalAgentsPath
    if (-not $globalPath) {
        if ($env:USERPROFILE) { $globalPath = Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode\AGENTS.md' }
        elseif ($env:HOME) { $globalPath = Join-Path (Join-Path $env:HOME '.config') 'opencode/AGENTS.md' }
    }
    if ($globalPath) {
        $globalTarget.Path = $globalPath
        if (Test-Path -LiteralPath $globalPath -PathType Leaf) {
            $globalTarget.Limit = $GlobalAgentsMaxBytes
            $size = (Get-Item -LiteralPath $globalPath).Length
            $globalTarget.Checked = 1
            $globalTarget.Status = 'PASS'
            $globalTarget.Detail = ''
            if ($size -le $GlobalAgentsMaxBytes) { $globalTarget.Passed = 1 }
            else { $globalTarget.Violations += [pscustomobject]@{ Path = $globalPath; Bytes = [long]$size; Limit = $GlobalAgentsMaxBytes }; $globalTarget.Status = 'FAIL' }
        }
    }
}
$targets.Add($globalTarget)

# 2. .harness/DECISIONS.md
$decPath = Join-Path (Join-Path $rootFull '.harness') 'DECISIONS.md'
$decTarget = New-TargetResult -Name '.harness/DECISIONS.md' -Path $decPath
try { Add-FileCheck -Target $decTarget -File $decPath -Limit $DecisionsMaxBytes }
catch { Write-Host "context-budget-lint: ERROR: $($_.Exception.Message)"; exit 2 }
$targets.Add($decTarget)

# 3. .harness/PROJECT_STATE.md
$statePath = Join-Path (Join-Path $rootFull '.harness') 'PROJECT_STATE.md'
$stateTarget = New-TargetResult -Name '.harness/PROJECT_STATE.md' -Path $statePath
try { Add-FileCheck -Target $stateTarget -File $statePath -Limit $ProjectStateMaxBytes }
catch { Write-Host "context-budget-lint: ERROR: $($_.Exception.Message)"; exit 2 }
$targets.Add($stateTarget)

# 4. docs/**/*.md
$docsTarget = New-TargetResult -Name 'docs/**/*.md' -Path (Join-Path $rootFull 'docs')
try { Add-DocsTarget -Target $docsTarget -RootFull $rootFull -Limit $DocMaxBytes }
catch { Write-Host "context-budget-lint: ERROR: $($_.Exception.Message)"; exit 2 }
$targets.Add($docsTarget)

# --- changed-only markdown delta (T1020/#992) -----------------------------------
$changedMdRows = @()
$changedMdHasAlwaysLoadedBreach = $false
if ($ChangedOnly) {
    if (-not $BaseRef) {
        Write-Host 'context-budget-lint: ERROR: -ChangedOnly requires -BaseRef <sha>'
        exit 2
    }
    # Resolve once: changed-file diff and base text must use the same commit.
    $effectiveBase = Resolve-EffectiveBase -RootFull $rootFull -BaseRef $BaseRef
    $changedList = @()
    try { $changedList = @(Get-ChangedMdFiles -RootFull $rootFull -BaseRef $effectiveBase) }
    catch { Write-Host "context-budget-lint: ERROR: $($_.Exception.Message)"; exit 2 }

    foreach ($rel in $changedList) {
        $abs = Join-Path $rootFull ($rel -replace '/', '\')
        $workText = $null
        $workBytes = 0
        $existsNow = Test-Path -LiteralPath $abs -PathType Leaf
        if ($existsNow) {
            $workText = [System.IO.File]::ReadAllText($abs)
            $workBytes = (Get-Item -LiteralPath $abs).Length
        }
        $baseText = Get-GitTextAtRef -RootFull $rootFull -Ref $effectiveBase -RelPath $rel
        $baseBytes = 0
        if ($null -ne $baseText) { $baseBytes = [System.Text.Encoding]::UTF8.GetByteCount($baseText) }
        $workTokens = Get-MdTokenCount -Text $workText
        $baseTokens = Get-MdTokenCount -Text $baseText
        $deltaBytes = [long]$workBytes - [long]$baseBytes
        $deltaTokens = [int]$workTokens - [int]$baseTokens
        $isAlwaysLoaded = Test-AlwaysLoadedMd -RelPath $rel
        $kind = if ($isAlwaysLoaded) { 'always-loaded' } else { 'on-demand' }

        # Budget evaluation for this file (size gate)
        $limit = $DocMaxBytes
        if ($rel -ieq '.harness/DECISIONS.md') { $limit = $DecisionsMaxBytes }
        elseif ($rel -ieq '.harness/PROJECT_STATE.md') { $limit = $ProjectStateMaxBytes }
        elseif ($isAlwaysLoaded -and ([System.IO.Path]::GetFileName($rel) -ieq 'AGENTS.md' -or $rel -ieq 'skills/harness-rules/SKILL.md')) { $limit = $GlobalAgentsMaxBytes }
        $breach = ($existsNow -and $workBytes -gt $limit)
        $status = 'OK'
        if ($breach -and $isAlwaysLoaded) { $status = 'FAIL'; $changedMdHasAlwaysLoadedBreach = $true }
        elseif ($breach) { $status = 'WARN' }
        elseif (-not $existsNow) { $status = 'DELETED' }

        $changedMdRows += [pscustomobject]@{
            path = $rel
            kind = $kind
            base_bytes = [long]$baseBytes
            bytes = [long]$workBytes
            delta_bytes = [long]$deltaBytes
            base_tokens = [int]$baseTokens
            tokens = [int]$workTokens
            delta_tokens = [int]$deltaTokens
            limit = [int]$limit
            status = $status
        }
    }

    # In ChangedOnly mode: on-demand doc budget breaches are WARN (not FAIL) per #992.
    # Always-loaded breaches remain FAIL (handled via $changedMdHasAlwaysLoadedBreach).
    if ($docsTarget.Status -eq 'FAIL') {
        $docsTarget.Status = 'WARN'
        $docsTarget.Detail = 'on-demand doc(s) over budget (warn in -ChangedOnly mode)'
        $warnings.Add('on-demand docs over budget (warn-only in -ChangedOnly mode); see delta report')
    }
}

# --- decision-id duplicates ------------------------------------------------------

$dupStatus = 'PASS'
$dupDetail = 'no duplicate decision ids'
$crossFile = @()
$trueDuplicates = @()
$harnessDec = Join-Path (Join-Path $rootFull '.harness') 'DECISIONS.md'
$docsDec = Join-Path (Join-Path $rootFull 'docs') 'DECISIONS.md'
try {
    $idsByFile = [ordered]@{}
    foreach ($pair in @(@{ Path = $harnessDec; Label = '.harness/DECISIONS.md' }, @{ Path = $docsDec; Label = 'docs/DECISIONS.md' })) {
        if (-not (Test-Path -LiteralPath $pair.Path -PathType Leaf)) { continue }
        $ids = @(Get-DecisionEntryIds -Path $pair.Path)
        $idsByFile[$pair.Label] = $ids
        $seen = @{}
        foreach ($id in $ids) {
            $count = 0
            if ($seen.ContainsKey($id)) { $count = $seen[$id] }
            $count++
            $seen[$id] = $count
            if ($count -gt 1) { $trueDuplicates += [pscustomobject]@{ File = $pair.Label; Id = $id; Count = $count } }
        }
    }
    $labels = @($idsByFile.Keys)
    if ($labels.Count -eq 2) {
        foreach ($id in @($idsByFile[$labels[0]] | Where-Object { $idsByFile[$labels[1]] -contains $_ } | Select-Object -Unique)) {
            $crossFile += $id
        }
    }
}
catch { Write-Host "context-budget-lint: ERROR: $($_.Exception.Message)"; exit 2 }

if ($trueDuplicates.Count -gt 0) {
    $dupStatus = 'FAIL'
    $dupDetail = 'true duplicate(s): ' + (($trueDuplicates | ForEach-Object { "$($_.Id) x$($_.Count) in $($_.File)" }) -join '; ')
}
elseif ($crossFile.Count -gt 0) {
    $dupDetail = 'cross-file (warning): ' + ($crossFile -join ', ') + ' in both .harness/DECISIONS.md and docs/DECISIONS.md'
    foreach ($id in $crossFile) { $warnings.Add("decision id $id is an entry in both .harness/DECISIONS.md and docs/DECISIONS.md") }
}

# --- output ----------------------------------------------------------------------

$hasViolation = (@($targets | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) -or ($dupStatus -eq 'FAIL')
if ($ChangedOnly -and $changedMdHasAlwaysLoadedBreach) { $hasViolation = $true }
$status = 'PASS'
if ($hasViolation) { $status = 'FAIL' }

function Format-TargetLine {
    param($Target)
    $ratio = ''
    if ($Target.Status -ne 'SKIP') { $ratio = "$($Target.Passed)/$($Target.Checked) within $($Target.Limit) bytes" }
    if ($Target.Status -eq 'SKIP') { return ('SKIP  {0,-24} {1}' -f $Target.Name, $(if ($Target.Detail) { $Target.Detail } else { 'not found' })) }
    $line = '{0}  {1,-24} {2}' -f $Target.Status, $Target.Name, $ratio
    if ($Target.Status -eq 'FAIL' -or $Target.Status -eq 'WARN') {
        $over = @($Target.Violations)
        $shown = @($over | Select-Object -First 3 | ForEach-Object { "$(Get-ShortPath -Path $_.Path -RootFull $rootFull) $($_.Bytes)B" })
        if ($shown.Count -gt 0) { $line += '; over: ' + ($shown -join ', ') }
        if ($over.Count -gt 3) { $line += " (+$($over.Count - 3) more)" }
        if ($Target.Status -eq 'FAIL' -and $Target.Name -eq '.harness/DECISIONS.md') { $line += ' -> run context-budget-compact.ps1 -Apply' }
        elseif ($Target.Status -eq 'FAIL' -and $over.Count -gt 0) { $line += " -> edit $(Get-ShortPath -Path $over[0].Path -RootFull $rootFull)" }
        if ($Target.Detail) { $line += " ($($Target.Detail))" }
    }
    return $line
}

if (-not $Json) {
    Write-Host '[context-budget] context size gate (read-only)'
    Write-Host ("[context-budget] root: {0}" -f $rootFull)
    foreach ($t in $targets) { Write-Host (Format-TargetLine -Target $t) }
    Write-Host ('{0}  decision ids           {1}' -f $dupStatus, $dupDetail)
    foreach ($w in $warnings) { Write-Host "WARN  $w" }
    if ($ChangedOnly) {
        Write-Host ''
        Write-Host ("[context-budget] changed markdown delta vs {0} (chars/4 tokens)" -f $BaseRef)
        if ($changedMdRows.Count -eq 0) {
            Write-Host '  (no changed *.md files)'
        } else {
            foreach ($r in $changedMdRows) {
                $signB = if ($r.delta_bytes -ge 0) { '+' } else { '' }
                $signT = if ($r.delta_tokens -ge 0) { '+' } else { '' }
                Write-Host ("  {0,-6} {1,-13} bytes={2} ({3}{4}) tokens={5} ({6}{7})  {8}" -f $r.status, $r.kind, $r.bytes, $signB, $r.delta_bytes, $r.tokens, $signT, $r.delta_tokens, $r.path)
            }
        }
    }
    Write-Host ''
    if ($status -eq 'PASS') { Write-Host 'context-budget-lint: PASS' }
    else { Write-Host 'context-budget-lint: FAIL (context over budget or duplicate decision ids)' }
}
else {
    $jsonOut = [ordered]@{
        status     = $status
        root       = $rootFull
        targets    = @($targets | ForEach-Object {
                [ordered]@{
                    name       = $_.Name
                    path       = $_.Path
                    status     = $_.Status
                    limit      = $_.Limit
                    checked    = $_.Checked
                    passed     = $_.Passed
                    violations = @($_.Violations | ForEach-Object { [ordered]@{ path = $_.Path; bytes = $_.Bytes; limit = $_.Limit } })
                }
            })
        decisionIds = [ordered]@{ status = $dupStatus; crossFile = @($crossFile); duplicates = @($trueDuplicates) }
        warnings   = @($warnings)
        changedMarkdown = @($changedMdRows | ForEach-Object {
                [ordered]@{
                    path = $_.path; kind = $_.kind; base_bytes = $_.base_bytes; bytes = $_.bytes; delta_bytes = $_.delta_bytes;
                    base_tokens = $_.base_tokens; tokens = $_.tokens; delta_tokens = $_.delta_tokens; limit = $_.limit; status = $_.status
                }
            })
    }
    Write-Output ($jsonOut | ConvertTo-Json -Depth 8)
}

if ($hasViolation) { exit 1 }
exit 0
