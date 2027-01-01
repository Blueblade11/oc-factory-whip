<#
.SYNOPSIS
    Default-disabled delegation gate for the Z-workstream (Vice + Qwen3.5 worker).

.DESCRIPTION
    Controls whether delegation dispatch (Vice -> Qwen3.5 worker) is permitted.
    State is stored in a JSON file (default:
    <repo>\orchestration\state\z-delegation.json). An absent or missing file
    means DISABLED. A corrupt/invalid file fails closed (treated as disabled
    with an explicit error).

    Actions:
      -Status           Report enabled/disabled + state path (exit 0).
      -Test / -AssertEnabled
                       Exit 0 when enabled; non-zero + refusal message when
                       disabled ("delegation dispatch refused: gate disabled ...").
      -Enable          Enable delegation. Requires -Confirm switch OR a non-empty
                       -Reason (never auto-enables). Records reason + timestamp.
      -Disable         Disable delegation (writes enabled=false).

    Writes are atomic (temp file + rename in the same directory). No Basalt
    interaction.

.PARAMETER StatePath
    Path to the JSON state file. Defaults to orchestration/state/z-delegation.json
    relative to the repository root (parent of this script's folder). Override
    for tests with a temp path.

.PARAMETER Status
    Report current state.

.PARAMETER Test
    Assert enabled; exit 0 if enabled, non-zero if disabled.

.PARAMETER AssertEnabled
    Alias for -Test.

.PARAMETER Enable
    Enable the gate (requires -Confirm or -Reason).

.PARAMETER Disable
    Disable the gate.

.PARAMETER Confirm
    Explicit confirmation switch required (with -Enable) unless -Reason given.

.PARAMETER Reason
    Human-readable reason recorded in the state file; also satisfies the explicit
    confirmation requirement for -Enable.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Status
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Test
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Enable -Reason "owner authorised batch Z004"
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Disable
#>
[CmdletBinding()]
param(
    [string]$StatePath,
    [switch]$Status,
    [switch]$Test,
    [switch]$AssertEnabled,
    [switch]$Enable,
    [switch]$Disable,
    [switch]$Confirm,
    [string]$Reason = ''
)

$ErrorActionPreference = 'Stop'

if (-not $StatePath -or $StatePath.Trim() -eq '') {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
        # module source layout: <repo>/modules/factory-tools/tools -> <repo>
        $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
    }
    $StatePath = Join-Path $repoRoot 'orchestration\state\z-delegation.json'
}

function Read-State {
    param([string]$Path)
    # Returns @{ Enabled = bool; Reason = string; Error = string; Exists = bool }
    $r = @{ Enabled = $false; Reason = ''; Error = ''; Exists = $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $r
    }
    $r.Exists = $true
    $raw = ''
    try { $raw = [System.IO.File]::ReadAllText($Path) } catch { $r.Error = "cannot read state file: $($_.Exception.Message)"; return $r }
    $parsed = $null
    try { $parsed = $raw | ConvertFrom-Json } catch { $r.Error = "corrupt state file (invalid JSON): $($_.Exception.Message)"; return $r }
    if ($null -eq $parsed) { $r.Error = "corrupt state file (empty)"; return $r }
    $ep = $parsed.PSObject.Properties['enabled']
    if ($ep) {
        try { $r.Enabled = [bool]$ep.Value } catch { $r.Error = "corrupt state file (enabled not boolean): $($_.Exception.Message)"; $r.Enabled = $false; return $r }
    } else {
        $r.Error = "corrupt state file (missing 'enabled' field)"
        return $r
    }
    $rp = $parsed.PSObject.Properties['reason']
    if ($rp) { $r.Reason = [string]$rp.Value }
    return $r
}

function Write-State {
    param([string]$Path, [bool]$Enabled, [string]$ReasonText)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $obj = [ordered]@{
        enabled    = $Enabled
        reason     = $ReasonText
        updatedUtc = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')   # T1158: tz-immune UTC
    }
    $json = $obj | ConvertTo-Json -Compress
    $tmp = "$Path.z-delegation-$PID.tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}

# Default action: if none specified, treat as Status.
if (-not ($Status -or $Test -or $AssertEnabled -or $Enable -or $Disable)) {
    $Status = $true
}

if ($Test -or $AssertEnabled) {
    $st = Read-State -Path $StatePath
    if ($st.Error -ne '') {
        Write-Host "delegation dispatch refused: gate disabled (state file corrupt: $($st.Error)) [path=$StatePath]"
        exit 1
    }
    if ($st.Enabled) {
        Write-Host "delegation gate: ENABLED [path=$StatePath]$(if ($st.Reason) { ' reason=' + $st.Reason })"
        exit 0
    }
    Write-Host "delegation dispatch refused: gate disabled [path=$StatePath]"
    exit 1
}

if ($Status) {
    $st = Read-State -Path $StatePath
    if ($st.Error -ne '') {
        Write-Host "delegation gate: DISABLED (state file corrupt: $($st.Error)) [path=$StatePath]"
        exit 0
    }
    if ($st.Enabled) {
        Write-Host "delegation gate: ENABLED [path=$StatePath]$(if ($st.Reason) { ' reason=' + $st.Reason })"
    } else {
        if ($st.Exists) {
            Write-Host "delegation gate: DISABLED [path=$StatePath]"
        } else {
            Write-Host "delegation gate: DISABLED (no state file) [path=$StatePath]"
        }
    }
    exit 0
}

if ($Enable) {
    if (-not $Confirm -and [string]::IsNullOrWhiteSpace($Reason)) {
        Write-Host "refusing to enable: explicit confirmation required (-Confirm switch or -Reason). Gate stays disabled. [path=$StatePath]"
        exit 1
    }
    $r = $Reason
    if ([string]::IsNullOrWhiteSpace($r)) { $r = 'enabled by explicit operator action' }
    try { Write-State -Path $StatePath -Enabled $true -ReasonText $r } catch {
        Write-Host "ERROR: failed to write state: $($_.Exception.Message) [path=$StatePath]"
        exit 1
    }
    Write-Host "delegation gate: ENABLED [path=$StatePath] reason=$r"
    exit 0
}

if ($Disable) {
    $r = $Reason
    if ([string]::IsNullOrWhiteSpace($r)) { $r = 'disabled by explicit operator action' }
    try { Write-State -Path $StatePath -Enabled $false -ReasonText $r } catch {
        Write-Host "ERROR: failed to write state: $($_.Exception.Message) [path=$StatePath]"
        exit 1
    }
    Write-Host "delegation gate: DISABLED [path=$StatePath]"
    exit 0
}