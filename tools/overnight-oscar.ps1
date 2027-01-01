#Requires -Version 7.0
<#
.SYNOPSIS
    Switch Oscar (orchestrator) to a lightweight local qwen3.5 model for
    unattended overnight runs without heavy reasoning (T499 / #642).

.DESCRIPTION
    -Enable   : health-check llama-swap (/v1/models on 127.0.0.1:8090), back up
                opencode.json, atomically set top-level model and
                agents.orchestrator.model to the chosen qwen3.5 variant, and
                record the previous values in a local restore state file.
    -Restore  : restore the exact previous top-level/orchestrator models.
    -Status   : report current mode, target model, and restore state.

    SAFETY: backup-first + atomic temp+move + read-back JSON validation; never
    blanks opencode.json. Fails closed when llama-swap is unreachable or the
    config/state file is malformed. No Basalt-Ada process changes, no G7 edits.

.PARAMETER Model
    Target model id under the llama-local provider. Defaults to
    'llama-local/qwen3.5-9b'; 'llama-local/qwen3.5-4b' is the lighter option.

.PARAMETER EnableTurbo
    Also enable tools/dispatch-turbo.ps1 -Enable for high-throughput dispatch.

.PARAMETER ConfigPath / StatePath / HealthUrl / TurboScriptPath
    Overrides for hermetic testing; no live config is touched by tests.
#>
[CmdletBinding()]
param(
    [switch]$Enable,
    [switch]$Restore,
    [switch]$Status,
    [string]$Model = 'llama-local/qwen3.5-9b',
    [switch]$EnableTurbo,
    [string]$ConfigPath = '',
    [string]$StatePath = '',
    [string]$HealthUrl = 'http://127.0.0.1:8090/v1/models',
    [string]$TurboScriptPath = '',
    [string]$CooldownRegistryPath = '',
    [switch]$SkipHealthCheck
)
$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json' }
if (-not $StatePath) { $StatePath = Join-Path $env:USERPROFILE '.local\state\opencode\overnight-oscar.json' }
if (-not $TurboScriptPath) { $TurboScriptPath = Join-Path $PSScriptRoot 'dispatch-turbo.ps1' }

# --- cooldown gate (T1147 / #1274) ------------------------------------------
# Dot-source the shared cooldown helper; a missing helper fails closed on the
# -Enable write path (the writer cannot prove its target is cooldown-safe).
$script:CooldownGateLoadError = ''
try {
    $cooldownHelperPath = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\model-pin-cooldown.ps1'
    if (-not (Test-Path -LiteralPath $cooldownHelperPath -PathType Leaf)) { throw "cooldown helper not found: $cooldownHelperPath" }
    . $cooldownHelperPath
}
catch { $script:CooldownGateLoadError = $_.Exception.Message }

function Read-JsonStrict {
    param([string]$Path)
    $raw = Get-Content -LiteralPath $Path -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "empty JSON file: $Path" }
    return ($raw | ConvertFrom-Json)
}

