#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic apply + verify for the vendored opencode-d224-autoswap plugin (T1090 / #1066).

.DESCRIPTION
    Commands:
      apply   Sync the repo vendor source (orchestration/vendor/opencode-d224-autoswap)
              to the installed OpenCode vendor path. Idempotent: when the target
              already matches the source byte-for-byte nothing is written and the
              run reports state=already-current. Changed/missing files are copied;
              stale files under the vendor target are removed so verify stays
              deterministic.
      verify  Read-only comparison of the installed vendor path against the repo
              source (file set + SHA-256). Never writes.

    Source sanity is always enforced: package.json must parse with
    name=opencode-d224-autoswap and the required entry files must exist.

.PARAMETER Command
    apply or verify (default: verify). May also be passed positionally or as -Command.

.PARAMETER SourcePath
    Repo vendor source directory.
    Default: <repo>/orchestration/vendor/opencode-d224-autoswap.

.PARAMETER VendorPath
    Installed vendor target directory.
    Default: <home>/.config/opencode/orchestration/vendor/opencode-d224-autoswap.

.PARAMETER Json
    Emit machine-readable JSON only on stdout; the human line goes to stderr.
    Without -Json, both the human summary and a `RESULT_JSON=` line go to stdout.

.PARAMETER Help
    Print usage and exit 2.

.EXAMPLE
    pwsh tools/opencode-d224-autoswap-apply.ps1 apply
    pwsh tools/opencode-d224-autoswap-apply.ps1 verify -Json

.OUTPUTS
    Exit codes: 0 = PASS, 1 = FAIL (drift / error), 2 = usage error.
#>

$ErrorActionPreference = 'Stop'

$script:PluginName = 'opencode-d224-autoswap'
$script:DefaultSourceRelative = 'orchestration/vendor/opencode-d224-autoswap'
$script:DefaultVendorRelative = '.config/opencode/orchestration/vendor/opencode-d224-autoswap'
$script:RequiredSourceFiles = @('package.json', 'index.js', 'src/index.js', 'src/setup.js')

function Show-Usage {
    $text = @(
        'Usage: opencode-d224-autoswap-apply.ps1 [apply|verify] [-SourcePath <dir>] [-VendorPath <dir>] [-Json]'
        '  apply  sync repo vendor source -> installed vendor path (idempotent)'
        '  verify read-only drift check of installed vendor path against repo source'
        '  Exit 0 = PASS, 1 = FAIL, 2 = usage error.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict    = 'USAGE'
        command    = ''
        sourcePath = ''
        vendorPath = ''
        state      = 'usage'
        reason     = $Message
        errors     = @($Message)
    }
    $json = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] opencode-d224-autoswap-apply: $Message")
    [Console]::Error.WriteLine("RESULT_JSON=$json")
    Show-Usage
    exit 2
}

