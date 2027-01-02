#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic 0-inference compliance guard for the CI fast-preflight job
    (D-255; T1178).

.DESCRIPTION
    Audits the `preflight` job of .github/workflows/ci.yml with no inference,
    no network call and no YAML module dependency (deterministic line
    scanner). Contract enforced:

      C1 every preflight step is classified: either a pinned checkout action
         (actions/checkout@<40-hex-sha>, no run block) or a named step in the
         known deterministic-script table below.
      C2 a known script step runs under `shell: pwsh`, carries a `run:` block,
         references its declared deterministic script(s) and no other repo
         .ps1 script, and the invoked script exists on disk.
      C3 no preflight step text and no invoked preflight script contains a
         forbidden inference marker: LLM/HTTP inference endpoints, HTTP client
         invocations (Invoke-RestMethod/Invoke-WebRequest/curl/wget/irm/iwr/
         HttpClient/WebClient), `decision-gate.ps1 -Enabled`, inference CLIs
         (opencode run, ollama run, llama-server, llama-cli, vllm, liteLLM)
         or GitHub secrets access in the workflow step.
      C4 any unknown preflight step fails closed: a new step must be
         classified here with its deterministic script.
      C5 documented exceptions must carry a non-empty Reason; an exception
         that suppresses nothing (stale) also fails closed.

    Comment-only lines (leading '#') are ignored by the marker scan so a
    comment that names a forbidden marker does not trip the guard. Scripts
    invoked by preflight are scanned on disk; the guard's own source is
    recorded as a documented self-scan exception because its marker table is
    data by construction and its execution is deterministic.

    Dot-source to reuse the checks without running the CLI:
        . ./tools/zero-token-preflight-guard.ps1
        Test-ZeroTokenPreflight -Content $text -RepoRoot C:\repo

    Exit codes: 0 = clean, 1 = violation, 2 = usage/IO error.

    Read-only; never calls a model, the network or gh. Compatible with
    Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$WorkflowPath = '',
    [object[]]$Exceptions = $null,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$script:ZeroTokenGuardScriptPath = ''
if ($PSCommandPath) { $script:ZeroTokenGuardScriptPath = [System.IO.Path]::GetFullPath($PSCommandPath) }
elseif ($MyInvocation.MyCommand.Path) { $script:ZeroTokenGuardScriptPath = [System.IO.Path]::GetFullPath($MyInvocation.MyCommand.Path) }

