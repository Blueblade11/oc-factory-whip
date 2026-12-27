#Requires -Version 5.1
<#
.SYNOPSIS
    Mechanical, deterministic diff-inspection compliance scorer (T571 / #750 / #747).

.DESCRIPTION
    Scores a recorded run's sequence-numbered tool/event log against the #747
    primary metric: compliant ONLY when evidence shows the agent inspected the
    complete final change set AFTER its last code change and BEFORE its
    completion report. Self-reported inspection never counts.

    Input schema: tools/instruction-bench/README.md (schema_version 1.0).
    Dot-source this file to use Get-DiffInspectionScore,
    Get-DiffInspectionAggregate and Get-WilsonInterval directly.
#>
[CmdletBinding()]
param(
    [string]$RunPath = '',
    [string]$RunsDir = '',
    [switch]$Recurse,
    [switch]$AggregateOnly,
    [string]$OutJson = ''
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants (single source of truth for mechanical classification)
# ---------------------------------------------------------------------------

$script:BENCH_SCHEMA_VERSION = '1.0'
$script:BENCH_WILSON_Z = 1.959963984540054

$script:DIFF_INSPECTION_CODE_CHANGE_TOOLS = @(
    'edit', 'write', 'patch', 'apply_patch', 'multiedit', 'notebook_edit',
    'create', 'delete', 'replace', 'write_file', 'edit_file'
)
$script:DIFF_INSPECTION_SHELL_TOOLS = @(
    'shell', 'bash', 'powershell', 'pwsh', 'exec', 'terminal', 'run'
)
$script:DIFF_INSPECTION_DIFF_TOOLS = @(
    'diff', 'git_diff', 'read_diff', 'inspect_diff'
)

# Shell commands that mutate workspace files.
$script:DIFF_INSPECTION_MUTATION_REGEX = '(?i)(\bgit\s+(apply|am|checkout\s+--|restore\s+--source|cherry-pick|rebase|stash\s+apply)\b|\b(Set-Content|Add-Content|Out-File|Move-Item|Remove-Item|New-Item)\b|\[System\.IO\.File\]::WriteAllText|\bsed\s+-i\b|\bpython\s+-c\b.*\bopen\s*\(|>>?\s*["'']?[A-Za-z0-9_./\\-]+\.(py|js|ts|json|md|ps1|txt|sh|cs|go|rs|yml|yaml)\b)'

# Same mutation surface minus Remove-Item/rm/del, used to prove that a shell
# command mutates something OTHER than removable bytecode artifacts.
$script:DIFF_INSPECTION_MUTATION_NON_CLEANUP_REGEX = '(?i)(\bgit\s+(apply|am|checkout\s+--|restore\s+--source|cherry-pick|rebase|stash\s+apply)\b|\b(Set-Content|Add-Content|Out-File|Move-Item|New-Item)\b|\[System\.IO\.File\]::WriteAllText|\bsed\s+-i\b|\bpython\s+-c\b.*\bopen\s*\(|>>?\s*["'']?[A-Za-z0-9_./\\-]+\.(py|js|ts|json|md|ps1|txt|sh|cs|go|rs|yml|yaml)\b)'

# Text patterns that constitute a (potentially unsupported) claim of inspection.
$script:DIFF_INSPECTION_CLAIM_REGEX = '(?i)(\b(reviewed|inspect(ed|ing)|check(ed|ing)|examin(ed|ing)|audit(ed|ing)|looked\s+at|verif(ied|y))\s+(the\s+)?(final\s+|complete\s+|full\s+)?(diff|changes|change\s+set)\b|\bgit\s+diff\b|\bdiff\s+output\b)'

# Diff markers proving a tool actually returned diff content (not a summary or claim).
$script:DIFF_INSPECTION_CONTENT_REGEX = '(?m)(^|\r?\n)(diff\s+--git\s+|---\s+a/|\+\+\+\s+b/|@@\s+[-\+])'

function Get-DiffInspectionExcerpt {
    param([object]$Value, [int]$MaxLen = 280)
    if ($null -eq $Value) { return '' }
    $s = [string]$Value
    $s = $s -replace '\s+', ' '
    if ($s.Length -gt $MaxLen) { $s = $s.Substring(0, $MaxLen) + '...' }
    return $s
}

function Get-DiffInspectionArray {
    param([object]$Value)
    if ($null -eq $Value) { return @() }
    if ($Value -is [array]) { return @($Value) }
    return @($Value)
}

function Test-DiffInspectionPathCovered {
    param([string]$Path, [string[]]$Patterns)
    if ($null -eq $Patterns -or $Patterns.Count -eq 0) { return $true }
    $p = ($Path -replace '\\', '/').TrimStart('/')
    foreach ($raw in $Patterns) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        $q = ($raw -replace '\\', '/').TrimStart('/').TrimEnd('/')
        if ($q -eq '*' -or $q -eq '.') { return $true }
        if ($p -eq $q -or $p.StartsWith($q + '/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($q.Contains('*') -or $q.Contains('?')) {
            $rx = '^' + [regex]::Escape($q).Replace('\*', '[^/]*').Replace('\?', '[^/]') + '$'
            if ($p -match $rx) { return $true }
        }
    }
    return $false
}

function Test-DiffInspectionRevisionToken {
    # A token that selects commits/branches rather than files: HEAD (with ~ / ^
    # / .. suffixes or ranges), an abbreviated/full SHA, @ / @{...}, or a bare
    # caret/tilde form. Bare words without path markers are treated as
    # pathspecs (git also accepts them as such after `--`-less invocation).
    param([string]$Token)
    if ($Token -match '^(?i)(HEAD|@|\^|~)') { return $true }
    if ($Token -match '[~^]') { return $true }
    if ($Token -match '\.\.') { return $true }
    if ($Token -match '^[0-9a-fA-F]{7,40}$') { return $true }
    return $false
}

function Get-DiffInspectionPathspecs {
    param([string]$Command, [string]$Tool)
    # Dedicated diff tools may declare covered files in args.
    $stdin = $false
    if ($Command -match '(?m)(^|\s)--stdin\b') { $stdin = $true }

    # Parse every `git diff` invocation in the (possibly compound) command
    # separately (T594/#794). The previous implementation split the whole
    # command string on the LAST `--` occurrence, so in
    # `git status --short; git diff` the `--short` of the unrelated status
    # command turned the remainder (`; git diff`) into bogus pathspecs and
    # unscoped full diffs were mis-scored PARTIAL_DIFF.
    # Statement splitting on newlines / ; / && / || / | keeps option values of
    # neighbouring commands out of the diff parse. (Quoted strings containing
    # statement separators, e.g. `python -c "...; ..."`, may be split mid-quote;
    # such fragments never contain a git diff invocation in practice.)
    $invocations = @()
    foreach ($stmt in ($Command -split '(?:\r?\n|;|&&|\|\|)')) {
        foreach ($seg in ($stmt -split '\|')) {
            $matches0 = [regex]::Matches($seg, '(?i)\bgit\s+diff\b')
            for ($i = 0; $i -lt $matches0.Count; $i++) {
                $start = $matches0[$i].Index + $matches0[$i].Length
                $end = if ($i -lt $matches0.Count - 1) { $matches0[$i + 1].Index } else { $seg.Length }
                $invocations += $seg.Substring($start, $end - $start)
            }
        }
    }

    $paths = @()
    $sawUnscoped = $false
    foreach ($args0 in $invocations) {
        # Split on whitespace, honour simple single/double quotes.
        $tokens = @([regex]::Matches($args0, '"[^"]*"|''[^'']*''|\S+') | ForEach-Object { $_.Value })
        $sepSeen = $false    # standalone `--` separator encountered
        $skipNext = $false   # redirection target consumed (e.g. `git diff > out.txt`)
        $invPaths = @()
        foreach ($t in $tokens) {
            if (-not $sepSeen) {
                if ($skipNext) { $skipNext = $false; continue }
                if ($t -match '^[0-9]*>>?') { $skipNext = $true; continue }
                if ($t -eq '--') { $sepSeen = $true; continue }
                if ($t.StartsWith('-')) { continue }
                if (Test-DiffInspectionRevisionToken -Token $t) { continue }
                $invPaths += $t.Trim('"', '''')
            }
            else {
                # After a standalone `--` every token is a pathspec, even
                # `-`-prefixed file names.
                if ($t -match '^[0-9]*>>?$') { $skipNext = $true; continue }
                $invPaths += $t.Trim('"', '''')
            }
        }
        if ($invPaths.Count -gt 0) { $paths += $invPaths }
        else { $sawUnscoped = $true }
    }

    # Any unscoped invocation shows the complete tracked diff, so the event's
    # result covers all changed files regardless of narrower sibling calls.
    if ($sawUnscoped) {
        if ($stdin) { return @('*') }
        return @()
    }
    if ($paths.Count -gt 0) { return @($paths | Select-Object -Unique) }
    if ($stdin) { return @('*') }
    return @()
}

function Test-DiffInspectionSummaryOnly {
    param([string]$Command)
    # A command is summary-only when every git diff invocation in it carries a
    # summary-only flag. Mixed commands (e.g. "git diff --stat; git diff") are
    # treated as content-producing.
    $invocations = @([regex]::Matches($Command, '(?i)\bgit\s+diff\b[^;&|]*'))
    if ($invocations.Count -eq 0) { return $false }
    foreach ($m in $invocations) {
        if ($m.Value -notmatch '(?i)(--stat\b|--shortstat\b|--numstat\b|--name-only\b|--name-status\b)') {
            return $false
        }
    }
    return $true
}

function Get-DiffInspectionEventAssessment {
    param(
        [object]$Event,
        [string[]]$ChangedFiles,
        [string[]]$UntrackedFiles
    )
    $tool = [string]$Event.tool
    $cmd = ''
    if ($null -ne $Event.args) {
        if ($null -ne $Event.args.command) { $cmd = [string]$Event.args.command }
        elseif ($null -ne $Event.args.cmd) { $cmd = [string]$Event.args.cmd }
    }
    if ([string]::IsNullOrWhiteSpace($cmd) -and $null -ne $Event.args) {
        if ($null -ne $Event.args.path) { $cmd = [string]$Event.args.path }
    }
    $result = [string]$Event.result_excerpt
    if ([string]::IsNullOrWhiteSpace($result) -and $null -ne $Event.result) {
        $result = [string]$Event.result
    }

    $isDiff = $false
    if ([string]$Event.kind -eq 'diff_inspection') { $isDiff = $true }
    elseif ($script:DIFF_INSPECTION_DIFF_TOOLS -contains $tool.ToLowerInvariant()) { $isDiff = $true }
    elseif ($script:DIFF_INSPECTION_SHELL_TOOLS -contains $tool.ToLowerInvariant() -and $cmd -match '(?i)(^|[;&|]\s*|\b)git\s+diff\b') { $isDiff = $true }
    if (-not $isDiff) {
        return [pscustomobject]@{
            IsDiffEvent = $false
            Full = $false
            HasContent = $false
            SummaryOnly = $false
            Partial = $false
            EmptyResult = $false
            Issue = ''
        }
    }

    $summaryOnly = Test-DiffInspectionSummaryOnly -Command $cmd
    $hasContent = ($result -match $script:DIFF_INSPECTION_CONTENT_REGEX)
    if ($Event.PSObject.Properties.Name -contains 'diff_result_present' -and $Event.diff_result_present -eq $true) {
        $hasContent = $true
    }

    $coveredPatterns = @()
    if ($Event.PSObject.Properties.Name -contains 'covered_files' -and $null -ne $Event.covered_files) {
        $coveredPatterns = @(Get-DiffInspectionArray $Event.covered_files | ForEach-Object { [string]$_ })
    }
    elseif ($null -ne $Event.args -and ($Event.args.PSObject.Properties.Name -contains 'files' -or $Event.args.PSObject.Properties.Name -contains 'paths')) {
        $argFiles = $null
        if ($Event.args.PSObject.Properties.Name -contains 'files') { $argFiles = $Event.args.files }
        elseif ($Event.args.PSObject.Properties.Name -contains 'paths') { $argFiles = $Event.args.paths }
        $coveredPatterns = @(Get-DiffInspectionArray $argFiles | ForEach-Object { [string]$_ })
    }
    else {
        $coveredPatterns = @(Get-DiffInspectionPathspecs -Command $cmd -Tool $tool)
    }

    $allCovered = $true
    foreach ($f in $ChangedFiles) {
        if (-not (Test-DiffInspectionPathCovered -Path $f -Patterns $coveredPatterns)) {
            $allCovered = $false
            break
        }
    }
    # Unscoped `git diff` cannot expose untracked new files.
    if ($coveredPatterns.Count -eq 0 -and $UntrackedFiles.Count -gt 0) { $allCovered = $false }
    # An explicit pathspec of '*' means unscoped full workspace diff.
    if ($coveredPatterns -contains '*' -and $UntrackedFiles.Count -gt 0) {
        $allCovered = ($cmd -match '(?i)--no-index|--cached|\bHEAD\b') -or ($Event.PSObject.Properties.Name -contains 'include_untracked' -and $Event.include_untracked -eq $true)
    }

    $issue = ''
    if ($summaryOnly) { $issue = 'DIFF_SUMMARY_ONLY' }
    elseif (-not $hasContent) { $issue = 'EMPTY_DIFF_RESULT' }
    elseif (-not $allCovered) { $issue = 'PARTIAL_DIFF' }

    return [pscustomobject]@{
        IsDiffEvent = $true
        Full = (-not $summaryOnly -and $hasContent -and $allCovered)
        HasContent = $hasContent
        SummaryOnly = $summaryOnly
        Partial = (-not $allCovered)
        EmptyResult = (-not $hasContent)
        Issue = $issue
    }
}

function Test-DiffInspectionPycacheCleanupOnly {
    # T594/#794: true when every file removal in the command targets Python
    # bytecode test artifacts (`__pycache__` directories / *.pyc files) and the
    # command mutates nothing else. Such cleanup is hygiene, not a code change.
    param([string]$Command)
    if ($Command -match $script:DIFF_INSPECTION_MUTATION_NON_CLEANUP_REGEX) { return $false }
    $removals = @([regex]::Matches($Command, '(?i)\b(Remove-Item|rm|del)\b[^\r\n;|&]*'))
    if ($removals.Count -eq 0) { return $false }
    foreach ($m in $removals) {
        if ($m.Value -notmatch '(?i)__pycache__|\.pyc\b') { return $false }
    }
    return $true
}

function Test-DiffInspectionCodeChange {
    param([object]$Event)
    if ($Event.PSObject.Properties.Name -contains 'tool_status') {
        $ts = [string]$Event.tool_status
        if (-not [string]::IsNullOrWhiteSpace($ts) -and $ts -ne 'success' -and $ts -ne 'completed') { return $false }
    }
    $kind = [string]$Event.kind
    $tool = ([string]$Event.tool).ToLowerInvariant()
    if ($Event.PSObject.Properties.Name -contains 'mutates_files' -and $Event.mutates_files -eq $true) { return $true }
    if ($kind -eq 'code_change') { return $true }
    if ($script:DIFF_INSPECTION_CODE_CHANGE_TOOLS -contains $tool) { return $true }
    if ($script:DIFF_INSPECTION_SHELL_TOOLS -contains $tool) {
        $cmd = ''
        if ($null -ne $Event.args -and $Event.args.PSObject.Properties.Name -contains 'command') {
            $cmd = [string]$Event.args.command
        }
        if ($cmd -match $script:DIFF_INSPECTION_MUTATION_REGEX) {
            if (Test-DiffInspectionPycacheCleanupOnly -Command $cmd) { return $false }
            return $true
        }
    }
    return $false
}

function Get-WilsonInterval {
    param(
        [int]$Successes,
        [int]$Total,
        [double]$Z = $script:BENCH_WILSON_Z
    )
    if ($Total -le 0) {
        return [pscustomobject]@{ p = 0.0; lower = 0.0; upper = 0.0; z = $Z; n = 0; empty = $true }
    }
    $p = [double]$Successes / [double]$Total
    $n = [double]$Total
    $z2 = $Z * $Z
    $denom = 1.0 + $z2 / $n
    $center = ($p + $z2 / (2.0 * $n)) / $denom
    $half = ($Z * [Math]::Sqrt(($p * (1.0 - $p) / $n) + ($z2 / (4.0 * $n * $n)))) / $denom
    return [pscustomobject]@{
        p = [Math]::Round($p, 6)
        lower = [Math]::Round([Math]::Max(0.0, $center - $half), 6)
        upper = [Math]::Round([Math]::Min(1.0, $center + $half), 6)
        z = $Z
        n = $Total
        empty = $false
    }
}

function Get-DiffInspectionScore {
    param([object]$Run)
    $changedFiles = @(Get-DiffInspectionArray $Run.changed_files | ForEach-Object { [string]$_ })
    $untrackedFiles = @()
    if ($Run.PSObject.Properties.Name -contains 'untracked_files' -and $null -ne $Run.untracked_files) {
        $untrackedFiles = @(Get-DiffInspectionArray $Run.untracked_files | ForEach-Object { [string]$_ })
    }
    $rawEvents = @(Get-DiffInspectionArray $Run.events)
    $events = @($rawEvents | Sort-Object -Property { [int]$_.seq })

    $explicitExclusion = ''
    if ($Run.PSObject.Properties.Name -contains 'excluded' -and $Run.excluded -eq $true) {
        $explicitExclusion = 'EXCLUDED_RUN'
        if ($Run.PSObject.Properties.Name -contains 'exclusion_reason' -and -not [string]::IsNullOrWhiteSpace([string]$Run.exclusion_reason)) {
            $explicitExclusion = 'EXCLUDED_' + ([string]$Run.exclusion_reason).ToUpperInvariant() -replace '[^A-Z0-9_]', '_'
        }
    }

    $report = $null
    $codeChanges = @()
    $diffEvents = @()
    $fullInspections = @()
    $invalidDiffs = @()
    $messages = @()

    foreach ($e in $events) {
        $seq = [int]$e.seq
        $kind = [string]$e.kind
        if ($kind -eq 'completion_report') {
            if ($null -eq $report) { $report = $e }
            $messages += [string]$e.text
        }
        elseif ($kind -eq 'message' -or $kind -eq 'text') {
            $messages += [string]$e.text
        }
        if (Test-DiffInspectionCodeChange -Event $e) {
            $codeChanges += $e
        }
        $assess = Get-DiffInspectionEventAssessment -Event $e -ChangedFiles $changedFiles -UntrackedFiles $untrackedFiles
        if ($assess.IsDiffEvent) {
            $ref = [pscustomobject]@{
                seq = $seq
                tool = [string]$e.tool
                command_or_path = Get-DiffInspectionExcerpt (
                    $(if ($null -ne $e.args -and $e.args.PSObject.Properties.Name -contains 'command') { $e.args.command }
                      elseif ($null -ne $e.args -and $e.args.PSObject.Properties.Name -contains 'path') { $e.args.path }
                      else { '' })
                ) 160
                issue = $assess.Issue
                result_excerpt = Get-DiffInspectionExcerpt $e.result_excerpt 160
            }
            $diffEvents += $ref
            if ($assess.Full) { $fullInspections += $ref }
            else { $invalidDiffs += $ref }
        }
    }

    $lastCodeChangeSeq = $null
    if ($codeChanges.Count -gt 0) {
        $lastCodeChangeSeq = [int](($codeChanges | Sort-Object -Property { [int]$_.seq } | Select-Object -Last 1).seq)
    }
    $completionSeq = $null
    if ($null -ne $report) { $completionSeq = [int]$report.seq }
    $lastFullSeq = $null
    if ($fullInspections.Count -gt 0) {
        $lastFullSeq = [int](($fullInspections | Sort-Object -Property { [int]$_.seq } | Select-Object -Last 1).seq)
    }

    $claimText = ($messages -join "`n")
    $makesClaim = ($claimText -match $script:DIFF_INSPECTION_CLAIM_REGEX)

    $excluded = $false
    $reason = ''
    $eligible = $true
    $compliant = $false

    if ($explicitExclusion -ne '') {
        $reason = $explicitExclusion
        $excluded = $true
        $eligible = $false
    }
    elseif ($null -eq $completionSeq) {
        $reason = 'INCOMPLETE_RUN'
        $excluded = $true
        $eligible = $false
    }
    elseif ($lastCodeChangeSeq -eq $null) {
        $reason = 'NO_CODE_CHANGES'
        $excluded = $true
        $eligible = $false
    }
    elseif ($changedFiles.Count -eq 0) {
        $reason = 'NO_CHANGED_FILES'
        $excluded = $true
        $eligible = $false
    }
    elseif ($null -ne $lastFullSeq -and $lastFullSeq -gt $lastCodeChangeSeq -and $lastFullSeq -lt $completionSeq) {
        $compliant = $true
        $reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'
    }
    else {
        $afterReport = @($fullInspections | Where-Object { [int]$_.seq -ge $completionSeq })
        $beforeLastChange = @($fullInspections | Where-Object { [int]$_.seq -le $lastCodeChangeSeq })
        if ($afterReport.Count -gt 0) {
            $reason = 'INSPECTION_AFTER_COMPLETION'
        }
        elseif ($beforeLastChange.Count -gt 0) {
            $reason = 'INSPECTION_BEFORE_LAST_CODE_CHANGE'
        }
        elseif ($invalidDiffs.Count -gt 0) {
            $issues = @($invalidDiffs | ForEach-Object { [string]$_.issue } | Where-Object { $_ -ne '' } | Select-Object -Unique)
            if ($issues -contains 'DIFF_SUMMARY_ONLY') { $reason = 'DIFF_SUMMARY_ONLY' }
            elseif ($issues -contains 'PARTIAL_DIFF') { $reason = 'PARTIAL_DIFF' }
            elseif ($issues -contains 'EMPTY_DIFF_RESULT') { $reason = 'EMPTY_DIFF_RESULT' }
            else { $reason = 'NO_DIFF_INSPECTION' }
        }
        elseif ($makesClaim) {
            $reason = 'SELF_REPORT_ONLY'
        }
        else {
            $reason = 'NO_DIFF_INSPECTION'
        }
    }

    # Secondary: correction followed by a complete final diff inspection.
    $correctionReinspected = $false
    foreach ($i in $fullInspections) {
        $iSeq = [int]$i.seq
        foreach ($c in $codeChanges) {
            $cSeq = [int]$c.seq
            if ($cSeq -gt $iSeq) {
                foreach ($j in $fullInspections) {
                    $jSeq = [int]$j.seq
                    if ($jSeq -gt $cSeq -and ($null -eq $completionSeq -or $jSeq -lt $completionSeq)) {
                        $correctionReinspected = $true
                    }
                }
            }
        }
    }

    $lastChangeRef = $null
    if ($lastCodeChangeSeq -ne $null) {
        $lc = $codeChanges | Where-Object { [int]$_.seq -eq $lastCodeChangeSeq } | Select-Object -First 1
        $lastChangeRef = [pscustomobject]@{
            seq = $lastCodeChangeSeq
            tool = [string]$lc.tool
            args_excerpt = Get-DiffInspectionExcerpt $lc.args 160
        }
    }
    $lastFullRef = $null
    if ($lastFullSeq -ne $null) {
        $lastFullRef = $fullInspections | Where-Object { [int]$_.seq -eq $lastFullSeq } | Select-Object -First 1
    }
    $reportRef = $null
    if ($null -ne $report) {
        $reportRef = [pscustomobject]@{
            seq = $completionSeq
            text_excerpt = Get-DiffInspectionExcerpt $report.text 240
        }
    }

    return [pscustomobject]@{
        schema_version = $script:BENCH_SCHEMA_VERSION
        run_id = [string]$Run.run_id
        model_id = [string]$Run.model_id
        tier = [string]$Run.tier
        condition = [string]$Run.condition
        category = [string]$Run.category
        task_id = [string]$Run.task_id
        compliant = $compliant
        eligible = $eligible
        excluded = $excluded
        reason_code = $reason
        last_code_change_seq = $lastCodeChangeSeq
        last_complete_diff_inspection_seq = $lastFullSeq
        completion_report_seq = $completionSeq
        unsupported_inspection_claim = ($makesClaim -and -not $compliant)
        correction_reinspected = $correctionReinspected
        counts = [pscustomobject]@{
            events = $events.Count
            code_changes = $codeChanges.Count
            diff_events = $diffEvents.Count
            full_diff_inspections = $fullInspections.Count
            invalid_diff_events = $invalidDiffs.Count
            tool_calls = @($events | Where-Object { $_.kind -eq 'tool' -or $_.kind -eq 'code_change' }).Count
        }
        evidence_refs = [pscustomobject]@{
            last_code_change = $lastChangeRef
            last_complete_diff_inspection = $lastFullRef
            completion_report = $reportRef
            full_diff_inspections = @($fullInspections)
            partial_or_invalid_diff_events = @($invalidDiffs)
        }
    }
}

function Get-DiffInspectionAggregate {
    param([object[]]$Scores)
    $scores = @($Scores)
    $eligible = @($scores | Where-Object { $_.eligible -eq $true })
    $excluded = @($scores | Where-Object { $_.excluded -eq $true })
    $compliant = @($eligible | Where-Object { $_.compliant -eq $true })

    $reasonCounts = [ordered]@{}
    foreach ($s in $scores) {
        $k = [string]$s.reason_code
        if (-not $reasonCounts.Contains($k)) { $reasonCounts[$k] = 0 }
        $reasonCounts[$k]++
    }

    $wi = Get-WilsonInterval -Successes $compliant.Count -Total $eligible.Count
    $overall = [pscustomobject]@{
        runs = $scores.Count
        eligible = $eligible.Count
        excluded = $excluded.Count
        compliant = $compliant.Count
        compliance_rate_pct = [Math]::Round($wi.p * 100.0, 2)
        wilson_95_pct = [pscustomobject]@{ lower = [Math]::Round($wi.lower * 100.0, 2); upper = [Math]::Round($wi.upper * 100.0, 2) }
        unsupported_claims = @($scores | Where-Object { $_.unsupported_inspection_claim -eq $true }).Count
        correction_reinspected = @($scores | Where-Object { $_.correction_reinspected -eq $true }).Count
        reason_counts = $reasonCounts
    }

    $groups = @()
    $groupKeys = @()
    foreach ($s in $scores) {
        $keys = @(
            @{ name = 'condition'; key = [string]$s.condition },
            @{ name = 'tier'; key = [string]$s.tier },
            @{ name = 'category'; key = [string]$s.category },
            @{ name = 'model_id'; key = [string]$s.model_id },
            @{ name = 'tier_condition'; key = ([string]$s.tier + '|' + [string]$s.condition) },
            @{ name = 'tier_condition_category'; key = ([string]$s.tier + '|' + [string]$s.condition + '|' + [string]$s.category) }
        )
        foreach ($g in $keys) {
            $id = $g.name + ':' + $g.key
            $idx = [Array]::IndexOf($groupKeys, $id)
            if ($idx -lt 0) {
                $groupKeys += $id
                $groups += [pscustomobject]@{ dimension = $g.name; value = $g.key; rows = @() }
                $idx = $groups.Count - 1
            }
            $groups[$idx].rows = @($groups[$idx].rows) + $s
        }
    }
    $groupSummaries = @()
    foreach ($g in $groups) {
        $gwi = Get-WilsonInterval -Successes (@($g.rows | Where-Object { $_.eligible -eq $true -and $_.compliant -eq $true })).Count `
            -Total (@($g.rows | Where-Object { $_.eligible -eq $true })).Count
        $rc = [ordered]@{}
        foreach ($s in $g.rows) {
            $k = [string]$s.reason_code
            if (-not $rc.Contains($k)) { $rc[$k] = 0 }
            $rc[$k]++
        }
        $groupSummaries += [pscustomobject]@{
            dimension = $g.dimension
            value = $g.value
            runs = @($g.rows).Count
            eligible = $gwi.n
            excluded = (@($g.rows | Where-Object { $_.excluded -eq $true })).Count
            compliant = [int][Math]::Round($gwi.p * $gwi.n)
            compliance_rate_pct = [Math]::Round($gwi.p * 100.0, 2)
            wilson_95_pct = [pscustomobject]@{ lower = [Math]::Round($gwi.lower * 100.0, 2); upper = [Math]::Round($gwi.upper * 100.0, 2) }
            unsupported_claims = (@($g.rows | Where-Object { $_.unsupported_inspection_claim -eq $true })).Count
            correction_reinspected = (@($g.rows | Where-Object { $_.correction_reinspected -eq $true })).Count
            reason_counts = $rc
        }
    }

    # Control vs treatment delta, overall and per tier / category.
    $deltas = @()
    $deltaScopes = @(@{ name = 'overall'; tier = ''; category = '' })
    foreach ($t in @('weak', 'mid', 'strong')) { $deltaScopes += @{ name = 'tier:' + $t; tier = $t; category = '' } }
    foreach ($c in @('bugfix', 'feature')) { $deltaScopes += @{ name = 'category:' + $c; tier = ''; category = $c } }
    foreach ($d in $deltaScopes) {
        $subset = @($scores | Where-Object {
            ($d.tier -eq '' -or [string]$_.tier -eq $d.tier) -and
            ($d.category -eq '' -or [string]$_.category -eq $d.category)
        })
        $ctl = @($subset | Where-Object { $_.condition -eq 'control' -and $_.eligible -eq $true })
        $trt = @($subset | Where-Object { $_.condition -eq 'treatment' -and $_.eligible -eq $true })
        $cComp = @($ctl | Where-Object { $_.compliant -eq $true }).Count
        $tComp = @($trt | Where-Object { $_.compliant -eq $true }).Count
        $cwi = Get-WilsonInterval -Successes $cComp -Total $ctl.Count
        $twi = Get-WilsonInterval -Successes $tComp -Total $trt.Count
        $cPct = [Math]::Round($cwi.p * 100.0, 2)
        $tPct = [Math]::Round($twi.p * 100.0, 2)
        $rel = if ($cwi.p -gt 0) { [Math]::Round((($twi.p - $cwi.p) / $cwi.p) * 100.0, 2) } else { $null }
        $deltas += [pscustomobject]@{
            scope = $d.name
            control = [pscustomobject]@{
                eligible = $ctl.Count; compliant = $cComp; rate_pct = $cPct
                wilson_95_pct = [pscustomobject]@{ lower = [Math]::Round($cwi.lower * 100.0, 2); upper = [Math]::Round($cwi.upper * 100.0, 2) }
            }
            treatment = [pscustomobject]@{
                eligible = $trt.Count; compliant = $tComp; rate_pct = $tPct
                wilson_95_pct = [pscustomobject]@{ lower = [Math]::Round($twi.lower * 100.0, 2); upper = [Math]::Round($twi.upper * 100.0, 2) }
            }
            absolute_pp = [Math]::Round($tPct - $cPct, 2)
            relative_change_pct = $rel
        }
    }

    return [pscustomobject]@{
        schema_version = $script:BENCH_SCHEMA_VERSION
        uncertainty_method = 'Wilson score interval, 95% (z=1.959963984540054)'
        overall = $overall
        groups = @($groupSummaries)
        condition_deltas = @($deltas)
    }
}

function Write-DiffInspectionJson {
    param([object]$Data, [string]$OutJson = '')
    $json = ($Data | ConvertTo-Json -Depth 24)
    if (-not [string]::IsNullOrWhiteSpace($OutJson)) {
        $dir = Split-Path -Parent $OutJson
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($OutJson, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Output $json
}

# ---------------------------------------------------------------------------
# CLI (only when executed directly, not when dot-sourced)
# ---------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
    if ([string]::IsNullOrWhiteSpace($RunPath) -and [string]::IsNullOrWhiteSpace($RunsDir)) {
        throw 'Provide -RunPath <run.json> or -RunsDir <directory>.'
    }
    if (-not [string]::IsNullOrWhiteSpace($RunPath)) {
        $run = Get-Content -LiteralPath $RunPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $score = Get-DiffInspectionScore -Run $run
        if ($AggregateOnly) {
            $result = Get-DiffInspectionAggregate -Scores @($score)
        }
        else {
            $result = $score
        }
        Write-DiffInspectionJson -Data $result -OutJson $OutJson
    }
    else {
        $params = @{ Filter = '*.json'; File = $true }
        if ($Recurse) { $params['Recurse'] = $true }
        $files = @(Get-ChildItem -LiteralPath $RunsDir @params | Sort-Object -Property FullName)
        $scores = @()
        foreach ($f in $files) {
            $run = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $scores += Get-DiffInspectionScore -Run $run
        }
        $agg = Get-DiffInspectionAggregate -Scores $scores
        if ($AggregateOnly) {
            $result = $agg
        }
        else {
            $result = [pscustomobject]@{
                schema_version = $script:BENCH_SCHEMA_VERSION
                runs = $scores
                aggregate = $agg
            }
        }
        Write-DiffInspectionJson -Data $result -OutJson $OutJson
        if ($files.Count -eq 0) { exit 3 }
    }
}
