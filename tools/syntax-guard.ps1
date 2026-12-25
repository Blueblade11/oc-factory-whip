#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic PowerShell syntax guard (AST parse only).

.DESCRIPTION
    Project-agnostic parse gate for .ps1/.psm1/.psd1 files. Uses
    [System.Management.Automation.Language.Parser]::ParseFile so it catches
    syntax errors (missing braces, bad param blocks, stray tokens such as the
    [switch], interpolation defect) without executing the target script.

    Dot-source this file to reuse the helpers without running the CLI:
        . ./tools/syntax-guard.ps1
        Test-PsParse -File ./tools/foo.ps1
        Assert-PsParseAfterWrite -File ./tools/foo.ps1

    CLI modes:
        -File <path>              Parse one file (<2s target). Exit 0/1/2.
        -Root <dir> -Recurse      Parse a tree (ordinal-sorted, deterministic).
        -Exclude <pattern[]>      Directory/file name patterns to skip. Defaults
                                  to .git, .harness, node_modules, worktrees.

    Exit codes:
        0  all parsed cleanly
        1  one or more parse errors (file:line:col: message)
        2  usage/input error

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??, no
    -AsHashtable, no Join-Path -AdditionalChildPath).
#>
[CmdletBinding()]
param(
    [string]$File,
    [string]$Root,
    [switch]$Recurse,
    [string[]]$Exclude
)

Set-StrictMode -Version 2.0

$script:SyntaxGuardDefaultExclude = @('.git', '.harness', 'node_modules', 'worktrees')
$script:SyntaxGuardExtensions = @('.ps1', '.psm1', '.psd1')

function Test-PsParse {
    <#
    .SYNOPSIS
        Parse a PowerShell file with the AST parser and return a result object.
    .OUTPUTS
        PSCustomObject with Ok, File, Errors (Line, Column, Message, Text).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File
    )

    $resolved = $File
    if (Test-Path -LiteralPath $File) {
        $resolved = (Resolve-Path -LiteralPath $File).Path
    }

    $tokens = $null
    $errors = $null
    # ParseFile reads the file from disk (no execution).
    [void][System.Management.Automation.Language.Parser]::ParseFile($resolved, [ref]$tokens, [ref]$errors)

    $errList = @()
    foreach ($e in @($errors)) {
        $line = 0
        $col = 0
        $text = ''
        $msg = ''
        if ($null -ne $e) {
            if ($null -ne $e.Extent) {
                $line = [int]$e.Extent.StartLineNumber
                $col = [int]$e.Extent.StartColumnNumber
                $text = [string]$e.Extent.Text
            }
            $msg = [string]$e.Message
        }
        $errList += [PSCustomObject]@{
            Line    = $line
            Column  = $col
            Message = $msg
            Text    = $text
        }
    }

    return [PSCustomObject]@{
        Ok     = ($errList.Count -eq 0)
        File   = $resolved
        Errors = $errList
    }
}

function Assert-PsParseAfterWrite {
    <#
    .SYNOPSIS
        Read back a written file and throw when the AST parser reports errors.
    .DESCRIPTION
        Intended to be called immediately after writing a generated/edited
        PowerShell file. It reads the on-disk content via ParseFile and throws a
        terminating error that includes file:line:col details on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File
    )

    if (-not (Test-Path -LiteralPath $File)) {
        throw "syntax-guard: file not found for read-back parse: $File"
    }

    $result = Test-PsParse -File $File
    if (-not $result.Ok) {
        $detail = @(foreach ($e in @($result.Errors)) {
            '{0}:{1}:{2}: {3}' -f $result.File, $e.Line, $e.Column, $e.Message
        }) -join [Environment]::NewLine
        throw "syntax-guard: parse errors after write:`n$detail"
    }

    return $result
}