# Known deterministic preflight steps (T1178 audit snapshot of origin/main).
# Every entry maps the exact workflow step name to the deterministic script(s)
# its run block must invoke. A new/renamed preflight step is an unknown-step
# violation until it is classified here with its deterministic script.
$script:ZeroTokenKnownSteps = @(
    @{ Name = 'Manifest + root-module drift guard'; Scripts = @('tools/root-module-drift-guard.ps1') },
    @{ Name = 'Defender forbidden-op guard (T1111 / #1087)'; Scripts = @('tools/defender-forbidden-op-guard.ps1') },
    @{ Name = 'Decision-ID citation guard (T1133 / #1140)'; Scripts = @('tools/decision-citation-guard.ps1') },
    @{ Name = 'PowerShell syntax / BOM / native-stderr guard (changed .ps1)'; Scripts = @('tools/syntax-guard.ps1') },
    @{ Name = 'Shell command preflight guard tests (T1141 / #1161)'; Scripts = @('tools/shell-command-preflight-tests.ps1') },
    @{ Name = 'PS1 BOM guard self-tests (T1142/#996)'; Scripts = @('tools/ps1-bom-guard-tests.ps1') },
    @{ Name = 'Anti-cheat lint (T1008/#979)'; Scripts = @('tools/anti-cheat-lint.ps1') },
    @{ Name = 'Anti-cheat lint self-tests (T1008/#979)'; Scripts = @('tools/anti-cheat-lint-tests.ps1') },
    @{ Name = 'Policy registry validator (T1140/#1152, ratchet T1145/#1244)'; Scripts = @('tools/policy-registry-validator.ps1') },
    @{ Name = 'Pre-push secret/PII diff scan (T986 / #953)'; Scripts = @('tools/push-pii-scrub-scan.ps1') },
    @{ Name = 'README drift check (T1137 / #1035)'; Scripts = @('tools/readme-drift-check.ps1') },
    @{ Name = 'Markdown token-delta gate (changed .md, T1020/#992)'; Scripts = @('tools/context-budget-lint.ps1') },
    @{ Name = 'Issue dedup guard tests (hermetic, no network)'; Scripts = @('tools/issue-create-dedup-tests.ps1') },
    @{ Name = 'min_tests test-count floor guard (T1009/#980)'; Scripts = @('tools/min-tests-guard.ps1') },
    @{ Name = 'min_tests guard self-tests (T1009/#980)'; Scripts = @('tools/min-tests-guard-tests.ps1') },
    @{ Name = 'Swarm idle-capacity guard tests (PS 7, fail-closed)'; Scripts = @('tools/swarm-idle-guard-tests.ps1') },
    @{ Name = 'AGENTS invariant lint (T1014/#985, blocking)'; Scripts = @('tools/agents-invariant-lint.ps1') },
    @{ Name = 'Context budget lint (always-loaded AGENTS.md / DECISIONS)'; Scripts = @('tools/context-budget-lint.ps1') },
    @{ Name = 'Rules token audit (dry-run, no report written)'; Scripts = @('tools/rules-token-audit.ps1') },
    @{ Name = 'README docs drift check (high/medium drift fails)'; Scripts = @('tools/docs-drift-check.ps1') },
    @{ Name = 'Advisory ledger guard (check-only, side-effect-free)'; Scripts = @('tools/advisory-action-guard.ps1') },
    @{ Name = 'Deny-path commit guard (T1163/#1305)'; Scripts = @('tools/deny-path-commit-guard.ps1') }
)

# Only this pinned checkout action may appear as a `uses:` step in preflight.
$script:ZeroTokenAllowedUsesPattern = '^actions/checkout@[0-9a-f]{40}(\s+#.*)?$'

# Forbidden inference markers (D-255). Each is deterministic regex data.
$script:ZeroTokenForbiddenMarkers = @(
    @{
        Id = 'inference-endpoint'
        Pattern = '(?i)(api\.openai\.com|api\.anthropic\.com|generativelanguage\.googleapis\.com|openrouter\.ai|api\.deepseek\.com|api\.groq\.com|api\.mistral\.ai|api\.together\.(?:xyz|ai)|localhost:11434|localhost:8080|127\.0\.0\.1:8080|/v1/chat/completions|/v1/completions|/v1/responses|/v1/embeddings|/v1/messages)'
    },
    @{
        Id = 'http-client'
        Pattern = '(?i)\b(Invoke-RestMethod|Invoke-WebRequest|irm|iwr|curl|curl\.exe|wget|Start-BitsTransfer|HttpClient|WebClient)\b'
    },
    @{
        Id = 'decision-gate-inference'
        Pattern = '(?i)decision-gate\.ps1[^\r\n]*-Enabled'
    },
    @{
        Id = 'inference-cli'
        Pattern = '(?i)\b(opencode\s+run|opencode\s+serve|ollama\s+run|llama-server|llama-cli|vllm|liteLLM)\b'
    },
    @{
        Id = 'secrets-access'
        Pattern = '(?i)\$\{\{\s*secrets\.'
    }
)

# Documented exceptions: @{ Step = '<exact step name or *>'; Marker = '<marker id>'; Reason = '<non-empty why>' }
# Empty today: all preflight steps are clean deterministic scripts.
$script:ZeroTokenPreflightExceptions = @()

function New-ZeroTokenViolation {
    [CmdletBinding()]
    param(
        [string]$Step = '',
        [Parameter(Mandatory = $true)][string]$Rule,
        [Parameter(Mandatory = $true)][string]$Detail
    )
    return [pscustomobject]@{ Step = $Step; Rule = $Rule; Detail = $Detail }
}

