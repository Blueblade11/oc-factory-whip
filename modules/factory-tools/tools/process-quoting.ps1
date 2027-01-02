#Requires -Version 5.1
<#
.SYNOPSIS
    Shared Windows command-line quoting helper for child processes (T1005/#973).

.DESCRIPTION
    Start-Process joins -ArgumentList array elements with spaces WITHOUT quoting
    on BOTH PS 5.1 and PS 7, so a path containing spaces (e.g.
    F:\Opencode Projects\...) splits into multiple arguments. These helpers quote
    each argument per the Windows CommandLineToArgvW rules and compose ONE
    pre-quoted string, which both hosts pass through verbatim.

    Use Start-QuotedProcess instead of Start-Process whenever -ArgumentList is
    needed, or pass (Join-QuotedProcessArgumentList $args) explicitly. This is
    the single source of truth for the quoting rule; do not hand-roll quoting.

    PS 5.1 + PS 7 compatible, ASCII-only, fail-closed.

.EXAMPLE
    . (Join-Path $PSScriptRoot 'process-quoting.ps1')
    $p = Start-QuotedProcess -FilePath $psExe -ArgumentList @('-File', $script, '-Path', $spaced) -PassThru -Wait
#>
[CmdletBinding()]
param()

# NOTE: no Set-StrictMode here - this file is dot-sourced into callers and
# strict mode would leak into their scope.

function ConvertTo-QuotedProcessArgument {
    # Quote one argument per Windows CommandLineToArgvW rules: quote only when it
    # contains whitespace or a double quote; escape " as \" and double backslash
    # runs that precede a quote (including the closing quote).
    [CmdletBinding()]
    param([string]$Value = '')

    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    $bs = 0
    foreach ($c in $Value.ToCharArray()) {
        if ($c -eq '\') { $bs++; continue }
        if ($c -eq '"') {
            $null = $sb.Append('\' * ($bs * 2 + 1))
            $null = $sb.Append('"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) { $null = $sb.Append('\' * $bs); $bs = 0 }
        $null = $sb.Append($c)
    }
    if ($bs -gt 0) { $null = $sb.Append('\' * ($bs * 2)) }
    return '"' + $sb.ToString() + '"'
}

function Join-QuotedProcessArgumentList {
    # Compose a single pre-quoted command-line string from an argument array.
    [CmdletBinding()]
    param([string[]]$ArgumentList = @())

    if ($null -eq $ArgumentList) { return '' }
    $parts = @()
    foreach ($a in @($ArgumentList)) {
        $parts += (ConvertTo-QuotedProcessArgument -Value ([string]$a))
    }
    return ($parts -join ' ')
}

function Start-QuotedProcess {
    # Drop-in Start-Process wrapper: quotes -ArgumentList through the shared helper.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory,
        [switch]$Wait,
        [switch]$PassThru,
        [switch]$NoNewWindow,
        [string]$RedirectStandardOutput,
        [string]$RedirectStandardError,
        [string]$RedirectStandardInput,
        [string]$WindowStyle,
        [switch]$UseNewEnvironment,
        [System.Management.Automation.PSCredential]$Credential,
        [string]$Verb,
        [string]$UserName,
        [string]$Password,
        [switch]$LoadUserProfile
    )

    $sp = @{
        FilePath     = $FilePath
        ArgumentList = (Join-QuotedProcessArgumentList -ArgumentList $ArgumentList)
    }
    foreach ($name in @('WorkingDirectory', 'RedirectStandardOutput', 'RedirectStandardError', 'RedirectStandardInput', 'WindowStyle', 'Verb', 'UserName', 'Password')) {
        if ($PSBoundParameters.ContainsKey($name)) { $sp[$name] = $PSBoundParameters[$name] }
    }
    foreach ($name in @('Wait', 'PassThru', 'NoNewWindow', 'UseNewEnvironment', 'LoadUserProfile')) {
        if ($PSBoundParameters.ContainsKey($name)) { $sp[$name] = $PSBoundParameters[$name] }
    }
    if ($PSBoundParameters.ContainsKey('Credential')) { $sp['Credential'] = $Credential }

    return (Start-Process @sp)
}

# CLI entry point: dot-source this file and call the helpers.
if ($MyInvocation.InvocationName -ne '.') {
    [Console]::Error.WriteLine('process-quoting.ps1: dot-source this file and use Start-QuotedProcess or Join-QuotedProcessArgumentList.')
    exit 2
}
