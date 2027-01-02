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
$script:SyntaxGuardContentExtensions = @('.ps1', '.psm1', '.psd1', '.md')
# G7 files are owner-controlled; this tool must not modify them (T517 constraint).
# Exempt the exact root-level G7 compat copies and their module-side mirrors,
# because module-layout parity requires the mirror to match the untouchable root.
$script:SyntaxGuardG7ExemptRootFiles = @(
    'tools\doctor.ps1',
    'tools\bootstrap.ps1',
    'tools\backup.ps1',
    'tools\restore.ps1',
    'modules\factory-tools\tools\doctor.ps1',
    'modules\factory-tools\tools\bootstrap.ps1',
    'modules\factory-tools\tools\backup.ps1',
    'modules\factory-tools\tools\restore.ps1'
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
        foreach ($allowed in $script:SyntaxGuardContentExtensions) {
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
    try { $item = Get-Item -LiteralPath $full -ErrorAction Stop; if ($item) { $full = $item.FullName } } catch { }
    $rootResolved = ''
    if (-not [string]::IsNullOrWhiteSpace($Root)) {
        try { $rootResolved = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).Path } catch { $rootResolved = [string]$Root }
        try { $ritem = Get-Item -LiteralPath $rootResolved -ErrorAction Stop; if ($ritem) { $rootResolved = $ritem.FullName } } catch { }
    }
    if (-not [string]::IsNullOrWhiteSpace($rootResolved)) {
        $prefix = $rootResolved.TrimEnd('\', '/')
        if ($full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $full.Substring($prefix.Length).TrimStart('\', '/')
        }
    }
    return $full
}

function Test-SyntaxGuardG7Exempt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$Root
    )
    $rel = Get-SyntaxGuardRelativePath -File $File -Root $Root
    $relNorm = $rel.Replace('/', '\').TrimStart('\')
    foreach ($g7 in $script:SyntaxGuardG7ExemptRootFiles) {
        if ([string]::Equals($relNorm, $g7, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-SyntaxGuardIsPs51Run {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    # PS5.1-run candidate: no '#Requires -Version 7' (or 7.x) declaration.
    if ($Text -match '(?im)^\s*#Requires\s+-Version\s+7(\.\d+)?\s*(\r?\n|$)') { return $false }
    return $true
}

function Test-SyntaxGuardBom {
    <#
    .SYNOPSIS
        S10: every shipped .ps1 must have a UTF-8 BOM.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$File)

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }
    $bytes = [System.IO.File]::ReadAllBytes($resolved)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $errs = @()
    if (-not $hasBom) {
        $errs += [PSCustomObject]@{
            Line    = 1
            Column  = 1
            Message = 'S10: missing UTF-8 BOM; shipped .ps1 files must be UTF-8 with BOM (PS5.1-safe encoding)'
            Text    = ''
            Rule    = 'S10'
        }
    }
    return @($errs)
}

function Test-SyntaxGuardAscii {
    <#
    .SYNOPSIS
        S11: ASCII-only content in PS5.1-run scripts (no U+2014 em dash, no emoji/non-ASCII).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$File)

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }
    $text = [System.IO.File]::ReadAllText($resolved)
    $errs = @()
    if (-not (Test-SyntaxGuardIsPs51Run -Text $text)) { return @($errs) }

    $line = 1
    $col = 1
    $chars = $text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $ch = $chars[$i]
        $cp = [int][char]$ch
        if ($i -eq 0 -and $cp -eq 0xFEFF) { $col++; continue }
        if ($ch -eq "`n") { $line++; $col = 1; continue }
        if ($ch -eq "`r") { continue }
        if ($cp -gt 127) {
            $cpHex = ('U+{0:X4}' -f $cp)
            $errs += [PSCustomObject]@{
                Line    = $line
                Column  = $col
                Message = ("S11: non-ASCII character {0} (decimal {1}) in PS5.1-run script; use ASCII-only (no U+2014 em dash, no emoji)" -f $cpHex, $cp)
                Text    = $cpHex
                Rule    = 'S11'
            }
        }
        $col++
    }
    return @($errs)
}