function Get-ZeroTokenPreflightBlock {
    <#
    .SYNOPSIS
        Returns the `preflight` job lines (with 1-based workflow line numbers).
        Found=$false when no preflight job exists under jobs:.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Content)
    $lines = @($Content -split "`r?`n")
    $block = New-Object 'System.Collections.Generic.List[object]'
    $inJobs = $false
    $inPreflight = $false
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        $number = $i + 1
        if (-not $inJobs) {
            if ($line -match '^jobs:\s*$') { $inJobs = $true }
            continue
        }
        if ($inPreflight) {
            if ($line -match '^\S') { break }
            if ($line -match '^  [A-Za-z0-9_-]+:\s*(#.*)?$') { break }
            $block.Add([pscustomobject]@{ Number = $number; Text = $line })
            continue
        }
        if ($line -match '^  preflight:\s*(#.*)?$') {
            $inPreflight = $true
            $found = $true
            continue
        }
        if ($line -match '^\S') { break }
    }
    return [pscustomobject]@{ Found = $found; Lines = @($block.ToArray()) }
}

function Get-ZeroTokenRawSteps {
    <#
    .SYNOPSIS
        Splits the preflight job's `steps:` block into raw step line lists.
    #>
    [CmdletBinding()]
    param([object[]]$BlockLines)
    $steps = New-Object 'System.Collections.Generic.List[object]'
    if ($null -eq $BlockLines) { return @() }
    $inSteps = $false
    $current = $null
    foreach ($bl in @($BlockLines)) {
        $text = [string]$bl.Text
        $number = [int]$bl.Number
        if (-not $inSteps) {
            if ($text -match '^    steps:\s*$') { $inSteps = $true }
            continue
        }
        if ($text -match '^      - (.*)$') {
            if ($null -ne $current) { $steps.Add($current) }
            $current = [pscustomobject]@{
                FirstLine = $number
                Lines = New-Object 'System.Collections.Generic.List[object]'
            }
            $current.Lines.Add([pscustomobject]@{ Number = $number; Text = [string]$Matches[1]; First = $true })
            continue
        }
        if ($null -eq $current) { continue }
        if ($text -match '^\s*$') { continue }
        if ($text -match '^      #') { continue }
        if ($text -match '^ {0,6}\S') {
            $steps.Add($current)
            $current = $null
            $inSteps = $false
            continue
        }
        $current.Lines.Add([pscustomobject]@{ Number = $number; Text = $text; First = $false })
    }
    if ($null -ne $current) { $steps.Add($current) }
    return @($steps.ToArray())
}

function ConvertTo-ZeroTokenStep {
    <#
    .SYNOPSIS
        Extracts name/uses/shell/run from one raw preflight step.
    #>
    [CmdletBinding()]
    param($RawStep)
    $name = ''
    $uses = ''
    $shell = ''
    $hasRun = $false
    $runLines = New-Object 'System.Collections.Generic.List[object]'
    $lines = $RawStep.Lines.ToArray()
    $i = 0
    while ($i -lt $lines.Count) {
        $text = [string]$lines[$i].Text
        $isFirst = [bool]$lines[$i].First
        $pattern = if ($isFirst) { '^([A-Za-z0-9_-]+):\s*(.*)$' } else { '^        ([A-Za-z0-9_-]+):\s*(.*)$' }
        if ($text -notmatch $pattern) { $i++; continue }
        $key = $Matches[1].ToLowerInvariant()
        $val = ([string]$Matches[2]).Trim()
        if ($key -eq 'run') {
            $hasRun = $true
            if ($val -in @('|', '>', '|-', '>-', '|+', '>+')) {
                $i++
                while ($i -lt $lines.Count) {
                    $rt = [string]$lines[$i].Text
                    if ($rt -match '^\s*$') {
                        $runLines.Add([pscustomobject]@{ Number = [int]$lines[$i].Number; Text = '' })
                        $i++
                        continue
                    }
                    if ($rt -match '^ {0,8}\S') { break }
                    $runLines.Add([pscustomobject]@{ Number = [int]$lines[$i].Number; Text = $rt })
                    $i++
                }
                continue
            }
            if ($val.Length -gt 0) {
                $runLines.Add([pscustomobject]@{ Number = [int]$lines[$i].Number; Text = $val })
            }
            $i++
            continue
        }
        if ($key -eq 'name' -and $name -eq '') { $name = $val }
        elseif ($key -eq 'uses' -and $uses -eq '') { $uses = $val }
        elseif ($key -eq 'shell' -and $shell -eq '') { $shell = $val }
        $i++
    }
    $allLines = New-Object 'System.Collections.Generic.List[string]'
    $allNumbers = New-Object 'System.Collections.Generic.List[int]'
    foreach ($l in $lines) {
        $allLines.Add([string]$l.Text)
        $allNumbers.Add([int]$l.Number)
    }
    return [pscustomobject]@{
        Name = $name
        Uses = $uses
        Shell = $shell
        HasRun = $hasRun
        RunLines = @($runLines.ToArray())
        RunText = ((@($runLines.ToArray() | ForEach-Object { $_.Text })) -join "`n")
        AllLines = @($allLines.ToArray())
        AllNumbers = @($allNumbers.ToArray())
        StartLine = [int]$RawStep.FirstLine
    }
}

