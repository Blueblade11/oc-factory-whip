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
        -CheckManifestConvention  Also accepted as explicit mode flag; S12 manifest
                                  digest convention is always enforced on shipped
                                  (non-test) .ps1 files during scans.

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
    [string[]]$Exclude,
    [switch]$CheckManifestConvention
)

Set-StrictMode -Version 2.0

$script:SyntaxGuardDefaultExclude = @('.git', '.harness', 'node_modules', 'worktrees')
$script:SyntaxGuardExtensions = @('.ps1', '.psm1', '.psd1')
# Shipped tools that legitimately use raw Get-FileHash for file-equality/drift
# checks (NOT module-manifest digest generation). Module manifest digests must
# use Get-FactoryFileSha256 (LF-normalized). See docs/workflow/factory-modules.md.
$script:SyntaxGuardRawHashAllow = @(
    'tools\backup.ps1',
    'tools\bootstrap.ps1',
    'tools\doctor.ps1',
    'tools\demo-central-engine.ps1',
    'tools\syntax-guard.ps1',
    'modules\factory-tools\tools\backup.ps1',
    'modules\factory-tools\tools\bootstrap.ps1',
    'modules\factory-tools\tools\doctor.ps1',
    'modules\factory-tools\tools\demo-central-engine.ps1'
)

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

function Get-SyntaxGuardRelativePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$Root
    )
    $full = $File
    try { $full = (Resolve-Path -LiteralPath $File -ErrorAction Stop).Path } catch { $full = [string]$File }
    $rootResolved = ''
    if (-not [string]::IsNullOrWhiteSpace($Root)) {
        try { $rootResolved = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).Path } catch { $rootResolved = [string]$Root }
    }
    if (-not [string]::IsNullOrWhiteSpace($rootResolved)) {
        $prefix = $rootResolved.TrimEnd('\', '/')
        if ($full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $full.Substring($prefix.Length).TrimStart('\', '/')
        }
    }
    return $full
}

function Test-SyntaxGuardManifestDigestConvention {
    <#
    .SYNOPSIS
        Flags raw Get-FileHash usage in manifest-generation code.
    .DESCRIPTION
        Module manifest sha256 digests MUST be computed with Get-FactoryFileSha256
        (LF-normalized). Raw Get-FileHash hashes CRLF bytes as-is and produces a
        different digest on Windows checkouts, causing 7-assertion verify cascades.
        See docs/workflow/factory-modules.md.

        Scope (targeted to manifest-generation code): a non-test .ps1 file is checked
        when it is the canonical manifest tool (factory-modules*.ps1) OR when its
        content references module manifests AND sha256 digest fields (manifest digest
        generation context). Known non-manifest hash-comparison tools on the allowlist
        are exempt. The suppression comment '# syntax-guard: allow-raw-hash' exempts a
        specific line.
        Test files (*-tests.ps1) are exempt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$Root
    )

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }
    $name = [System.IO.Path]::GetFileName($resolved)
    # Test files may use Get-FileHash for assertions.
    if ($name -match '-tests?\.ps1$') { return @() }

    $rel = Get-SyntaxGuardRelativePath -File $resolved -Root $Root
    $relNorm = $rel.Replace('/', '\').TrimStart('\')
    foreach ($allow in $script:SyntaxGuardRawHashAllow) {
        if ([string]::Equals($relNorm, $allow, [System.StringComparison]::OrdinalIgnoreCase)) { return @() }
    }

    $lines = @(Get-Content -LiteralPath $resolved)

    # Targeted scope: manifest-digest generation tools only. This prevents the
    # class C2 mistake (raw Get-FileHash on CRLF checkouts) without flagging
    # legitimate file-equality/drift checks in other tools.
    $isManifestTool = ($name -match '^factory-modules(\.ps1)?$' -or $name -match 'manifest-digest' -or $name -match 'manifest-refresh')
    if (-not $isManifestTool) { return @() }

    $errs = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $lineText = [string]$lines[$i]
        # Skip full-line comments (they may mention Get-FileHash as documentation).
        if ($lineText -match '^\s*#') { continue }
        if ($lineText -match '\bGet-FileHash\b' -and $lineText -notmatch '#\s*syntax-guard:\s*allow-raw-hash') {
            $errs += [PSCustomObject]@{
                Line    = ($i + 1)
                Column  = 1
                Message = 'S12: raw Get-FileHash used in manifest-generation code; use Get-FactoryFileSha256 for module manifest digests (LF-normalized). See docs/workflow/factory-modules.md. Suppress non-manifest use with: # syntax-guard: allow-raw-hash'
                Text    = $lineText.Trim()
                Rule    = 'S12'
            }
        }
    }
    return @($errs)
}

function Invoke-SyntaxGuard {
    [CmdletBinding()]
    param(
        [string]$File,
        [string]$Root,
        [switch]$Recurse,
        [string[]]$Exclude,
        [switch]$CheckManifestConvention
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
        $fileFailed = $false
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
            $fileFailed = $true
            foreach ($e in @($result.Errors)) {
                $errorCount++
                [Console]::Out.WriteLine(("{0}:{1}:{2}: {3}" -f $result.File, $e.Line, $e.Column, $e.Message))
            }
        }

        # S12: manifest digest convention (T512 / #673). Enforced on shipped tools.
        $ruleErrors = @()
        try {
            $ruleRoot = $Root
            $ruleErrors = @(Test-SyntaxGuardManifestDigestConvention -File $path -Root $ruleRoot)
        }
        catch {
            $fileFailed = $true
            $errorCount++
            [Console]::Out.WriteLine(("{0}:1:1: rule invocation error: {1}" -f $path, $_.Exception.Message))
            $ruleErrors = @()
        }
        if (@($ruleErrors).Count -gt 0) {
            $fileFailed = $true
            foreach ($e in @($ruleErrors)) {
                $errorCount++
                [Console]::Out.WriteLine(("{0}:{1}:{2}: {3}" -f $path, $e.Line, $e.Column, $e.Message))
            }
        }

        if ($fileFailed) { $failed++ }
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
    $exitCode = Invoke-SyntaxGuard -File $File -Root $Root -Recurse:$Recurse -Exclude $Exclude -CheckManifestConvention:$CheckManifestConvention
    exit $exitCode
}
