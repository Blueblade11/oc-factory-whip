#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic READ-ONLY drift guard for the vendored opencode-d224-autoswap plugin pin (T1090 / #1066).

.DESCRIPTION
    Fails when the check target's `plugins` entry for opencode-d224-autoswap is
    not exactly the vendored local file:// package with the pinned options.

    PASS: exactly one opencode-d224-autoswap plugin entry exists, its package
          equals the expected vendored file:/// URL (case-insensitive, trailing
          slash ignored), and its options object has exactly
          maxSwapsPerSession=3 and onlyChildSessions=true.
    FAIL: missing plugins key, missing entry, duplicate entries, package drift
          (e.g. an upstream/forked URL), options drift/missing/extra keys,
          duplicate plugins key, malformed JSON, non-object root, missing file.

    Default target is the committed repo template config/opencode.json.template,
    so the guard is deterministic on any host (including CI runners whose $HOME
    differs). The expected package is a fixed constant, not derived from $HOME.

    READ-ONLY: never writes, creates backups or mutates state.

.PARAMETER ConfigPath
    Path to the opencode.json or opencode.json.template to inspect.
    Default: <repo>/config/opencode.json.template.

.PARAMETER ExpectedPackage
    Override for the expected plugin package string (tests only).
    Default: file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap.

.PARAMETER Json
    Emit machine-readable JSON only on stdout; the human line goes to stderr.
    Without -Json, both the human summary and a `GUARD_JSON=` line go to stdout.

.PARAMETER Help
    Print usage and exit 2.

.EXAMPLE
    pwsh tools/opencode-d224-autoswap-plugin-drift-guard.ps1
    pwsh tools/opencode-d224-autoswap-plugin-drift-guard.ps1 -ConfigPath <fixture> -Json

.OUTPUTS
    Exit codes: 0 = PASS, 1 = FAIL (drift), 2 = usage/parse error.
#>

$ErrorActionPreference = 'Stop'

$script:VendoredPackage = 'file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap'
$script:PluginName = 'opencode-d224-autoswap'
$script:ExpectedMaxSwapsPerSession = 3
$script:ExpectedOnlyChildSessions = $true
$script:ExpectedOptionKeys = @('maxSwapsPerSession', 'onlyChildSessions')

function Show-Usage {
    $text = @(
        'Usage: opencode-d224-autoswap-plugin-drift-guard.ps1 [-ConfigPath <opencode.json|opencode.json.template>] [-ExpectedPackage <url>] [-Json]'
        '  Read-only. Exit 0 = PASS, 1 = FAIL (drift), 2 = usage/parse error.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict         = 'USAGE'
        reason          = $Message
        configPath      = ''
        expectedPackage = $script:VendoredPackage
        pluginPackage   = $null
        matchCount      = 0
        optionsMatch    = $false
        errors          = @($Message)
    }
    $json = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] opencode-d224-autoswap-plugin-drift-guard: $Message")
    [Console]::Error.WriteLine("GUARD_JSON=$json")
    Show-Usage
    exit 2
}

# Manual argument parsing: any bad/unknown switch is a deterministic exit 2 on
# both Windows PowerShell 5.1 and PowerShell 7.
$ConfigPath = ''
$ExpectedPackage = ''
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
        '-ExpectedPackage' {
            if ($null -ne $inlineValue) { $ExpectedPackage = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-ExpectedPackage requires a value' }
                $ExpectedPackage = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-Json' { $AsJson = $true; $i++ }
        '-Help' { Write-UsageError 'help requested' }
        '--help' { Write-UsageError 'help requested' }
        default { Write-UsageError "unknown or malformed argument '$arg'" }
    }
}

function Resolve-RepoRoot {
    # root tools layout: <repo>/tools -> <repo>
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $dir = $PSScriptRoot
    for ($d = 0; $d -lt 4; $d++) {
        if (Test-Path -LiteralPath (Join-Path $dir 'orchestration')) { return $dir }
        $parent = Split-Path -Parent $dir
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $dir) { break }
        $dir = $parent
    }
    return (Split-Path -Parent $PSScriptRoot)
}

if ([string]::IsNullOrWhiteSpace($ExpectedPackage)) { $ExpectedPackage = $script:VendoredPackage }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path (Resolve-RepoRoot) 'config/opencode.json.template'
}

function Read-JsonText {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    return @{ Text = $text; HasBom = $hasBom }
}