function Test-SyntaxGuardMojibake {
    <#
    .SYNOPSIS
        S12: mojibake regression guard for shipped .md and .ps1 files.
    .DESCRIPTION
        Flags the known section-sign mojibake signatures (box-drawing + superscript
        heading artifact U+252C U+00BA, and the older Gamma-odieresis-frac14-box
        sequence) and common CP437/850/CP1252 artifact sequences (UTF-8 bytes
        mis-decoded as 8-bit code pages). Applied to .md and .ps1 files only.
        Proper section sign U+00A7 is valid text and is not flagged.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File
    )

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }
    $ext = [System.IO.Path]::GetExtension($resolved)
    $isMd = [string]::Equals($ext, '.md', [System.StringComparison]::OrdinalIgnoreCase)
    $isPs1 = [string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $isMd -and -not $isPs1) { return @() }

    $text = [System.IO.File]::ReadAllText($resolved)
    $errs = @()

    # Known mojibake signatures (built from codepoints so this script stays ASCII-only).
    # Box-drawing U+252C + masculine ordinal U+00BA: the section-sign (U+00A7,
    # UTF-8 C2 A7) artifact produced when the heading byte pair is decoded through
    # a CP437/UTF-8 mismatch (T902/#804: 31 headings in harness-rules/SKILL.md).
    $sigSectionBox = [string][char]0x252C + [string][char]0x00BA
    $sigGamma = [string][char]0x0393 + [string][char]0x00F6 + [string][char]0x00BC + [string][char]0x252C + [string][char]0x2551
    $sigAElig = [string][char]0x00E2 + [string][char]0x20AC
    $sigAtilde = [string][char]0x00C3
    $sigAcirc = [string][char]0x00C2

    $patterns = @(
        @{ Name = 'mojibake-section-sign-box-superscript'; Value = $sigSectionBox },
        @{ Name = 'mojibake-signature-Gamma-odieresis-frac14-box'; Value = $sigGamma },
        @{ Name = 'mojibake-cp1252-aeuro'; Value = $sigAElig },
        @{ Name = 'mojibake-cp1252-Atilde'; Value = $sigAtilde },
        @{ Name = 'mojibake-latin1-Acirc'; Value = $sigAcirc }
    )

    $lineStarts = New-Object System.Collections.Generic.List[int]
    $lineStarts.Add(0) | Out-Null
    $chars = $text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        if ($chars[$i] -eq "`n") { $lineStarts.Add($i + 1) | Out-Null }
    }

    foreach ($pat in $patterns) {
        $needle = [string]$pat.Value
        if ([string]::IsNullOrEmpty($needle)) { continue }
        $startIndex = 0
        while ($startIndex -le ($text.Length - $needle.Length)) {
            $idx = $text.IndexOf($needle, $startIndex, [System.StringComparison]::Ordinal)
            if ($idx -lt 0) { break }

            $line = 1
            $lo = 0
            $hi = $lineStarts.Count - 1
            while ($lo -le $hi) {
                $mid = [int][Math]::Floor(($lo + $hi) / 2)
                if ($lineStarts[$mid] -le $idx) { $line = $mid + 1; $lo = $mid + 1 } else { $hi = $mid - 1 }
            }
            $col = ($idx - $lineStarts[$line - 1]) + 1

            $errs += [PSCustomObject]@{
                Line    = $line
                Column  = $col
                Message = ("S12: mojibake sequence detected ({0}); file must be clean UTF-8/ASCII text (no CP437/850/CP1252 decode artifacts)" -f $pat.Name)
                Text    = $pat.Name
                Rule    = 'S12'
            }
            $startIndex = $idx + $needle.Length
        }
    }

    return @($errs)
}

