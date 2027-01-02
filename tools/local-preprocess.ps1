#Requires -Version 7.0
<#
.SYNOPSIS
    Optional local-inference preprocessing wrapper (T512, issue #668 / epic #658).

.DESCRIPTION
    Backend-independent, OPTIONAL preprocessing interface for bounded artifacts.
    Uses a local model ONLY when it is already resident (status probe reports
    loaded=true), only when the benefit gate passes, and only within a per-task
    budget. On any failure/timeout/unavailability the wrapper falls back
    deterministically to the T511 compiler/tool-output output and records the
    fallback. It NEVER triggers model load/unload and NEVER blocks on a hung
    local call (bounded timeout; skip not block).

    Operations:
      - summarize: bounded summary of an artifact (fallback = deterministic head/tail + provenance)
      - extract-constraints: fixed-schema extraction of acceptance criteria/constraints with source pointers
      - classify: semantic classification of tool output (fallback = deterministic rule-based)

    Cache-prefix discipline: emits an APPENDED BLOCK (separate file) carrying
    source paths + SHA-256 hashes; originals are never rewritten. Never-compress
    categories (tools/context-never-compress.json) pass through verbatim.

    No network in tests: -StatusJsonPath / -ChatResponsePath / -HttpGetOverride /
    -HttpPostOverride provide hermetic seams. No live Basalt endpoint is called in CI.

.EXAMPLE
    pwsh tools/local-preprocess.ps1 -Operation extract-constraints -InFile issue.md -Id T512 -Project . -Enabled -StatusJsonPath status.json -ChatResponsePath chat.json -Json

.NOTES
    Compatibility: PowerShell 7 (pwsh) only (T397/#489).
    Exit codes: 0 = ok (including deterministic fallback/skip), 2 = usage/input error. Unexpected runtime errors surface as non-zero PowerShell errors.
#>
[CmdletBinding()]
param(
    [ValidateSet('summarize', 'extract-constraints', 'classify')]
    [string]$Operation = 'summarize',

    [string]$Text,
    [Parameter(ValueFromPipeline = $true)]
    [string]$InputObject,
    [string]$InFile,

    [string]$Id = 'unknown',
    [string]$Project = '.',

    # Gate controls (default OFF: explicit opt-in required).
    [switch]$Enabled,
    [string]$StatusUrl = 'http://127.0.0.1:8080/v1/status',
    [string]$ChatUrl = 'http://127.0.0.1:8080/v1/chat/completions',
    [string]$Model = 'qwen4-local',

    # Benefit gate (bytes). Default 20000 (~20KB, the tool_output threshold and the
    # point where bounded artifacts become meaningful cache-miss contributors per
    # T513 baseline/methodology). Only invoke when estimated prompt bytes exceed this.
    [int]$MinPromptBytes = 20000,

    # T580 (#764): hard fail-closed input cap (bytes, LF-normalized). Inputs above
    # the cap are rejected (exit 2) instead of being processed unbounded; callers
    # should bound oversized output with tools/tool-output-artifact.ps1 first.
    [int]$MaxInputBytes = 1048576,

    # Budget gates.
    [int]$MaxTokens = 1024,
    [int]$MaxCallsPerTask = 3,
    [int]$TimeoutSec = 15,
    [string]$BudgetFile,

    # Deterministic fallback input (T511 compiler output or a bounded artifact summary).
    [string]$FallbackPath,

    # Paths / output.
    [string]$NeverCompressPath,
    [string]$OutDir,
    [string]$OutFile,
    [string]$TelemetryFile,

    # Hermetic seams (no network when set).
    [string]$StatusJsonPath,
    [string]$ChatResponsePath,
    [scriptblock]$HttpGetOverride,
    [scriptblock]$HttpPostOverride,

    [switch]$Json
)

begin {
    $ErrorActionPreference = 'Stop'
    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $captured = New-Object System.Text.StringBuilder
    if ($Text) { [void]$captured.Append($Text) }
    if (-not $InFile -and -not $Text -and -not $MyInvocation.ExpectingInput -and [Console]::IsInputRedirected) {
        [void]$captured.Append([Console]::In.ReadToEnd())
    }
}

process {
    if ($null -ne $InputObject) {
        if ($captured.Length -gt 0) { [void]$captured.Append("`n") }
        [void]$captured.Append($InputObject)
    }
}

end {
    function Get-Sha256Hex([string]$s) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return (($sha.ComputeHash($Utf8NoBom.GetBytes([string]$s)) | ForEach-Object { $_.ToString('X2') }) -join '') }
        finally { $sha.Dispose() }
    }
    function Get-Rel([string]$Full, [string]$Root) {
        $f = [System.IO.Path]::GetFullPath($Full)
        $r = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
        if ($f.StartsWith($r + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return (($f.Substring($r.Length + 1)) -replace '\\', '/') }
        if ($f.StartsWith($r + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $f.Substring($r.Length + 1) }
        return ($f -replace '\\', '/')
    }
    function Read-Text([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    }
    function Load-NeverCompress([string]$Path) {
        $patterns = @()
        $txt = Read-Text $Path
        if ($null -eq $txt) { return $patterns }
        $cfg = $txt | ConvertFrom-Json
        foreach ($cat in @($cfg.categories)) {
            foreach ($p in @($cat.patterns)) {
                if ($p) { $patterns += [pscustomobject]@{ Category = [string]$cat.id; Regex = [regex]::new([string]$p) } }
            }
        }
        return $patterns
    }
    function Match-Protected([string[]]$Lines, [object[]]$Patterns) {
        $out = @()
        foreach ($line in $Lines) {
            foreach ($p in $Patterns) {
                if ($p.Regex.IsMatch($line)) { $out += [pscustomobject]@{ Category = $p.Category; Line = $line }; break }
            }
        }
        return $out
    }
    function ConvertTo-BoolExplicit([object]$Value) {
        if ($null -eq $Value) { return $false }
        if ($Value -is [bool]) { return [bool]$Value }
        $s = ([string]$Value).Trim().ToLowerInvariant()
        if ($s -eq 'true' -or $s -eq '1' -or $s -eq 'yes') { return $true }
        if ($s -eq 'false' -or $s -eq '0' -or $s -eq 'no' -or $s -eq '') { return $false }
        # Unknown string: fail closed.
        return $false
    }
    function Get-StatusLoaded([string]$Url, [string]$Fixture, [scriptblock]$Override) {
        try {
            $raw = $null
            if ($Override) { $raw = [string](& $Override $Url) }
            elseif ($Fixture) { $raw = Read-Text $Fixture }
            else {
                $raw = Invoke-RestMethod -Uri $Url -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop | ConvertTo-Json -Depth 10
            }
            if (-not $raw) { return @{ loaded = $false; reason = 'status-empty' } }
            $obj = $raw | ConvertFrom-Json
            # Tolerant detection: top-level loaded/model_loaded, or models[]/data[] entries.
            # Fail closed: only explicit true/1/yes means loaded; string "false" is NOT loaded.
            if ($null -ne $obj.loaded) {
                $isLoaded = ConvertTo-BoolExplicit $obj.loaded
                return @{ loaded = $isLoaded; reason = $(if ($isLoaded) { 'status-loaded-true' } else { 'status-loaded-false' }); model = $obj.model }
            }
            if ($null -ne $obj.model_loaded) {
                $isLoaded = ConvertTo-BoolExplicit $obj.model_loaded
                return @{ loaded = $isLoaded; reason = $(if ($isLoaded) { 'status-model_loaded-true' } else { 'status-model_loaded-false' }); model = $obj.model }
            }
            foreach ($arrName in @('models', 'data')) {
                $arr = $obj.$arrName
                if ($null -ne $arr) {
                    foreach ($m in @($arr)) {
                        $isLoaded = $false
                        if ($null -ne $m.loaded) { $isLoaded = ConvertTo-BoolExplicit $m.loaded }
                        elseif ($null -ne $m.status -and "$($m.status)" -match '(?i)^(loaded|ready|active)$') { $isLoaded = $true }
                        if ($isLoaded) { return @{ loaded = $true; reason = 'status-model-entry'; model = $m.id } }
                    }
                    return @{ loaded = $false; reason = 'status-no-loaded-model' }
                }
            }
            # If we got JSON but no load signal, fail closed.
            return @{ loaded = $false; reason = 'status-no-load-signal' }
        }
        catch { return @{ loaded = $false; reason = ("status-error:{0}" -f $_.Exception.Message) } }
    }
    function Invoke-Chat([string]$Url, [string]$ModelName, [string]$Prompt, [int]$MaxTok, [string]$Fixture, [scriptblock]$Override) {
        $body = [ordered]@{
            model       = $ModelName
            temperature = 0
            max_tokens  = $MaxTok
            messages    = @(@{ role = 'user'; content = $Prompt })
        }
        $bodyJson = $body | ConvertTo-Json -Depth 8
        if ($Override) {
            $raw = [string](& $Override $Url $bodyJson)
            return ($raw | ConvertFrom-Json)
        }
        if ($Fixture) {
            return ((Read-Text $Fixture) | ConvertFrom-Json)
        }
        # Real call (bounded timeout). Never used in CI tests.
        $resp = Invoke-RestMethod -Uri $Url -Method Post -ContentType 'application/json; charset=utf-8' -Body $bodyJson -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $resp
    }
    function Read-Budget([string]$Path) {
        if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ calls = 0; tokens = 0 } }
        try {
            $o = (Read-Text $Path) | ConvertFrom-Json
            return @{ calls = [int]$o.calls; tokens = [int]$o.tokens }
        } catch { return @{ calls = 0; tokens = 0 } }
    }
    function Write-Budget([string]$Path, [int]$Calls, [int]$Tokens) {
        if (-not $Path) { return }
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $obj = [ordered]@{ calls = $Calls; tokens = $Tokens; updatedAt = (Get-Date).ToUniversalTime().ToString('o') }
        # T580 (#764): PID + unique token so same-process concurrent writes cannot collide.
        $tmp = "$Path.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"
        [System.IO.File]::WriteAllText($tmp, (($obj | ConvertTo-Json -Depth 4) -replace "`r`n", "`n") + "`n", $Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
    function New-DeterministicExtract([string]$SourceText, [string]$SourceRef, [string]$SourceHash, [object[]]$Patterns, [string]$FallbackText) {
        $basis = if ($FallbackText) { $FallbackText } else { $SourceText }
        $lines = @($basis -replace "`r`n", "`n" -split "`n")
        $accept = @()
        $constraints = @()
        $issueRefs = @()
        $hardRules = @()
        $seen = @{}
        foreach ($line in $lines) {
            $trim = $line.TrimEnd()
            if (-not $trim.Trim()) { continue }
            $matchedCats = @()
            foreach ($p in $Patterns) { if ($p.Regex.IsMatch($trim)) { $matchedCats += $p.Category } }
            if (-not $matchedCats.Count) { continue }
            $key = $trim.Trim()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $entry = [ordered]@{
                text      = $trim
                source    = $SourceRef
                sha256    = $SourceHash
                categories = @($matchedCats | Sort-Object -Unique)
            }
            if ($matchedCats -contains 'acceptance-criteria') { $accept += $entry }
            if ($matchedCats -contains 'hard-rules') { $hardRules += $entry }
            if ($matchedCats -contains 'issue-board-mapping') { $issueRefs += $entry }
            if ($matchedCats -contains 'hard-rules' -or $matchedCats -contains 'acceptance-criteria' -or $matchedCats -contains 'verify-stage-declarations') { $constraints += $entry }
        }
        return [ordered]@{
            schema    = 't512.constraints.v1'
            operation = 'extract-constraints'
            source    = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash }
            acceptance_criteria = @($accept)
            hard_rules          = @($hardRules)
            issue_board_mapping = @($issueRefs)
            constraints         = @($constraints)
            note      = 'deterministic extraction (never-compress pattern match); no local model invoked'
        }
    }
    function New-DeterministicClassify([string]$SourceText, [string]$SourceRef, [string]$SourceHash, [object[]]$Patterns, [string]$FallbackText) {
        $basis = if ($FallbackText) { $FallbackText } else { $SourceText }
        $lines = @($basis -replace "`r`n", "`n" -split "`n")
        $counts = @{}
        $protected = @(Match-Protected -Lines $lines -Patterns $Patterns)
        foreach ($p in $protected) { $counts[$p.Category] = [int]$counts[$p.Category] + 1 }
        $kind = 'unclassified'
        if ($counts['exact-paths-commands-errors'] -and $counts.Count -eq 1) { $kind = 'tool-output' }
        elseif ($counts['acceptance-criteria'] -or $counts['issue-board-mapping']) { $kind = 'issue-or-task-spec' }
        elseif ($counts['hard-rules']) { $kind = 'policy-or-rule' }
        elseif ($counts.Count -gt 0) { $kind = 'mixed-protected' }
        return [ordered]@{
            schema    = 't512.classify.v1'
            operation = 'classify'
            source    = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash }
            kind      = $kind
            protected_category_counts = $counts
            protected_line_count      = $protected.Count
            total_lines               = $lines.Count
            note      = 'deterministic rule-based classification; no local model invoked'
        }
    }
    function New-DeterministicSummary([string]$SourceText, [string]$SourceRef, [string]$SourceHash, [string]$FallbackText) {
        $basis = if ($FallbackText) { $FallbackText } else { $SourceText }
        $lines = @($basis -replace "`r`n", "`n" -split "`n")
        $headN = [Math]::Min(20, $lines.Count)
        $tailStart = [Math]::Max($headN, $lines.Count - 20)
        $head = @($lines[0..([Math]::Max(0,$headN-1))])
        $tail = @(); if ($tailStart -lt $lines.Count) { $tail = @($lines[$tailStart..($lines.Count-1)]) }
        return [ordered]@{
            schema    = 't512.summary.v1'
            operation = 'summarize'
            source    = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash }
            bytes     = $Utf8NoBom.GetByteCount($SourceText)
            lines     = $lines.Count
            head      = $head
            tail      = $tail
            omitted_lines = [Math]::Max(0, $tailStart - $headN)
            note      = 'deterministic fallback summary (head/tail); no local model invoked'
        }
    }

    # --- resolve input ---------------------------------------------------------------
    if ($InFile) {
        if (-not (Test-Path -LiteralPath $InFile -PathType Leaf)) { [Console]::Error.WriteLine("input file not found: $InFile"); exit 2 }
        $payload = [System.IO.File]::ReadAllText($InFile, [System.Text.Encoding]::UTF8)
        $sourceRefInput = $InFile
    }
    else {
        $payload = $captured.ToString()
        $sourceRefInput = '(inline)'
    }
    if ($null -eq $payload -or $payload.Length -eq 0) { [Console]::Error.WriteLine('no input provided (-Text, -InFile, or pipeline)'); exit 2 }

    if (-not (Test-Path -LiteralPath $Project)) { [Console]::Error.WriteLine("project path not found: $Project"); exit 2 }
    $ProjectFull = (Get-Item -LiteralPath $Project).FullName
    if (-not $NeverCompressPath) { $NeverCompressPath = Join-Path $PSScriptRoot 'context-never-compress.json' }
    if (-not (Test-Path -LiteralPath $NeverCompressPath -PathType Leaf)) { [Console]::Error.WriteLine("never-compress config not found: $NeverCompressPath"); exit 2 }
    if (-not $OutDir) { $OutDir = Join-Path $ProjectFull ".harness/evidence/preprocess/$Id" }
    $OutDirFull = [System.IO.Path]::GetFullPath($OutDir)
    if (-not $BudgetFile) { $BudgetFile = Join-Path $OutDirFull 'budget.json' }
    $BudgetFileFull = [System.IO.Path]::GetFullPath($BudgetFile)
    if (-not $TelemetryFile) { $TelemetryFile = Join-Path $OutDirFull 'telemetry.jsonl' }
    $TelemetryFileFull = [System.IO.Path]::GetFullPath($TelemetryFile)

    $patterns = @(Load-NeverCompress $NeverCompressPath)
    $normalized = $payload -replace "`r`n", "`n"
    $sourceBytes = $Utf8NoBom.GetByteCount($normalized)
    # T580 (#764): fail closed on oversized input (never process/summarize unbounded text).
    if ($MaxInputBytes -gt 0 -and $sourceBytes -gt $MaxInputBytes) { [Console]::Error.WriteLine("input too large: $sourceBytes bytes exceeds -MaxInputBytes $MaxInputBytes; bound it with tools/tool-output-artifact.ps1"); exit 2 }
    $sourceHash = Get-Sha256Hex $normalized
    $sourceRef = if ($InFile) { Get-Rel $InFile $ProjectFull } else { '(inline)' }
    $sourceLines = @($normalized -split "`n")
    $protectedSource = @(Match-Protected -Lines $sourceLines -Patterns $patterns)

    # Fallback content (T511 compiler output when supplied; else deterministic from source).
    $fallbackText = $null
    $fallbackRef = $null
    $fallbackHash = $null
    if ($FallbackPath) {
        if (-not (Test-Path -LiteralPath $FallbackPath -PathType Leaf)) { [Console]::Error.WriteLine("fallback path not found: $FallbackPath"); exit 2 }
        $fallbackText = [System.IO.File]::ReadAllText($FallbackPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n"
        $fallbackRef = Get-Rel $FallbackPath $ProjectFull
        $fallbackHash = Get-Sha256Hex $fallbackText
    }

    # --- gate decisions --------------------------------------------------------------
    $gate = [ordered]@{
        enabled        = [bool]$Enabled
        status_loaded  = $false
        benefit_pass   = $false
        budget_pass    = $false
        decision       = 'skip'   # invoke | skip | fallback
        reason         = ''
    }
    $budget = Read-Budget $BudgetFileFull
    $estimatedPromptBytes = $sourceBytes
    $benefitThreshold = $MinPromptBytes

    if (-not $Enabled) {
        $gate.decision = 'skip'
        $gate.reason = 'disabled-default-off'
    }
    elseif ($estimatedPromptBytes -le $benefitThreshold) {
        $gate.decision = 'skip'
        $gate.reason = 'below-benefit-threshold'
        $gate.benefit_pass = $false
    }
    elseif ($budget.calls -ge $MaxCallsPerTask) {
        $gate.decision = 'skip'
        $gate.reason = 'budget-calls-exceeded'
        $gate.benefit_pass = $true
    }
    elseif ($budget.tokens -ge ($MaxTokens * $MaxCallsPerTask)) {
        $gate.decision = 'skip'
        $gate.reason = 'budget-tokens-exceeded'
        $gate.benefit_pass = $true
    }
    else {
        $gate.benefit_pass = $true
        $gate.budget_pass = $true
        # Availability probe (status endpoint only; never load/unload).
        $status = Get-StatusLoaded -Url $StatusUrl -Fixture $StatusJsonPath -Override $HttpGetOverride
        $gate.status_loaded = [bool]$status.loaded
        $gate.status_reason = $status.reason
        $gate.status_model = $status.model
        if (-not $status.loaded) {
            $gate.decision = 'fallback'
            $gate.reason = "local-model-unavailable:$($status.reason)"
        }
        else {
            $gate.decision = 'invoke'
            $gate.reason = 'gates-passed'
        }
    }

    # --- perform operation -----------------------------------------------------------
    $resultObj = $null
    $localTokensIn = 0
    $localTokensOut = 0
    $localTokensTotal = 0
    $invoked = $false
    $fallbackUsed = $false
    $fallbackReason = $null

    function Normalize-ConstraintEntries([object]$Value, [string]$SourceRef, [string]$SourceHash, [string]$Category) {
        $out = @()
        foreach ($item in @($Value)) {
            if ($null -eq $item) { continue }
            $text = $null
            $cats = @($Category)
            if ($item -is [string]) { $text = [string]$item }
            elseif ($item.PSObject) {
                if ($item.PSObject.Properties['text']) { $text = [string]$item.text }
                elseif ($item.PSObject.Properties['value']) { $text = [string]$item.value }
                elseif ($item.PSObject.Properties['criterion']) { $text = [string]$item.criterion }
                if ($item.PSObject.Properties['categories'] -and $item.categories) { $cats = @($item.categories | ForEach-Object { [string]$_ }) }
            }
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            $out += [ordered]@{
                text       = $text.Trim()
                source     = $SourceRef
                sha256     = $SourceHash
                categories = @($cats | Where-Object { $_ } | Sort-Object -Unique)
            }
        }
        return @($out)
    }
    function ConvertTo-NormalizedExtract([object]$Parsed, [string]$SourceRef, [string]$SourceHash) {
        # Require the documented keys (arrays). Fail closed if missing/wrong shape.
        $required = @('acceptance_criteria','hard_rules','issue_board_mapping','constraints')
        foreach ($k in $required) {
            if (-not $Parsed.PSObject.Properties[$k]) { return $null }
            $v = $Parsed.PSObject.Properties[$k].Value
            if ($null -eq $v -or -not ($v -is [System.Collections.IEnumerable]) -or ($v -is [string])) { return $null }
        }
        $accept = @(Normalize-ConstraintEntries -Value $Parsed.acceptance_criteria -SourceRef $SourceRef -SourceHash $SourceHash -Category 'acceptance-criteria')
        $hard = @(Normalize-ConstraintEntries -Value $Parsed.hard_rules -SourceRef $SourceRef -SourceHash $SourceHash -Category 'hard-rules')
        $issues = @(Normalize-ConstraintEntries -Value $Parsed.issue_board_mapping -SourceRef $SourceRef -SourceHash $SourceHash -Category 'issue-board-mapping')
        $constraints = @(Normalize-ConstraintEntries -Value $Parsed.constraints -SourceRef $SourceRef -SourceHash $SourceHash -Category 'constraint')
        # T580 (#764): schema-valid but all-empty extraction carries no value - fail
        # closed so a vacuous model response falls back to deterministic extraction.
        if (($accept.Count + $hard.Count + $issues.Count + $constraints.Count) -eq 0) { return $null }
        return [ordered]@{
            schema              = 't512.constraints.v1'
            operation           = 'extract-constraints'
            source              = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash }
            acceptance_criteria = $accept
            hard_rules          = $hard
            issue_board_mapping = $issues
            constraints         = $constraints
            note                = 'local model output normalized to fixed schema; never-compress lines preserved verbatim'
        }
    }
    function ConvertTo-NormalizedClassify([object]$Parsed, [string]$SourceRef, [string]$SourceHash, [string]$SourceText, [object[]]$Patterns) {
        $allowed = @('issue-or-task-spec','tool-output','policy-or-rule','mixed-protected','unclassified')
        if (-not $Parsed.PSObject.Properties['kind']) { return $null }
        $kind = [string]$Parsed.kind
        if ($allowed -notcontains $kind) { return $null }
        $lines = @($SourceText -replace "`r`n", "`n" -split "`n")
        $counts = @{}
        $protected = @(Match-Protected -Lines $lines -Patterns $Patterns)
        foreach ($p in $protected) { $counts[$p.Category] = [int]$counts[$p.Category] + 1 }
        $rationale = if ($Parsed.PSObject.Properties['rationale']) { [string]$Parsed.rationale } else { '' }
        return [ordered]@{
            schema                    = 't512.classify.v1'
            operation                 = 'classify'
            source                    = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash }
            kind                      = $kind
            protected_category_counts = $counts
            protected_line_count      = $protected.Count
            total_lines               = $lines.Count
            rationale                 = $rationale
            note                      = 'local model output validated/normalized to fixed schema'
        }
    }
    function ConvertTo-NormalizedSummary([object]$Parsed, [string]$SourceRef, [string]$SourceHash, [string]$SourceText, [string]$FallbackText) {
        # Accept a model summary but normalize to t512.summary.v1 shape. Require summary string.
        if (-not $Parsed.PSObject.Properties['summary']) { return $null }
        $summaryText = [string]$Parsed.summary
        if ([string]::IsNullOrWhiteSpace($summaryText)) { return $null }
        $basis = if ($FallbackText) { $FallbackText } else { $SourceText }
        $lines = @($basis -replace "`r`n", "`n" -split "`n")
        $headN = [Math]::Min(20, $lines.Count)
        $tailStart = [Math]::Max($headN, $lines.Count - 20)
        $head = @($lines[0..([Math]::Max(0,$headN-1))])
        $tail = @(); if ($tailStart -lt $lines.Count) { $tail = @($lines[$tailStart..($lines.Count-1)]) }
        $protectedList = @()
        if ($Parsed.PSObject.Properties['protected'] -and $Parsed.protected) {
            foreach ($p in @($Parsed.protected)) { if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p)) { $protectedList += [string]$p } }
        }
        return [ordered]@{
            schema        = 't512.summary.v1'
            operation     = 'summarize'
            source        = [ordered]@{ ref = $SourceRef; sha256 = $SourceHash; bytes = $Utf8NoBom.GetByteCount($SourceText) }
            bytes         = $Utf8NoBom.GetByteCount($SourceText)
            lines         = $lines.Count
            model_summary = $summaryText
            model_protected = $protectedList
            head          = $head
            tail          = $tail
            omitted_lines = [Math]::Max(0, $tailStart - $headN)
            note          = 'local model output validated/normalized to fixed schema; deterministic head/tail retained'
        }
    }
    function Build-Fallback([string]$Reason) {
        $script:fallbackUsed = $true
        $script:fallbackReason = $Reason
        switch ($Operation) {
            'extract-constraints' { return (New-DeterministicExtract -SourceText $normalized -SourceRef $sourceRef -SourceHash $sourceHash -Patterns $patterns -FallbackText $fallbackText) }
            'classify'            { return (New-DeterministicClassify -SourceText $normalized -SourceRef $sourceRef -SourceHash $sourceHash -Patterns $patterns -FallbackText $fallbackText) }
            default               { return (New-DeterministicSummary -SourceText $normalized -SourceRef $sourceRef -SourceHash $sourceHash -FallbackText $fallbackText) }
        }
    }

    if ($gate.decision -eq 'invoke') {
        # Charge the budget call up-front (attempted invoke counts, including timeout/error).
        $budget.calls = [int]$budget.calls + 1
        Write-Budget -Path $BudgetFileFull -Calls $budget.calls -Tokens ([int]$budget.tokens)
        $invokeAttempted = $false
        try {
            $prompt = switch ($Operation) {
                'extract-constraints' {
                    @(
                        'Extract acceptance criteria, hard rules, and issue/board mappings from the ARTIFACT below.'
                        'Return ONLY JSON with keys: acceptance_criteria (array of strings), hard_rules (array of strings), issue_board_mapping (array of strings), constraints (array of strings).'
                        'Preserve exact identifiers, paths, commands, and error strings verbatim. Do not invent items.'
                        "ARTIFACT (source=$sourceRef sha256=$sourceHash):"
                        $normalized
                    ) -join "`n"
                }
                'classify' {
                    @(
                        'Classify the TOOL OUTPUT below. Return ONLY JSON with keys: kind (one of issue-or-task-spec, tool-output, policy-or-rule, mixed-protected, unclassified), rationale (string).'
                        "TOOL OUTPUT (source=$sourceRef sha256=$sourceHash):"
                        $normalized
                    ) -join "`n"
                }
                default {
                    @(
                        'Summarize the ARTIFACT below for downstream task context. Preserve every acceptance criterion, hard rule, issue/board mapping, exact path, command, and error string verbatim in a "protected" list.'
                        'Return ONLY JSON with keys: summary (string), protected (array of strings).'
                        "ARTIFACT (source=$sourceRef sha256=$sourceHash):"
                        $normalized
                    ) -join "`n"
                }
            }
            $resp = Invoke-Chat -Url $ChatUrl -ModelName $Model -Prompt $prompt -MaxTok $MaxTokens -Fixture $ChatResponsePath -Override $HttpPostOverride
            $invokeAttempted = $true
            $invoked = $true
            # Parse token usage (OpenAI-compatible shape).
            if ($resp.usage) {
                $localTokensIn = [int]($resp.usage.prompt_tokens | ForEach-Object { $_ })
                $localTokensOut = [int]($resp.usage.completion_tokens | ForEach-Object { $_ })
                $localTokensTotal = [int]($resp.usage.total_tokens | ForEach-Object { $_ })
                if (-not $localTokensTotal) { $localTokensTotal = $localTokensIn + $localTokensOut }
            }
            $content = $null
            if ($resp.choices -and $resp.choices.Count -gt 0) { $content = [string]$resp.choices[0].message.content }
            if (-not $content) { throw 'empty-model-response' }
            # Try parse model JSON; on parse failure fall back deterministically.
            $parsed = $null
            try { $parsed = $content | ConvertFrom-Json } catch { $parsed = $null }
            if ($null -eq $parsed) {
                $gate.decision = 'fallback'
                $gate.reason = 'model-response-not-json'
                $resultObj = Build-Fallback 'model-response-not-json'
            }
            else {
                # Validate + normalize to the documented fixed schema per operation.
                # Invalid/mismatched model output fails closed to deterministic fallback.
                $protectedVerbatim = @($protectedSource | ForEach-Object { [ordered]@{ category = $_.Category; text = $_.Line; source = $sourceRef; sha256 = $sourceHash } })
                $normalizedResult = $null
                switch ($Operation) {
                    'extract-constraints' { $normalizedResult = ConvertTo-NormalizedExtract -Parsed $parsed -SourceRef $sourceRef -SourceHash $sourceHash }
                    'classify'            { $normalizedResult = ConvertTo-NormalizedClassify -Parsed $parsed -SourceRef $sourceRef -SourceHash $sourceHash -SourceText $normalized -Patterns $patterns }
                    default               { $normalizedResult = ConvertTo-NormalizedSummary -Parsed $parsed -SourceRef $sourceRef -SourceHash $sourceHash -SourceText $normalized -FallbackText $fallbackText }
                }
                if ($null -eq $normalizedResult) {
                    $gate.decision = 'fallback'
                    $gate.reason = 'model-response-invalid-schema'
                    $resultObj = Build-Fallback 'model-response-invalid-schema'
                }
                else {
                    # Keep the normalized fixed-schema result and always carry never-compress lines verbatim.
                    $normalizedResult['invoked'] = $true
                    $normalizedResult['model'] = $Model
                    $normalizedResult['protected_verbatim'] = $protectedVerbatim
                    $resultObj = $normalizedResult
                }
            }
            # Persist token accounting (call was already counted up-front).
            $budget.tokens = [int]$budget.tokens + $localTokensTotal
            Write-Budget -Path $BudgetFileFull -Calls $budget.calls -Tokens $budget.tokens
        }
        catch {
            # Call was attempted/charged; record fallback deterministically.
            $invoked = $invokeAttempted
            $gate.decision = 'fallback'
            $gate.reason = "invoke-error:$($_.Exception.Message)"
            $resultObj = Build-Fallback $gate.reason
            # Persist budget (call already counted). Tokens remain as recorded.
            Write-Budget -Path $BudgetFileFull -Calls $budget.calls -Tokens ([int]$budget.tokens)
        }
    }
    else {
        # skip or fallback (pre-invoke)
        $reason = $gate.reason
        $resultObj = Build-Fallback $reason
        if ($gate.decision -eq 'skip') {
            # For skip we still produce deterministic output but mark skipped (not fallback-from-error).
            $fallbackUsed = $false
            $fallbackReason = $null
        }
    }

    # --- build appended block (cache-prefix safe: appended AFTER stable prefix) --------
    # The block is self-contained and traceable; it never replaces originals.
    $fallbackRefOut = if ($fallbackRef) { $fallbackRef } else { '' }
    $fallbackHashOut = if ($fallbackHash) { $fallbackHash } else { '' }
    $protectedBlock = @()
    foreach ($p in $protectedSource) {
        $protectedBlock += [ordered]@{ category = $p.Category; text = $p.Line; source = $sourceRef; sha256 = $sourceHash }
    }

    $appended = [ordered]@{
        kind       = 't512.preprocess.appended-block.v1'
        taskId     = $Id
        operation  = $Operation
        decision   = $gate.decision
        reason     = $gate.reason
        enabled    = [bool]$Enabled
        gates      = $gate
        source     = [ordered]@{
            ref              = $sourceRef
            sha256           = $sourceHash
            bytes            = $sourceBytes
            lines            = $sourceLines.Count
            fallback_ref     = $fallbackRefOut
            fallback_sha256  = $fallbackHashOut
        }
        result     = $resultObj
        never_compress = [ordered]@{
            config_ref    = (Get-Rel $NeverCompressPath $ProjectFull)
            config_sha256 = Get-Sha256Hex (Read-Text $NeverCompressPath)
            protected_verbatim = $protectedBlock
            protected_count    = $protectedBlock.Count
        }
        accounting = [ordered]@{
            local_tokens_in    = $localTokensIn
            local_tokens_out   = $localTokensOut
            local_tokens_total = $localTokensTotal
            estimated_source_bytes = $sourceBytes
            estimated_source_tokens_chars4 = [int][Math]::Ceiling($sourceBytes / 4.0)
            downstream_savings_bytes_est = if ($gate.decision -eq 'invoke' -and $invoked -and -not $fallbackUsed) { [Math]::Max(0, $sourceBytes - $Utf8NoBom.GetByteCount(($resultObj | ConvertTo-Json -Depth 8))) } else { 0 }
            downstream_savings_tokens_est_chars4 = 0
            budget_calls_used  = [int]$budget.calls
            budget_tokens_used = [int]$budget.tokens
        }
    }
    $appended.accounting.downstream_savings_tokens_est_chars4 = [int][Math]::Ceiling($appended.accounting.downstream_savings_bytes_est / 4.0)

    # Render appended block as text (for prompt injection after stable prefix).
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!-- T512 PREPROCESS APPENDED BLOCK (append after stable prefix; never replace originals) -->")
    [void]$sb.AppendLine("<!-- source: $sourceRef sha256=$sourceHash bytes=$sourceBytes -->")
    if ($fallbackRefOut) { [void]$sb.AppendLine("<!-- fallback-source: $fallbackRefOut sha256=$fallbackHashOut -->") }
    [void]$sb.AppendLine("## Local preprocessing ($Operation) [$($gate.decision)]")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("- task: $Id")
    [void]$sb.AppendLine("- decision: $($gate.decision) reason=$($gate.reason)")
    [void]$sb.AppendLine("- source: $sourceRef sha256=$sourceHash bytes=$sourceBytes")
    if ($fallbackRefOut) { [void]$sb.AppendLine("- fallback: $fallbackRefOut sha256=$fallbackHashOut") }
    [void]$sb.AppendLine("- never-compress: $((Get-Rel $NeverCompressPath $ProjectFull)) sha256=$($appended.never_compress.config_sha256)")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('### Result (deterministic/fallback-safe)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('```json')
    [void]$sb.AppendLine((($resultObj | ConvertTo-Json -Depth 10) -replace "`r`n", "`n"))
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('### Never-compress lines (verbatim, preserved)')
    [void]$sb.AppendLine('<!-- source: ' + $sourceRef + ' sha256=' + $sourceHash + ' -->')
    [void]$sb.AppendLine('')
    if ($protectedBlock.Count -eq 0) {
        [void]$sb.AppendLine('- (none matched)')
    } else {
        foreach ($p in $protectedBlock) {
            # Emit each protected line verbatim in a fenced-safe bullet.
            $safe = $p.text -replace "`r", ''
            [void]$sb.AppendLine("- [$($p.category)] $safe")
        }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('<!-- END T512 PREPROCESS APPENDED BLOCK -->')
    $blockText = ($sb.ToString() -replace "`r`n", "`n")

    # --- write outputs ---------------------------------------------------------------
    if (-not (Test-Path -LiteralPath $OutDirFull)) { New-Item -ItemType Directory -Force -Path $OutDirFull | Out-Null }
    $blockPath = if ($OutFile) { [System.IO.Path]::GetFullPath($OutFile) } else { Join-Path $OutDirFull ("$Operation-$($sourceHash.Substring(0,12)).md") }
    $blockDir = Split-Path -Parent $blockPath
    if ($blockDir -and -not (Test-Path -LiteralPath $blockDir)) { New-Item -ItemType Directory -Force -Path $blockDir | Out-Null }
    [System.IO.File]::WriteAllText($blockPath, $blockText, $Utf8NoBom)

    $jsonPath = [System.IO.Path]::ChangeExtension($blockPath, '.json')
    [System.IO.File]::WriteAllText($jsonPath, (([pscustomobject]$appended | ConvertTo-Json -Depth 12) -replace "`r`n", "`n") + "`n", $Utf8NoBom)

    # Telemetry (append-only JSONL) for T513-format accounting.
    $telemetryDir = Split-Path -Parent $TelemetryFileFull
    if ($telemetryDir -and -not (Test-Path -LiteralPath $telemetryDir)) { New-Item -ItemType Directory -Force -Path $telemetryDir | Out-Null }
    $telemetry = [ordered]@{
        ts         = (Get-Date).ToUniversalTime().ToString('o')
        taskId     = $Id
        operation  = $Operation
        decision   = $gate.decision
        reason     = $gate.reason
        model      = $Model
        source_ref = $sourceRef
        source_sha256 = $sourceHash
        source_bytes  = $sourceBytes
        local_tokens_in    = $localTokensIn
        local_tokens_out   = $localTokensOut
        local_tokens_total = $localTokensTotal
        est_source_tokens_chars4 = $appended.accounting.estimated_source_tokens_chars4
        downstream_savings_bytes_est = $appended.accounting.downstream_savings_bytes_est
        downstream_savings_tokens_est_chars4 = $appended.accounting.downstream_savings_tokens_est_chars4
        invoked    = $invoked
        fallback   = ($gate.decision -eq 'fallback')
        skipped    = ($gate.decision -eq 'skip')
    }
    [System.IO.File]::AppendAllText($TelemetryFileFull, (([pscustomobject]$telemetry | ConvertTo-Json -Depth 6 -Compress) + "`n"), $Utf8NoBom)

    $result = [pscustomobject]@{
        Status          = $gate.decision
        Reason          = $gate.reason
        TaskId          = $Id
        Operation       = $Operation
        Source          = $sourceRef
        SourceSha256    = $sourceHash
        SourceBytes     = $sourceBytes
        BlockPath       = (Get-Rel $blockPath $ProjectFull)
        JsonPath        = (Get-Rel $jsonPath $ProjectFull)
        TelemetryPath   = (Get-Rel $TelemetryFileFull $ProjectFull)
        Invoked         = $invoked
        Fallback        = ($gate.decision -eq 'fallback')
        Skipped         = ($gate.decision -eq 'skip')
        LocalTokensIn   = $localTokensIn
        LocalTokensOut  = $localTokensOut
        LocalTokensTotal= $localTokensTotal
        ProtectedLines  = $protectedBlock.Count
        BenefitThresholdBytes = $MinPromptBytes
        BudgetCallsUsed = [int]$budget.calls
        BudgetTokensUsed= [int]$budget.tokens
    }
    if ($Json) { $result | ConvertTo-Json -Depth 8 }
    else {
        Write-Output "local-preprocess [$($gate.decision)] op=$Operation task=$Id source=$sourceRef bytes=$sourceBytes protected=$($protectedBlock.Count) reason=$($gate.reason)"
        Write-Output "  block: $($result.BlockPath)"
        Write-Output "  json:  $($result.JsonPath)"
    }
    exit 0
}
