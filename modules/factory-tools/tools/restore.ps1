# restore.ps1  -  restore an opencode state archive (created by tools/backup.ps1) into a target dir.
#
# Behaviour:
#   * Pre-backup: the CURRENT target state is zipped to %TEMP% before anything changes
#     (path is printed; delete it once you trust the restore).
#   * Idempotent: files already present with an identical SHA256 are skipped untouched.
#   * Differing files are overwritten ONLY with -Force; otherwise they are reported as
#     conflicts and left alone.
#   * Secret-pattern files inside the archive (service.json, *api-key*, *.pem, *.key,
#     *.pfx, *.p12, id_rsa*, id_ed25519*, *credentials*) are SKIPPED unless -Force.
#     Backup zips exclude secrets by default, so this is a belt-and-braces rule.
#   * manifest.json is informational; it is not restored as a live file.
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7. No hardcoded current-PC paths.

[CmdletBinding()]
param(
    # Path to the backup zip (opencode-state-*.zip).
    [Parameter(Mandatory = $true)]
    [string]$Archive,

    # Target directory to restore into (defaults to ~/.config/opencode).
    [string]$Target = (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode'),

    # Overwrite differing files and allow secret-pattern files from the archive.
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

function Write-Info  { param([string]$m) Write-Host "[restore] $m" }
function Write-Warn2 { param([string]$m) Write-Host "[restore][WARN] $m" -ForegroundColor Yellow }
function Write-Fail  { param([string]$m) Write-Host "[restore][FAIL] $m" -ForegroundColor Red }

function Test-SecretFile {
    # True when the file NAME matches a secret pattern (mirrors backup.ps1 / .gitignore).
    param([string]$Name)
    $n = $Name.ToLowerInvariant()
    if ($n -eq 'service.json') { return $true }
    if ($n -like '*api-key*' -or $n -like '*apikey*') { return $true }
    foreach ($ext in @('.pem', '.key', '.pfx', '.p12')) { if ($n.EndsWith($ext)) { return $true } }
    if ($n -like '*id_rsa*' -or $n -like '*id_ed25519*' -or $n -like '*credential*') { return $true }
    return $false
}

if (-not (Test-Path -LiteralPath $Archive)) {
    Write-Fail "archive not found: $Archive"
    exit 1
}

# --- 1. Pre-backup of the current target state ------------------------------------

if (Test-Path -LiteralPath $Target) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $preZip = Join-Path $env:TEMP ("opencode-pre-restore-" + $stamp + ".zip")
    Compress-Archive -Path (Join-Path $Target '*') -DestinationPath $preZip -CompressionLevel Optimal -Force
    Write-Info "pre-restore backup of current target written: $preZip"
}
else {
    Write-Info "target does not exist yet ($Target)  -  nothing to pre-backup."
}

# --- 2. Extract archive to a scratch dir -------------------------------------------

$scratch = Join-Path $env:TEMP ("opencode-restore-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null
Expand-Archive -LiteralPath $Archive -DestinationPath $scratch -Force

$scratchFull = [System.IO.Path]::GetFullPath($scratch)
$restored = 0; $skippedIdentical = 0; $skippedConflict = 0; $skippedSecret = 0

Get-ChildItem -LiteralPath $scratch -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($scratchFull.Length).TrimStart('\', '/')
    if ($rel -ieq 'manifest.json') { return }  # informational only

    if ((Test-SecretFile -Name (Split-Path -Leaf $rel)) -and -not $Force) {
        Write-Warn2 "skipped secret-pattern file from archive (use -Force to allow): $rel"
        $skippedSecret++
        return
    }

    $dest = Join-Path $Target $rel
    if (Test-Path -LiteralPath $dest) {
        if ((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash -eq
            (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash) {
            $skippedIdentical++
            return
        }
        if (-not $Force) {
            Write-Warn2 "conflict (differs, left untouched  -  re-run with -Force): $rel"
            $skippedConflict++
            return
        }
        $parent = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
        $restored++
        return
    }
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
    $restored++
}

Remove-Item -LiteralPath $scratch -Recurse -Force

# --- 3. Report ----------------------------------------------------------------------

Write-Info ("restored: {0}, skipped identical: {1}, conflicts: {2}, secrets skipped: {3}" -f `
    $restored, $skippedIdentical, $skippedConflict, $skippedSecret)
if ($skippedConflict -gt 0) {
    Write-Warn2 "$skippedConflict file(s) differed and were NOT overwritten  -  re-run with -Force after review."
    exit 1
}
Write-Info 'restore complete.'
exit 0
