#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic READ-ONLY drift guard for the OpenCode default model (T501 / #646).

.DESCRIPTION
    Checks exactly two fields of an opencode.json config:
      * top-level `model`
      * `agents.orchestrator.model`

    Managed models (canonical owner default):
      Remote = commandcode/deepseek/deepseek-v4.1-flash
      Local  = basalt/qwen4-local

    PASS: both fields equal the SAME managed model (Remote+Remote or Local+Local).
    FAIL: fields disagree; either field is not one of the two managed models
          (e.g. an unmanaged pin such as llama-local/qwen3.5-9b); either key is
          missing; a managed key is duplicated (ambiguous JSON); non-string
          value; malformed JSON; or the detected mode differs from -Mode.

    READ-ONLY: never writes, creates backups, starts/stops servers or mutates
    harness state. Safe to invoke from the pre-dispatch gate.

.PARAMETER ConfigPath
    Path to opencode.json. Default: <home>/.config/opencode/opencode.json.
    Tests always pass a temp fixture copy.

.PARAMETER Mode
    Optional expected mode: Remote or Local. When supplied, a consistent state
    in the other mode FAILs (owner-selection drift check).

.PARAMETER Json
    Emit machine-readable JSON only on stdout; the human line goes to stderr.
    Without -Json, both the human summary and a `GUARD_JSON=` line go to stdout.

.PARAMETER Help
    Print usage and exit 2.

.EXAMPLE
    pwsh tools/model-drift-guard.ps1 -ConfigPath <fixture>
    pwsh tools/model-drift-guard.ps1 -ConfigPath <fixture> -Mode Remote -Json

.OUTPUTS
    Exit codes: 0 = PASS, 1 = FAIL (drift), 2 = usage/parse error.
#>

$ErrorActionPreference = 'Stop'

$script:RemoteModel = 'commandcode/deepseek/deepseek-v4.1-flash'
$script:LocalModel = 'basalt/qwen4-local'

function Show-Usage {
    $text = @(
        'Usage: model-drift-guard.ps1 [-ConfigPath <opencode.json>] [-Mode Remote|Local] [-Json]'
        '  Read-only. Exit 0 = PASS, 1 = FAIL (drift), 2 = usage/parse error.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict            = 'USAGE'
        reason             = $Message
        expectedMode       = ''
        detectedMode       = 'Unknown'
        topModel           = $null
        orchestratorModel  = $null
        managedRemote      = $script:RemoteModel
        managedLocal       = $script:LocalModel
        configPath         = ''
        errors             = @($Message)
    }
    $json = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] model-drift-guard: $Message")
    [Console]::Error.WriteLine("GUARD_JSON=$json")
    Show-Usage
    exit 2
}

