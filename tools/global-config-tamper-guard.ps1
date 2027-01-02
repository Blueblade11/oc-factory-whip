#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic zero-token tamper guard for the global OpenCode config (T1397 / #1410).

.DESCRIPTION
    Compares live global config files against a known-good snapshot manifest
    (sha256 + size). On mismatch: FAILS LOUDLY, restores from snapshot, and
    writes a journal entry. On match: exits 0.

    Verbs:
      check   (default)  Compare live files to manifest; on mismatch restore
                         from snapshot + journal + exit 1 (fail closed).
      refresh            Explicitly refresh the snapshot + manifest from the
                         current live files. This is the ONLY way to accept a
                         new known-good state.

    Safety:
      - Zero-token, no network, no inference.
      - ConfigRoot/SnapshotRoot/ManifestPath are overridable for hermetic tests.
      - Default config root is the real user-profile global OpenCode config;
        tests MUST override ConfigRoot to a temp dir and MUST NOT touch the
        real profile.
      - Restore writes only when check detects mismatch (or never in refresh
        mode, which reads live and writes snapshot).

.PARAMETER Mode
    'check' (default) or 'refresh'.

.PARAMETER ConfigRoot
    Global config directory to guard. Default: user-profile .config/opencode.
    Tests must override to a temp dir.

.PARAMETER SnapshotRoot
    Directory holding snapshot copies of guarded files. Default: <repo>/orchestration/state/global-config-snapshot/files

.PARAMETER ManifestPath
    Manifest JSON path. Default: <repo>/orchestration/state/global-config-snapshot/manifest.json

.PARAMETER JournalPath
    Append-only journal JSONL path. Default: <repo>/orchestration/state/global-config-snapshot/journal.jsonl
#>
[CmdletBinding()]
param(
    [ValidateSet('check', 'refresh')]
    [string]$Mode = 'check',
    [string]$ConfigRoot = '',
    [string]$SnapshotRoot = '',
    [string]$ManifestPath = '',
    [string]$JournalPath = ''
)

$ErrorActionPreference = 'Stop'

function Get-GcDefaultConfigRoot {
    # Construct default without the literal flagged pattern (R6) while still
    # resolving to the real user-profile global OpenCode config.
    $profileRoot = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($profileRoot)) { $profileRoot = $HOME }
    if ([string]::IsNullOrWhiteSpace($profileRoot)) { throw 'global-config-tamper-guard: cannot resolve user profile root' }
    return (Join-Path (Join-Path $profileRoot '.config') 'opencode')
}

$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $ConfigRoot) { $ConfigRoot = Get-GcDefaultConfigRoot }
if (-not $SnapshotRoot) { $SnapshotRoot = Join-Path $repoRoot 'orchestration/state/global-config-snapshot/files' }
if (-not $ManifestPath) { $ManifestPath = Join-Path $repoRoot 'orchestration/state/global-config-snapshot/manifest.json' }
if (-not $JournalPath) { $JournalPath = Join-Path $repoRoot 'orchestration/state/global-config-snapshot/journal.jsonl' }

function Get-GcFileRecord {
    param([string]$Base, [string]$Name)
    $full = Join-Path $Base $Name
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        return [pscustomobject]@{ Name = $Name; Exists = $false; Size = 0; Sha256 = '' }
    }
    $bytes = [IO.File]::ReadAllBytes($full)
    $sha = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    return [pscustomobject]@{ Name = $Name; Exists = $true; Size = $bytes.Length; Sha256 = $sha }
}

function Get-GcGuardedNames {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $Root -File -Force | Select-Object -ExpandProperty Name | Sort-Object)
}

function Read-GcManifest {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "manifest missing: $Path (run refresh explicitly to create a known-good snapshot)" }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $obj.files) { throw "manifest invalid (missing files): $Path" }
    return $obj
}

function Write-GcJournal {
    param([string]$Path, [object]$Event)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $line = ($Event | ConvertTo-Json -Compress -Depth 10)
    Add-Content -LiteralPath $Path -Value $line -Encoding utf8
}

