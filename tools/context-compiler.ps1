#Requires -Version 7.0
<#
.SYNOPSIS
    Deterministic Task Context Compiler (T511, issue #667 / epic #658).

.DESCRIPTION
    Assembles a bounded, traceable CONTEXT.md for one task from canonical repo
    inputs, with a source reference (relative path + SHA-256) on every emitted
    section. Output: <HarnessDir>/evidence/context/<Id>/CONTEXT.md plus an
    invalidation index <HarnessDir>/evidence/context/context-index.json.

    Inputs (in stable order):
      * .harness/tasks.json - the task entry (deps, notes, accept, files, ...)
      * linked GitHub issue body via `gh issue view` (skipped with a recorded
        warning when -NoIssue is set, when no issue is linked, or when offline)
      * .harness/CONTEXT.md or .harness/evidence/<Id>/CONTEXT.md (six blocks)
      * .harness/DECISIONS.md and docs/DECISIONS.md - POINTERS ONLY, never copies
      * six-block template (modules/factory-core/engine/templates/context.md)
      * tools/context-never-compress.json - protected categories

    Invalidation is keyed by (taskId + all input SHA-256 hashes). If every
    input hash matches the index and the rendered output hash matches, the
    compiler is a no-op (builtAt is unchanged). CONTEXT.md has NO timestamps:
    identical inputs always produce byte-identical output.

    Protected lines (never-compress categories) are never truncated,
    paraphrased or deduplicated by the compiler.

    No network is required: -NoIssue or -IssueBodyPath <file> makes the
    compiler fully hermetic. No live OpenCode config is touched.

.EXAMPLE
    pwsh tools/context-compiler.ps1 -Id T511 -Project . -NoIssue

.EXAMPLE
    pwsh tools/context-compiler.ps1 -Id T511 -Project . -IssueBodyPath .\fixture\issue.md -Json

.NOTES
    Compatibility: PowerShell 7 (pwsh) only (T397/#489).
    Exit codes: 0 = built/up-to-date, 1 = error, 2 = usage error.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')]
    [string]$Id,
    [string]$Project = '.',
    [string]$HarnessDir,
    [string]$OutDir,
    [string]$IndexFile,
    [string]$TemplatePath,
    [string]$NeverCompressPath,
    [string]$IssueBodyPath,
    [switch]$NoIssue,
    [switch]$Force,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = Split-Path -Parent $PSScriptRoot

function Get-TextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (($sha.ComputeHash($Utf8NoBom.GetBytes([string]$Text)) | ForEach-Object { $_.ToString('X2') }) -join '') }
    finally { $sha.Dispose() }
}