function Find-ZeroTokenMarkers {
    <#
    .SYNOPSIS
        Line-scans text for forbidden markers; comment-only lines are ignored.
        Returns first matching line per marker id, in marker-table order.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Lines = @(),
        [AllowEmptyCollection()][int[]]$Numbers = @(),
        [object[]]$Markers = $null
    )
    if ($null -eq $Markers) { $Markers = $script:ZeroTokenForbiddenMarkers }
    $found = New-Object 'System.Collections.Generic.List[object]'
    $texts = @()
    $nums = @()
    for ($i = 0; $i -lt @($Lines).Count; $i++) {
        $t = [string]$Lines[$i]
        $trim = $t.Trim()
        if ($trim.StartsWith('#')) { continue }
        $texts += $t
        $n = 0
        if ($i -lt @($Numbers).Count) { $n = [int]$Numbers[$i] }
        $nums += $n
    }
    foreach ($m in @($Markers)) {
        for ($j = 0; $j -lt $texts.Count; $j++) {
            if ($texts[$j] -match $m.Pattern) {
                $excerpt = ($texts[$j].Trim())
                if ($excerpt.Length -gt 160) { $excerpt = $excerpt.Substring(0, 160) + '...' }
                $found.Add([pscustomobject]@{ Id = [string]$m.Id; Line = [int]$nums[$j]; Excerpt = $excerpt })
                break
            }
        }
    }
    return @($found.ToArray())
}

function Get-ZeroTokenScriptRefs {
    <#
    .SYNOPSIS
        Normalized repo-relative .ps1 paths referenced by a run block
        (comment-only lines ignored).
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text)
    $refs = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    foreach ($raw in @($Text -split "`r?`n")) {
        $line = [string]$raw
        if ($line.Trim().StartsWith('#')) { continue }
        foreach ($m in [regex]::Matches($line, '(?i)[A-Za-z0-9_./\\-]+\.ps1')) {
            $p = $m.Value.Replace('\', '/')
            while ($p.StartsWith('./')) { $p = $p.Substring(2) }
            $p = $p.ToLowerInvariant()
            if (-not $seen.ContainsKey($p)) {
                $seen[$p] = $true
                $refs.Add($p)
            }
        }
    }
    return @($refs.ToArray())
}

