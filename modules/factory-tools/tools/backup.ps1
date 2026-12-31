# backup.ps1  -  zip a timestamped archive of persistent operational state.
#
# Included by default (all under ~/.config/opencode unless noted):
#   opencode.json, agents/, orchestration/README.md,
#   orchestration/state/ (if present), orchestration/harness/selftest-results/ (if present),
#   plus anything passed via -ExtraPaths (e.g. project .harness dirs).
#
# Secrets: EXCLUDED by default  -  service.json, *api-key*/*apikey*, *.pem, *.key,
# *.pfx, *.p12, id_rsa*, id_ed25519*, *credentials* are never copied.
# -IncludeSecrets may include service.json ONLY (prominently warned). API-key files
# and key material are NEVER included. Secrets should travel out-of-band, not in this zip.
#
# The archive contains a manifest.json (file list + SHA256 + sizes) at its root.
# Compatibility: Windows PowerShell 5.1 and PowerShell 7. No hardcoded current-PC paths.

[CmdletBinding()]
param(
    # Directory the timestamped zip is written to (created if missing).
    [Parameter(Mandatory = $true)]
    [string]$Destination,

    # Allow service.json into the backup (prominent warning printed). Never includes
    # api-key files or key material. Secrets should travel out-of-band regardless.
    [switch]$IncludeSecrets,

    # Extra absolute paths (files or directories) to fold into the archive under extras/.
    [string[]]$ExtraPaths = @(),

    # Live opencode config dir (defaults to ~/.config/opencode).
    [string]$LiveDir = (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode')
)

$ErrorActionPreference = 'Stop'

function Write-Info  { param([string]$m) Write-Host "[backup] $m" }
function Write-Warn2 { param([string]$m) Write-Host "[backup][WARN] $m" -ForegroundColor Yellow }

function Test-SecretFile {
    # True when the file NAME matches a secret pattern (mirrors .gitignore secrets section).
    param([string]$Name)
    $n = $Name.ToLowerInvariant()
    if ($n -eq 'service.json') { return $true }
    if ($n -like '*api-key*' -or $n -like '*apikey*') { return $true }
    foreach ($ext in @('.pem', '.key', '.pfx', '.p12')) { if ($n.EndsWith($ext)) { return $true } }
    if ($n -like '*id_rsa*' -or $n -like '*id_ed25519*' -or $n -like '*credential*') { return $true }
    return $false
}

$script:SecretsSkipped = @()

function Copy-TreeFiltered {
    # Recursively copy $SourceTree into $DestTree, skipping secret files.
    param([string]$SourceTree, [string]$DestTree)
    $srcFull = [System.IO.Path]::GetFullPath($SourceTree)
    Get-ChildItem -LiteralPath $SourceTree -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($srcFull.Length).TrimStart('\', '/')
        if (Test-SecretFile -Name $_.Name) {
            $script:SecretsSkipped += $rel
            return
        }
        $dest = Join-Path $DestTree $rel
        $parent = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
    }
}

function Copy-OneFiltered {
    # Copy a single file, skipping it when absent or when its name looks secret.
    param([string]$Source, [string]$Dest)
    if (-not (Test-Path -LiteralPath $Source)) { return }
    if (Test-SecretFile -Name (Split-Path -Leaf $Source)) {
        $script:SecretsSkipped += (Split-Path -Leaf $Source)
        return
    }
    $parent = Split-Path -Parent $Dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Copy-Item -LiteralPath $Source -Destination $Dest -Force
}

# --- Stage files -----------------------------------------------------------------

if (-not (Test-Path -LiteralPath $LiveDir)) {
    Write-Host "[backup][FAIL] live dir not found: $LiveDir (nothing to back up)." -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Force -Path $Destination | Out-Null }

if ($IncludeSecrets) {
    Write-Warn2 'SECURITY: -IncludeSecrets is set  -  service.json (if present) WILL be in the archive.'
    Write-Warn2 'Secrets should travel out-of-band (encrypted channel), not inside backup zips.'
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$staging = Join-Path $env:TEMP ("opencode-backup-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $staging | Out-Null

# Core config + agents
Copy-OneFiltered -Source (Join-Path $LiveDir 'opencode.json') -Dest (Join-Path $staging 'opencode.json')
$liveAgents = Join-Path $LiveDir 'agents'
if (Test-Path -LiteralPath $liveAgents) { Copy-TreeFiltered -SourceTree $liveAgents -DestTree (Join-Path $staging 'agents') }

# Orchestration: README always; state/ and selftest-results/ only when present.
Copy-OneFiltered -Source (Join-Path $LiveDir 'orchestration\README.md') -Dest (Join-Path $staging 'orchestration\README.md')
foreach ($opt in @('orchestration\state', 'orchestration\harness\selftest-results')) {
    $p = Join-Path $LiveDir $opt
    if (Test-Path -LiteralPath $p) {
        $leaf = Split-Path -Leaf $p
        $destRel = if ($opt -eq 'orchestration\state') { 'orchestration\state' } else { 'orchestration\harness\selftest-results' }
        Copy-TreeFiltered -SourceTree $p -DestTree (Join-Path $staging $destRel)
    }
}

# Extra paths (e.g. project .harness dirs), folded under extras/<leaf-name>.
foreach ($x in $ExtraPaths) {
    if (-not (Test-Path -LiteralPath $x)) { Write-Warn2 "ExtraPath not found, skipped: $x"; continue }
    $leaf = Split-Path -Leaf ([System.IO.Path]::GetFullPath($x))
    $item = Get-Item -LiteralPath $x
    if ($item.PSIsContainer) { Copy-TreeFiltered -SourceTree $x -DestTree (Join-Path $staging (Join-Path 'extras' $leaf)) }
    else { Copy-OneFiltered -Source $x -Dest (Join-Path $staging (Join-Path 'extras' $leaf)) }
}

# --- Manifest --------------------------------------------------------------------

$files = @()
Get-ChildItem -LiteralPath $staging -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring([System.IO.Path]::GetFullPath($staging).Length).TrimStart('\', '/')
    $files += [pscustomobject]@{
        path   = $rel
        sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        bytes  = $_.Length
    }
}
$manifest = [pscustomobject]@{
    createdUtc     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    source         = $LiveDir
    includeSecrets = [bool]$IncludeSecrets
    secretsSkipped = $script:SecretsSkipped
    fileCount      = $files.Count
    files          = $files
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $staging 'manifest.json') -Encoding UTF8

Write-Info ("manifest ({0} files):" -f $files.Count)
$files | Format-Table -AutoSize path, bytes | Out-String | Write-Host
if ($script:SecretsSkipped.Count -gt 0) {
    Write-Warn2 ('secret-pattern files excluded: ' + ($script:SecretsSkipped -join ', '))
}

# --- Zip --------------------------------------------------------------------------

$zip = Join-Path $Destination ("opencode-state-" + $stamp + ".zip")
Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zip -CompressionLevel Optimal -Force
Remove-Item -LiteralPath $staging -Recurse -Force

Write-Info ("backup written: {0}" -f $zip)
Write-Info ("size: {0:N0} bytes" -f (Get-Item -LiteralPath $zip).Length)
exit 0