function Get-StringSpan {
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
    # All direct members named $Name of the JSON object starting at $OpenIndex
    # (the '{'). Used to detect duplicate keys ConvertFrom-Json collapses.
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

function Test-SamePackage {
    param([string]$Actual, [string]$Expected)
    $a = $Actual.Trim().TrimEnd('/')
    $b = $Expected.Trim().TrimEnd('/')
    return ($a -ieq $b)
}

function Test-ExpectedOptions {
    # Returns @{ Ok = bool; Errors = string[] } for a plugin entry's options.
    param($Entry)
    $errs = @()
    if ($null -eq $Entry -or $Entry -is [string] -or $Entry -isnot [pscustomobject]) {
        return @{ Ok = $false; Errors = @('plugin entry must be the object form with options') }
    }
    $optionsProp = $Entry.PSObject.Properties['options']
    if (-not $optionsProp) {
        return @{ Ok = $false; Errors = @('plugin entry options missing') }
    }
    $options = $optionsProp.Value
    if ($null -eq $options -or $options -isnot [pscustomobject]) {
        return @{ Ok = $false; Errors = @('plugin entry options is not an object') }
    }
    $keys = @($options.PSObject.Properties.Name | Sort-Object)
    $wantKeys = @($script:ExpectedOptionKeys | Sort-Object)
    if (@(Compare-Object -ReferenceObject $wantKeys -DifferenceObject $keys).Count -gt 0) {
        $errs += "options keys drift: expected [$($wantKeys -join ', ')], found [$($keys -join ', ')]"
    }
    $maxProp = $options.PSObject.Properties['maxSwapsPerSession']
    if (-not $maxProp) {
        $errs += 'options.maxSwapsPerSession missing'
    }
    elseif (-not ($maxProp.Value -is [int] -or $maxProp.Value -is [long])) {
        $errs += "options.maxSwapsPerSession must be an integer, found '$($maxProp.Value)'"
    }
    elseif ([long]$maxProp.Value -ne [long]$script:ExpectedMaxSwapsPerSession) {
        $errs += "options.maxSwapsPerSession drift: expected $($script:ExpectedMaxSwapsPerSession), found $($maxProp.Value)"
    }
    $onlyProp = $options.PSObject.Properties['onlyChildSessions']
    if (-not $onlyProp) {
        $errs += 'options.onlyChildSessions missing'
    }
    elseif (-not ($onlyProp.Value -is [bool])) {
        $errs += "options.onlyChildSessions must be a boolean, found '$($onlyProp.Value)'"
    }
    elseif ([bool]$onlyProp.Value -ne [bool]$script:ExpectedOnlyChildSessions) {
        $errs += "options.onlyChildSessions drift: expected $($script:ExpectedOnlyChildSessions.ToString().ToLowerInvariant()), found $($onlyProp.Value)"
    }
    return @{ Ok = ($errs.Count -eq 0); Errors = @($errs) }
}

$errors = @()
$pluginPackage = $null
$matchCount = 0
$optionsMatch = $false

try {
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "config not found: $ConfigPath"
    }
    $textInfo = Read-JsonText -Path $ConfigPath
    $text = $textInfo.Text
    $parsed = $text | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $parsed -or $parsed -isnot [pscustomobject]) {
        $errors += 'config root is not a JSON object'
    }
    else {
        $openIndex = $text.IndexOf('{')
        $pluginsHits = @()
        if ($openIndex -ge 0) {
            $pluginsHits = @(Find-DirectMember -Text $text -OpenIndex $openIndex -Name 'plugins')
        }
        if ($pluginsHits.Count -eq 0) {
            $errors += 'missing plugins key'
        }
        elseif ($pluginsHits.Count -gt 1) {
            $errors += "duplicate plugins key ($($pluginsHits.Count) occurrences)"
        }
        elseif ($pluginsHits[0].IsString -or $pluginsHits[0].ValueStart -ge $text.Length -or $text[$pluginsHits[0].ValueStart] -ne '[') {
            $errors += 'plugins is not a JSON array'
        }
        else {
            $entries = @()
            foreach ($entry in @($parsed.plugins)) {
                if ($null -eq $entry) { continue }
                $pkg = $null
                if ($entry -is [string]) { $pkg = $entry }
                elseif ($entry -is [pscustomobject] -and $entry.PSObject.Properties['package']) { $pkg = $entry.package }
                else { continue }
                if ($null -eq $pkg) { continue }
                $vals = @()
                if ($pkg -is [array]) { foreach ($v in @($pkg)) { $vals += [string]$v } }
                else { $vals += [string]$pkg }
                $matching = @($vals | Where-Object { $_.ToLowerInvariant().Contains($script:PluginName) })
                if ($matching.Count -eq 0) { continue }
                foreach ($p in $matching) {
                    $entries += @{ Package = $p; Entry = $entry }
                }
            }

            $matchCount = $entries.Count
            if ($entries.Count -eq 0) {
                $errors += "no $($script:PluginName) plugin entry in $ConfigPath"
            }
            elseif ($entries.Count -gt 1) {
                $errors += "multiple $($script:PluginName) plugin entries ($($entries.Count)): $(@($entries | ForEach-Object { $_.Package }) -join ', ')"
            }
            else {
                $pluginPackage = [string]$entries[0].Package
                if (-not (Test-SamePackage -Actual $pluginPackage -Expected $ExpectedPackage)) {
                    $errors += "plugin package drift: expected '$ExpectedPackage' (vendored), found '$pluginPackage'"
                }
                $optCheck = Test-ExpectedOptions -Entry $entries[0].Entry
                if (-not $optCheck.Ok) {
                    $optionsMatch = $false
                    foreach ($e in @($optCheck.Errors)) { $errors += $e }
                }
                else {
                    $optionsMatch = $true
                }
            }
        }
    }
}
catch {
    $errors += $_.Exception.Message
}

$verdict = if ($errors.Count -eq 0) { 'PASS' } else { 'FAIL' }
$exitCode = if ($errors.Count -eq 0) { 0 } else { 1 }
$reason = if ($errors.Count -eq 0) {
    "plugin package is the vendored path ($pluginPackage) with pinned options"
} else { $errors -join '; ' }

$result = [ordered]@{
    verdict         = $verdict
    configPath      = $ConfigPath
    expectedPackage = $ExpectedPackage
    pluginPackage   = $pluginPackage
    matchCount      = $matchCount
    optionsMatch    = $optionsMatch
    reason          = $reason
    errors          = @($errors)
}
$json = $result | ConvertTo-Json -Depth 6 -Compress
$human = "[$verdict] opencode-d224-autoswap-plugin-drift-guard: config=$ConfigPath pluginPackage=$pluginPackage optionsMatch=$optionsMatch reason=$reason"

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
