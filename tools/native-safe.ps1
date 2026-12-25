#Requires -Version 5.1
<#
.SYNOPSIS
    Shared helper for safe native-command invocation under PS5.1 + EAP Stop.
.DESCRIPTION
    PS 5.1 turns native stderr lines (redirected with 2>&1) into terminating
    ErrorRecords when $ErrorActionPreference = 'Stop'. That makes informational
    stderr (e.g. git "Preparing worktree..." progress) fail a script even when
    the native command exits 0 (C4 class, T509/#665).

    Invoke-NativeSafe relaxes EAP around the native call, captures all output,
    and returns the exit code + output. Callers decide what a non-zero exit
    means (fail closed vs best-effort) and throw their own message.

    Usage:
        . ./tools/native-safe.ps1
        $r = Invoke-NativeSafe { git -C $repo status --porcelain 2>&1 }
        if ($r.ExitCode -ne 0) { throw "git failed: $($r.Output -join ' ')" }
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0

function Invoke-NativeSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Command
    )

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = $null
    $exitCode = 0
    try {
        # 2>&1 inside the scriptblock merges native stderr into the output stream
        # so it can be captured without becoming a terminating error under EAP Stop.
        $out = & $Command
        $exitCode = [int]$LASTEXITCODE
    }
    catch {
        # Preserve any real PowerShell exception as output; exit code may be unset.
        $out = @($_.Exception.Message)
        if ($null -eq $LASTEXITCODE -or $LASTEXITCODE -eq 0) { $exitCode = 1 } else { $exitCode = [int]$LASTEXITCODE }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    $output = @()
    foreach ($item in @($out)) {
        if ($null -ne $item) { $output += "$item" }
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output   = $output
    }
}

# CLI entry point: when invoked as a script (not dot-sourced), print usage and exit 2.
if ($MyInvocation.InvocationName -ne '.') {
    [Console]::Error.WriteLine("native-safe.ps1: dot-source this file and call Invoke-NativeSafe { <native command> 2>&1 }.")
    exit 2
}