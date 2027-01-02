#Requires -Version 7.0
<#
.SYNOPSIS
    Self-contained tests for tools/task-hidden-launcher.vbs (T107, issue #221).
.DESCRIPTION
    Verifies the windowless launcher: static contract (Shell.Run window style 0,
    WaitOnReturn True, exit-code propagation via WScript.Quit) and functional
    execution via cscript.exe //B //NoLogo (captures exit code; no console UI).
    PowerShell 7 (pwsh) only (T400/#492).

    Prints "N/M passed" and exits non-zero on any failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$script:Pass = 0
$script:Fail = 0

function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:Pass++
        Write-Host "  PASS  $Name"
    }
    else {
        $script:Fail++
        $msg = "  FAIL  $Name"
        if ($Detail) { $msg += " :: $Detail" }
        Write-Host $msg -ForegroundColor Red
    }
}

function Assert-Equal {
    param([string]$Name, $Actual, $Expected)
    $ok = "$Actual" -eq "$Expected"
    $detail = if ($ok) { '' } else { "expected=$Expected actual=$Actual" }
    Assert-True -Name $Name -Condition $ok -Detail $detail
}

function Invoke-Launcher {
    param([string[]]$Arguments)
    # cscript.exe runs the VBS in a console host so exit code is observable.
    # //B suppresses script-error UI; //NoLogo suppresses the banner.
    $allArgs = @('//B', '//NoLogo', $script:LauncherPath) + $Arguments
    & cscript.exe @allArgs 2>$null | Out-Null
    return $LASTEXITCODE
}

$script:LauncherPath = Join-Path $PSScriptRoot 'task-hidden-launcher.vbs'

Write-Host "task-hidden-launcher tests (T107)"
Write-Host "Launcher: $($script:LauncherPath)"

# --- Static checks ---
Write-Host ""
Write-Host "Static contract"
Assert-True 'launcher .vbs exists' (Test-Path -LiteralPath $script:LauncherPath)

$content = if (Test-Path -LiteralPath $script:LauncherPath) {
    [System.IO.File]::ReadAllText($script:LauncherPath)
} else { '' }

# Must run hidden and wait: Shell.Run(cmd, 0, True)
Assert-True 'calls Shell.Run with window style 0 and WaitOnReturn True' ($content -match '(?i)\.Run\s*\(\s*\w+\s*,\s*0\s*,\s*True\s*\)')
# Must propagate exit code
Assert-True 'propagates exit code via WScript.Quit' ($content -match '(?i)WScript\.Quit\s+(rc|\w+)')
# Must handle no-args case with non-zero
Assert-True 'handles no-arguments case' ($content -match '(?i)Arguments\.Count\s*=\s*0')
Assert-True 'no-args exits with non-zero code 2' ($content -match '(?i)WScript\.Quit\s+2')
# Must not show UI
Assert-True 'no MsgBox calls' ($content -notmatch '(?i)\bMsgBox\b')
# Documents //B //NoLogo usage
Assert-True 'documents //B //NoLogo usage' (($content -match '//B') -and ($content -match '//NoLogo'))

# --- Functional checks ---
Write-Host ""
Write-Host "Functional"

# no-args invocation -> non-zero (2)
$rcNoArgs = Invoke-Launcher -Arguments @()
Assert-Equal 'no-args invocation exits 2' $rcNoArgs 2

# success child -> 0
$rcOk = Invoke-Launcher -Arguments @('powershell.exe', '-NoProfile', '-Command', 'exit 0')
Assert-Equal 'success child exits 0' $rcOk 0

# failing child propagates exit code -> 7
$rc7 = Invoke-Launcher -Arguments @('powershell.exe', '-NoProfile', '-Command', 'exit 7')
Assert-Equal 'child exit code 7 is propagated' $rc7 7

# argument containing spaces is quoted correctly and exits 0
$work = Join-Path $env:TEMP ('thl tests ' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
    $okScript = Join-Path $work 'exit ok.ps1'
    [System.IO.File]::WriteAllText($okScript, "exit 0`n")

    # The -File argument contains a space (the temp dir name includes a space).
    # If the launcher fails to quote it, powershell.exe will not find the script
    # and will exit non-zero.
    $rcSpace = Invoke-Launcher -Arguments @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $okScript)
    Assert-Equal 'argument containing spaces is quoted correctly (exit 0)' $rcSpace 0

    # Also verify a child that receives an argument with spaces and echoes/checks it.
    $echoScript = Join-Path $work 'echo arg.ps1'
    # The script exits 0 if $args[0] is exactly "hello world", else 9.
    [System.IO.File]::WriteAllText($echoScript, "if (`$args.Count -ge 1 -and `$args[0] -eq 'hello world') { exit 0 } else { exit 9 }`n")
    $rcArgSpace = Invoke-Launcher -Arguments @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $echoScript, 'hello world')
    Assert-Equal 'single argument containing a space is preserved as one arg' $rcArgSpace 0
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Summary ---
$total = $script:Pass + $script:Fail
Write-Host ""
Write-Host "$($script:Pass)/$total passed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
