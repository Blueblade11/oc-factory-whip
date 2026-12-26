<#
.SYNOPSIS
    Sync repo tools/model-schedule/* and tools/deepseek-gate/* into the
    factory-live runtime tree (board task T910 / issue #828).

.DESCRIPTION
    The model-schedule automations execute the runtime copy under
    C:\Users\Blu\.config\opencode\factory-live\tools\..., but nothing synced
    repo -> factory-live (a stale copy nearly reverted pins on 2026-12-26).
    This script closes that gap:

      - copies repo tools/model-schedule/* and tools/deepseek-gate/* into the
        factory-live tree, preserving the tools/<dir>/ layout;
      - verifies SHA256 of every staged copy against the source before any
        destination is touched, then moves verified files into place;
      - fail-closed: on any mismatch or error exits 1 with NO partial state
        (destinations are never modified unless every file verifies);
      - -Check is a read-only drift report (no writes, no staging);
      - writes ONLY under -FactoryLiveRoot.

    Works on Windows PowerShell 5.1 and pwsh 7.

.PARAMETER FactoryLiveRoot
    Factory-live runtime root. Default:
    C:\Users\Blu\.config\opencode\factory-live

.PARAMETER RepoRoot
    Repository root containing tools/model-schedule and tools/deepseek-gate.
    Default: resolved relative to this script (../..).

.PARAMETER Check
    Read-only drift report. Compares source vs destination hashes; exits 1 if
    any file is missing or differs, 0 if all match. Never writes.

.PARAMETER Quiet
    Suppress progress output (suitable for scheduled-task runs).

.OUTPUTS
    Exit codes: 0 = in-sync / sync completed successfully;
                1 = drift detected (-Check) or error/mismatch (fail-closed).
#>
[CmdletBinding()]
param(
    [string]$FactoryLiveRoot = 'C:\Users\Blu\.config\opencode\factory-live',
    [string]$RepoRoot = '',
    [switch]$Check,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Write-Info {
    param([string]$Message)
    if (-not $Quiet) { Write-Host "[sync-factory-live] $Message" }
}

function Fail {
    param([string]$Message)
    [Console]::Error.WriteLine("[sync-factory-live] ERROR: $Message")
    exit 1
}

function Get-Sha256Hex {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Resolve repo root (default: ../.. from this script's directory).
if ([string]::IsNullOrEmpty($RepoRoot)) {
    $RepoRoot = Join-Path $PSScriptRoot '..\..'
}
try { $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot -ErrorAction Stop).Path }
catch { Fail "RepoRoot not found: $RepoRoot" }

# Factory-live root must be an absolute path so we can enforce the "writes ONLY
# under factory-live root" invariant. Do NOT resolve-path it (it may not exist
# yet in a -Check against a fresh target); normalize lexically instead.
if ([string]::IsNullOrEmpty($FactoryLiveRoot)) { Fail "FactoryLiveRoot is empty." }
if (-not [System.IO.Path]::IsPathRooted($FactoryLiveRoot)) {
    Fail "FactoryLiveRoot must be an absolute path: $FactoryLiveRoot"
}
$FactoryLiveRoot = [System.IO.Path]::GetFullPath($FactoryLiveRoot)

$subdirs = @('tools\model-schedule', 'tools\deepseek-gate')

# Enumerate source files (non-recursive, files only), preserving layout.
$items = @()
foreach ($sub in $subdirs) {
    $srcDir = Join-Path $RepoRoot $sub
    if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) {
        Fail "source directory missing: $srcDir"
    }
    $files = @(Get-ChildItem -LiteralPath $srcDir -File | Sort-Object -Property Name)
    if ($files.Count -eq 0) {
        Fail "source directory is empty: $srcDir"
    }
    foreach ($f in $files) {
        $rel = Join-Path $sub $f.Name
        $items += [pscustomobject]@{
            RelativePath = $rel
            SourcePath   = $f.FullName
            DestPath     = Join-Path $FactoryLiveRoot $rel
        }
    }
}

if ($items.Count -eq 0) { Fail "no source files found to sync." }

# Compute source hashes up front (read-only).
foreach ($it in $items) {
    $hash = $null
    try { $hash = Get-Sha256Hex $it.SourcePath }
    catch { Fail "cannot hash source $($it.SourcePath): $($_.Exception.Message)" }
    Add-Member -InputObject $it -NotePropertyName SourceHash -NotePropertyValue $hash -Force
}

if ($Check) {
    Write-Info "CHECK mode (read-only) - FactoryLiveRoot: $FactoryLiveRoot"
    $drift = @()
    foreach ($it in $items) {
        $destExists = Test-Path -LiteralPath $it.DestPath -PathType Leaf
        if (-not $destExists) {
            $drift += [pscustomobject]@{ Status = 'MISSING'; RelativePath = $it.RelativePath; SourceHash = $it.SourceHash; DestHash = '' }
            continue
        }
        $destHash = $null
        try { $destHash = Get-Sha256Hex $it.DestPath }
        catch { Fail "cannot hash destination $($it.DestPath): $($_.Exception.Message)" }
        if ($destHash -ne $it.SourceHash) {
            $drift += [pscustomobject]@{ Status = 'DRIFT'; RelativePath = $it.RelativePath; SourceHash = $it.SourceHash; DestHash = $destHash }
        }
        else {
            Write-Info "OK    $($it.RelativePath)"
        }
    }
    if ($drift.Count -gt 0) {
        foreach ($d in $drift) {
            [Console]::Error.WriteLine("[sync-factory-live] DRIFT $($d.Status) $($d.RelativePath) src=$($d.SourceHash) dst=$($d.DestHash)")
        }
        [Console]::Error.WriteLine("[sync-factory-live] CHECK FAILED: $($drift.Count) file(s) out of sync.")
        exit 1
    }
    Write-Info "CHECK OK: $($items.Count) file(s) in sync."
    exit 0
}

# --- Sync mode (fail-closed, no partial state on mismatch) -------------------
# Guard: never write outside FactoryLiveRoot.
foreach ($it in $items) {
    $fullDest = [System.IO.Path]::GetFullPath($it.DestPath)
    $rootWithSep = $FactoryLiveRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not ($fullDest.StartsWith($rootWithSep, [System.StringComparison]::OrdinalIgnoreCase) -or
              $fullDest.Equals($FactoryLiveRoot, [System.StringComparison]::OrdinalIgnoreCase))) {
        Fail "refusing to write outside FactoryLiveRoot: $fullDest"
    }
    $it.DestPath = $fullDest
}

# Stage under FactoryLiveRoot so we satisfy "writes ONLY under factory-live root"
# and so we can verify before touching any destination.
$stageRoot = Join-Path $FactoryLiveRoot ('.sync-staging-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
try {
    New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
}
catch {
    Fail "cannot create staging dir under FactoryLiveRoot ($stageRoot): $($_.Exception.Message)"
}

$staged = @()
try {
    foreach ($it in $items) {
        $stagePath = Join-Path $stageRoot $it.RelativePath
        $stageDir = Split-Path -Parent $stagePath
        if (-not (Test-Path -LiteralPath $stageDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
        }
        Copy-Item -LiteralPath $it.SourcePath -Destination $stagePath -Force
        $stageHash = Get-Sha256Hex $stagePath
        if ($stageHash -ne $it.SourceHash) {
            # Fail closed: no destination touched yet; staging will be removed in finally.
            Fail "SHA256 mismatch after staging $($it.RelativePath) (src=$($it.SourceHash) staged=$stageHash) - no destinations modified."
        }
        $staged += [pscustomobject]@{
            RelativePath = $it.RelativePath
            StagePath    = $stagePath
            DestPath     = $it.DestPath
            Hash         = $it.SourceHash
        }
    }

    # All staged copies verified. Commit: move each into place atomically.
    # Moves happen only after full verification, so a mismatch can never produce
    # partial state. (An IO error mid-commit is still fail-closed with exit 1.)
    foreach ($s in $staged) {
        $destDir = Split-Path -Parent $s.DestPath
        if (-not (Test-Path -LiteralPath $destDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        }
        $tmp = $s.DestPath + '.sync-tmp-' + $pid
        try {
            Copy-Item -LiteralPath $s.StagePath -Destination $tmp -Force
            $tmpHash = Get-Sha256Hex $tmp
            if ($tmpHash -ne $s.Hash) {
                throw "post-copy hash mismatch (expected $($s.Hash) got $tmpHash)"
            }
            Move-Item -LiteralPath $tmp -Destination $s.DestPath -Force
        }
        catch {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            throw
        }
        Write-Info "SYNC  $($s.RelativePath)  $($s.Hash)"
    }

    Write-Info "SYNC OK: $($staged.Count) file(s) synced to $FactoryLiveRoot"
    exit 0
}
catch {
    # Fail closed. Staging is cleaned in finally; destinations may have been
    # partially updated only if a mid-commit move failed after verification
    # passed (IO error) - we still exit 1 and report clearly.
    [Console]::Error.WriteLine("[sync-factory-live] ERROR: $($_.Exception.Message)")
    exit 1
}
finally {
    if (Test-Path -LiteralPath $stageRoot) {
        Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