# Manual argument parsing: any bad/unknown switch is a deterministic exit 2 on
# both Windows PowerShell 5.1 and PowerShell 7.
$Command = ''
$SourcePath = ''
$VendorPath = ''
$AsJson = $false
$positional = @()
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
        '-Command' {
            if ($null -ne $inlineValue) { $Command = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-Command requires a value' }
                $Command = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-SourcePath' {
            if ($null -ne $inlineValue) { $SourcePath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-SourcePath requires a value' }
                $SourcePath = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-VendorPath' {
            if ($null -ne $inlineValue) { $VendorPath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-VendorPath requires a value' }
                $VendorPath = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-Json' { $AsJson = $true; $i++ }
        '-Help' { Write-UsageError 'help requested' }
        '--help' { Write-UsageError 'help requested' }
        default {
            if ($arg.StartsWith('-')) { Write-UsageError "unknown or malformed argument '$arg'" }
            $positional += $arg
            $i++
        }
    }
}

if ($positional.Count -gt 1) { Write-UsageError "unexpected argument '$($positional[1])'" }
if ($positional.Count -eq 1) {
    if ($Command -ne '') { Write-UsageError "command specified twice ('$Command' and '$($positional[0])')" }
    $Command = $positional[0]
}
if ([string]::IsNullOrWhiteSpace($Command)) { $Command = 'verify' }
$Command = $Command.ToLowerInvariant()
if ($Command -notin @('apply', 'verify')) {
    Write-UsageError "invalid command '$Command' (expected apply or verify)"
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
    return (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
}

function Get-HomeDir {
    $homeDir = $HOME
    if ([string]::IsNullOrEmpty($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    return $homeDir
}

function Get-FileSha256Hex {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $bytes = $sha.ComputeHash($stream)
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToUpperInvariant()
}

function Get-FileMap {
    param([string]$Root)
    $map = @{}
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $map }
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    $prefixLen = $rootFull.TrimEnd('\', '/').Length + 1
    foreach ($file in @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | Sort-Object FullName)) {
        $full = [System.IO.Path]::GetFullPath($file.FullName)
        $rel = $full.Substring($prefixLen).Replace('\', '/')
        $map[$rel] = @{ Full = $full; Sha256 = (Get-FileSha256Hex -Path $full) }
    }
    return $map
}

function Compare-FileMaps {
    param([hashtable]$SourceMap, [hashtable]$TargetMap)
    $missing = @()
    $changed = @()
    $extra = @()
    foreach ($rel in @($SourceMap.Keys | Sort-Object)) {
        if (-not $TargetMap.ContainsKey($rel)) { $missing += $rel }
        elseif ($SourceMap[$rel].Sha256 -ne $TargetMap[$rel].Sha256) { $changed += $rel }
    }
    foreach ($rel in @($TargetMap.Keys | Sort-Object)) {
        if (-not $SourceMap.ContainsKey($rel)) { $extra += $rel }
    }
    return @{ Missing = @($missing); Changed = @($changed); Extra = @($extra) }
}

$repoRoot = Resolve-RepoRoot
$homeDir = Get-HomeDir
if ([string]::IsNullOrWhiteSpace($SourcePath)) { $SourcePath = Join-Path $repoRoot $script:DefaultSourceRelative }
if ([string]::IsNullOrWhiteSpace($VendorPath)) { $VendorPath = Join-Path $homeDir $script:DefaultVendorRelative }
$SourcePath = [System.IO.Path]::GetFullPath($SourcePath)
$VendorPath = [System.IO.Path]::GetFullPath($VendorPath)

if ($SourcePath.TrimEnd('\', '/') -ieq $VendorPath.TrimEnd('\', '/')) {
    Write-UsageError 'source path and vendor path must differ'
}
if (-not (Test-Path -LiteralPath $SourcePath -PathType Container)) {
    Write-UsageError "source path not found: $SourcePath"
}

$errors = @()
$state = if ($Command -eq 'apply') { 'apply' } else { 'verify' }
$fileCount = 0
$missing = @()
$changed = @()
$extra = @()
$removed = @()
$copied = @()

try {
    # Source sanity: required files + package identity.
    foreach ($rel in $script:RequiredSourceFiles) {
        $full = Join-Path $SourcePath ($rel.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            $errors += "source file missing: $rel"
        }
    }
    $pkgPath = Join-Path $SourcePath 'package.json'
    if (Test-Path -LiteralPath $pkgPath -PathType Leaf) {
        try {
            $pkg = [System.IO.File]::ReadAllText($pkgPath) | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $pkg -or $pkg -isnot [pscustomobject] -or -not $pkg.PSObject.Properties['name'] -or [string]$pkg.name -ne $script:PluginName) {
                $errors += "source package.json name is not '$($script:PluginName)'"
            }
        }
        catch {
            $errors += "source package.json is malformed: $($_.Exception.Message)"
        }
    }

    $sourceMap = Get-FileMap -Root $SourcePath
    $fileCount = $sourceMap.Count
    $targetMap = Get-FileMap -Root $VendorPath
    $diff = Compare-FileMaps -SourceMap $sourceMap -TargetMap $targetMap
    $missing = @($diff.Missing)
    $changed = @($diff.Changed)
    $extra = @($diff.Extra)

    if ($Command -eq 'apply') {
        if ($errors.Count -eq 0) {
            if ($missing.Count -eq 0 -and $changed.Count -eq 0 -and $extra.Count -eq 0) {
                $state = 'already-current'
            }
            else {
                $existed = Test-Path -LiteralPath $VendorPath -PathType Container
                if (-not $existed) {
                    New-Item -ItemType Directory -Path $VendorPath -Force | Out-Null
                }
                foreach ($rel in @((@($missing) + @($changed)) | Sort-Object -Unique)) {
                    $dest = Join-Path $VendorPath ($rel.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
                    $destDir = Split-Path -Parent $dest
                    if (-not (Test-Path -LiteralPath $destDir -PathType Container)) {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $sourceMap[$rel].Full -Destination $dest -Force
                    $copied += $rel
                }
                foreach ($rel in @($extra | Sort-Object)) {
                    $stale = Join-Path $VendorPath ($rel.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
                    if (Test-Path -LiteralPath $stale -PathType Leaf) {
                        Remove-Item -LiteralPath $stale -Force
                        $removed += $rel
                    }
                }
                # Prune empty directories left behind by stale-file removal.
                $vendorFull = [System.IO.Path]::GetFullPath($VendorPath).TrimEnd('\', '/')
                foreach ($dir in @(Get-ChildItem -LiteralPath $vendorFull -Recurse -Directory -Force | Sort-Object { $_.FullName.Length } -Descending)) {
                    if (@(Get-ChildItem -LiteralPath $dir.FullName -Force).Count -eq 0) {
                        Remove-Item -LiteralPath $dir.FullName -Force
                    }
                }
                $state = if ($existed) { 'updated' } else { 'created' }

                # Post-condition: re-compare; any remaining difference is an error.
                $after = Compare-FileMaps -SourceMap $sourceMap -TargetMap (Get-FileMap -Root $VendorPath)
                if (@($after.Missing).Count -gt 0 -or @($after.Changed).Count -gt 0 -or @($after.Extra).Count -gt 0) {
                    $errors += "post-apply drift remains (missing=$(@($after.Missing) -join ',') changed=$(@($after.Changed) -join ',') extra=$(@($after.Extra) -join ','))"
                }
            }
        }
    }
    else {
        if ($errors.Count -eq 0) {
            if (-not (Test-Path -LiteralPath $VendorPath -PathType Container)) {
                $errors += "vendor path not found: $VendorPath"
                $missing = @($sourceMap.Keys | Sort-Object)
            }
            else {
                if ($missing.Count -gt 0) { $errors += "missing files: $($missing -join ', ')" }
                if ($changed.Count -gt 0) { $errors += "changed files: $($changed -join ', ')" }
                if ($extra.Count -gt 0) { $errors += "extra files: $($extra -join ', ')" }
            }
            $state = if ($errors.Count -eq 0) { 'current' } else { 'drift' }
        }
    }
}
catch {
    $errors += $_.Exception.Message
}

$verdict = if ($errors.Count -eq 0) { 'PASS' } else { 'FAIL' }
$exitCode = if ($errors.Count -eq 0) { 0 } else { 1 }
$reason = if ($errors.Count -eq 0) {
    if ($Command -eq 'apply' -and $state -eq 'already-current') {
        "vendor copy already current ($fileCount files)"
    }
    elseif ($Command -eq 'apply') {
        "vendor copy $state (copied=$($copied.Count) removed=$($removed.Count), $fileCount files)"
    }
    else {
        "vendor copy matches source ($fileCount files)"
    }
}
else { $errors -join '; ' }

$result = [ordered]@{
    verdict    = $verdict
    command    = $Command
    sourcePath = $SourcePath
    vendorPath = $VendorPath
    state      = $state
    fileCount  = $fileCount
    missing    = @($missing)
    changed    = @($changed)
    extra      = @($extra)
    copied     = @($copied)
    removed    = @($removed)
    reason     = $reason
    errors     = @($errors)
}
$json = $result | ConvertTo-Json -Depth 6 -Compress
$human = "[$verdict] opencode-d224-autoswap-apply: command=$Command state=$state fileCount=$fileCount reason=$reason"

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
    Write-Output "RESULT_JSON=$json"
}
exit $exitCode
