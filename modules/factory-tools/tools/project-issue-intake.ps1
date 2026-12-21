<#
.SYNOPSIS
  Project-to-board improvement intake (T304 / issue #350).

.DESCRIPTION
  Scans the central project registry and, for every registered project, reads
  ONLY its harness state - .harness/journal.jsonl, .harness/tasks.json,
  .harness/PROJECT.md, .harness/engine-pin and evidence-directory metadata -
  strictly READ-ONLY. The source project is never written to: no tasks, no
  marker files, no config/session edits, no commits.

  Rule-based signals (deterministic, no model involved):
    * verify-fail-repeat - a task with 2+ verify-fail journal events
    * task-blocked       - a Blocked task with its escalation note
    * task-failed        - a Failed task with its escalation note
    * engine-drift       - engine-pin / version string disagrees with the repo engine
    * manual             - an operator-supplied candidate file (-Candidates)

  Every signal becomes a deterministic proposal record: source project, source
  task/evidence path, signal type, a minimal REDACTED evidence excerpt, a
  suggested issue title/body and a dedupe key. Proposals are deduplicated
  against existing GitHub issues in Blueblade11/oc-factory-whip with
  `gh issue list --state all --limit N --search <key>` (or a canned
  -IssuesJson list for hermetic runs).

  Output (always factory-side -OutDir, never under a project root):
    proposals.json, proposals.md
    apply-receipt.json, ack.txt   (only with -Apply)

  DEFAULT IS A DRY RUN: no GitHub writes, no board writes. With -Apply (and an
  explicit -ApprovedBy approval) the tool files `gh issue create` and adds a
  tracking task to -BoardProject via `harness.ps1 add`, cross-linking the issue
  and the board id. A compact ack (issue URL + board id + status) is emitted;
  the full proposal never leaves the factory-side OutDir.

  Fail closed: malformed registry/board JSON, unreadable paths and failed
  dedupe queries abort with an error - nothing is skipped silently and nothing
  is applied after a failure.

.PARAMETER Registry
  Central project registry (default: <home>/.config/opencode/orchestration/state/projects.json).

.PARAMETER OutDir
  Factory-side output directory. Required. Refused when it is inside a registered project.

.PARAMETER Candidates
  Optional JSON candidate files (object or array): title (required), body,
  evidence, project, task, key. Manual candidates for the orchestrator's judgment.

.PARAMETER Gh
  gh executable/script used for dedupe and -Apply (default: gh).

.PARAMETER IssuesJson
  Canned issue list (JSON array: number,title,state,url,body) - replaces every gh
  read call. Used by hermetic tests; -Apply still uses -Gh to create issues.

.PARAMETER Repo
  GitHub repository for intake issues (default: Blueblade11/oc-factory-whip).

.PARAMETER Limit
  `gh issue list --limit` value (default 200).

.PARAMETER Apply
  File issues and board tasks. Requires -ApprovedBy. Without it: dry run.

.PARAMETER ApprovedBy
  Explicit approval identity (orchestrator/human). Required with -Apply and
  recorded in the receipt.

.PARAMETER BoardProject
  Harness board that receives tracking tasks on -Apply (default: this factory
  repo). A proposal whose source project IS the board project is refused - the
  source project is never written to.

.PARAMETER Harness
  harness.ps1 used for `add` (default: the engine resolved from this repo/live layout).

.PARAMETER EngineVersion
  Factory engine version used for drift detection (default: parsed from harness.ps1).

.PARAMETER MaxExcerpt
  Maximum length of a redacted evidence excerpt (default 200).

.PARAMETER Json
  Emit the run summary as JSON on stdout.

  Exit codes: 0 = ok, 1 = fail-closed processing error, 2 = usage/IO error.
  Compatible with Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Registry,
    [string]$OutDir,
    [string[]]$Candidates = @(),
    [string]$Gh = 'gh',
    [string]$IssuesJson,
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [int]$Limit = 200,
    [switch]$Apply,
    [string]$ApprovedBy,
    [string]$Harness,
    [string]$BoardProject,
    [string]$EngineVersion,
    [int]$MaxExcerpt = 200,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:IntakeUtf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-IntakeError {
    param([string]$Message)
    [Console]::Error.WriteLine("[project-issue-intake][ERROR] $Message")
}

function Write-IntakeWarn {
    param([string]$Message)
    [Console]::Error.WriteLine("[project-issue-intake][WARN] $Message")
}

# ---------------------------------------------------------------- paths / layout

function Get-IntakeRepoRoot {
    # Repo root from this script's location: module checkout, live install or legacy checkout.
    $root = Split-Path -Parent $PSScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'modules'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'modules')) { $root = $candidate }
    }
    return $root
}

function Get-IntakeEnginePath {
    param([string]$Root)
    $moduleEngine = Join-Path $Root 'modules\factory-core\engine\harness.ps1'
    if (Test-Path -LiteralPath $moduleEngine -PathType Leaf) { return $moduleEngine }
    $liveEngine = Join-Path $Root 'orchestration\harness\harness.ps1'
    if (Test-Path -LiteralPath $liveEngine -PathType Leaf) { return $liveEngine }
    return ''
}

