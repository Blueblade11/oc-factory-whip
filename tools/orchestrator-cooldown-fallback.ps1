#Requires -Version 7.0
<#
.SYNOPSIS
    Cooldown-aware orchestrator fallback for the */5 cron (T499 / #642).

.DESCRIPTION
    Unlike tools/orchestrator-fallback.ps1 (fixed primary/fallback reachability
    probe), this script consults tools/worker-model-select.ps1 -Depth 1 to pick
    a free model that is NOT off cooldown, and updates ONLY
    agents.orchestrator.model in opencode.json when the current orchestrator
    model is on cooldown, rate-limited, or unavailable.

    Safety:
      - backup-first + atomic temp+move + read-back JSON validation;
      - never blanks opencode.json, never edits top-level model or other agents;
      - savant/subq models excluded (worker-model-select policy);
      - -ProbeOnly reports without writing; -Quiet suppresses progress;
      - fails closed on malformed config or selector errors (no write).

.PARAMETER SelectorPath / ConfigPath / Depth / ModelOverride
    Overrides for hermetic testing.
#>
[CmdletBinding()]
param(
    [switch]$ProbeOnly,
    [switch]$Quiet,
    [switch]$Force,
    [int]$Depth = 1,
    [string]$ConfigPath = '',
    [string]$SelectorPath = '',
    [string]$ModelOverride = '',
    [string]$OvernightStatePath = ''
)
$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json' }
if (-not $SelectorPath) { $SelectorPath = Join-Path $PSScriptRoot 'worker-model-select.ps1' }
if (-not $OvernightStatePath) { $OvernightStatePath = Join-Path $env:USERPROFILE '.local\state\opencode\overnight-oscar.json' }
function Write-Msg { param([string]$M) if (-not $Quiet) { Write-Output $M } }

# Overnight lock: never override the owner's active qwen3.5 takeover.
if (-not $Force -and (Test-Path -LiteralPath $OvernightStatePath)) {
    try {
        $overnight = Get-Content -LiteralPath $OvernightStatePath -Raw | ConvertFrom-Json
        if ($null -ne $overnight -and $overnight.active -eq $true) {
            Write-Msg "[orchestrator-cooldown-fallback] NO_CHANGE overnight qwen3.5 takeover active (target='$($overnight.target_model)'); pass -Force to override"
            exit 0
        }
    } catch {
        throw "malformed overnight state '$OvernightStatePath'; refusing to guess"
    }
}

$raw = Get-Content -LiteralPath $ConfigPath -Raw
if ([string]::IsNullOrWhiteSpace($raw)) { throw "empty config: $ConfigPath" }
$cfg = $raw | ConvertFrom-Json
if (-not ($cfg.agents -and $cfg.agents.orchestrator -and $cfg.agents.orchestrator.PSObject.Properties.Name -contains 'model')) {
    throw "missing agents.orchestrator.model in $ConfigPath"
}
$current = [string]$cfg.agents.orchestrator.model

# Ask the free-first selector for the current non-cooldown model.
$sel = $null
if ($ModelOverride) { $sel = [ordered]@{ selected_model = $ModelOverride } }
else {
    if (-not (Test-Path -LiteralPath $SelectorPath)) { throw "selector not found: $SelectorPath" }
    $selText = & $SelectorPath -Depth $Depth 2>&1 | Out-String
    try { $sel = ($selText | ConvertFrom-Json) } catch { throw "selector returned non-JSON: $($selText.Substring(0,[Math]::Min(200,$selText.Length)))" }
}
$target = [string]$sel.selected_model
if ([string]::IsNullOrWhiteSpace($target)) { throw 'selector returned no selected_model; refusing to guess' }
if ($target -match '(?i)savant|subq') { throw "selected model '$target' is in the deprecated savant/subq family; refusing" }

# Determine whether current model is on cooldown / rate-limited by checking selector reasons.
$cooldownHit = $false
if ($sel.PSObject.Properties.Name -contains 'reasons') {
    foreach ($r in @($sel.reasons)) {
        if ([string]$r -match '(?i)cooling off|rate limited|rate_limit|429|cooldown') { $cooldownHit = $true }
    }
}
$currentOnCooldown = ($current -ne $target) -and ($cooldownHit -or (-not $Force -and $false))
# If the current orchestrator model is explicitly named in a cooldown reason, swap.
foreach ($r in @($sel.reasons)) {
    if ([string]$r -match '(?i)cooling off|rate limited|cooldown' -and [string]$r -match [regex]::Escape($current)) { $currentOnCooldown = $true }
}
if ($current -ne $target -and -not $currentOnCooldown -and -not $Force) {
    Write-Msg "[orchestrator-cooldown-fallback] NO_CHANGE current='$current' target='$target' (no cooldown evidence)"
    exit 0
}
if ($current -eq $target) {
    Write-Msg "[orchestrator-cooldown-fallback] NO_CHANGE current='$current' already non-cooldown"
    exit 0
}
Write-Msg "[orchestrator-cooldown-fallback] SWAP current='$current' -> target='$target' (non-cooldown free model)"
if ($ProbeOnly) { exit 4 }

# Backup-first atomic single-field edit via ConvertTo-Json (config is JSON; structural guard afterwards).
$backupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\orchestrator-cooldown-fallback'
if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
Copy-Item -LiteralPath $ConfigPath -Destination (Join-Path $backupDir "opencode.json.$stamp.bak") -Force
$cfg.agents.orchestrator.model = $target
$newJson = $cfg | ConvertTo-Json -Depth 40
$null = $newJson | ConvertFrom-Json
$temp = "$ConfigPath.tmp.$PID"
try {
    [System.IO.File]::WriteAllText($temp, $newJson + "`n", (New-Object System.Text.UTF8Encoding($false)))
    $check = Get-Content -LiteralPath $temp -Raw | ConvertFrom-Json
    if ($check.model -ne $cfg.model -or $check.agents.orchestrator.model -ne $target) { throw 'post-edit structural guard failed' }
    Move-Item -LiteralPath $temp -Destination $ConfigPath -Force
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
}
Write-Msg "[orchestrator-cooldown-fallback] APPLIED agents.orchestrator.model='$target'"
exit 2
