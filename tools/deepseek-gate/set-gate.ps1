<#
.SYNOPSIS
Point OpenCode's deepseek provider at the local DeepSeek price-gate proxy.

.DESCRIPTION
-manages providers.deepseek.settings.baseURL in an OpenCode config file:

  Enable   -> ensure providers.deepseek.settings.baseURL = http://127.0.0.1:8791/v1
              (creates the providers.deepseek / settings objects if absent;
              every other existing key is preserved untouched)
  Disable  -> remove providers.deepseek.settings.baseURL; if the resulting
              providers.deepseek object is empty, remove the object (same for
              an emptied settings object)
  Status   -> report the current baseURL and whether the proxy port answers
              /_gate/health (read-only)

Fail-closed: an unparseable or missing target file is REFUSED (exit 1, no
mutation, no backup). Before any mutation a timestamped backup
<configname>.pre-deepseek-gate-<yyyyMMdd-HHmmss>.bak is written next to the
target. The post-edit JSON is re-validated before it is written. Enable and
Disable are idempotent (a no-op run makes no change and creates no backup).

NOTES
- The file is rewritten via ConvertTo-Json, so JSONC comments would be lost.
  The live $env:USERPROFILE\.config\opencode\opencode.json is plain JSON.
- UTF-8 without BOM is written (OpenCode/JSON parsers tolerate BOM poorly).
- Works on Windows PowerShell 5.1 and pwsh 7.

.EXAMPLE
.\set-gate.ps1 -Action Enable -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json
.EXAMPLE
.\set-gate.ps1 -Action Status -ConfigPath .\opencode.json
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Enable', 'Disable', 'Status')]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'

$GateBaseURL = 'http://127.0.0.1:8791/v1'
$HealthUrl = 'http://127.0.0.1:8791/_gate/health'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("deepseek-price-gate set-gate: $Message")
    exit 1
}

function Get-Prop($Object, [string]$Name) {
    if ($null -ne $Object -and $Object.PSObject -and $Object.PSObject.Properties[$Name]) {
        return $Object.PSObject.Properties[$Name].Value
    }
    return $null
}

function Set-Prop($Object, [string]$Name, $Value) {
    if ($Object.PSObject.Properties[$Name]) {
        $Object.PSObject.Properties[$Name].Value = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Remove-Prop($Object, [string]$Name) {
    if ($Object.PSObject -and $Object.PSObject.Properties[$Name]) {
        $Object.PSObject.Properties.Remove($Name)
    }
}

function Test-EmptyObject($Object) {
    return ($null -ne $Object) -and (@($Object.PSObject.Properties).Count -eq 0)
}

# --- load + strict parse ----------------------------------------------------

$resolved = $null
try {
    $resolved = (Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).Path
}
catch {
    Fail "config file not found: $ConfigPath"
}

$raw = $null
try {
    $raw = [System.IO.File]::ReadAllText($resolved)
}
catch {
    Fail "cannot read $resolved : $($_.Exception.Message)"
}

$cfg = $null
try {
    $cfg = $raw | ConvertFrom-Json
}
catch {
    Fail "refusing: $resolved is not valid JSON ($($_.Exception.Message)); file left untouched"
}
if ($null -eq $cfg -or $cfg -is [array] -or $cfg -isnot [pscustomobject]) {
    Fail "refusing: $resolved must parse to a JSON object; file left untouched"
}

$providers = Get-Prop $cfg 'providers'
$deepseek = Get-Prop $providers 'deepseek'
$settings = Get-Prop $deepseek 'settings'
$currentBaseURL = Get-Prop $settings 'baseURL'

# --- actions -----------------------------------------------------------------

if ($Action -eq 'Status') {
    $baseDisplay = if ($currentBaseURL) { [string]$currentBaseURL } else { '(not configured)' }
    $health = 'UNKNOWN'
    try {
        $resp = Invoke-RestMethod -Uri $HealthUrl -TimeoutSec 2 -ErrorAction Stop
        if ($resp.status -eq 'ok') { $health = 'OK' } else { $health = 'UNEXPECTED RESPONSE' }
    }
    catch {
        $health = 'NOT REACHABLE'
    }
    Write-Output 'deepseek-price-gate status'
    Write-Output "config: $resolved"
    Write-Output "baseURL: $baseDisplay"
    Write-Output "health: $health ($HealthUrl)"
    exit 0
}

$alreadyEnabled = ($null -ne $currentBaseURL) -and ([string]$currentBaseURL -eq $GateBaseURL)
$alreadyDisabled = ($null -eq $currentBaseURL)

if ($Action -eq 'Enable' -and $alreadyEnabled) {
    Write-Output "deepseek-price-gate: already enabled (baseURL $GateBaseURL); no change"
    exit 0
}
if ($Action -eq 'Disable' -and $alreadyDisabled) {
    Write-Output 'deepseek-price-gate: providers.deepseek.settings.baseURL not set; no change'
    exit 0
}

$verb = if ($Action -eq 'Enable') {
    "Enable deepseek price gate (set providers.deepseek.settings.baseURL=$GateBaseURL)"
}
else {
    'Disable deepseek price gate (remove providers.deepseek.settings.baseURL)'
}

if ($WhatIfPreference) {
    Write-Output "deepseek-price-gate: would $verb in $resolved (WhatIf -- no change made)"
    exit 0
}
if (-not $PSCmdlet.ShouldProcess($resolved, $verb)) {
    exit 0
}

# --- mutate (backup first, then write, then re-validate) ----------------------

$dir = Split-Path -Parent $resolved
$leaf = Split-Path -Leaf $resolved
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupPath = Join-Path $dir ($leaf + ".pre-deepseek-gate-" + $stamp + ".bak")
try {
    [System.IO.File]::WriteAllBytes($backupPath, [System.IO.File]::ReadAllBytes($resolved))
}
catch {
    Fail "cannot write backup $backupPath : $($_.Exception.Message); file left untouched"
}

if ($Action -eq 'Enable') {
    if ($null -eq $providers) {
        $providers = [pscustomobject]@{}
        Set-Prop $cfg 'providers' $providers
    }
    if ($null -eq $deepseek) {
        $deepseek = [pscustomobject]@{}
        Set-Prop $providers 'deepseek' $deepseek
    }
    if ($null -eq $settings) {
        $settings = [pscustomobject]@{}
        Set-Prop $deepseek 'settings' $settings
    }
    Set-Prop $settings 'baseURL' $GateBaseURL
}
else {
    Remove-Prop $settings 'baseURL'
    if (Test-EmptyObject $settings) {
        Remove-Prop $deepseek 'settings'
        if (Test-EmptyObject $deepseek) {
            Remove-Prop $providers 'deepseek'
        }
    }
}

$json = $cfg | ConvertTo-Json -Depth 100
try {
    $null = $json | ConvertFrom-Json
}
catch {
    Fail "internal error: post-edit JSON failed validation; $resolved left untouched (backup at $backupPath)"
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [System.IO.File]::WriteAllText($resolved, $json, $utf8NoBom)
}
catch {
    Fail "cannot write $resolved : $($_.Exception.Message); backup preserved at $backupPath"
}

if ($Action -eq 'Enable') {
    Write-Output "deepseek-price-gate: enabled baseURL $GateBaseURL in $resolved (backup: $backupPath)"
}
else {
    Write-Output "deepseek-price-gate: disabled (removed providers.deepseek.settings.baseURL; backup: $backupPath)"
}
exit 0