function Test-SyntaxGuardStartProcessQuoting {
    <#
    .SYNOPSIS
        S13: raw Start-Process -ArgumentList is forbidden (T1005/#973).
    .DESCRIPTION
        Start-Process joins -ArgumentList array elements with spaces WITHOUT
        quoting on PS 5.1 and PS 7, so any spaced path (e.g.
        F:\Opencode Projects\...) splits into multiple arguments. Every child
        launch must go through Start-QuotedProcess or
        (Join-QuotedProcessArgumentList $args) from process-quoting.ps1. The
        shared helper itself and retired scripts are exempt.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$File)

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }
    if ([System.IO.Path]::GetFileName($resolved) -ieq 'process-quoting.ps1') { return @() }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($resolved, [ref]$tokens, [ref]$parseErrors)
    $errs = @()
    $commands = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            ([string]$node.GetCommandName() -ieq 'Start-Process')
    }, $true)
    foreach ($cmd in @($commands)) {
        $hasRawArgs = $false
        foreach ($el in @($cmd.CommandElements)) {
            if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and
                ([string]$el.ParameterName -imatch '^(ArgumentList|Args|Arg)$')) {
                $hasRawArgs = $true
                break
            }
        }
        if ($hasRawArgs) {
            $errs += [PSCustomObject]@{
                Line    = [int]$cmd.Extent.StartLineNumber
                Column  = [int]$cmd.Extent.StartColumnNumber
                Message = 'S13: raw Start-Process -ArgumentList splits spaced paths on PS 5.1/7; use Start-QuotedProcess or Join-QuotedProcessArgumentList from process-quoting.ps1'
                Text    = 'Start-Process -ArgumentList'
                Rule    = 'S13'
            }
        }
    }
    return @($errs)
}

function Test-SyntaxGuardRules {
    <#
    .SYNOPSIS
        Run S10/S11/S12 content rules for a file. Returns error objects (same shape as parse errors).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$Root
    )

    $resolved = $File
    if (Test-Path -LiteralPath $File) { $resolved = (Resolve-Path -LiteralPath $File).Path }

    if (Test-SyntaxGuardG7Exempt -File $resolved -Root $Root) { return @() }

    $errs = @()
    $ext = [System.IO.Path]::GetExtension($resolved)
    $isPs1 = [string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase)
    $isPsScript = $isPs1 -or
        [string]::Equals($ext, '.psm1', [System.StringComparison]::OrdinalIgnoreCase) -or
        [string]::Equals($ext, '.psd1', [System.StringComparison]::OrdinalIgnoreCase)

    # S10: UTF-8 BOM required for shipped .ps1 files.
    if ($isPs1) {
        $errs += @(Test-SyntaxGuardBom -File $resolved)
    }
    # S11: ASCII-only for PS5.1-run scripts (all scanned script extensions).
    if ($isPsScript) {
        $errs += @(Test-SyntaxGuardAscii -File $resolved)
    }
    # S12: mojibake regression guard for shipped .md and .ps1 files.
    $isMd = [string]::Equals($ext, '.md', [System.StringComparison]::OrdinalIgnoreCase)
    if ($isPs1 -or $isMd) {
        $errs += @(Test-SyntaxGuardMojibake -File $resolved)
    }
    # S13: raw Start-Process -ArgumentList forbidden (T1005/#973).
    $rel = (Get-SyntaxGuardRelativePath -File $resolved -Root $Root).Replace('/', '\').TrimStart('\')
    $isRetired = ($rel -imatch '(^|\\)orchestration\\retired(\\|$)')
    if ($isPs1 -and -not $isRetired) {
        $errs += @(Test-SyntaxGuardStartProcessQuoting -File $resolved)
    }
    return @($errs)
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
        $fileFailed = $false

        $ext = [System.IO.Path]::GetExtension($path)
        $isPsScript = [string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($ext, '.psm1', [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($ext, '.psd1', [System.StringComparison]::OrdinalIgnoreCase)

        if ($isPsScript) {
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
        }

        # S10/S11 content rules (T517 / #678).
        $ruleErrors = @()
        try {
            $ruleRoot = $Root
            if ([string]::IsNullOrWhiteSpace($ruleRoot) -and $hasRoot) { $ruleRoot = $Root }
            $ruleErrors = @(Test-SyntaxGuardRules -File $path -Root $ruleRoot)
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
    $exitCode = Invoke-SyntaxGuard -File $File -Root $Root -Recurse:$Recurse -Exclude $Exclude
    exit $exitCode
}
