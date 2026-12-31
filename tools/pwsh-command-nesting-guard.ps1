#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic validator rejecting nested `& '<path>' -Status` inside a
    double-quoted pwsh -Command string (T1134 / #1142).

.DESCRIPTION
    The T1098 automatic model-schedule cutover command used a nested call form
    inside a double-quoted pwsh -Command string:

        pwsh -NoProfile -Command "& 'tools\model-schedule\set-time-routed-model.ps1' -Status"

    Windows PowerShell / pwsh parses the inner `-Status` as a bare token and
    fails with:

        ParserError: Unexpected token '-Status' in expression or statement.

    The SAFE form is a direct -File invocation (no nested `&` call inside a
    quoted -Command string):

        pwsh -NoProfile -File tools\model-schedule\set-time-routed-model.ps1 -Status

    This validator inspects a command line (argument or -File text) and, when
    it sees a nested call operator `& '<path>'` (single- or double-quoted path)
    followed by `-Status` (`-ProbeOnly`) inside a double-quoted pwsh
    `-Command` string, reports a violation with the safe -File replacement.

    READ-ONLY: never executes the command, never writes.

.PARAMETER CommandText
    The command line to validate. May also be supplied via -File.

.PARAMETER File
    Read the command text from a file (one command per line, or the whole
    text). Lines that are blank or start with `#` are skipped.

.PARAMETER Json
    Emit machine-readable JSON only on stdout; the human line goes to stderr.

.PARAMETER Help
    Print usage and exit 2.

.EXAMPLE
    pwsh tools/pwsh-command-nesting-guard.ps1 -CommandText "pwsh -NoProfile -Command `"& 'tools\model-schedule\set-time-routed-model.ps1' -Status`""

.EXAMPLE
    pwsh tools/pwsh-command-nesting-guard.ps1 -File crons.txt

.OUTPUTS
    Exit codes: 0 = PASS (no nested -Status call), 1 = VIOLATION (unsafe
    nested call found), 2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$CommandText = '',
    [string]$File = '',
    [switch]$Json,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

function Show-Usage {
    $text = @(
        'Usage: pwsh-command-nesting-guard.ps1 -CommandText <command> | -File <path> [-Json] [-Help]'
        '  Read-only. Exit 0 = PASS, 1 = VIOLATION (unsafe nested -Status call), 2 = usage/IO error.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict  = 'USAGE'
        reason   = $Message
        findings = @()
        errors   = @($Message)
    }
    $jsonText = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] pwsh-command-nesting-guard: $Message")
    [Console]::Error.WriteLine("GUARD_JSON=$jsonText")
    exit 2
}

function Test-NestedStatusCall {
    <#
        Returns findings for one command line. A finding is a nested call
        operator `& '<path>'` immediately followed by a -Status/-ProbeOnly
        switch, when the enclosing invocation is a double-quoted pwsh /
        powershell -Command string.
    #>
    param([string]$Line)
    $findings = @()
    # Does the line invoke pwsh/powershell with -Command?
    $isCommand = $Line -match '(?i)\b(pwsh|powershell(\.exe)?)\b[^\r\n]*\s-Command\b'
    if (-not $isCommand) { return @() }
    # Nested call operator with a quoted script path followed by -Status or -ProbeOnly.
    $rx = [regex]"(?i)&\s*('(?:[^']+)'|""(?:[^""]+)"")\s+(-Status|-ProbeOnly)\b"
    foreach ($m in $rx.Matches($Line)) {
        $path = $m.Groups[1].Value.Trim([char]39, [char]34)
        $swName = $m.Groups[2].Value
        $safe = "pwsh -NoProfile -File $path $swName"
        $findings += [ordered]@{
            offending = $m.Value
            path      = $path
            switch    = $swName
            safeForm  = $safe
        }
    }
    return $findings
}

if ($Help) { Show-Usage; exit 2 }
if ([string]::IsNullOrWhiteSpace($CommandText) -and [string]::IsNullOrWhiteSpace($File)) {
    Write-UsageError 'one of -CommandText or -File is required'
}
if ([string]::IsNullOrWhiteSpace($CommandText) -and -not (Test-Path -LiteralPath $File -PathType Leaf)) {
    Write-UsageError "file not found: $File"
}

$lines = @()
if (-not [string]::IsNullOrWhiteSpace($CommandText)) {
    $lines += ($CommandText -split "`r?`n")
}
else {
    $raw = [System.IO.File]::ReadAllText($File)
    $lines += ($raw -split "`r?`n")
}
$adjusted = @($lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not ($_ -match '^\s*#') })
if ($adjusted.Count -eq 0) { Write-UsageError 'no command line to validate' }

$allFindings = @()
foreach ($line in $adjusted) {
    $f = @(Test-NestedStatusCall -Line $line)
    foreach ($item in $f) {
        $item['line'] = $line
        $allFindings += $item
    }
}

$verdict = $(if ($allFindings.Count -eq 0) { 'PASS' } else { 'VIOLATION' })
$obj = [ordered]@{
    verdict   = $verdict
    findings  = @($allFindings)
    safeNote  = 'Use a direct -File invocation: pwsh -NoProfile -File <path> -Status'
    errors    = @()
}
$jsonText = ($obj | ConvertTo-Json -Depth 8 -Compress)

if ($verdict -eq 'PASS') {
    $human = "PASS: no nested -Status call inside a quoted -Command string"
    if ($Json) { [Console]::Out.WriteLine($jsonText); [Console]::Error.WriteLine($human) }
    else { [Console]::Out.WriteLine($human); [Console]::Out.WriteLine("GUARD_JSON=$jsonText") }
    exit 0
}

$human = "VIOLATION: nested -Status call inside a double-quoted -Command string will ParserError (Unexpected token '-Status'). Use: $($allFindings[0].safeForm)"
if ($Json) { [Console]::Out.WriteLine($jsonText); [Console]::Error.WriteLine($human) }
else {
    [Console]::Out.WriteLine($human)
    foreach ($f in $allFindings) { [Console]::Out.WriteLine("  offending: $($f.offending) -> safe: $($f.safeForm)") }
    [Console]::Out.WriteLine("GUARD_JSON=$jsonText")
}
exit 1
