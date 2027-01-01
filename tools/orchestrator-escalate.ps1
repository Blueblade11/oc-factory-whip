#Requires -Version 7.0
<#
.SYNOPSIS
    Stuck-detection escalation from lightweight qwen3.5 Oscar to a
    higher-reasoning free remote model (T499 / #642).

.DESCRIPTION
    -RecordFailure : increment a local consecutive-failure counter (with TTL
                     reset after -WindowMinutes). When >= -Threshold, auto-
                     escalate agents.orchestrator.model to -EscalateModel
                     (default commandcode/deepseek/deepseek-v4.1-flash) with backup-first atomic
                     edit, saving the previous model in an escalation state
                     file. Does NOT touch top-level model or any other agent.
    -Escalate      : escalate immediately (e.g. owner says "it's stuck").
    -Restore       : return agents.orchestrator.model to the saved model and
                     clear the failure counter.
    -Status        : report failure counter and escalation state.

    Fails closed on malformed config/state; never blanks opencode.json.
    Respects savant/subq exclusion when choosing an escalation model.
#>
[CmdletBinding()]
param(
    [switch]$RecordFailure,
    [switch]$Escalate,
    [switch]$Restore,
    [switch]$Status,
    [switch]$Quiet,
    [int]$Threshold = 3,
    [int]$WindowMinutes = 30,
    [string]$EscalateModel = 'commandcode/deepseek/deepseek-v4.1-flash',
    [string]$ConfigPath = '',
    [string]$StatePath = '',
    [string]$CooldownRegistryPath = ''
)
$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json' }
if (-not $StatePath) { $StatePath = Join-Path $env:USERPROFILE '.local\state\opencode\orchestrator-escalation.json' }

# --- cooldown gate (T1147 / #1274) ------------------------------------------
# Dot-source the shared cooldown helper; a missing helper fails closed on the
# escalation write paths (the writer cannot prove its target is cooldown-safe).
$script:CooldownGateLoadError = ''
try {
    $cooldownHelperPath = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\model-pin-cooldown.ps1'
    if (-not (Test-Path -LiteralPath $cooldownHelperPath -PathType Leaf)) { throw "cooldown helper not found: $cooldownHelperPath" }
    . $cooldownHelperPath
}
catch { $script:CooldownGateLoadError = $_.Exception.Message }
function Say { param([string]$M) if (-not $Quiet) { Write-Output $M } }

$modeCount = @($RecordFailure, $Escalate, $Restore, $Status | Where-Object { $_ }).Count
if ($modeCount -ne 1) { throw 'Specify exactly one of -RecordFailure, -Escalate, -Restore, -Status' }
if ($EscalateModel -match '(?i)savant|subq') { throw "escalation model '$EscalateModel' is deprecated savant/subq; refusing" }

function Read-JsonSafe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [ordered]@{ failures = 0; first_failure_at = $null; escalated = $false; saved_model = $null; escalated_at = $null } }
    $raw = Get-Content -LiteralPath $Path -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "empty state file: $Path" }
    return ($raw | ConvertFrom-Json)
}
function Write-JsonAtomic {
    param([string]$Path, $Obj)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $txt = ($Obj | ConvertTo-Json -Depth 10)
    $null = $txt | ConvertFrom-Json
    $tmp = "$Path.tmp.$PID"
    try {
        [System.IO.File]::WriteAllText($tmp, $txt + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $null = Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}
function Set-OrchestratorModel {
    param([string]$Path, [string]$Model)
    $raw = Get-Content -LiteralPath $Path -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "empty config: $Path" }
    $cfg = $raw | ConvertFrom-Json
    if (-not ($cfg.agents -and $cfg.agents.orchestrator -and $cfg.agents.orchestrator.PSObject.Properties.Name -contains 'model')) {
        throw "missing agents.orchestrator.model in $Path"
    }
    $prev = [string]$cfg.agents.orchestrator.model
    $backupDir = Join-Path (Split-Path -Parent $Path) 'backups\orchestrator-escalate'
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $Path -Destination (Join-Path $backupDir "opencode.json.$stamp.bak") -Force
    $cfg.agents.orchestrator.model = $Model
    $txt = $cfg | ConvertTo-Json -Depth 40
    $null = $txt | ConvertFrom-Json
    $tmp = "$Path.tmp.$PID"
    try {
        [System.IO.File]::WriteAllText($tmp, $txt + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $check = Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json
        if ($check.model -ne $cfg.model -or $check.agents.orchestrator.model -ne $Model) { throw 'post-edit structural guard failed' }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    return $prev
}

$st = Read-JsonSafe -Path $StatePath
$rawCfg = Get-Content -LiteralPath $ConfigPath -Raw
if ([string]::IsNullOrWhiteSpace($rawCfg)) { throw "empty config: $ConfigPath" }
$cfg = $rawCfg | ConvertFrom-Json
$current = [string]$cfg.agents.orchestrator.model

if ($Status) {
    Say "[orchestrator-escalate] current='$current' failures=$($st.failures) escalated=$($st.escalated) saved_model='$($st.saved_model)' threshold=$Threshold"
    exit 0
}

if ($RecordFailure) {
    $now = Get-Date
    $first = if ($st.first_failure_at) { [datetime]::Parse([string]$st.first_failure_at, [System.Globalization.CultureInfo]::InvariantCulture) } else { $now }
    if (($now - $first).TotalMinutes -gt $WindowMinutes) { $st.failures = 0; $first = $now }
    $st.failures = [int]$st.failures + 1
    $st.first_failure_at = $first.ToUniversalTime().ToString('o')
    if ($st.failures -ge $Threshold -and -not $st.escalated) {
        # Cooldown gate (T1147 / #1274): never escalate onto a cooling/exhausted
        # model. Skip = record the failure count, warn, exit 0 (cron-safe no-op).
        if ($script:CooldownGateLoadError) { throw "cooldown gate unavailable: $($script:CooldownGateLoadError)" }
        $escalateGate = Invoke-PinCooldownGate -Model $EscalateModel -RegistryPath $CooldownRegistryPath -ToolName 'orchestrator-escalate'
        if ($escalateGate.Action -eq 'refuse') { throw $escalateGate.Message }
        if ($escalateGate.Action -eq 'skip') {
            Write-Warning "[orchestrator-escalate] WARN: $($escalateGate.Message)"
            Write-JsonAtomic -Path $StatePath -Obj $st
            exit 0
        }
        $prev = Set-OrchestratorModel -Path $ConfigPath -Model $EscalateModel
        $st.escalated = $true
        $st.saved_model = $prev
        $st.escalated_at = $now.ToUniversalTime().ToString('o')
        Write-JsonAtomic -Path $StatePath -Obj $st
        Write-Warning "[orchestrator-escalate] STUCK THRESHOLD reached ($($st.failures)/$Threshold): escalated '$prev' -> '$EscalateModel' (restore with -Restore)"
        Say "[orchestrator-escalate] ESCALATED current='$EscalateModel' saved='$prev'"
        exit 2
    }
    Write-JsonAtomic -Path $StatePath -Obj $st
    Say "[orchestrator-escalate] recorded failure $($st.failures)/$Threshold (current='$current')"
    exit 0
}

if ($Escalate) {
    if ($st.escalated) { Say "[orchestrator-escalate] already escalated to '$current'; saved='$($st.saved_model)'"; exit 0 }
    # Cooldown gate (T1147 / #1274): refuse to escalate onto a cooling/exhausted
    # model; skip = warn + exit 0 (deliberate no-op, state untouched).
    if ($script:CooldownGateLoadError) { throw "cooldown gate unavailable: $($script:CooldownGateLoadError)" }
    $escalateGate = Invoke-PinCooldownGate -Model $EscalateModel -RegistryPath $CooldownRegistryPath -ToolName 'orchestrator-escalate'
    if ($escalateGate.Action -eq 'refuse') { throw $escalateGate.Message }
    if ($escalateGate.Action -eq 'skip') {
        Write-Warning "[orchestrator-escalate] WARN: $($escalateGate.Message)"
        exit 0
    }
    $prev = Set-OrchestratorModel -Path $ConfigPath -Model $EscalateModel
    $st.escalated = $true
    $st.saved_model = $prev
    $st.escalated_at = (Get-Date).ToUniversalTime().ToString('o')
    $st.failures = 0
    Write-JsonAtomic -Path $StatePath -Obj $st
    Write-Warning "[orchestrator-escalate] ESCALATED '$prev' -> '$EscalateModel'"
    exit 2
}

if ($Restore) {
    if (-not $st.escalated -or -not $st.saved_model) { Say '[orchestrator-escalate] not escalated; no change'; exit 0 }
    # Restore returns the PRE-escalation pin, so it proceeds even when that
    # model is cooling (T1147/#1274 exemption): skipping it would strand the
    # config in the escalated state. The dispatch-time pin guard fail-closes on
    # cooled pins, so the 429-loop cannot recur via a restore; warn loudly.
    if (-not $script:CooldownGateLoadError) {
        $restoreGate = Invoke-PinCooldownGate -Model ([string]$st.saved_model) -RegistryPath $CooldownRegistryPath -ToolName 'orchestrator-escalate'
        if ($restoreGate.Action -eq 'skip') {
            Write-Warning "[orchestrator-escalate] WARN: restore target is cooling/exhausted - restoring anyway to leave the pre-escalation state; the dispatch pin guard blocks cooled pins: $($restoreGate.Message)"
        }
    }
    $null = Set-OrchestratorModel -Path $ConfigPath -Model ([string]$st.saved_model)
    $target = [string]$st.saved_model
    $st.escalated = $false
    $st.saved_model = $null
    $st.failures = 0
    $st.first_failure_at = $null
    Write-JsonAtomic -Path $StatePath -Obj $st
    Say "[orchestrator-escalate] RESTORED current='$target'"
    exit 0
}