# Manual argument parsing: any bad/unknown switch is a deterministic exit 2 on
# both Windows PowerShell 5.1 and PowerShell 7 (native parameter binding would
# otherwise exit 1 on -File invocation).
$ConfigPath = ''
$ExpectedMode = ''
$AsJson = $false
$i = 0
while ($i -lt $args.Count) {
    $arg = [string]$args[$i]
    $name = $arg
    $inlineValue = $null
    $eq = $arg.IndexOf('=')
    if ($arg.StartsWith('-') -and $eq -gt 1) {
        $name = $arg.Substring(0, $eq)
        $inlineValue = $arg.Substring($eq + 1)
    }
    switch ($name) {
        '-ConfigPath' {
            if ($null -ne $inlineValue) { $ConfigPath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-ConfigPath requires a value' }
                $ConfigPath = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-Mode' {
            if ($null -ne $inlineValue) { $ExpectedMode = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-Mode requires a value (Remote or Local)' }
                $ExpectedMode = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-Json' { $AsJson = $true; $i++ }
        '-Help' { Write-UsageError 'help requested' }
        '--help' { Write-UsageError 'help requested' }
        default { Write-UsageError "unknown or malformed argument '$arg'" }
    }
}
if ($ExpectedMode -ne '' -and $ExpectedMode -notin @('Remote', 'Local')) {
    Write-UsageError "invalid -Mode '$ExpectedMode' (expected Remote or Local)"
}
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $homeDir = $HOME
    if ([string]::IsNullOrEmpty($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    $ConfigPath = Join-Path $homeDir '.config/opencode/opencode.json'
}

function Read-JsonText {
    # Reads a file as UTF-8 text, stripping a leading BOM. Returns @{ Text; HasBom }.
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    return @{ Text = $text; HasBom = $hasBom }
}

function Get-StringSpan {
    # Index of the closing quote (inclusive) for the JSON string starting at
    # $QuoteIndex; escape aware. Returns $null when unterminated.
    param([string]$Text, [int]$QuoteIndex)
    $j = $QuoteIndex + 1
    while ($j -lt $Text.Length) {
        $c = $Text[$j]
        if ($c -eq '\') { $j += 2; continue }
        if ($c -eq '"') { return @{ Start = $QuoteIndex; End = $j } }
        $j++
    }
    return $null
}

function Find-DirectMember {
    <#
        All direct members named $Name of the JSON object starting at $OpenIndex
        (the '{'). Returns an array of @{ Key; ValueStart; ValueEnd; IsString;
        Value }. Brace/bracket and string aware; used to detect duplicate keys
        that ConvertFrom-Json silently collapses.
    #>
    param([string]$Text, [int]$OpenIndex, [string]$Name)
    $found = @()
    $k = $OpenIndex + 1
    $depth = 1
    while ($k -lt $Text.Length) {
        $c = $Text[$k]
        if ($c -eq '"') {
            $span = Get-StringSpan $Text $k
            if ($null -eq $span) { throw 'unterminated JSON string' }
            $j = $span.End + 1
            while ($j -lt $Text.Length -and [char]::IsWhiteSpace($Text[$j])) { $j++ }
            if ($depth -eq 1 -and $j -lt $Text.Length -and $Text[$j] -eq ':') {
                $key = $Text.Substring($span.Start + 1, $span.End - $span.Start - 1)
                $v = $j + 1
                while ($v -lt $Text.Length -and [char]::IsWhiteSpace($Text[$v])) { $v++ }
                if ($v -lt $Text.Length -and $Text[$v] -eq '"') {
                    $vspan = Get-StringSpan $Text $v
                    if ($null -eq $vspan) { throw 'unterminated JSON string value' }
                    if ($key -eq $Name) {
                        $found += @{
                            Key        = $key
                            ValueStart = $v
                            ValueEnd   = $vspan.End + 1
                            IsString   = $true
                            Value      = $Text.Substring($vspan.Start + 1, $vspan.End - $vspan.Start - 1)
                        }
                    }
                    $k = $vspan.End + 1
                    continue
                }
                if ($key -eq $Name) {
                    $found += @{ Key = $key; ValueStart = $v; ValueEnd = $null; IsString = $false; Value = $null }
                }
                $k = $v
                continue
            }
            $k = $span.End + 1
            continue
        }
        if ($c -eq '{' -or $c -eq '[') { $depth++ }
        elseif ($c -eq '}' -or $c -eq ']') {
            $depth--
            if ($depth -eq 0) { break }
        }
        $k++
    }
    return @($found)
}

function Get-RootOpenIndex {
    param([string]$Text)
    $k = 0
    while ($k -lt $Text.Length -and [char]::IsWhiteSpace($Text[$k])) { $k++ }
    if ($k -ge $Text.Length -or $Text[$k] -ne '{') { throw 'config root is not a JSON object' }
    return $k
}

$topModel = $null
$orchModel = $null
$detectedMode = 'Unknown'
$errors = @()

try {
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "config not found: $ConfigPath"
    }
    $read = Read-JsonText $ConfigPath
    $text = $read.Text
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "malformed JSON: $($_.Exception.Message)" }
    if ($null -eq $parsed -or $parsed -isnot [pscustomobject]) {
        throw 'config root is not a JSON object'
    }
    $rootOpen = Get-RootOpenIndex $text

    $topHits = @(Find-DirectMember -Text $text -OpenIndex $rootOpen -Name 'model')
    if ($topHits.Count -eq 0) { $errors += 'missing top-level model key' }
    elseif ($topHits.Count -gt 1) { $errors += "duplicate top-level model key ($($topHits.Count) occurrences)" }
    elseif (-not $topHits[0].IsString) { $errors += 'top-level model is not a JSON string' }
    else { $topModel = [string]$parsed.PSObject.Properties['model'].Value }

    $agentsHits = @(Find-DirectMember -Text $text -OpenIndex $rootOpen -Name 'agents')
    if ($agentsHits.Count -eq 0) { $errors += 'missing agents key' }
    elseif ($agentsHits.Count -gt 1) { $errors += "duplicate agents key ($($agentsHits.Count) occurrences)" }
    elseif ($agentsHits[0].ValueStart -ge $text.Length -or $text[$agentsHits[0].ValueStart] -ne '{') {
        $errors += 'agents is not a JSON object'
    }
    else {
        $agentsOpen = [int]$agentsHits[0].ValueStart
        $orchHits = @(Find-DirectMember -Text $text -OpenIndex $agentsOpen -Name 'orchestrator')
        if ($orchHits.Count -eq 0) { $errors += 'missing agents.orchestrator key' }
        elseif ($orchHits.Count -gt 1) { $errors += "duplicate agents.orchestrator key ($($orchHits.Count) occurrences)" }
        elseif ($orchHits[0].ValueStart -ge $text.Length -or $text[$orchHits[0].ValueStart] -ne '{') {
            $errors += 'agents.orchestrator is not a JSON object'
        }
        else {
            $orchOpen = [int]$orchHits[0].ValueStart
            $orchModelHits = @(Find-DirectMember -Text $text -OpenIndex $orchOpen -Name 'model')
            if ($orchModelHits.Count -eq 0) { $errors += 'missing agents.orchestrator.model key' }
            elseif ($orchModelHits.Count -gt 1) { $errors += "duplicate agents.orchestrator.model key ($($orchModelHits.Count) occurrences)" }
            elseif (-not $orchModelHits[0].IsString) { $errors += 'agents.orchestrator.model is not a JSON string' }
            else { $orchModel = [string]$parsed.agents.orchestrator.PSObject.Properties['model'].Value }
        }
    }
}
catch {
    $errors += $_.Exception.Message
}

if ($errors.Count -eq 0) {
    $managed = @($script:RemoteModel, $script:LocalModel)
    if ($topModel -notin $managed) { $errors += "unmanaged top-level model '$topModel'" }
    if ($orchModel -notin $managed) { $errors += "unmanaged agents.orchestrator.model '$orchModel'" }
    if ($topModel -ne $orchModel) {
        $errors += "fields disagree (model='$topModel', agents.orchestrator.model='$orchModel')"
    }
    if ($errors.Count -eq 0) {
        $detectedMode = if ($topModel -eq $script:RemoteModel) { 'Remote' } else { 'Local' }
        if ($ExpectedMode -ne '' -and $detectedMode -ne $ExpectedMode) {
            $errors += "mode drift: detected '$detectedMode', expected '$ExpectedMode'"
        }
    }
}

$verdict = if ($errors.Count -eq 0) { 'PASS' } else { 'FAIL' }
$exitCode = if ($errors.Count -eq 0) { 0 } else { 1 }
$reason = if ($errors.Count -eq 0) {
    "consistent $detectedMode (model=$topModel; agents.orchestrator.model=$orchModel)"
} else { $errors -join '; ' }

$result = [ordered]@{
    verdict           = $verdict
    expectedMode      = $ExpectedMode
    detectedMode      = $detectedMode
    topModel          = $topModel
    orchestratorModel = $orchModel
    managedRemote     = $script:RemoteModel
    managedLocal      = $script:LocalModel
    configPath        = $ConfigPath
    reason            = $reason
    errors            = @($errors)
}
$json = $result | ConvertTo-Json -Depth 6 -Compress
$human = "[$verdict] model-drift-guard: mode=$detectedMode model=$topModel agents.orchestrator.model=$orchModel reason=$reason"

if ($AsJson) {
    [Console]::Error.WriteLine($human)
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes($json)
    $stream = [System.Console]::OpenStandardOutput()
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}
else {
    Write-Output $human
    Write-Output "GUARD_JSON=$json"
}
exit $exitCode