function Write-JsonAtomic {
    param([string]$Path, [string]$JsonText)
    $null = $JsonText | ConvertFrom-Json
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $temp = "$Path.tmp.$PID"
    try {
        [System.IO.File]::WriteAllText($temp, $JsonText + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $null = Get-Content -LiteralPath $temp -Raw | ConvertFrom-Json
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

function Test-Health {
    param([string]$Url)
    if ($SkipHealthCheck) { return $true }
    try {
        $r = Invoke-RestMethod -Uri $Url -TimeoutSec 10
        return ($null -ne $r -and $null -ne $r.data)
    } catch { return $false }
}

$modeCount = @($Enable, $Restore, $Status | Where-Object { $_ }).Count
if ($modeCount -ne 1) { throw 'Specify exactly one of -Enable, -Restore, -Status' }

$cfg = Read-JsonStrict -Path $ConfigPath
$state = $null
if (Test-Path -LiteralPath $StatePath) { $state = Read-JsonStrict -Path $StatePath }

if ($Status) {
    $active = ($null -ne $state -and $state.active -eq $true)
    $label = if ($active) { 'OVERNIGHT' } else { 'DAYTIME' }
    Write-Output "[overnight-oscar] mode=$label model=$($cfg.model) orchestrator=$($cfg.agents.orchestrator.model) target='$($state.target_model)' saved_top='$($state.previous_model)' saved_orch='$($state.previous_orchestrator_model)'"
    exit 0
}

if ($Enable) {
    if ($null -ne $state -and $state.active -eq $true) {
        Write-Output "[overnight-oscar] already active target='$($state.target_model)'; no change"
        exit 0
    }
    if (-not (Test-Health -Url $HealthUrl)) {
        throw "llama-swap health check failed ($HealthUrl); refusing to switch Oscar to '$Model' (fail closed)"
    }
    # Validate target exists in provider catalog (provider/model syntax).
    if ($Model -notmatch '^([^/]+)/(.+)$') { throw "Model must be 'provider/model', got '$Model'" }
    $prov = $Matches[1]; $modelId = $Matches[2]
    $providersRoot = if ($cfg.providers) { $cfg.providers } elseif ($cfg.provider) { $cfg.provider } else { $null }
    $providerBlock = if ($providersRoot) { $providersRoot.$prov } else { $null }
    $modelsBlock = if ($providerBlock -and $providerBlock.models) { $providerBlock.models } else { $null }
    $declared = $false
    if ($modelsBlock) {
        $prop = $modelsBlock.PSObject.Properties[$modelId]
        $declared = ($null -ne $prop)
    }
    if (-not $declared) {
        throw "target model '$Model' is not declared in opencode.json provider catalog; refusing switch"
    }
    # Cooldown gate (T1147 / #1274): never switch Oscar onto a cooling/exhausted
    # model. Skip = warn + exit 0 (deliberate no-op; config and state untouched).
    if ($script:CooldownGateLoadError) { throw "cooldown gate unavailable: $($script:CooldownGateLoadError)" }
    $enableGate = Invoke-PinCooldownGate -Model $Model -RegistryPath $CooldownRegistryPath -ToolName 'overnight-oscar'
    if ($enableGate.Action -eq 'refuse') { throw $enableGate.Message }
    if ($enableGate.Action -eq 'skip') {
        Write-Warning "[overnight-oscar] WARN: $($enableGate.Message)"
        exit 0
    }
    # Backup-first before any mutation.
    $backupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\overnight-oscar'
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
    $stamp = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('yyyyMMdd-HHmmss')   # T1158: tz-immune UTC
    $backupPath = Join-Path $backupDir "opencode.json.$stamp.bak"
    Copy-Item -LiteralPath $ConfigPath -Destination $backupPath -Force

    $prevTop = [string]$cfg.model
    $prevOrch = [string]$cfg.agents.orchestrator.model
    $cfg.model = $Model
    $cfg.agents.orchestrator.model = $Model
    Write-JsonAtomic -Path $ConfigPath -JsonText ($cfg | ConvertTo-Json -Depth 40)
    $st = [ordered]@{
        active                          = $true
        target_model                    = $Model
        previous_model                  = $prevTop
        previous_orchestrator_model     = $prevOrch
        enabled_at                      = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')
        backup_path                     = $backupPath
    }
    Write-JsonAtomic -Path $StatePath -JsonText ($st | ConvertTo-Json -Depth 6)
    if ($EnableTurbo -and (Test-Path -LiteralPath $TurboScriptPath)) {
        & $TurboScriptPath -Enable -Reason 'overnight qwen3.5 Oscar takeover'
    }
    Write-Warning "[overnight-oscar] ENABLED: Oscar now uses '$Model' (low-reasoning overnight takeover). Restore with -Restore."
    Write-Output "[overnight-oscar] enabled target='$Model' previous_top='$prevTop' previous_orch='$prevOrch' backup='$backupPath'"
    exit 0
}

if ($Restore) {
    if ($null -eq $state -or $state.active -ne $true) {
        Write-Output '[overnight-oscar] not active; no change'
        exit 0
    }
    # Restore returns the PRE-takeover pins, so it proceeds even when those
    # models are cooling (T1147/#1274 exemption): skipping it would strand the
    # config in overnight mode. The dispatch-time pin guard fail-closes on
    # cooled pins, so the 429-loop cannot recur via a restore; warn loudly.
    if (-not $script:CooldownGateLoadError) {
        foreach ($restoreModel in @([string]$state.previous_model, [string]$state.previous_orchestrator_model)) {
            if ([string]::IsNullOrWhiteSpace($restoreModel)) { continue }
            $restoreGate = Invoke-PinCooldownGate -Model $restoreModel -RegistryPath $CooldownRegistryPath -ToolName 'overnight-oscar'
            if ($restoreGate.Action -eq 'skip') {
                Write-Warning "[overnight-oscar] WARN: restore target is cooling/exhausted - restoring anyway to leave the pre-takeover state; the dispatch pin guard blocks cooled pins: $($restoreGate.Message)"
            }
        }
    }
    $cfg.model = [string]$state.previous_model
    $cfg.agents.orchestrator.model = [string]$state.previous_orchestrator_model
    Write-JsonAtomic -Path $ConfigPath -JsonText ($cfg | ConvertTo-Json -Depth 40)
    $st = [ordered]@{ active = $false; target_model = $null; previous_model = $state.previous_model; previous_orchestrator_model = $state.previous_orchestrator_model; restored_at = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o') }
    Write-JsonAtomic -Path $StatePath -JsonText ($st | ConvertTo-Json -Depth 6)
    if (Test-Path -LiteralPath $TurboScriptPath) { & $TurboScriptPath -Disable | Out-Null }
    Write-Output "[overnight-oscar] RESTORED top='$($cfg.model)' orchestrator='$($cfg.agents.orchestrator.model)'"
    exit 0
}