function Test-ZeroTokenPreflight {
    <#
    .SYNOPSIS
        Audits a ci.yml text for D-255 preflight compliance. Returns
        Ok/Steps/Exceptions/Violations without touching the network.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [string]$RepoRoot = '',
        [object[]]$Exceptions = $null
    )
    $violations = New-Object 'System.Collections.Generic.List[object]'
    $exceptionsOut = New-Object 'System.Collections.Generic.List[object]'
    $stepsOut = New-Object 'System.Collections.Generic.List[object]'

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
    }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

    if ($null -eq $Exceptions) { $Exceptions = $script:ZeroTokenPreflightExceptions }

    # Normalize/validate documented exceptions first (fail closed on bad data).
    $excList = New-Object 'System.Collections.Generic.List[object]'
    foreach ($e in @($Exceptions)) {
        if ($null -eq $e) { continue }
        $eStep = ''
        $eMarker = ''
        $eReason = ''
        if ($e -is [System.Collections.IDictionary]) {
            if ($e.Contains('Step')) { $eStep = [string]$e['Step'] }
            elseif ($e.Contains('step')) { $eStep = [string]$e['step'] }
            if ($e.Contains('Marker')) { $eMarker = [string]$e['Marker'] }
            elseif ($e.Contains('marker')) { $eMarker = [string]$e['marker'] }
            if ($e.Contains('Reason')) { $eReason = [string]$e['Reason'] }
            elseif ($e.Contains('reason')) { $eReason = [string]$e['reason'] }
        }
        else {
            if ($e.PSObject.Properties['Step']) { $eStep = [string]$e.Step }
            if ($e.PSObject.Properties['Marker']) { $eMarker = [string]$e.Marker }
            if ($e.PSObject.Properties['Reason']) { $eReason = [string]$e.Reason }
        }
        if ([string]::IsNullOrWhiteSpace($eStep) -or [string]::IsNullOrWhiteSpace($eMarker) -or [string]::IsNullOrWhiteSpace($eReason)) {
            $violations.Add((New-ZeroTokenViolation -Step $eStep -Rule 'exception-without-reason' -Detail 'documented exception must have Step, Marker and a non-empty Reason'))
            continue
        }
        $excList.Add([pscustomobject]@{ Step = $eStep; Marker = $eMarker; Reason = $eReason; Used = $false })
    }

    $block = Get-ZeroTokenPreflightBlock -Content $Content
    if (-not $block.Found) {
        $violations.Add((New-ZeroTokenViolation -Rule 'preflight-job-not-found' -Detail 'no `preflight:` job found under jobs: in the workflow'))
        return [pscustomobject]@{
            Ok = $false
            StepCount = 0
            Steps = @()
            Exceptions = @()
            Violations = @($violations.ToArray())
        }
    }

    $rawSteps = @(Get-ZeroTokenRawSteps -BlockLines $block.Lines)
    if ($rawSteps.Count -eq 0) {
        $violations.Add((New-ZeroTokenViolation -Rule 'preflight-steps-not-found' -Detail 'preflight job has no parseable `steps:` entries'))
    }

    foreach ($raw in $rawSteps) {
        $step = ConvertTo-ZeroTokenStep -RawStep $raw
        $label = $step.Name
        if ([string]::IsNullOrWhiteSpace($label) -and -not [string]::IsNullOrWhiteSpace($step.Uses)) { $label = $step.Uses }
        if ([string]::IsNullOrWhiteSpace($label)) { $label = ('line ' + $step.StartLine) }
        $status = 'pass'
        $scriptsOut = @()
        $kind = 'script'
        $stepViolationStart = $violations.Count

        # Marker scan over the whole step text (name, uses, shell, run).
        $stepMarkers = @(Find-ZeroTokenMarkers -Lines $step.AllLines -Numbers $step.AllNumbers)
        foreach ($hit in $stepMarkers) {
            $matchedExc = $null
            foreach ($exc in $excList) {
                if ($exc.Marker -ne $hit.Id) { continue }
                if ($exc.Step -ne '*' -and -not [string]::Equals($exc.Step, $step.Name, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                $matchedExc = $exc
                break
            }
            if ($null -ne $matchedExc) {
                $matchedExc.Used = $true
                $exceptionsOut.Add([pscustomobject]@{ Step = $label; Marker = $hit.Id; Reason = $matchedExc.Reason; Line = $hit.Line })
                continue
            }
            $violations.Add((New-ZeroTokenViolation -Step $label -Rule ('forbidden-marker-' + $hit.Id) -Detail ("workflow line {0}: {1}" -f $hit.Line, $hit.Excerpt)))
        }

        if (-not [string]::IsNullOrWhiteSpace($step.Uses)) {
            $kind = 'uses'
            if ($step.Uses -notmatch $script:ZeroTokenAllowedUsesPattern) {
                $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'unexpected-uses' -Detail ("preflight uses step is not an allowlisted pinned checkout action: {0}" -f $step.Uses)))
            }
            if ($step.HasRun) {
                $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'uses-with-run' -Detail 'a uses step must not also carry a run block'))
            }
            if ($violations.Count -gt $stepViolationStart) { $status = 'fail' }
            $stepsOut.Add([pscustomobject]@{
                Name = $step.Name
                Kind = $kind
                Uses = $step.Uses
                Shell = $step.Shell
                Scripts = @()
                Status = $status
                Line = $step.StartLine
            })
            continue
        }

        if ([string]::IsNullOrWhiteSpace($step.Name)) {
            $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'missing-name' -Detail 'preflight script step must have a name so it can be classified'))
        }

        $expected = New-Object 'System.Collections.Generic.List[string]'
        $known = $null
        foreach ($k in @($script:ZeroTokenKnownSteps)) {
            if ([string]::Equals([string]$k.Name, $step.Name, [System.StringComparison]::OrdinalIgnoreCase)) {
                $known = $k
                break
            }
        }

        if ($null -eq $known) {
            $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'unknown-step' -Detail 'unknown preflight step (fail closed): classify it in tools/zero-token-preflight-guard.ps1 with its deterministic script'))
        }
        else {
            if ($step.Shell -ne 'pwsh') {
                $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'non-pwsh-shell' -Detail ("known step must declare `shell: pwsh` (found: '{0}')" -f $step.Shell)))
            }
            if (-not $step.HasRun) {
                $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'missing-run' -Detail 'known deterministic step has no `run:` block'))
            }

            foreach ($s in @($known.Scripts)) { $expected.Add(([string]$s).Replace('\', '/').ToLowerInvariant()) }
            $refs = @(Get-ZeroTokenScriptRefs -Text $step.RunText)
            foreach ($r in $refs) {
                if (-not $expected.Contains($r)) {
                    $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'unknown-script' -Detail ("run block references undeclared script '{0}' (declared: {1})" -f $r, (@($expected.ToArray()) -join ', '))))
                }
            }
            foreach ($exp in @($expected.ToArray())) {
                if ($refs -notcontains $exp) {
                    $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'missing-script-ref' -Detail ("run block does not invoke its declared deterministic script '{0}'" -f $exp)))
                }
                $full = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $exp.Replace('/', [System.IO.Path]::DirectorySeparatorChar)))
                if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                    $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'missing-script-file' -Detail ("declared script not found on disk: {0}" -f $exp)))
                    continue
                }
                if ($script:ZeroTokenGuardScriptPath -ne '' -and [string]::Equals($full, $script:ZeroTokenGuardScriptPath, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $exceptionsOut.Add([pscustomobject]@{ Step = $label; Marker = 'self-scan'; Reason = 'guard source holds the forbidden-marker table as data; execution is deterministic (read-only scan, no network/model calls)'; Line = 0 })
                    continue
                }
                $scriptText = ''
                try { $scriptText = [System.IO.File]::ReadAllText($full) } catch { $violations.Add((New-ZeroTokenViolation -Step $label -Rule 'script-unreadable' -Detail ("cannot read {0}: {1}" -f $exp, $_.Exception.Message))); continue }
                $scriptLines = @($scriptText -split "`r?`n")
                $scriptNumbers = @()
                for ($ln = 1; $ln -le $scriptLines.Count; $ln++) { $scriptNumbers += $ln }
                $scriptMarkers = @(Find-ZeroTokenMarkers -Lines $scriptLines -Numbers $scriptNumbers)
                foreach ($hit in $scriptMarkers) {
                    $matchedExc = $null
                    foreach ($exc in $excList) {
                        if ($exc.Marker -ne $hit.Id) { continue }
                        if ($exc.Step -ne '*' -and -not [string]::Equals($exc.Step, $step.Name, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                        $matchedExc = $exc
                        break
                    }
                    if ($null -ne $matchedExc) {
                        $matchedExc.Used = $true
                        $exceptionsOut.Add([pscustomobject]@{ Step = $label; Marker = $hit.Id; Reason = $matchedExc.Reason; Line = $hit.Line })
                        continue
                    }
                    $violations.Add((New-ZeroTokenViolation -Step $label -Rule ('script-forbidden-marker-' + $hit.Id) -Detail ("{0}:{1}: {2}" -f $exp, $hit.Line, $hit.Excerpt)))
                }
                $scriptsOut += $exp
            }
        }

        if ($violations.Count -gt $stepViolationStart) { $status = 'fail' }
        $stepsOut.Add([pscustomobject]@{
            Name = $step.Name
            Kind = 'script'
            Uses = ''
            Shell = $step.Shell
            Scripts = @($expected.ToArray())
            Status = $status
            Line = $step.StartLine
        })
    }

    foreach ($exc in $excList) {
        if (-not $exc.Used) {
            $violations.Add((New-ZeroTokenViolation -Step $exc.Step -Rule 'stale-exception' -Detail ("documented exception suppresses nothing (marker '{0}')" -f $exc.Marker)))
        }
    }

    return [pscustomobject]@{
        Ok = ($violations.Count -eq 0)
        StepCount = $stepsOut.Count
        Steps = @($stepsOut.ToArray())
        Exceptions = @($exceptionsOut.ToArray())
        Violations = @($violations.ToArray())
    }
}