function Read-IntakeEngineVersion {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $m = [regex]::Match((Get-Content -LiteralPath $Path -Raw -Encoding UTF8), "EngineVersion\s*=\s*'([^']+)'")
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-IntakePathKey {
    # Canonical comparison key: absolute, forward slashes, no trailing separator, lowercase.
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $full = $full.Replace('/', '\').TrimEnd('\')
    if ($full -match '^[A-Za-z]:$') { $full += '\' }
    return $full.ToLowerInvariant()
}

function Test-IntakePathUnder {
    # True when Child is Parent or lies inside it (case-insensitive, separator-safe).
    param([string]$Child, [string]$Parent)
    $c = Get-IntakePathKey $Child
    $p = Get-IntakePathKey $Parent
    if ($c -eq $p) { return $true }
    $prefix = $p
    if (-not $prefix.EndsWith('\')) { $prefix += '\' }
    return $c.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

# ---------------------------------------------------------------- text hygiene

function Protect-IntakeText {
    # Redacts secrets/identifiers from any text that can reach an output file or
    # an issue. -MaxLength > 0 additionally collapses whitespace and truncates
    # to the smallest useful single-line excerpt.
    param([string]$Text, [int]$MaxLength = 0)
    if ($null -eq $Text) { return '' }
    $t = [string]$Text
    $t = [regex]::Replace($t, '(?i)\b(api[-_]?key|token|secret|password|passwd|authorization)\b\s*[:=]\s*("[^"]*"|''[^'']*''|[^\s,;]+)', '$1=<redacted>')
    $t = [regex]::Replace($t, '\bgh[pousr]_[A-Za-z0-9]{20,}\b', '<redacted-token>')
    $t = [regex]::Replace($t, '\bgithub_pat_[A-Za-z0-9_]{20,}\b', '<redacted-token>')
    $t = [regex]::Replace($t, '\bsk-[A-Za-z0-9_-]{16,}\b', '<redacted-token>')
    $t = [regex]::Replace($t, '(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+', 'Bearer <redacted>')
    $t = [regex]::Replace($t, '\b(ses|req|msg|user)_[A-Za-z0-9]{6,}\b', '$1_<redacted>')
    $t = [regex]::Replace($t, '([A-Za-z]:\\Users\\)[^\\\s]+', '$1<user>')
    $t = [regex]::Replace($t, '(?i)([\\/])[^\\/\s]*(api[-_]?key|token|secret|credential)[^\\/\s]*', '$1<redacted>')
    if ($MaxLength -gt 0) {
        $t = ($t -replace '\s+', ' ').Trim()
        if ($t.Length -gt $MaxLength) { $t = $t.Substring(0, $MaxLength) + '...' }
    }
    return $t
}

function Get-IntakeSlug {
    param([string]$Text)
    if ($null -eq $Text) { return 'x' }
    $s = ($Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $s) { return 'x' }
    return $s
}

function Get-IntakeShortHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes([string]$Text))
    }
    finally { $sha.Dispose() }
    $hex = (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    return $hex.Substring(0, 6)
}

function Get-IntakeField {
    # Safe JSON object field access (never throws, returns '' for absent values).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return '' }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return ''
    }
    if ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return ''
}

# ---------------------------------------------------------------- registry / board

function Read-IntakeRegistry {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "registry not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $reg = $raw | ConvertFrom-Json }
    catch { throw "malformed registry JSON ($Path): $($_.Exception.Message)" }
    if ($null -eq $reg -or -not $reg.PSObject.Properties['projects']) { throw "registry has no 'projects' array: $Path" }
    $seen = @{}
    $out = @()
    foreach ($entry in @($reg.projects)) {
        $entryPath = [string](Get-IntakeField $entry 'path')
        if ([string]::IsNullOrWhiteSpace($entryPath)) {
            throw "registry entry without a 'path' value: $Path"
        }
        $full = [System.IO.Path]::GetFullPath($entryPath)
        $key = Get-IntakePathKey $full
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $out += $full
    }
    return @($out | Sort-Object)
}

function Read-IntakeBoard {
    param([string]$BoardProject)
    if (-not (Test-Path -LiteralPath $BoardProject -PathType Container)) { throw "board project not found: $BoardProject" }
    $tasksPath = Join-Path (Join-Path $BoardProject '.harness') 'tasks.json'
    if (-not (Test-Path -LiteralPath $tasksPath -PathType Leaf)) { throw "board tasks.json not found: $tasksPath" }
    try { $board = Get-Content -LiteralPath $tasksPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { throw "board tasks.json is malformed ($tasksPath): $($_.Exception.Message)" }
    if ($null -eq $board -or -not $board.PSObject.Properties['tasks']) { throw "board tasks.json has no 'tasks' array: $tasksPath" }
    return $board
}

function Get-IntakeNextBoardId {
    param($Board)
    $next = 1
    foreach ($t in @($Board.tasks)) {
        $id = [string](Get-IntakeField $t 'id')
        $m = [regex]::Match($id, '^T(\d+)$')
        if ($m.Success) { $next = [Math]::Max($next, [int]$m.Groups[1].Value + 1) }
    }
    return ('T{0:d3}' -f $next)
}

function Get-IntakeBoardIdAfter {
    param([string]$BoardId)
    $m = [regex]::Match($BoardId, '^T(\d+)$')
    if (-not $m.Success) { throw "unexpected board id '$BoardId'" }
    return ('T{0:d3}' -f ([int]$m.Groups[1].Value + 1))
}

# ---------------------------------------------------------------- project scan

function Get-IntakeEvidenceMeta {
    # Directory METADATA only (file count / total bytes); evidence content is never read.
    param([string]$HarnessDir, [string]$TaskId)
    $dir = Join-Path (Join-Path $HarnessDir 'evidence') $TaskId
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction Stop)
    $bytes = [long]0
    foreach ($f in $files) { $bytes += [long]$f.Length }
    return [ordered]@{ path = ".harness/evidence/$TaskId"; files = $files.Count; bytes = $bytes }
}

function Get-IntakeEngineDriftReason {
    # Same semantics as the harness engine-pin gate: '>=X.Y[.Z]' minimum, bare 'X.Y[.Z]' exact.
    param([string]$Declared, [string]$Engine)
    if ([string]::IsNullOrWhiteSpace($Declared)) { return 'engine version declaration is empty' }
    try { $engineVersion = [version]$Engine } catch { return "factory engine version is unparseable: '$Engine'" }
    $mMin = [regex]::Match($Declared.Trim(), '^>=\s*(\d+(?:\.\d+){0,2})$')
    if ($mMin.Success) {
        $required = [version]$mMin.Groups[1].Value
        if ($engineVersion -lt $required) { return "pin requires >=$required but the factory engine is $Engine" }
        return $null
    }
    $mExact = [regex]::Match($Declared.Trim(), '^\d+(?:\.\d+){0,2}$')
    if ($mExact.Success) {
        $required = [version]$Declared.Trim()
        if ($engineVersion -ne $required) { return "pin requires exact $required but the factory engine is $Engine" }
        return $null
    }
    return "engine version format not recognised: '$Declared'"
}

function New-IntakeProposal {
    param(
        [string]$Signal,
        [string]$ProjectPath,
        [string]$ProjectName,
        [string]$TaskId,
        [string]$SourcePath,
        [string]$SourceRelative,
        [string]$EvidenceText,
        [string]$Summary,
        [string]$Action,
        [int]$MaxExcerpt,
        [string]$Key
    )
    $shortSignal = @{
        'verify-fail-repeat' = 'verifyfail'
        'task-blocked'       = 'blocked'
        'task-failed'        = 'failed'
        'engine-drift'       = 'enginedrift'
        'manual'             = 'manual'
    }
    $token = $Signal
    if ($shortSignal.ContainsKey($Signal)) { $token = $shortSignal[$Signal] }
    if (-not $Key) {
        $slug = Get-IntakeSlug $ProjectName
        $hash = Get-IntakeShortHash (Get-IntakePathKey $ProjectPath)
        $suffix = 'project'
        if ($TaskId) { $suffix = Get-IntakeSlug $TaskId }
        if ($Signal -eq 'engine-drift') { $suffix = 'engine' }
        $Key = "intake-$token-$slug-$hash-$suffix"
    }
    $evidence = Protect-IntakeText -Text $EvidenceText -MaxLength $MaxExcerpt
    $summary = Protect-IntakeText -Text $Summary -MaxLength 160
    $action = Protect-IntakeText -Text $Action
    $title = "[$Key] $summary"
    $proposal = [ordered]@{
        key            = $Key
        signal         = $Signal
        project        = $ProjectPath
        projectName    = $ProjectName
        task           = $(if ($TaskId) { $TaskId } else { $null })
        source         = $SourcePath
        sourceRelative = $SourceRelative
        evidence       = $evidence
        summary        = $summary
        action         = $action
        title          = $title
        body           = ''
        dedupe         = [ordered]@{ state = 'not-checked'; issue = $null; url = $null }
    }
    $proposal.body = New-IntakeIssueBody -Proposal $proposal
    return $proposal
}

function New-IntakeIssueBody {
    param($Proposal, [string]$BoardId)
    $lines = @()
    $lines += "<!-- intake-key: $($Proposal.key) -->"
    $lines += ''
    $lines += "## Intake proposal: $($Proposal.signal)"
    $lines += ''
    $lines += "- **Intake key:** ``$($Proposal.key)``"
    $lines += "- **Source project:** ``$($Proposal.projectName)``"
    if ($Proposal.task) { $lines += "- **Source task:** ``$($Proposal.task)``" } else { $lines += '- **Source task:** n/a' }
    $lines += "- **Source evidence:** ``$($Proposal.sourceRelative)``"
    if ($BoardId) { $lines += "- **Board task:** ``$BoardId``" }
    $lines += ''
    $lines += '### Evidence'
    $lines += ''
    $excerpt = [string]$Proposal.evidence
    if (-not $excerpt) { $excerpt = '(no excerpt)' }
    $lines += '> ' + ($excerpt -replace "`r?`n", "`n> ")
    $lines += ''
    $lines += '### Suggested action'
    $lines += ''
    $lines += [string]$Proposal.action
    $lines += ''
    $lines += '---'
    $lines += '_Proposed by `project-issue-intake.ps1` from harness state (rule-based signal). Filed only after orchestrator approval._'
    # Defence in depth (F1): every field is already redacted at proposal creation,
    # but the assembled body is the last thing that can reach GitHub - redact it
    # again so no free-text path can leak a secret.
    return (Protect-IntakeText -Text ($lines -join "`n"))
}

function Read-IntakeProject {
    # READ-ONLY scan of one project. Never opens a project file for writing.
    param([string]$ProjectPath, [int]$MaxExcerpt, [string]$RepoEngineVersion)
    $name = Split-Path -Leaf ($ProjectPath.TrimEnd('\', '/'))
    $proposals = @()
    $errors = @()
    $result = [ordered]@{ path = $ProjectPath; name = $name; proposals = @(); errors = @() }

    if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
        $result.errors = @("project path is not a readable directory: $ProjectPath")
        return $result
    }
    $harnessDir = Join-Path $ProjectPath '.harness'
    if (-not (Test-Path -LiteralPath $harnessDir -PathType Container)) {
        $result.errors = @("no .harness directory in registered project: $ProjectPath")
        return $result
    }
    $tasksPath = Join-Path $harnessDir 'tasks.json'
    $journalPath = Join-Path $harnessDir 'journal.jsonl'

    $board = $null
    if (-not (Test-Path -LiteralPath $tasksPath -PathType Leaf)) {
        $errors += "missing .harness/tasks.json: $ProjectPath"
    }
    else {
        try {
            $board = Get-Content -LiteralPath $tasksPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -eq $board -or -not $board.PSObject.Properties['tasks']) {
                $errors += ".harness/tasks.json has no 'tasks' array: $ProjectPath"
            }
        }
        catch { $errors += ".harness/tasks.json is malformed ($ProjectPath): $($_.Exception.Message)" }
    }
    if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
        $errors += "missing .harness/journal.jsonl: $ProjectPath"
    }
    if ($errors.Count -gt 0) { $result.errors = @($errors); return $result }

    # journal: verify-fail repetition (metadata only, no writes)
    $verifyFails = @{}
    $lineNo = 0
    try {
        foreach ($line in [System.IO.File]::ReadLines($journalPath)) {
            $lineNo++
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $ev = $line | ConvertFrom-Json }
            catch { $errors += "journal.jsonl line ${lineNo} is not valid JSON: $ProjectPath"; continue }
            if ($null -eq $ev -or -not $ev.PSObject.Properties['cmd']) {
                $errors += "journal.jsonl line ${lineNo} has no 'cmd' field: $ProjectPath"
                continue
            }
            if ([string]$ev.cmd -ne 'verify-fail') { continue }
            $taskId = [string](Get-IntakeField $ev 'task')
            if (-not $taskId) { $errors += "journal.jsonl line ${lineNo}: verify-fail without a task id: $ProjectPath"; continue }
            if (-not $verifyFails.ContainsKey($taskId)) { $verifyFails[$taskId] = @{ count = 0; last = '' } }
            $verifyFails[$taskId].count++
            $detail = [string](Get-IntakeField $ev 'detail')
            if ($detail) { $verifyFails[$taskId].last = $detail }
        }
    }
    catch { $errors += "cannot read .harness/journal.jsonl ($ProjectPath): $($_.Exception.Message)" }

    if ($errors.Count -gt 0) { $result.errors = @($errors); return $result }

    foreach ($taskId in @($verifyFails.Keys | Sort-Object)) {
        $info = $verifyFails[$taskId]
        if ($info.count -lt 2) { continue }
        $excerpt = "verify-fail x$($info.count)"
        if ($info.last) { $excerpt += ": $($info.last)" }
        $proposals += New-IntakeProposal -Signal 'verify-fail-repeat' -ProjectPath $ProjectPath -ProjectName $name `
            -TaskId $taskId -SourcePath (Join-Path $harnessDir 'journal.jsonl') -SourceRelative '.harness/journal.jsonl' `
            -EvidenceText $excerpt -Summary "repeated verify-fail x$($info.count) on $taskId" `
            -Action 'Inspect the task''s verification evidence, root-cause the repeated failure and either fix it or re-scope the task.' `
            -MaxExcerpt $MaxExcerpt
    }

    # board: Failed / Blocked tasks with their escalation note
    foreach ($t in @($board.tasks | Sort-Object { [string](Get-IntakeField $_ 'id') })) {
        $taskId = [string](Get-IntakeField $t 'id')
        if (-not $taskId) { continue }
        $status = [string](Get-IntakeField $t 'status')
        if (@('Blocked', 'Failed') -notcontains $status) { continue }
        $excerpt = ''
        $blockReason = [string](Get-IntakeField $t 'blockReason')
        $notes = [string](Get-IntakeField $t 'notes')
        if ($blockReason) { $excerpt = "blockReason: $blockReason" }
        elseif ($notes) { $excerpt = "notes: $notes" }
        else { $excerpt = "status=$status (no escalation note recorded)" }
        $attempts = [string](Get-IntakeField $t 'attempts')
        $maxAttempts = [string](Get-IntakeField $t 'maxAttempts')
        if ($attempts -ne '') { $excerpt += " attempts=$attempts"; if ($maxAttempts -ne '') { $excerpt += "/$maxAttempts" } }
        $evMeta = $null
        try { $evMeta = Get-IntakeEvidenceMeta -HarnessDir $harnessDir -TaskId $taskId }
        catch { $errors += "cannot read evidence metadata for ${taskId} ($ProjectPath): $($_.Exception.Message)" }
        if ($evMeta) { $excerpt += " evidence=$($evMeta.path) ($($evMeta.files) file(s), $($evMeta.bytes) bytes)" }
        $signal = 'task-failed'
        if ($status -eq 'Blocked') { $signal = 'task-blocked' }
        $proposals += New-IntakeProposal -Signal $signal -ProjectPath $ProjectPath -ProjectName $name `
            -TaskId $taskId -SourcePath $tasksPath -SourceRelative '.harness/tasks.json' `
            -EvidenceText $excerpt -Summary "$status task $taskId" `
            -Action "The task is $status. Re-strategise from the recorded evidence: unblock, reopen, split or retire it." `
            -MaxExcerpt $MaxExcerpt
    }

    # engine drift: pin > tasks.json engineVersion > PROJECT.md version string
    $declared = ''
    $declSource = ''
    $pinPath = Join-Path $harnessDir 'engine-pin'
    if (Test-Path -LiteralPath $pinPath -PathType Leaf) {
        try {
            $pinRaw = Get-Content -LiteralPath $pinPath -Raw -Encoding UTF8
            $firstLine = @($pinRaw -split "`r?`n")[0].Trim()
            $declared = $firstLine
            $declSource = '.harness/engine-pin'
        }
        catch { $errors += "cannot read .harness/engine-pin ($ProjectPath): $($_.Exception.Message)" }
    }
    elseif ($board.PSObject.Properties['engineVersion'] -and [string]$board.engineVersion) {
        $declared = [string]$board.engineVersion
        $declSource = '.harness/tasks.json (engineVersion)'
    }
    else {
        $projectMd = Join-Path $harnessDir 'PROJECT.md'
        if (Test-Path -LiteralPath $projectMd -PathType Leaf) {
            try {
                $md = Get-Content -LiteralPath $projectMd -Raw -Encoding UTF8
                $m = [regex]::Match($md, '(?im)^\s*engine(?:[ _-]?version)?\s*[:=]\s*v?(\d+(?:\.\d+){1,2})\b')
                if ($m.Success) { $declared = $m.Groups[1].Value; $declSource = '.harness/PROJECT.md' }
            }
            catch { $errors += "cannot read .harness/PROJECT.md ($ProjectPath): $($_.Exception.Message)" }
        }
    }
    if ($declared) {
        $reason = Get-IntakeEngineDriftReason -Declared $declared -Engine $RepoEngineVersion
        if ($reason) {
            $proposals += New-IntakeProposal -Signal 'engine-drift' -ProjectPath $ProjectPath -ProjectName $name `
                -TaskId '' -SourcePath $pinPath -SourceRelative $declSource `
                -EvidenceText "$declSource declares '$declared'; $reason" -Summary "engine version drift in $name" `
                -Action 'Align the project engine and its pin deliberately (update the pin or update the project engine); do not edit the pin blindly.' `
                -MaxExcerpt $MaxExcerpt
        }
    }

    $result.proposals = @($proposals)
    $result.errors = @($errors)
    return $result
}

# ---------------------------------------------------------------- manual candidates

function Read-IntakeCandidateFiles {
    param([string[]]$Files, [int]$MaxExcerpt)
    $proposals = @()
    $errors = @()
    foreach ($file in @($Files)) {
        if ([string]::IsNullOrWhiteSpace($file)) { continue }
        $full = [System.IO.Path]::GetFullPath($file)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $errors += "candidate file not found: $full"; continue }
        try { $data = Get-Content -LiteralPath $full -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { $errors += "candidate file is not valid JSON ($full): $($_.Exception.Message)"; continue }
        foreach ($item in @($data)) {
            if ($null -eq $item) { continue }
            $rawTitle = [string](Get-IntakeField $item 'title')
            if ([string]::IsNullOrWhiteSpace($rawTitle)) { $errors += "candidate entry without 'title' in $full"; continue }
            $title = Protect-IntakeText -Text $rawTitle -MaxLength 120
            $evidence = [string](Get-IntakeField $item 'evidence')
            $body = [string](Get-IntakeField $item 'body')
            $projectPath = [string](Get-IntakeField $item 'project')
            $task = [string](Get-IntakeField $item 'task')
            if (-not $projectPath) { $projectPath = 'manual' }
            $projectName = 'manual'
            if ($projectPath -ne 'manual') { $projectName = Split-Path -Leaf ($projectPath.TrimEnd('\', '/')) }
            $key = ''
            if ([string](Get-IntakeField $item 'key')) { $key = 'intake-manual-' + (Get-IntakeSlug ([string](Get-IntakeField $item 'key'))) }
            else { $key = 'intake-manual-' + (Get-IntakeShortHash $title) }
            $action = $body
            if (-not $action) { $action = 'Review the candidate and decide whether to file an issue.' }
            $proposal = New-IntakeProposal -Signal 'manual' -ProjectPath $projectPath -ProjectName $projectName `
                -TaskId $task -SourcePath $full -SourceRelative (Split-Path -Leaf $full) `
                -EvidenceText $evidence -Summary $title -Action $action -MaxExcerpt $MaxExcerpt -Key $key
            if ($body) { $proposal.body = New-IntakeIssueBody -Proposal $proposal }
            $proposals += $proposal
        }
    }
    return [pscustomobject]@{ Proposals = @($proposals); Errors = @($errors) }
}

# ---------------------------------------------------------------- external calls

function Invoke-IntakeNativeCapture {
    # Runs an external command and captures stdout+stderr without letting
    # Windows PowerShell 5.1 turn native stderr into a terminating error; the
    # caller always decides from the exit code.
    param([string]$Command, [string[]]$Arguments = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $out = & $Command @Arguments 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ ExitCode = $code; Output = (($out | Out-String).Trim()) }
}

# ---------------------------------------------------------------- dedupe

function Read-IntakeIssuesJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "issues JSON not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $data = $raw | ConvertFrom-Json }
    catch { throw "issues JSON is malformed ($Path): $($_.Exception.Message)" }
    if ($null -eq $data) { return @() }
    return @($data)
}

function Find-IntakeDuplicate {
    # Exact intake-key match in title/body (case-insensitive) - never fuzzy.
    param([string]$Key, $Issues)
    foreach ($issue in @($Issues)) {
        if ($null -eq $issue) { continue }
        $hay = ''
        $t = Get-IntakeField $issue 'title'
        if ($t) { $hay += ' ' + [string]$t }
        $b = Get-IntakeField $issue 'body'
        if ($b) { $hay += ' ' + [string]$b }
        if ($hay.IndexOf($Key, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $issue }
    }
    return $null
}

function Get-IntakeGhIssues {
    param([string]$Gh, [string]$Repo, [int]$Limit, [string]$Key)
    $ghArgs = @('issue', 'list', '--repo', $Repo, '--state', 'all', '--limit', [string]$Limit, '--search', $Key, '--json', 'number,title,state,url,body')
    $run = Invoke-IntakeNativeCapture -Command $Gh -Arguments $ghArgs
    if ($run.ExitCode -ne 0) { throw "gh issue list failed for '$Key' (exit $($run.ExitCode)): $($run.Output)" }
    if (-not $run.Output) { return @() }
    try { $data = $run.Output | ConvertFrom-Json }
    catch { throw "gh issue list returned malformed JSON for '${Key}': $($_.Exception.Message)" }
    if ($null -eq $data) { return @() }
    return @($data)
}

# ---------------------------------------------------------------- output

function Write-IntakeTextFile {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $normalized = ([string]$Text) -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $normalized, $script:IntakeUtf8NoBom)
}

function Format-IntakeMarkdown {
    param($Report)
    $lines = @()
    $lines += '# Project issue intake'
    $lines += ''
    $lines += "- mode: $($Report.mode)"
    $lines += "- registry: $($Report.registry)"
    $lines += "- factory engine: $($Report.engineVersion)"
    $lines += "- projects: $(@($Report.projects).Count)"
    $lines += "- proposals: $(@($Report.proposals).Count)"
    $newCount = @($Report.proposals | Where-Object { $_.dedupe.state -eq 'new' }).Count
    $dupCount = @($Report.proposals | Where-Object { $_.dedupe.state -eq 'duplicate' }).Count
    $lines += "- new: $newCount, duplicate: $dupCount"
    $lines += "- errors: $(@($Report.errors).Count)"
    $lines += ''
    if (@($Report.proposals).Count -gt 0) {
        $lines += '| Key | Signal | Project | Task | Dedupe |'
        $lines += '|---|---|---|---|---|'
        foreach ($p in @($Report.proposals)) {
            $state = [string]$p.dedupe.state
            if ($p.dedupe.issue) { $state += " (#$($p.dedupe.issue))" }
            $task = '-'
            if ($p.task) { $task = [string]$p.task }
            $lines += "| $($p.key) | $($p.signal) | $($p.projectName) | $task | $state |"
        }
        $lines += ''
        $lines += '## Details'
        foreach ($p in @($Report.proposals)) {
            $lines += ''
            $lines += "### $($p.title)"
            $lines += ''
            $lines += "- source: $($p.sourceRelative)"
            $lines += "- evidence: $($p.evidence)"
        }
    }
    if (@($Report.errors).Count -gt 0) {
        $lines += ''
        $lines += '## Errors'
        foreach ($e in @($Report.errors)) { $lines += "- $e" }
    }
    return ($lines -join "`n")
}

function Write-IntakeOutputs {
    param([string]$OutDir, $Report)
    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
    Write-IntakeTextFile -Path (Join-Path $OutDir 'proposals.json') -Text ($Report | ConvertTo-Json -Depth 10)
    Write-IntakeTextFile -Path (Join-Path $OutDir 'proposals.md') -Text (Format-IntakeMarkdown -Report $Report)
}

# ---------------------------------------------------------------- apply

function Invoke-IntakeGhCreate {
    param([string]$Gh, [string]$Repo, [string]$Title, [string]$Body)
    $ghArgs = @('issue', 'create', '--repo', $Repo, '--title', $Title, '--body', $Body)
    $run = Invoke-IntakeNativeCapture -Command $Gh -Arguments $ghArgs
    if ($run.ExitCode -ne 0) { throw "gh issue create failed (exit $($run.ExitCode)): $($run.Output)" }
    $url = ''
    foreach ($line in @($run.Output -split "`r?`n")) {
        $m = [regex]::Match($line.Trim(), '^https?://\S+$')
        if ($m.Success) { $url = $m.Value }
    }
    if (-not $url) { throw "gh issue create returned no issue URL: $($run.Output)" }
    return $url
}

function Invoke-IntakeHarnessAdd {
    param([string]$HarnessPath, [string]$BoardProject, [string]$BoardId, [string]$Title, [string]$Desc)
    $hostExe = (Get-Process -Id $PID).Path
    $hArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $HarnessPath, 'add',
               '-Project', $BoardProject, '-Id', $BoardId, '-Title', $Title, '-Desc', $Desc,
               '-Agent', 'orchestrator', '-Priority', '2')
    $run = Invoke-IntakeNativeCapture -Command $hostExe -Arguments $hArgs
    if ($run.ExitCode -ne 0) { throw "harness add failed (exit $($run.ExitCode)): $($run.Output)" }
    $m = [regex]::Match($run.Output, '(?m)^(T\d+)\s*->')
    if (-not $m.Success) { throw "harness add returned no task id: $($run.Output)" }
    if ($m.Groups[1].Value -ne $BoardId) { throw "harness add allocated '$($m.Groups[1].Value)' but '$BoardId' was requested" }
    return $m.Groups[1].Value
}

function Invoke-IntakeGhComment {
    # Cross-link comment (issue -> board id). Only ever called AFTER the board
    # task really exists, so an issue never carries a link to a phantom task.
    param([string]$Gh, [string]$Url, [string]$Body)
    $ghArgs = @('issue', 'comment', $Url, '--body', $Body)
    $run = Invoke-IntakeNativeCapture -Command $Gh -Arguments $ghArgs
    if ($run.ExitCode -ne 0) { throw "gh issue comment failed (exit $($run.ExitCode)): $($run.Output)" }
}

function Invoke-IntakeApply {
    param($Proposals, [string]$BoardProject, [string]$Harness, [string]$Gh, [string]$Repo, [string]$ApprovedBy)
    $board = Read-IntakeBoard -BoardProject $BoardProject
    $nextId = Get-IntakeNextBoardId -Board $board
    $boardKey = Get-IntakePathKey $BoardProject
    $results = @()
    $ack = @()
    $failures = 0
    $stopped = $false
    foreach ($pr in @($Proposals)) {
        $url = $null
        $boardId = $null
        $boardStatus = 'not-attempted'
        $linkStatus = 'not-attempted'
        $status = ''
        $failure = $null
        if ($stopped) { $status = 'not-attempted' }
        elseif ([string]$pr.dedupe.state -eq 'duplicate') {
            $status = 'duplicate'
            if ($pr.dedupe.url) { $url = [string]$pr.dedupe.url }
        }
        elseif ((Get-IntakePathKey ([string]$pr.project)) -eq $boardKey) {
            $status = 'refused-board-is-source'
        }
        else {
            $candidateId = $nextId
            $nextId = Get-IntakeBoardIdAfter $candidateId
            try {
                # The issue is created WITHOUT a board cross-link: a link is only
                # ever written after the board task really exists (F3).
                $url = Invoke-IntakeGhCreate -Gh $Gh -Repo $Repo -Title ([string]$pr.title) -Body (New-IntakeIssueBody -Proposal $pr)
            }
            catch {
                $status = 'failed-issue-create'
                $boardStatus = 'uncreated'
                $failures++
                $stopped = $true
                $failure = Protect-IntakeText -Text $_.Exception.Message
                Write-IntakeError "apply: $($_.Exception.Message)"
            }
            if (-not $status) {
                $taskText = 'project-level'
                if ($pr.task) { $taskText = "task $($pr.task)" }
                $desc = "Intake $($pr.key) from project '$($pr.projectName)' ($taskText): $url. Source: $($pr.sourceRelative). Filed by project-issue-intake (#350)."
                try {
                    $null = Invoke-IntakeHarnessAdd -HarnessPath $Harness -BoardProject $BoardProject -BoardId $candidateId -Title ([string]$pr.title) -Desc $desc
                    $boardId = $candidateId
                    $boardStatus = 'created'
                    $status = 'filed'
                }
                catch {
                    $status = 'failed-board-add'
                    $boardStatus = 'uncreated'
                    $failures++
                    $stopped = $true
                    $failure = Protect-IntakeText -Text $_.Exception.Message
                    Write-IntakeError "apply: $($_.Exception.Message)"
                }
            }
            if ($status -eq 'filed') {
                $linkBody = "Board task: ``$boardId`` (intake ``$($pr.key)``)."
                try { Invoke-IntakeGhComment -Gh $Gh -Url $url -Body $linkBody; $linkStatus = 'linked' }
                catch {
                    $linkStatus = 'failed'
                    $failure = Protect-IntakeText -Text $_.Exception.Message
                    Write-IntakeWarn "issue $url and board task $boardId exist, but the cross-link comment failed: $($_.Exception.Message)"
                }
            }
        }
        $results += [ordered]@{
            key         = $pr.key
            signal      = $pr.signal
            project     = $pr.project
            task        = $pr.task
            status      = $status
            issueUrl    = $url
            boardId     = $boardId
            boardStatus = $boardStatus
            linkStatus  = $linkStatus
            failure     = $failure
        }
        $ackUrl = '-'
        if ($url) { $ackUrl = $url }
        $ackBoard = '-'
        if ($boardId) { $ackBoard = $boardId }
        elseif ($boardStatus -eq 'uncreated') { $ackBoard = 'uncreated' }
        $ack += ("ACK {0} board={1} status={2}" -f $ackUrl, $ackBoard, $status)
    }
    return [pscustomobject]@{ Results = @($results); Ack = @($ack); Failures = $failures }
}

# ---------------------------------------------------------------- main

if (-not $OutDir) { Write-IntakeError 'missing -OutDir (a factory-side output directory is required)'; exit 2 }
if ($Limit -le 0) { Write-IntakeError "-Limit must be positive (got $Limit)"; exit 2 }
if ($MaxExcerpt -le 0) { Write-IntakeError "-MaxExcerpt must be positive (got $MaxExcerpt)"; exit 2 }

$layoutRoot = Get-IntakeRepoRoot
if (-not $Registry) {
    $homeDir = $env:USERPROFILE
    if (-not $homeDir) { $homeDir = $HOME }
    $Registry = Join-Path $homeDir '.config\opencode\orchestration\state\projects.json'
}
$Registry = [System.IO.Path]::GetFullPath($Registry)
$outFull = [System.IO.Path]::GetFullPath($OutDir)

try { $projectPaths = @(Read-IntakeRegistry -Path $Registry) }
catch { Write-IntakeError $_.Exception.Message; exit 2 }
foreach ($pp in $projectPaths) {
    if (Test-IntakePathUnder -Child $outFull -Parent $pp) {
        Write-IntakeError "OutDir must be outside every registered project (it is inside '$pp'): $outFull"
        exit 2
    }
}

if (-not $EngineVersion) {
    $enginePath = Get-IntakeEnginePath -Root $layoutRoot
    if ($enginePath) { $EngineVersion = Read-IntakeEngineVersion -Path $enginePath }
}
if (-not $EngineVersion) { Write-IntakeError 'cannot resolve the factory engine version (pass -EngineVersion)'; exit 2 }
if ($EngineVersion -notmatch '^\d+(\.\d+){1,2}$') { Write-IntakeError "invalid -EngineVersion '$EngineVersion'"; exit 2 }

if ($Apply) {
    $ApprovedBy = ([string]$ApprovedBy).Trim()
    if (-not $ApprovedBy) { Write-IntakeError '-Apply requires explicit approval: pass a non-empty -ApprovedBy <orchestrator|human>' ; exit 2 }
    if (-not $BoardProject) { $BoardProject = $layoutRoot }
    $BoardProject = [System.IO.Path]::GetFullPath($BoardProject)
    try { $null = Read-IntakeBoard -BoardProject $BoardProject }
    catch { Write-IntakeError $_.Exception.Message; exit 2 }
    if (-not $Harness) { $Harness = Get-IntakeEnginePath -Root $layoutRoot }
    if (-not $Harness -or -not (Test-Path -LiteralPath $Harness -PathType Leaf)) {
        Write-IntakeError "-Apply requires harness.ps1 (pass -Harness); resolved: '$Harness'"
        exit 2
    }
    $Harness = [System.IO.Path]::GetFullPath($Harness)
}

$scanResults = @()
$errors = @()
foreach ($pp in $projectPaths) {
    $r = Read-IntakeProject -ProjectPath $pp -MaxExcerpt $MaxExcerpt -RepoEngineVersion $EngineVersion
    $scanResults += $r
    $errors += @($r.errors)
}
$candidatesResult = Read-IntakeCandidateFiles -Files $Candidates -MaxExcerpt $MaxExcerpt
$errors += @($candidatesResult.Errors)

$proposals = @()
foreach ($r in $scanResults) { $proposals += @($r.proposals) }
$proposals += @($candidatesResult.Proposals)
$proposals = @($proposals | Sort-Object { [string]$_.key })

$mode = 'dry-run'
if ($Apply) { $mode = 'apply' }
$report = [ordered]@{
    version       = 1
    tool          = 'project-issue-intake'
    mode          = $mode
    registry      = $Registry
    engineVersion = $EngineVersion
    repo          = $Repo
    applied       = $false
    projects      = @($scanResults | ForEach-Object {
        [ordered]@{ path = $_.path; name = $_.name; proposals = @($_.proposals).Count; errors = @($_.errors).Count }
    })
    errors        = @($errors)
    proposals     = @($proposals)
}

if ($errors.Count -gt 0) {
    try { Write-IntakeOutputs -OutDir $outFull -Report $report }
    catch { Write-IntakeError "cannot write outputs to ${outFull}: $($_.Exception.Message)"; exit 2 }
    foreach ($e in $errors) { Write-IntakeError $e }
    Write-IntakeError "intake aborted before dedupe: $($errors.Count) error(s); nothing was applied"
    exit 1
}

$useIssuesJson = -not [string]::IsNullOrEmpty($IssuesJson)
$issuesCache = @()
if ($useIssuesJson) {
    try { $issuesCache = @(Read-IntakeIssuesJson -Path $IssuesJson) }
    catch { Write-IntakeError $_.Exception.Message; exit 1 }
}
foreach ($pr in $proposals) {
    try {
        if ($useIssuesJson) { $found = Find-IntakeDuplicate -Key ([string]$pr.key) -Issues $issuesCache }
        else {
            $issues = Get-IntakeGhIssues -Gh $Gh -Repo $Repo -Limit $Limit -Key ([string]$pr.key)
            $found = Find-IntakeDuplicate -Key ([string]$pr.key) -Issues $issues
        }
    }
    catch { Write-IntakeError "dedupe failed: $($_.Exception.Message)"; exit 1 }
    if ($null -ne $found) {
        $number = Get-IntakeField $found 'number'
        $url = Get-IntakeField $found 'url'
        $pr.dedupe = [ordered]@{ state = 'duplicate'; issue = $(if ($number -ne '') { [int]$number } else { $null }); url = $(if ($url) { [string]$url } else { $null }) }
    }
    else { $pr.dedupe = [ordered]@{ state = 'new'; issue = $null; url = $null } }
}
$report.proposals = @($proposals)

try { Write-IntakeOutputs -OutDir $outFull -Report $report }
catch { Write-IntakeError "cannot write outputs to ${outFull}: $($_.Exception.Message)"; exit 2 }

$newCount = @($proposals | Where-Object { $_.dedupe.state -eq 'new' }).Count
$dupCount = @($proposals | Where-Object { $_.dedupe.state -eq 'duplicate' }).Count
if (-not $Apply) {
    $summary = [ordered]@{
        mode = $mode; projects = $projectPaths.Count; proposals = $proposals.Count
        new = $newCount; duplicates = $dupCount; errors = 0; outDir = $outFull
    }
    if ($Json) { Write-Output ($summary | ConvertTo-Json -Depth 4) }
    else { Write-Host "[project-issue-intake] dry-run: $($proposals.Count) proposal(s) ($newCount new, $dupCount duplicate) -> $outFull" }
    exit 0
}

$applyResult = Invoke-IntakeApply -Proposals $proposals -BoardProject $BoardProject -Harness $Harness -Gh $Gh -Repo $Repo -ApprovedBy $ApprovedBy
$report.applied = ($applyResult.Failures -eq 0)
$receipt = [ordered]@{
    version      = 1
    tool         = 'project-issue-intake'
    mode         = 'apply'
    approvedBy   = $ApprovedBy
    repo         = $Repo
    boardProject = $BoardProject
    failures     = $applyResult.Failures
    results      = @($applyResult.Results)
    ack          = @($applyResult.Ack)
}
try {
    Write-IntakeTextFile -Path (Join-Path $outFull 'apply-receipt.json') -Text ($receipt | ConvertTo-Json -Depth 10)
    Write-IntakeTextFile -Path (Join-Path $outFull 'ack.txt') -Text ((@($applyResult.Ack) -join "`n") + "`n")
}
catch { Write-IntakeError "cannot write apply receipt to ${outFull}: $($_.Exception.Message)"; exit 2 }
foreach ($line in @($applyResult.Ack)) { Write-Output $line }
if ($applyResult.Failures -gt 0) { exit 1 }
exit 0