function Get-SyntaxGuardFiles {
    <#
    .SYNOPSIS
        Enumerate PowerShell files under a root, deterministically.
    .OUTPUTS
        String[] of full paths, ordinal-sorted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$Recurse,
        [string[]]$Exclude
    )

    $rootResolved = (Resolve-Path -LiteralPath $Root).Path
    $excludeList = @()
    foreach ($x in @($Exclude)) {
        if (-not [string]::IsNullOrWhiteSpace($x)) { $excludeList += $x }
    }

    $gci = @{
        LiteralPath = $rootResolved
        File        = $true
        ErrorAction = 'Stop'
    }
    if ($Recurse) { $gci['Recurse'] = $true }

    $items = @(Get-ChildItem @gci | Where-Object {
        $ext = [System.IO.Path]::GetExtension($_.Name)
        $extMatch = $false
        foreach ($allowed in $script:SyntaxGuardExtensions) {
            if ([string]::Equals($ext, $allowed, [System.StringComparison]::OrdinalIgnoreCase)) {
                $extMatch = $true
                break
            }
        }
        if (-not $extMatch) { return $false }

        # Exclude by directory/file name segment.
        $full = $_.FullName
        $rel = $full
        if ($full.StartsWith($rootResolved, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $full.Substring($rootResolved.Length).TrimStart('\', '/')
        }
        $segments = @($rel -split '[\\/]')
        $skip = $false
        foreach ($seg in $segments) {
            foreach ($pat in $excludeList) {
                if ([string]::Equals($seg, $pat, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $skip = $true
                    break
                }
            }
            if ($skip) { break }
        }
        return (-not $skip)
    })

    # Deterministic ordinal sort by full path.
    $pathList = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($items)) { $pathList.Add([string]$item.FullName) }
    $pathList.Sort([System.StringComparer]::Ordinal)
    return $pathList.ToArray()
}

function Invoke-SyntaxGuard {
    [CmdletBinding()]
    param(
        [string]$File,
        [string]$Root,
        [switch]$Recurse,
        [string[]]$Exclude
    )

    $hasFile = -not [string]::IsNullOrWhiteSpace($File)
    $hasRoot = -not [string]::IsNullOrWhiteSpace($Root)

    if ($hasFile -and $hasRoot) {
        [Console]::Error.WriteLine("syntax-guard: -File and -Root are mutually exclusive.")
        return 2
    }
    if (-not $hasFile -and -not $hasRoot) {
        [Console]::Error.WriteLine("syntax-guard: specify -File <path> or -Root <dir> [-Recurse].")
        return 2
    }

    $excludeList = @($script:SyntaxGuardDefaultExclude)
    foreach ($x in @($Exclude)) {
        if (-not [string]::IsNullOrWhiteSpace($x)) { $excludeList += $x }
    }

    $files = @()
    if ($hasFile) {
        if (-not (Test-Path -LiteralPath $File)) {
            [Console]::Error.WriteLine("syntax-guard: file not found: $File")
            return 2
        }
        $files = @((Resolve-Path -LiteralPath $File).Path)
    }
    else {
        if (-not (Test-Path -LiteralPath $Root)) {
            [Console]::Error.WriteLine("syntax-guard: root not found: $Root")
            return 2
        }
        $files = @(Get-SyntaxGuardFiles -Root $Root -Recurse:$Recurse -Exclude $excludeList)
    }

    # Deterministic ordinal sort (also covers single-file case harmlessly).
    $pathList = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($files)) { $pathList.Add([string]$p) }
    $pathList.Sort([System.StringComparer]::Ordinal)
    $files = @($pathList.ToArray())

    $total = 0
    $failed = 0
    $errorCount = 0
    foreach ($path in $files) {
        $total++
        $result = $null
        try {
            $result = Test-PsParse -File $path
        }
        catch {
            $failed++
            $errorCount++
            [Console]::Out.WriteLine(("{0}:1:1: parse invocation error: {1}" -f $path, $_.Exception.Message))
            continue
        }

        if (-not $result.Ok) {
            $failed++
            foreach ($e in @($result.Errors)) {
                $errorCount++
                [Console]::Out.WriteLine(("{0}:{1}:{2}: {3}" -f $result.File, $e.Line, $e.Column, $e.Message))
            }
        }

        # S10/S11 + native stderr preflight for shipped .ps1 files.
        $ext = [System.IO.Path]::GetExtension($path)
        if ([string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
            $fileBytes = [System.IO.File]::ReadAllBytes($path)
            $hasBom = ($fileBytes.Length -ge 3 -and $fileBytes[0] -eq 0xEF -and $fileBytes[1] -eq 0xBB -and $fileBytes[2] -eq 0xBF)
            # S10: UTF-8 BOM required for shipped .ps1 files.
            if (-not $hasBom) {
                $failed++
                $errorCount++
                [Console]::Out.WriteLine(("{0}:1:1: missing UTF-8 BOM" -f $path))
            }
            # S11: no non-ASCII literals.
            $textForScan = [System.Text.Encoding]::UTF8.GetString($fileBytes)
            if ($hasBom -and $textForScan.Length -gt 0) { $textForScan = $textForScan.Substring(1) }
            $lineNo = 1
            $colNo = 1
            $foundNonAscii = $false
            for ($ci = 0; $ci -lt $textForScan.Length; $ci++) {
                $ch = $textForScan[$ci]
                if ([int]$ch -gt 127) {
                    $foundNonAscii = $true
                    $failed++
                    $errorCount++
                    [Console]::Out.WriteLine(("{0}:{1}:{2}: non-ASCII literal U+{3:X4}" -f $path, $lineNo, $colNo, [int]$ch))
                    break
                }
                if ($ch -eq "`n") { $lineNo++; $colNo = 1 } else { $colNo++ }
            }
            # Native stderr redirection warning (non-fatal) with explicit exemption list.
            $script:SyntaxGuardNativeStderrExempt = @()
            # Exemption list (currently empty): add a basename only with an inline
            # justification comment. Warnings are non-fatal by design.
            $baseName = [System.IO.Path]::GetFileName($path)
            $exempt = $false
            foreach ($ex in @($script:SyntaxGuardNativeStderrExempt)) {
                if ([string]::Equals($baseName, $ex, [System.StringComparison]::OrdinalIgnoreCase)) { $exempt = $true; break }
            }
            if (-not $exempt -and ($textForScan -match '2>&1') -and ($textForScan -match "ErrorActionPreference\s*=\s*['""]Stop['""]")) {
                [Console]::Out.WriteLine(("{0}:1:1: WARNING risky native stderr redirection (2>&1) under ErrorActionPreference Stop" -f $path))
            }
        }
    }

    if ($failed -gt 0) {
        [Console]::Out.WriteLine(("syntax-guard: FAIL ({0} file(s) with errors, {1} error(s), {2} file(s) checked)" -f $failed, $errorCount, $total))
        return 1
    }

    [Console]::Out.WriteLine(("syntax-guard: OK ({0} file(s) checked)" -f $total))
    return 0
}

# CLI entry point: run only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = Invoke-SyntaxGuard -File $File -Root $Root -Recurse:$Recurse -Exclude $Exclude
    exit $exitCode
}