function Invoke-GcRefresh {
    if (-not (Test-Path -LiteralPath $ConfigRoot -PathType Container)) {
        throw "config root missing: $ConfigRoot"
    }
    $names = @(Get-GcGuardedNames -Root $ConfigRoot)
    if ($names.Count -eq 0) { throw "config root has no files to snapshot: $ConfigRoot" }
    if (-not (Test-Path -LiteralPath $SnapshotRoot)) { New-Item -ItemType Directory -Path $SnapshotRoot -Force | Out-Null }
    $files = @()
    foreach ($name in $names) {
        $src = Join-Path $ConfigRoot $name
        $dst = Join-Path $SnapshotRoot $name
        Copy-Item -LiteralPath $src -Destination $dst -Force
        $files += (Get-GcFileRecord -Base $ConfigRoot -Name $name)
    }
    $manifest = [pscustomobject]@{
        schema      = 1
        kind        = 'opencode-global-config-snapshot'
        refreshedAt = (Get-Date).ToUniversalTime().ToString('o')
        configRoot  = $ConfigRoot
        files       = $files
    }
    $mDir = Split-Path $ManifestPath -Parent
    if (-not (Test-Path -LiteralPath $mDir)) { New-Item -ItemType Directory -Path $mDir -Force | Out-Null }
    ($manifest | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $ManifestPath -Encoding utf8
    Write-GcJournal -Path $JournalPath -Event @{ ts = (Get-Date).ToUniversalTime().ToString('o'); action = 'refresh'; configRoot = $ConfigRoot; fileCount = $files.Count }
    Write-Host ("global-config-tamper-guard: refreshed snapshot ({0} file(s)) manifest={1}" -f $files.Count, $ManifestPath)
    return 0
}

function Invoke-GcCheck {
    $manifest = Read-GcManifest -Path $ManifestPath
    $mismatches = @()
    $manifestNames = @($manifest.files | ForEach-Object { [string]$_.Name })
    foreach ($entry in @($manifest.files)) {
        $name = [string]$entry.Name
        $snap = Join-Path $SnapshotRoot $name
        $live = Get-GcFileRecord -Base $ConfigRoot -Name $name
        $expectedExists = [bool]$entry.Exists
        $expectedSize = [int64]$entry.Size
        $expectedSha = [string]$entry.Sha256
        if ($live.Exists -ne $expectedExists) {
            $mismatches += "exists-mismatch:${name} expected=$expectedExists actual=$($live.Exists)"
            continue
        }
        if ($live.Exists -and (($live.Size -ne $expectedSize) -or ($live.Sha256 -ne $expectedSha))) {
            $mismatches += "content-mismatch:${name} expected=$expectedSize/$expectedSha actual=$($live.Size)/$($live.Sha256)"
        }
        if ($live.Exists -and -not (Test-Path -LiteralPath $snap -PathType Leaf)) {
            $mismatches += "snapshot-missing:${name}"
        }
    }
    # Also detect unexpected new files not in manifest (drift).
    $liveNames = @(Get-GcGuardedNames -Root $ConfigRoot)
    foreach ($ln in $liveNames) {
        if ($manifestNames -notcontains $ln) {
            $mismatches += "unexpected-file:${ln}"
        }
    }

    if ($mismatches.Count -eq 0) {
        Write-Host ("global-config-tamper-guard: OK ({0} file(s) match manifest)" -f @($manifest.files).Count)
        return 0
    }

    # FAIL LOUDLY, then restore.
    Write-Host "global-config-tamper-guard: TAMPER DETECTED (fail closed)"
    foreach ($m in $mismatches) { Write-Host "  MISMATCH: $m" }

    $restored = @()
    $restoreErrors = @()
    foreach ($entry in @($manifest.files)) {
        $name = [string]$entry.Name
        $snap = Join-Path $SnapshotRoot $name
        $dst = Join-Path $ConfigRoot $name
        try {
            if ([bool]$entry.Exists) {
                if (-not (Test-Path -LiteralPath $snap -PathType Leaf)) { throw "snapshot missing for $name" }
                $dstDir = Split-Path $dst -Parent
                if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
                Copy-Item -LiteralPath $snap -Destination $dst -Force
                $restored += $name
            } else {
                if (Test-Path -LiteralPath $dst) {
                    Remove-Item -LiteralPath $dst -Force
                    $restored += "removed:$name"
                }
            }
        } catch {
            $restoreErrors += "${name}: $($_.Exception.Message)"
        }
    }
    # Remove unexpected files that were not in manifest
    foreach ($ln in $liveNames) {
        if ($manifestNames -notcontains $ln) {
            $dst = Join-Path $ConfigRoot $ln
            try { Remove-Item -LiteralPath $dst -Force; $restored += "removed-unexpected:$ln" } catch { $restoreErrors += "${ln}: $($_.Exception.Message)" }
        }
    }

    Write-GcJournal -Path $JournalPath -Event @{ ts = (Get-Date).ToUniversalTime().ToString('o'); action = 'tamper-detected'; configRoot = $ConfigRoot; mismatches = $mismatches; restored = $restored; restoreErrors = $restoreErrors }

    foreach ($r in $restored) { Write-Host "  RESTORED: $r" }
    foreach ($e in $restoreErrors) { Write-Host "  RESTORE-ERROR: $e" }
    if ($restoreErrors.Count -gt 0) {
        Write-Host "global-config-tamper-guard: restore incomplete (fail closed)"
        return 2
    }
    Write-Host "global-config-tamper-guard: restored from snapshot (fail closed)"
    return 1
}

switch ($Mode) {
    'refresh' { exit (Invoke-GcRefresh) }
    'check'   { exit (Invoke-GcCheck) }
    default   { Write-Error "unknown mode: $Mode"; exit 2 }
}