function Get-RelPath {
    # Always returns a relative path: prefer repo-root relative, then project
    # relative, then a computed ../ path from the project root (never absolute).
    param([string]$Full, [string]$Root)
    $f = [System.IO.Path]::GetFullPath($Full)
    $r = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    if ($f.StartsWith($r + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return (($f.Substring($r.Length + 1)) -replace '\\', '/') }
    if ($f.StartsWith($r + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $f.Substring($r.Length + 1) }
    $fParts = @($f.TrimStart('\', '/') -split '[\\/]+')
    $rParts = @($r.TrimStart('\', '/') -split '[\\/]+')
    $common = 0
    while ($common -lt $fParts.Count -and $common -lt $rParts.Count -and $fParts[$common] -ieq $rParts[$common]) { $common++ }
    $ups = @()
    for ($k = $common; $k -lt $rParts.Count; $k++) { $ups += '..' }
    $downs = @()
    for ($k = $common; $k -lt $fParts.Count; $k++) { $downs += $fParts[$k] }
    return ((@($ups) + @($downs)) -join '/')
}

function Get-SourceRelPath {
    param([string]$Full)
    $rel = Get-RelPath -Full $Full -Root $RepoRoot
    if (-not $rel.StartsWith('..')) { return $rel }
    return (Get-RelPath -Full $Full -Root $ProjectFull)
}

function Read-Utf8Text {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Get-ProtectedPatterns {
    param([string]$Path)
    $cfg = Read-Utf8Text $Path
    if ($null -eq $cfg) { return @() }
    $obj = $cfg | ConvertFrom-Json
    $patterns = @()
    foreach ($cat in @($obj.categories)) {
        foreach ($p in @($cat.patterns)) { if ($p) { $patterns += [pscustomobject]@{ Category = [string]$cat.id; Regex = [regex]::new([string]$p) } } }
    }
    return $patterns
}

function Test-NeverCompressLine {
    param([string]$Line, [object[]]$Patterns)
    foreach ($p in $Patterns) { if ($p.Regex.IsMatch($Line)) { return $p.Category } }
    return ''
}

function Get-BlockText {
    # Extracts the inner text of one <block>...</block> from a context artifact.
    param([string]$Text, [string]$Name)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $m = [regex]::Match($Text, "(?is)<$Name>\s*(.*?)\s*</$Name>")
    if (-not $m.Success) { return '' }
    $inner = $m.Groups[1].Value
    # Drop HTML template comments so only real content is carried forward.
    $inner = [regex]::Replace($inner, '(?s)<!--.*?-->', '').Trim()
    return $inner
}

function Get-BlockNames {
    # Six-block order comes from the template, not from a hard-coded list.
    param([string]$Template)
    $names = @()
    foreach ($m in [regex]::Matches([string]$Template, '(?m)^<([a-z_]+)>\s*$')) { $names += $m.Groups[1].Value }
    if ($names.Count -ne 6) {
        $names = @('domain', 'decisions', 'canonical_refs', 'code_context', 'specifics', 'deferred')
    }
    return $names
}

function Get-DecisionPointers {
    # Pointer-only references: id, file, 1-based line number. Decision text is
    # NEVER copied into the compiled context (append-only authority stays put).
    param([string]$Text, [string]$RelPath, [string]$Sha)
    $ptrs = @()
    $lines = ([string]$Text -split "\r?\n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^##\s' -or $line -match '^\[\d{4}-\d{2}-\d{2}\]') {
            $m = [regex]::Match($line, '(?i)\bD-?\d+')
            if ($m.Success) {
                $ptrs += [pscustomobject]@{
                    Id      = $m.Value.ToUpperInvariant()
                    RelPath = $RelPath
                    Line    = $i + 1
                    Sha     = $Sha
                    Head    = (($line -replace '\s+', ' ').Trim())
                }
            }
        }
    }
    return $ptrs
}

function Format-SourceTag {
    param([object[]]$Inputs)
    return (($Inputs | ForEach-Object { "$($_.RelPath) sha256=$($_.Sha)" }) -join '; ')
}

function Join-Lines {
    param([string[]]$Lines)
    $clean = @($Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if (-not $clean.Count) { return '' }
    return ($clean -join "`n")
}

function New-InputRecord {
    param([string]$Key, [string]$RelPath, [string]$Content)
    return [pscustomobject]@{
        Key     = $Key
        RelPath = $RelPath
        Content = [string]$Content
        Sha     = Get-TextSha256 ([string]$Content)
    }
}

# --- resolve paths ----------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Project)) { Write-Error "project path not found: $Project"; exit 2 }
$ProjectFull = (Get-Item -LiteralPath $Project).FullName
if (-not $HarnessDir) { $HarnessDir = Join-Path $ProjectFull '.harness' }
$HarnessFull = [System.IO.Path]::GetFullPath($HarnessDir)
if (-not $OutDir) { $OutDir = Join-Path $HarnessFull "evidence/context/$Id" }
$OutFull = [System.IO.Path]::GetFullPath($OutDir)
if (-not $IndexFile) { $IndexFile = Join-Path $HarnessFull 'evidence/context/context-index.json' }
$IndexFull = [System.IO.Path]::GetFullPath($IndexFile)
if (-not $TemplatePath) { $TemplatePath = Join-Path $RepoRoot 'modules/factory-core/engine/templates/context.md' }
if (-not $NeverCompressPath) { $NeverCompressPath = Join-Path $PSScriptRoot 'context-never-compress.json' }

foreach ($required in @($TemplatePath, $NeverCompressPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { Write-Error "required input not found: $required"; exit 2 }
}

# --- gather canonical inputs (stable sorted key order) ------------------------------
$inputs = @()
$warnings = @()
$inputMap = @{}

$boardPath = Join-Path $HarnessFull 'tasks.json'
$boardText = Read-Utf8Text $boardPath
if ($null -eq $boardText) { Write-Error "tasks.json not found: $boardPath"; exit 1 }
$board = $boardText | ConvertFrom-Json
$task = @($board.tasks | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
if ($null -eq $task) { Write-Error "task '$Id' not found in $boardPath"; exit 1 }
$inputs += New-InputRecord -Key 'tasks.json' -RelPath (Get-SourceRelPath $boardPath) -Content $boardText
$inputMap['tasks.json'] = $inputs[-1]
$templateText = Read-Utf8Text $TemplatePath
$inputs += New-InputRecord -Key 'template' -RelPath (Get-SourceRelPath $TemplatePath) -Content $templateText
$inputMap['template'] = $inputs[-1]
$neverText = Read-Utf8Text $NeverCompressPath
$inputs += New-InputRecord -Key 'never-compress' -RelPath (Get-SourceRelPath $NeverCompressPath) -Content $neverText
$inputMap['never-compress'] = $inputs[-1]

# Structured CONTEXT.md blocks (project-level, then task-level; never output path).
$contextCandidates = @(
    (Join-Path $HarnessFull 'CONTEXT.md'),
    (Join-Path $HarnessFull "evidence/$Id/CONTEXT.md")
)
$contextBlocks = @{}
foreach ($cand in $contextCandidates) {
    $txt = Read-Utf8Text $cand
    if ($null -ne $txt) {
        $rel = Get-SourceRelPath $cand
        $key = 'context:' + $rel
        $rec = New-InputRecord -Key $key -RelPath $rel -Content $txt
        $inputs += $rec
        $inputMap[$key] = $rec
        foreach ($b in (Get-BlockNames $templateText)) {
            $inner = Get-BlockText -Text $txt -Name $b
            if ($inner) { $contextBlocks[$b] = @($contextBlocks[$b]) + @([pscustomobject]@{ Text = $inner; Ref = $rec }) }
        }
    }
}

# Decision pointers (two independent logs; never merged).
$decisionPointers = @()
foreach ($dRel in @('.harness/DECISIONS.md', 'docs/DECISIONS.md')) {
    $dFull = Join-Path $ProjectFull $dRel
    if (-not (Test-Path -LiteralPath $dFull -PathType Leaf)) { $dFull = Join-Path $RepoRoot $dRel }
    $dText = Read-Utf8Text $dFull
    if ($null -ne $dText) {
        $rec = New-InputRecord -Key ('decisions:' + $dRel) -RelPath $dRel -Content $dText
        $inputs += $rec
        $inputMap[$rec.Key] = $rec
        $decisionPointers += @(Get-DecisionPointers -Text $dText -RelPath $dRel -Sha $rec.Sha)
    }
}

# Linked issue body: explicit fixture > gh CLI > recorded offline warning.
$issueText = $null
$issueSource = ''
if ($IssueBodyPath) {
    if (-not (Test-Path -LiteralPath $IssueBodyPath -PathType Leaf)) { Write-Error "issue body fixture not found: $IssueBodyPath"; exit 2 }
    $issueText = Read-Utf8Text $IssueBodyPath
    $issueSource = Get-SourceRelPath $IssueBodyPath
    $issueRec = New-InputRecord -Key 'issue-body' -RelPath $issueSource -Content $issueText
    $inputs += $issueRec
    $inputMap['issue-body'] = $issueRec
}
elseif ($NoIssue) {
    $warnings += '-NoIssue set; linked issue body skipped (offline fallback)'
}
else {
    $issueNo = ''
    foreach ($prop in @('issue', 'issueNumber', 'githubIssue')) {
        if ($task.PSObject.Properties.Name -contains $prop -and "$($task.$prop)" -match '\d+') {
            $issueNo = [regex]::Match("$($task.$prop)", '\d+').Value; break
        }
    }
    if (-not $issueNo -and "$($task.issueUrl)" -match '/issues/(\d+)') { $issueNo = $Matches[1] }
    if (-not $issueNo) {
        $warnings += 'no linked issue number in tasks.json; issue body skipped'
    }
    else {
        $repoSlug = ''
        $projFile = Join-Path $HarnessFull 'PROJECT.md'
        $projText = Read-Utf8Text $projFile
        if ($projText -and $projText -match '(?i)(?:github\.com/)?([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)') { $repoSlug = $Matches[1] }
        $gh = Get-Command gh -ErrorAction SilentlyContinue
        if (-not $gh) { $warnings += "gh CLI unavailable; issue #$issueNo body skipped (offline fallback)" }
        elseif (-not $repoSlug) { $warnings += "issue repo unknown; issue #$issueNo body skipped (offline fallback)" }
        else {
            try {
                $out = & $gh issue view $issueNo --repo $repoSlug --json body --jq '.body' 2>$null | Out-String
                if ($LASTEXITCODE -eq 0 -and $out.Trim()) {
                    $issueText = $out.TrimEnd("`r", "`n")
                    $issueSha = Get-TextSha256 $issueText
                    $issueArtifactDir = Join-Path $HarnessFull 'evidence/issue-bodies'
                    if (-not (Test-Path -LiteralPath $issueArtifactDir)) { New-Item -ItemType Directory -Force -Path $issueArtifactDir | Out-Null }
                    $issueArtifactPath = Join-Path $issueArtifactDir ($issueSha + '.md')
                    if (-not (Test-Path -LiteralPath $issueArtifactPath -PathType Leaf)) { [System.IO.File]::WriteAllText($issueArtifactPath, $issueText, $Utf8NoBom) }
                    $issueSource = Get-SourceRelPath $issueArtifactPath
                    $issueRec = New-InputRecord -Key 'issue-body' -RelPath $issueSource -Content $issueText
                    $inputs += $issueRec
                    $inputMap['issue-body'] = $issueRec
                }
                else { $warnings += "gh issue view #$issueNo returned no body; skipped (offline fallback)" }
            }
            catch { $warnings += "gh issue view #$issueNo failed; skipped (offline fallback)" }
        }
    }
}

# Stable ordering of all inputs by key.
$inputs = @($inputs | Sort-Object Key)
$patterns = @(Get-ProtectedPatterns $NeverCompressPath)

# --- compose six blocks -------------------------------------------------------------
$blockNames = @(Get-BlockNames $templateText)
$taskRef = $inputMap['tasks.json']
$blockLines = @{}
$blockRefs = @{}

$blockLines['domain'] = @(
    "Task: $($task.id) - $($task.title)",
    "Status: $($task.status) | Priority: $($task.priority) | Agent: $($task.agent)",
    "Deps: $(@($task.deps) -join ', ')",
    "Description: $($task.description)",
    "Expected outcome: $($task.outcome)"
)
$blockRefs['domain'] = @($taskRef)

$ptrLines = @()
foreach ($p in ($decisionPointers | Sort-Object RelPath, Line)) {
    $ptrLines += "- $($p.Id) -> $($p.RelPath):$($p.Line) sha256=$($p.Sha) ($($p.Head))"
}
if (-not $ptrLines.Count) { $ptrLines += '- (no D-entries in .harness/DECISIONS.md or docs/DECISIONS.md)' }
$blockLines['decisions'] = $ptrLines
$blockRefs['decisions'] = @($inputs | Where-Object { $_.Key -like 'decisions:*' })

$refLines = @()
foreach ($inp in $inputs) { $refLines += "- $($inp.RelPath) sha256=$($inp.Sha)" }
foreach ($f in (@($task.files) | Where-Object { $_ } | Sort-Object)) { $refLines += "- task file: $f" }
$blockLines['canonical_refs'] = $refLines
$blockRefs['canonical_refs'] = @($inputs)

$blockLines['code_context'] = @(
    "Files in scope: $(@($task.files) -join ', ')",
    "Template order: $($blockNames -join ', ')"
)
$blockRefs['code_context'] = @($taskRef, $inputMap['template'])

$specLines = @()
if ($task.accept) { $specLines += "Acceptance criteria: $($task.accept)" }
if ($task.notes) { $specLines += "Notes: $($task.notes)" }
foreach ($v in @($task.verification)) {
    $specLines += "stage $($v.stage): $($v.result)$(if ($v.note) { " - $($v.note)" })$(if ($v.evidence) { " [evidence: $($v.evidence)]" })"
}
if ($issueText) { $specLines += @('Linked issue body (verbatim):', $issueText) }
$blockLines['specifics'] = $specLines
$blockRefs['specifics'] = @($taskRef) + @(if ($inputMap.ContainsKey('issue-body')) { $inputMap['issue-body'] })

$deferredLines = @('- (none)')
$blockRefs['deferred'] = @($taskRef)
if ($warnings.Count) {
    $blockLines['deferred'] = @('Offline / skipped inputs:') + @($warnings | ForEach-Object { "- $_" })
}
$blockRefs['deferred'] = @($inputMap['never-compress'])

# Merge six-block CONTEXT.md content verbatim (no truncation, protected lines intact).
foreach ($b in $blockNames) {
    foreach ($cb in @($contextBlocks[$b])) {
        $blockLines[$b] = @($blockLines[$b]) + @('---', $cb.Text)
        $blockRefs[$b] = @($blockRefs[$b]) + @($cb.Ref)
    }
    $blockRefs[$b] = @($blockRefs[$b] | Sort-Object Key -Unique)
}

# --- render deterministic document --------------------------------------------------
$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("# Task Context - $Id")
[void]$sb.AppendLine('<!-- deterministic output of tools/context-compiler.ps1; no timestamps in hashed content -->')
[void]$sb.AppendLine('')
[void]$sb.AppendLine("<!-- source: $(Format-SourceTag $inputs) -->")
[void]$sb.AppendLine('')
foreach ($b in $blockNames) {
    [void]$sb.AppendLine("<$b>")
    [void]$sb.AppendLine("<!-- source: $(Format-SourceTag $blockRefs[$b]) -->")
    $body = Join-Lines $blockLines[$b]
    if ($body) { [void]$sb.AppendLine($body) }
    else { [void]$sb.AppendLine('- (none)') }
    [void]$sb.AppendLine("</$b>")
    [void]$sb.AppendLine('')
}
[void]$sb.AppendLine('## Source provenance')
[void]$sb.AppendLine('<!-- source: tools/context-never-compress.json sha256=' + $inputMap['never-compress'].Sha + ' -->')
[void]$sb.AppendLine('')
foreach ($inp in $inputs) {
    [void]$sb.AppendLine("- $($inp.Key): $($inp.RelPath) sha256=$($inp.Sha)")
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Never-compress coverage')
[void]$sb.AppendLine('<!-- source: ' + $inputMap['never-compress'].RelPath + ' sha256=' + $inputMap['never-compress'].Sha + ' -->')
[void]$sb.AppendLine('')
$protected = 0
foreach ($line in ($sb.ToString() -split "`n")) {
    if (Test-NeverCompressLine -Line $line -Patterns $patterns) { $protected++ }
}
[void]$sb.AppendLine("- protected categories: $(@($patterns | ForEach-Object { $_.Category } | Sort-Object -Unique) -join ', ')")
[void]$sb.AppendLine("- protected lines present verbatim: $protected")
[void]$sb.AppendLine('')

$rendered = ($sb.ToString() -replace "`r`n", "`n")
$outputHash = Get-TextSha256 $rendered
$outPath = Join-Path $OutFull 'CONTEXT.md'

$inputHashes = [ordered]@{}
foreach ($inp in $inputs) { $inputHashes[$inp.Key] = $inp.Sha }

$indexEntries = [ordered]@{}
if (Test-Path -LiteralPath $IndexFull -PathType Leaf) {
    try {
        $existing = (Read-Utf8Text $IndexFull) | ConvertFrom-Json
        if ($existing -and $existing.entries) {
            foreach ($prop in $existing.entries.PSObject.Properties) { $indexEntries[$prop.Name] = $prop.Value }
        }
    }
    catch { $warnings += 'existing context-index.json unreadable; rebuilding entry' }
}

$needBuild = $Force
$oldEntry = if ($indexEntries.Contains($Id)) { $indexEntries[$Id] } else { $null }
if ($null -ne $oldEntry) {
    $sameInputs = $true
    foreach ($k in $inputHashes.Keys) {
        if (-not $oldEntry.inputHashes -or $oldEntry.inputHashes.PSObject.Properties[$k].Value -ne $inputHashes[$k]) { $sameInputs = $false; break }
    }
    $oldKeys = @($oldEntry.inputHashes.PSObject.Properties.Name | Sort-Object)
    $newKeys = @($inputHashes.Keys | Sort-Object)
    if (($oldKeys -join ',') -ne ($newKeys -join ',')) { $sameInputs = $false }
    $existingOut = Read-Utf8Text $outPath
    if (-not $sameInputs -or $null -eq $existingOut -or (Get-TextSha256 ($existingOut -replace "`r`n", "`n")) -ne $oldEntry.outputHash -or $outputHash -ne $oldEntry.outputHash) {
        $needBuild = $true
    }
}
else { $needBuild = $true }

$status = 'up-to-date'
if ($needBuild) {
    if (-not (Test-Path -LiteralPath $OutFull)) { New-Item -ItemType Directory -Force -Path $OutFull | Out-Null }
    $idxParent = Split-Path -Parent $IndexFull
    if (-not (Test-Path -LiteralPath $idxParent)) { New-Item -ItemType Directory -Force -Path $idxParent | Out-Null }
    [System.IO.File]::WriteAllText($outPath, $rendered, $Utf8NoBom)
    $entry = [pscustomobject]@{
        taskId      = $Id
        inputHashes = $inputHashes
        outputHash  = $outputHash
        builtAt     = (Get-Date).ToUniversalTime().ToString('o')
    }
    $indexEntries[$Id] = $entry
    $ordered = [ordered]@{}
    foreach ($k in (@($indexEntries.Keys) | Sort-Object)) { $ordered[$k] = $indexEntries[$k] }
    $indexJson = ([ordered]@{ version = 1; entries = $ordered } | ConvertTo-Json -Depth 8)
    [System.IO.File]::WriteAllText($IndexFull, ($indexJson -replace "`r`n", "`n") + "`n", $Utf8NoBom)
    $status = 'built'
}

$result = [pscustomobject]@{
    Status       = $status
    TaskId       = $Id
    Output       = Get-SourceRelPath $outPath
    OutputHash   = $outputHash
    OutputBytes  = $Utf8NoBom.GetByteCount($rendered)
    InputCount   = $inputs.Count
    DecisionPtrs = $decisionPointers.Count
    Protected    = $protected
    Warnings     = @($warnings)
}
if ($Json) { $result | ConvertTo-Json -Depth 6 }
else {
    Write-Output "Context compiler [$status]: $Id -> $($result.Output) ($($result.OutputBytes) bytes, sha256=$outputHash, $($inputs.Count) inputs, $($decisionPointers.Count) decision pointers)"
    foreach ($w in $warnings) { Write-Output "WARN: $w" }
}
exit 0
