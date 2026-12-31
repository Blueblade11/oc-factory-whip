#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic zero-inference UTF-8 BOM preflight guard for shipped .ps1
    files (T1142 / #996).

.DESCRIPTION
    PowerShell 7 Set-Content -Encoding UTF8 writes UTF-8 WITHOUT a BOM, so an
    authored .ps1 can silently fail CI syntax-guard S10 ("missing UTF-8 BOM;
    shipped .ps1 files must be UTF-8 with BOM"). This guard catches that
    deterministically before the commit/CI and also supports the follow-up
    manifest digest resync when a BOM changes the file bytes.

    Per-file checks (.ps1 only):
      S10              missing UTF-8 BOM (line 1:1)
      S10-NONASCII     non-ASCII content in a PS5.1-run .ps1 without BOM
                       (PS5.1 reads it as ANSI) - reported at first non-ASCII
                       character line:col
      BOM-WRONG        UTF-16/UTF-32 BOM instead of the UTF-8 BOM (EF BB BF)
      BOM-INVALID-UTF8 UTF-8 BOM present but the payload is not valid UTF-8
      NONASCII         non-ASCII character in a PS5.1-run .ps1 that already has
                       a valid UTF-8 BOM (S11 equivalent, line:col per char)
    PS7-only scripts (a '#Requires -Version 7' line) may carry non-ASCII text.

    Target selection (deterministic, ordinal-sorted):
      -Paths <path[]>    explicit files/directories (directories recurse *.ps1)
      -Staged            git staged added/copied/modified files
      -BaseRef <ref>     git diff --name-only <ref>...HEAD (PR-style diff)
      (none)             recursive repo-root walk (excludes .git, .harness,
                         node_modules, worktrees)

    Options:
      -Fix               opt-in repair: prepend UTF-8 BOM (valid UTF-8 payload)
                         or re-encode a UTF-16/UTF-32 BOM as UTF-8 with BOM.
                         A backup is written next to the file as
                         '<file>.bomguard.bak' before any write.
      -DryRun            with -Fix: report would-fix actions, write nothing
      -CheckManifestDigests
                         recompute the LF-normalized SHA-256 (same convention
                         as factory-modules.ps1 Get-FactoryFileSha256) for the
                         selected .ps1 files and report every mismatched
                         modules/*/manifest.json entry with the exact
                         replacement manifest line.
      -Json              machine-readable result object on stdout

    Dot-source to reuse the helpers without running the CLI:
        . ./tools/ps1-bom-guard.ps1
        Test-Ps1BomFile -File tools/foo.ps1
        Add-Ps1Utf8Bom -File tools/foo.ps1
        Write-Ps1Utf8BomFile -File tools/foo.ps1 -Text $text
        Test-Ps1BomManifestDigests -RepoRoot . -Paths tools/foo.ps1

    Exit codes: 0 = clean, 1 = BOM findings or manifest digest mismatches,
    2 = usage / IO error.

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??,
    no -AsHashtable, no ::new in executable code).
#>
[CmdletBinding()]
param(
    [string[]]$Paths = @(),
    [switch]$Staged,
    [string]$BaseRef = '',
    [string]$RepoRoot = '',
    [switch]$CheckManifestDigests,
    [switch]$Fix,
    [switch]$DryRun,
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Ps1BomDefaultRoot = ''
if ($PSScriptRoot) {
    $script:Ps1BomDefaultRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
}

function Get-Ps1BomDisplayPath {
    param([string]$Path, [string]$RepoRoot = '')
    $full = [System.IO.Path]::GetFullPath($Path)
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
        $sep = [System.IO.Path]::DirectorySeparatorChar
        if ($full.StartsWith($rootFull + $sep, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $full.Substring($rootFull.Length).TrimStart('\', '/')
            return ($rel -replace '\\', '/')
        }
    }
    return ($full -replace '\\', '/')
}

function Get-Ps1BomLfSha256 {
    <#
    .SYNOPSIS
        LF-normalized SHA-256 (CRLF -> LF) matching factory-modules.ps1
        Get-FactoryFileSha256. Uppercase hex.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $ms = New-Object System.IO.MemoryStream
    try {
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            $b = $bytes[$i]
            if ($b -eq 13 -and ($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 10) { continue }
            $ms.WriteByte($b)
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash($ms.ToArray()) } finally { $sha.Dispose() }
    }
    finally { $ms.Dispose() }
    return ([System.BitConverter]::ToString($digest) -replace '-', '').ToUpperInvariant()
}

function Add-Ps1Utf8Bom {
    <#
    .SYNOPSIS
        BOM-safe writer helper: prepend the UTF-8 BOM bytes (EF BB BF) when
        absent. Idempotent. Returns $true when the file was rewritten.
    #>
    param([Parameter(Mandatory = $true)][string]$File)
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "file not found: $File" }
    $p = (Resolve-Path -LiteralPath $File).Path
    $orig = [System.IO.File]::ReadAllBytes($p)
    if ($orig.Length -ge 3 -and $orig[0] -eq 0xEF -and $orig[1] -eq 0xBB -and $orig[2] -eq 0xBF) { return $false }
    $out = New-Object byte[] ($orig.Length + 3)
    $out[0] = 0xEF
    $out[1] = 0xBB
    $out[2] = 0xBF
    [System.Array]::Copy($orig, 0, $out, 3, $orig.Length)
    [System.IO.File]::WriteAllBytes($p, $out)
    return $true
}

function Write-Ps1Utf8BomFile {
    <#
    .SYNOPSIS
        BOM-safe writer helper: write text as UTF-8 WITH BOM (never use
        Set-Content -Encoding UTF8 on PS7: it omits the BOM).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )
    $p = $File
    if (Test-Path -LiteralPath $File) { $p = (Resolve-Path -LiteralPath $File).Path }
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($p, $Text, $enc)
}

function Get-Ps1BomEncodingInfo {
    param([Parameter(Mandatory = $true)][string]$FullPath)
    $bytes = [System.IO.File]::ReadAllBytes($FullPath)
    $len = $bytes.Length
    $info = [pscustomobject]@{
        Bytes         = $bytes
        HasUtf8Bom    = $false
        OtherBom      = ''
        ValidUtf8     = $true
        Text          = ''
        NonAsciiCount = 0
    }
    if ($len -ge 4 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE -and $bytes[2] -eq 0x00 -and $bytes[3] -eq 0x00) {
        $info.OtherBom = 'UTF-32 LE'
    }
    elseif ($len -ge 4 -and $bytes[0] -eq 0x00 -and $bytes[1] -eq 0x00 -and $bytes[2] -eq 0xFE -and $bytes[3] -eq 0xFF) {
        $info.OtherBom = 'UTF-32 BE'
    }
    elseif ($len -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $info.OtherBom = 'UTF-16 LE'
    }
    elseif ($len -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $info.OtherBom = 'UTF-16 BE'
    }
    elseif ($len -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $info.HasUtf8Bom = $true
    }

    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    if ($info.OtherBom -ne '') {
        $info.ValidUtf8 = $false
        try { $info.Text = [System.IO.File]::ReadAllText($FullPath) } catch { $info.Text = '' }
    }
    elseif ($info.HasUtf8Bom) {
        try { $info.Text = $strict.GetString($bytes, 3, $len - 3) }
        catch {
            $info.ValidUtf8 = $false
            $info.Text = $latin1.GetString($bytes, 3, $len - 3)
        }
    }
    else {
        try { $info.Text = $strict.GetString($bytes) }
        catch {
            $info.ValidUtf8 = $false
            $info.Text = $latin1.GetString($bytes)
        }
    }

    $nonAscii = 0
    $chars = $info.Text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $cp = [int][char]$chars[$i]
        if ($i -eq 0 -and $cp -eq 0xFEFF) { continue }
        if ($cp -gt 127) { $nonAscii++ }
    }
    $info.NonAsciiCount = $nonAscii
    return $info
}

function Test-Ps1BomIsPs51Run {
    param([AllowEmptyString()][string]$Text)
    if ($Text -match '(?im)^\s*#Requires\s+-Version\s+7(\.\d+)?\s*(\r?\n|$)') { return $false }
    return $true
}

function Test-Ps1BomFile {
    <#
    .SYNOPSIS
        Inspect one .ps1 file for missing/misplaced BOM and non-ASCII encoding
        issues. Returns an array of finding objects (empty when clean).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$RepoRoot = ''
    )
    $findings = @()
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return @() }
    $resolved = (Resolve-Path -LiteralPath $File).Path
    $ext = [System.IO.Path]::GetExtension($resolved)
    if (-not [string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase)) { return @() }

    $display = Get-Ps1BomDisplayPath -Path $resolved -RepoRoot $RepoRoot
    $pathLit = $resolved.Replace("'", "''")
    $fixBom = "`$p = '$pathLit'; [System.IO.File]::WriteAllBytes(`$p,([byte[]](239,187,191)+[System.IO.File]::ReadAllBytes(`$p)))"
    $fixReencode = "`$p = '$pathLit'; [System.IO.File]::WriteAllText(`$p, [System.IO.File]::ReadAllText(`$p), [System.Text.UTF8Encoding]::new(`$true))"

    $info = Get-Ps1BomEncodingInfo -FullPath $resolved

    if ($info.OtherBom -ne '') {
        $findings += [pscustomobject]@{
            File    = $display
            Line    = 1
            Column  = 1
            Rule    = 'BOM-WRONG'
            Message = ("{0} BOM detected; shipped .ps1 files must be UTF-8 with BOM (EF BB BF)" -f $info.OtherBom)
            Fix     = $fixReencode
        }
    }
    elseif ($info.HasUtf8Bom -and -not $info.ValidUtf8) {
        $fixInvalid = "`$p = '$pathLit'; re-save as ASCII/UTF-8 text with BOM: [System.Text.UTF8Encoding]::new(`$true)"
        $findings += [pscustomobject]@{
            File    = $display
            Line    = 1
            Column  = 1
            Rule    = 'BOM-INVALID-UTF8'
            Message = 'UTF-8 BOM present but file body is not valid UTF-8; re-save as UTF-8 with BOM (ASCII-only preferred)'
            Fix     = $fixInvalid
        }
    }
    elseif (-not $info.HasUtf8Bom) {
        $msg = 'S10: missing UTF-8 BOM; shipped .ps1 files must be UTF-8 with BOM (PS5.1-safe encoding)'
        if (-not $info.ValidUtf8) {
            $msg += '; body is not valid UTF-8'
        }
        elseif ($info.NonAsciiCount -gt 0) {
            $msg += ("; {0} non-ASCII char(s) present" -f $info.NonAsciiCount)
        }
        $findings += [pscustomobject]@{
            File    = $display
            Line    = 1
            Column  = 1
            Rule    = 'S10'
            Message = $msg
            Fix     = $fixBom
        }
        if (-not $info.ValidUtf8) {
            $findings += [pscustomobject]@{
                File    = $display
                Line    = 1
                Column  = 1
                Rule    = 'NON-UTF8'
                Message = 'file body contains bytes that are not valid UTF-8; save as ASCII/UTF-8 text with BOM'
                Fix     = $fixReencode
            }
        }
    }

    if ($info.OtherBom -eq '' -and $info.ValidUtf8 -and $info.NonAsciiCount -gt 0) {
        if (Test-Ps1BomIsPs51Run -Text $info.Text) {
            $line = 1
            $col = 1
            $chars = $info.Text.ToCharArray()
            $reportedFirst = $false
            for ($i = 0; $i -lt $chars.Length; $i++) {
                $ch = $chars[$i]
                $cp = [int][char]$ch
                if ($i -eq 0 -and $cp -eq 0xFEFF) { $col++; continue }
                if ($ch -eq "`n") { $line++; $col = 1; continue }
                if ($ch -eq "`r") { continue }
                if ($cp -gt 127) {
                    if (-not $info.HasUtf8Bom) {
                        if (-not $reportedFirst) {
                            $findings += [pscustomobject]@{
                                File    = $display
                                Line    = $line
                                Column  = $col
                                Rule    = 'S10-NONASCII'
                                Message = ("non-ASCII character U+{0:X4} in PS5.1-run .ps1 without UTF-8 BOM; PS5.1 reads the file as ANSI - use ASCII-only and add the UTF-8 BOM" -f $cp)
                                Fix     = $fixBom
                            }
                            $reportedFirst = $true
                        }
                    }
                    else {
                        $fixAscii = ("Replace U+{0:X4} with ASCII at {1}:{2}:{3}; then re-save with BOM: {4}" -f $cp, $display, $line, $col, $fixReencode)
                        $findings += [pscustomobject]@{
                            File    = $display
                            Line    = $line
                            Column  = $col
                            Rule    = 'NONASCII'
                            Message = ("non-ASCII character U+{0:X4} (decimal {1}) in PS5.1-run .ps1; use ASCII-only (no U+2014 em dash, no emoji)" -f $cp, $cp)
                            Fix     = $fixAscii
                        }
                    }
                }
                $col++
            }
        }
    }
    return @($findings)
}

function Repair-Ps1BomFile {
    <#
    .SYNOPSIS
        Opt-in repair: prepend UTF-8 BOM (valid UTF-8 payload) or re-encode a
        UTF-16/UTF-32 BOM as UTF-8 with BOM. Always backs up to
        '<file>.bomguard.bak' before writing. -DryRun reports without writing.
        Returns an array of action strings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [string]$RepoRoot = '',
        [switch]$DryRun
    )
    $actions = @()
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return @() }
    $resolved = (Resolve-Path -LiteralPath $File).Path
    $ext = [System.IO.Path]::GetExtension($resolved)
    if (-not [string]::Equals($ext, '.ps1', [System.StringComparison]::OrdinalIgnoreCase)) { return @() }

    $display = Get-Ps1BomDisplayPath -Path $resolved -RepoRoot $RepoRoot
    $info = Get-Ps1BomEncodingInfo -FullPath $resolved
    $kind = ''
    if ($info.OtherBom -ne '') { $kind = 'reencode' }
    elseif (-not $info.HasUtf8Bom -and $info.ValidUtf8) { $kind = 'prepend' }
    if ($kind -eq '') { return @() }

    $backup = $resolved + '.bomguard.bak'
    $backupDisplay = Get-Ps1BomDisplayPath -Path $backup -RepoRoot $RepoRoot
    if ($DryRun) {
        if ($kind -eq 'prepend') {
            $actions += ("would-fix: {0}: prepend UTF-8 BOM (backup {1})" -f $display, $backupDisplay)
        }
        else {
            $actions += ("would-fix: {0}: re-encode {1} BOM as UTF-8 with BOM (backup {2})" -f $display, $info.OtherBom, $backupDisplay)
        }
        return @($actions)
    }

    [System.IO.File]::Copy($resolved, $backup, $true)
    if ($kind -eq 'prepend') {
        Add-Ps1Utf8Bom -File $resolved | Out-Null
        $actions += ("fixed: {0}: prepended UTF-8 BOM (backup {1})" -f $display, $backupDisplay)
    }
    else {
        $text = [System.IO.File]::ReadAllText($resolved)
        Write-Ps1Utf8BomFile -File $resolved -Text $text
        $actions += ("fixed: {0}: re-encoded {1} BOM to UTF-8 with BOM (backup {2})" -f $display, $info.OtherBom, $backupDisplay)
    }
    return @($actions)
}

function Test-Ps1BomExcludedPath {
    param([string]$FullPath, [string]$RootFull, [string[]]$Exclude)
    $root = [System.IO.Path]::GetFullPath($RootFull).TrimEnd('\', '/')
    $full = [System.IO.Path]::GetFullPath($FullPath)
    if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $rel = $full.Substring($root.Length).TrimStart('\', '/')
    $segs = @($rel -split '[\\/]')
    for ($i = 0; $i -lt ($segs.Length - 1); $i++) {
        foreach ($x in $Exclude) {
            if ([string]::Equals($segs[$i], $x, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    return $false
}

function Invoke-Ps1BomGitNames {
    param([string]$RepoRoot, [string[]]$GitArgs)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = 1
    $raw = @()
    try {
        $raw = @(& git -C $RepoRoot @GitArgs 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $saved }
    if ($code -ne 0) {
        throw ("git " + ($GitArgs -join ' ') + " failed (exit $code) in " + $RepoRoot)
    }
    $names = @()
    foreach ($line in $raw) {
        $t = ([string]$line).Trim()
        if ($t -ne '') { $names += $t }
    }
    return @($names)
}

function Get-Ps1BomTargetFiles {
    param(
        [string]$RepoRoot,
        [string[]]$Paths = @(),
        [switch]$Staged,
        [string]$BaseRef = ''
    )
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $exclude = @('.git', '.harness', 'node_modules', 'worktrees')
    $list = New-Object System.Collections.Generic.List[string]

    if ($Paths.Count -gt 0) {
        foreach ($raw in $Paths) {
            if ([string]::IsNullOrWhiteSpace($raw)) { continue }
            $cand = $raw
            if (-not [System.IO.Path]::IsPathRooted($cand)) { $cand = Join-Path $rootFull $cand }
            if (Test-Path -LiteralPath $cand -PathType Container) {
                $candFull = (Resolve-Path -LiteralPath $cand).Path
                foreach ($f in @(Get-ChildItem -LiteralPath $candFull -Recurse -File -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
                    if (-not (Test-Ps1BomExcludedPath -FullPath $f.FullName -RootFull $rootFull -Exclude $exclude)) { $list.Add($f.FullName) }
                }
            }
            elseif (Test-Path -LiteralPath $cand -PathType Leaf) {
                $candFull = (Resolve-Path -LiteralPath $cand).Path
                if ([System.IO.Path]::GetExtension($candFull).ToLowerInvariant() -eq '.ps1') { $list.Add($candFull) }
            }
        }
    }
    elseif ($Staged) {
        $names = @(Invoke-Ps1BomGitNames -RepoRoot $rootFull -GitArgs @('diff', '--cached', '--name-only', '--diff-filter=ACM'))
        foreach ($n in $names) {
            if (-not $n.ToLowerInvariant().EndsWith('.ps1')) { continue }
            $full = Join-Path $rootFull ($n -replace '/', '\')
            if (Test-Path -LiteralPath $full -PathType Leaf) { $list.Add((Resolve-Path -LiteralPath $full).Path) }
        }
    }
    elseif ($BaseRef -ne '') {
        $names = @(Invoke-Ps1BomGitNames -RepoRoot $rootFull -GitArgs @('diff', '--name-only', '--diff-filter=ACM', ($BaseRef + '...HEAD')))
        foreach ($n in $names) {
            if (-not $n.ToLowerInvariant().EndsWith('.ps1')) { continue }
            $full = Join-Path $rootFull ($n -replace '/', '\')
            if (Test-Path -LiteralPath $full -PathType Leaf) { $list.Add((Resolve-Path -LiteralPath $full).Path) }
        }
    }
    else {
        foreach ($f in @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
            if (-not (Test-Ps1BomExcludedPath -FullPath $f.FullName -RootFull $rootFull -Exclude $exclude)) { $list.Add($f.FullName) }
        }
    }

    $list.Sort([System.StringComparer]::Ordinal)
    return @($list.ToArray())
}

function Test-Ps1BomManifestDigests {
    <#
    .SYNOPSIS
        Recompute the LF-normalized SHA-256 for the selected .ps1 files and
        report mismatched modules/*/manifest.json entries with the exact
        replacement manifest line.
    .DESCRIPTION
        A selected path matches a manifest entry when it is either the module
        source path (modules/<module>/<src>) or the installed dest path
        (<dest>). The digest is always computed over the module source file
        (the same file factory-modules.ps1 verify hashes).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string[]]$Paths = @()
    )
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $modulesDir = Join-Path $rootFull 'modules'
    if (-not (Test-Path -LiteralPath $modulesDir -PathType Container)) { return @() }

    $changed = @()
    foreach ($p in $Paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $full = [System.IO.Path]::GetFullPath($p)
        $rel = $full
        $sep = [System.IO.Path]::DirectorySeparatorChar
        if ($full.StartsWith($rootFull + $sep, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $full.Substring($rootFull.Length).TrimStart('\', '/')
        }
        $rel = ($rel -replace '\\', '/')
        $rel = [regex]::Replace($rel, '^\./', '')
        if ($rel.ToLowerInvariant().EndsWith('.ps1')) { $changed += $rel }
    }
    $changed = @($changed | Sort-Object -Unique)
    if ($changed.Count -eq 0) { return @() }

    $mismatches = @()
    foreach ($modDir in @(Get-ChildItem -LiteralPath $modulesDir -Directory | Sort-Object Name)) {
        $manifestPath = Join-Path $modDir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
        $raw = [System.IO.File]::ReadAllText($manifestPath)
        $manifest = $null
        try { $manifest = $raw | ConvertFrom-Json } catch { continue }
        if ($null -eq $manifest) { continue }
        if (-not $manifest.PSObject.Properties['files']) { continue }
        $entries = @($manifest.files)
        $manifestDisplay = 'modules/' + $modDir.Name + '/manifest.json'
        $manifestLines = @($raw -split "`r?`n")

        foreach ($entry in $entries) {
            $src = ''
            $dest = ''
            $sha = ''
            if ($entry.PSObject.Properties['src']) { $src = [string]$entry.src }
            if ($entry.PSObject.Properties['dest']) { $dest = [string]$entry.dest }
            if ($entry.PSObject.Properties['sha256']) { $sha = [string]$entry.sha256 }
            if ([string]::IsNullOrWhiteSpace($src) -or [string]::IsNullOrWhiteSpace($sha)) { continue }
            $srcRel = ($src -replace '\\', '/').TrimStart('/')
            $destRel = ($dest -replace '\\', '/').TrimStart('/')
            $moduleRel = 'modules/' + $modDir.Name + '/' + $srcRel

            $matched = $false
            foreach ($c in $changed) {
                if ([string]::Equals($c, $moduleRel, [System.StringComparison]::OrdinalIgnoreCase)) { $matched = $true; break }
                if ($destRel -ne '' -and [string]::Equals($c, $destRel, [System.StringComparison]::OrdinalIgnoreCase)) { $matched = $true; break }
            }
            if (-not $matched) { continue }

            $srcFull = Join-Path $modDir.FullName ($srcRel -replace '/', '\')
            if (-not (Test-Path -LiteralPath $srcFull -PathType Leaf)) { continue }
            $actual = Get-Ps1BomLfSha256 -Path $srcFull
            if ([string]::Equals($actual, $sha.ToUpperInvariant(), [System.StringComparison]::OrdinalIgnoreCase)) { continue }

            $replacement = ''
            $srcPattern = '^\s*"src"\s*:\s*"' + [regex]::Escape($src) + '"\s*,?\s*$'
            $srcIdx = -1
            for ($i = 0; $i -lt $manifestLines.Length; $i++) {
                if ($manifestLines[$i] -match $srcPattern) { $srcIdx = $i; break }
            }
            if ($srcIdx -ge 0) {
                for ($j = $srcIdx + 1; $j -lt $manifestLines.Length; $j++) {
                    if ($manifestLines[$j] -match '^\s*"src"\s*:') { break }
                    $m = [regex]::Match($manifestLines[$j], '^(\s*"sha256"\s*:\s*")[0-9A-Fa-f]{64}(".*)$')
                    if ($m.Success) {
                        $replacement = $m.Groups[1].Value + $actual + $m.Groups[2].Value
                        break
                    }
                }
            }
            if ($replacement -eq '') { $replacement = '"sha256":  "' + $actual + '"' }

            $mismatches += [pscustomobject]@{
                Manifest        = $manifestDisplay
                Module          = $modDir.Name
                Src             = $srcRel
                Dest            = $destRel
                OldSha256       = $sha.ToUpperInvariant()
                NewSha256       = $actual
                ReplacementLine = $replacement
            }
        }
    }
    return @($mismatches)
}

function Invoke-Ps1BomGuard {
    [CmdletBinding()]
    param(
        [string]$RepoRoot = '',
        [string[]]$Paths = @(),
        [switch]$Staged,
        [string]$BaseRef = '',
        [switch]$CheckManifestDigests,
        [switch]$Fix,
        [switch]$DryRun,
        [switch]$Json
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = $script:Ps1BomDefaultRoot }
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { throw 'repo root could not be determined; pass -RepoRoot' }
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) { throw "repo root not found: $RepoRoot" }
    $rootFull = (Resolve-Path -LiteralPath $RepoRoot).Path

    $files = @(Get-Ps1BomTargetFiles -RepoRoot $rootFull -Paths $Paths -Staged:$Staged -BaseRef $BaseRef)

    $findings = @()
    $actions = @()
    foreach ($f in $files) {
        if ($Fix) {
            $actions += @(Repair-Ps1BomFile -File $f -RepoRoot $rootFull -DryRun:$DryRun)
        }
        $findings += @(Test-Ps1BomFile -File $f -RepoRoot $rootFull)
    }

    $mismatches = @()
    if ($CheckManifestDigests) {
        $mismatches = @(Test-Ps1BomManifestDigests -RepoRoot $rootFull -Paths $files)
    }

    $displayFiles = @()
    foreach ($f in $files) { $displayFiles += (Get-Ps1BomDisplayPath -Path $f -RepoRoot $rootFull) }

    $ok = ($findings.Count -eq 0 -and $mismatches.Count -eq 0)
    return [pscustomobject]@{
        Ok                 = $ok
        RepoRoot           = $rootFull
        Checked            = $files.Count
        Files              = @($displayFiles)
        Findings           = @($findings)
        Actions            = @($actions)
        ManifestMismatches = @($mismatches)
    }
}

# CLI entry point: run only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Invoke-Ps1BomGuard -RepoRoot $RepoRoot -Paths $Paths -Staged:$Staged -BaseRef $BaseRef -CheckManifestDigests:$CheckManifestDigests -Fix:$Fix -DryRun:$DryRun -Json:$Json
    }
    catch {
        [Console]::Error.WriteLine("ps1-bom-guard: ERROR " + $_.Exception.Message)
        exit 2
    }

    if ($Json) {
        Write-Output ($result | ConvertTo-Json -Depth 6)
        if ($result.Ok) { exit 0 } else { exit 1 }
    }

    foreach ($a in @($result.Actions)) {
        Write-Output ("  {0}" -f $a)
    }
    foreach ($f in @($result.Findings)) {
        Write-Output ("{0}:{1}:{2}: {3}: {4}" -f $f.File, $f.Line, $f.Column, $f.Rule, $f.Message)
        Write-Output ("  fix: {0}" -f $f.Fix)
    }
    foreach ($m in @($result.ManifestMismatches)) {
        Write-Output ("manifest-mismatch: {0}: {1} (src {2} -> dest {3})" -f $m.Manifest, $m.Src, $m.Src, $m.Dest)
        Write-Output ("  old sha256: {0}" -f $m.OldSha256)
        Write-Output ("  new sha256: {0}" -f $m.NewSha256)
        Write-Output ("  replacement line: {0}" -f $m.ReplacementLine)
    }
    if ($result.Ok) {
        Write-Output ("ps1-bom-guard: OK ({0} file(s) checked)" -f $result.Checked)
        exit 0
    }
    $manifestCount = @($result.ManifestMismatches).Count
    Write-Output ("ps1-bom-guard: FAIL ({0} finding(s), {1} manifest mismatch(es), {2} file(s) checked)" -f @($result.Findings).Count, $manifestCount, $result.Checked)
    exit 1
}