# CLI entry point: run only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
            $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
        }
        $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
        if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
            [Console]::Error.WriteLine("zero-token-preflight-guard: ERROR repo root not found: $RepoRoot")
            exit 2
        }
        if ([string]::IsNullOrWhiteSpace($WorkflowPath)) {
            $WorkflowPath = Join-Path $RepoRoot '.github\workflows\ci.yml'
        }
        if (-not (Test-Path -LiteralPath $WorkflowPath -PathType Leaf)) {
            [Console]::Error.WriteLine("zero-token-preflight-guard: ERROR workflow not found: $WorkflowPath")
            exit 2
        }
        $content = [System.IO.File]::ReadAllText($WorkflowPath)
        $result = Test-ZeroTokenPreflight -Content $content -RepoRoot $RepoRoot -Exceptions $Exceptions
    }
    catch {
        [Console]::Error.WriteLine("zero-token-preflight-guard: ERROR " + $_.Exception.Message)
        exit 2
    }

    if ($Json) {
        $payload = [pscustomobject]@{
            ok = $result.Ok
            workflow = $WorkflowPath
            step_count = $result.StepCount
            steps = $result.Steps
            exceptions = $result.Exceptions
            violations = $result.Violations
        }
        Write-Output ($payload | ConvertTo-Json -Depth 6)
        if ($result.Ok) { exit 0 } else { exit 1 }
    }

    Write-Output ("zero-token-preflight-guard: auditing {0}" -f $WorkflowPath)
    foreach ($s in @($result.Steps)) {
        $what = ''
        if ($s.Kind -eq 'uses') { $what = 'pinned checkout action: ' + $s.Uses }
        else { $what = 'deterministic: ' + (@($s.Scripts) -join ', ') }
        Write-Output ("  {0}  {1} -> {2}" -f $s.Status.ToUpperInvariant(), $s.Name, $what)
    }
    foreach ($e in @($result.Exceptions)) {
        Write-Output ("  EXCEPTION  {0} marker={1} reason={2}" -f $e.Step, $e.Marker, $e.Reason)
    }
    foreach ($v in @($result.Violations)) {
        if ($v.Step) { Write-Output ("  FAIL  {0}: {1}: {2}" -f $v.Step, $v.Rule, $v.Detail) }
        else { Write-Output ("  FAIL  {0}: {1}" -f $v.Rule, $v.Detail) }
    }
    Write-Output ("zero-token-preflight-guard: {0} steps audited, {1} violations, {2} exceptions" -f $result.StepCount, $result.Violations.Count, $result.Exceptions.Count)
    if ($result.Ok) { exit 0 } else { exit 1 }
}
