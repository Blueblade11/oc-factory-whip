<#
.SYNOPSIS
    Periodic worker rate-limit check (T843) with the restored T333/#402
    outage-alert stage (running `tools/worker-outage-alert.ps1`).

.DESCRIPTION
    Wrapper for the verified T843 checker `tools/worker-rate-limit-check.ps1`:
    it forwards every rate-limit parameter unchanged, captures the checker's
    JSON summary, then runs `tools/worker-outage-alert.ps1` against that summary
    and emits a single combined JSON object with `worker_outage_alert` as the
    first key followed by all checker fields (the legacy turbo-642 shim output
    contract). Exit codes from either stage are preserved; a terminating error
    is never masked as success.

    Pass -NoOutageAlert for pure T843 checker output. Pass -OutageAlertDryRun
    with explicit temporary -AlertStatePath / -AlertEvidenceDir to rehearse
    trigger/dedupe/clear with zero live GitHub writes and zero live state writes
    (unset checker state paths are redirected into a TEMP directory in dry-run).

    Default live paths (when arguments are omitted) match the T843 automation:
      checker:   orchestration/state/worker-model-cooldown.json
                 orchestration/state/worker-model-rotation.json
                 orchestration/state/worker-model-swaps.json
                 orchestration/state/worker-model-lease.json
      alert:     orchestration/state/worker-outage-alert.json
                 .harness/evidence/worker-outage/
                 orchestration/state/worker-model-health.json
#>
[CmdletBinding()]
param(
    # --- T843 checker arguments (forwarded unchanged) ---
    [string]$CooldownStatePath = $null,
    [int]$CooldownMinutes = 60,
    [int]$LookbackMinutes = 15,
    [int]$TimeoutMinutes = 20,
    [string]$Now = $null,
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string[]]$MarkRateLimited = @(),
    [double]$MarkRetryAfterMs = 0,
    [string]$RegistryDir = $null,
    [string]$RotationStatePath = $null,
    [string]$SelectScript = $null,
    [int]$SwapThresholdMs = 120000,
    [int]$MaxSwapsPerSession = 3,
    [int]$SwapCapWindowMinutes = 120,
    [string]$SwapStatePath = $null,
    [string]$LeaseStatePath = $null,
    [switch]$SkipDetection,
    [switch]$NoSwap,
    [switch]$NoNextSelection,
    [string]$RecordPath = $null,

    # --- T333/#402 outage-alert stage arguments (not forwarded to T843) ---
    [string]$AlertStatePath = $null,
    [string]$AlertEvidenceDir = $null,
    [string]$HealthStatePath = $null,
    [string]$TransportEventsPath = $null,
    [string]$SelectorStatePath = $null,
    [string]$OutageAlertScript = $null,
    [switch]$OutageAlertDryRun,
    [switch]$NoOutageAlert
)

$ErrorActionPreference = 'Stop'

$checkerScript = Join-Path $PSScriptRoot 'worker-rate-limit-check.ps1'
$alertScript = if ($OutageAlertScript) { $OutageAlertScript } else { Join-Path $PSScriptRoot 'worker-outage-alert.ps1' }
if (-not (Test-Path -LiteralPath $checkerScript)) { Write-Error "T843 checker not found: $checkerScript"; exit 2 }

$alertKeys = @(
    'AlertStatePath', 'AlertEvidenceDir', 'HealthStatePath',
    'TransportEventsPath', 'SelectorStatePath', 'OutageAlertScript',
    'OutageAlertDryRun', 'NoOutageAlert'
)

try {
    if ($OutageAlertDryRun -and -not $NoOutageAlert) {
        if (-not $AlertStatePath -or -not $AlertEvidenceDir) {
            throw 'OutageAlertDryRun requires explicit -AlertStatePath and -AlertEvidenceDir temporary paths'
        }
        # Keep dry-run completely off live state: any checker state path not
        # explicitly supplied is redirected into a TEMP scratch directory.
        $dryScratch = Join-Path $env:TEMP ("wrlo-dryrun-$PID")
        New-Item -ItemType Directory -Force -Path $dryScratch | Out-Null
        if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $dryScratch 'worker-model-cooldown.json' }
        if (-not $RotationStatePath) { $RotationStatePath = Join-Path $dryScratch 'worker-model-rotation.json' }
        if (-not $SwapStatePath) { $SwapStatePath = Join-Path $dryScratch 'worker-model-swaps.json' }
        if (-not $LeaseStatePath) { $LeaseStatePath = Join-Path $dryScratch 'worker-model-lease.json' }
    }

    $forward = @{}
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($alertKeys -notcontains $kv.Key) { $forward[$kv.Key] = $kv.Value }
    }
    if ($OutageAlertDryRun -and -not $NoOutageAlert) {
        $forward['CooldownStatePath'] = $CooldownStatePath
        $forward['RotationStatePath'] = $RotationStatePath
        $forward['SwapStatePath'] = $SwapStatePath
        $forward['LeaseStatePath'] = $LeaseStatePath
    }

    $checkerStdout = (& $checkerScript @forward | Out-String).TrimEnd()
    $checkerExit = $LASTEXITCODE

    if ($NoOutageAlert -or -not (Test-Path -LiteralPath $alertScript)) {
        if ($checkerStdout) { Write-Output $checkerStdout }
        exit $checkerExit
    }

    # T333 (#402) corrective fix A: default -HealthStatePath to the companion
    # health-probe state so trigger #2 is wired into the unattended check.
    if (-not $HealthStatePath) {
        $candidateHealth = Join-Path (Split-Path -Parent $PSScriptRoot) 'orchestration\state\worker-model-health.json'
        if (Test-Path -LiteralPath $candidateHealth) { $HealthStatePath = $candidateHealth }
    }

    $alertParams = @{ CheckSummaryJson = $checkerStdout }
    foreach ($k in @('Now', 'LookbackMinutes', 'OpenCodeBin', 'SessionsFixturePath', 'ActiveFixturePath', 'MessagesFixtureDir', 'SkipDetection')) {
        if ($PSBoundParameters.ContainsKey($k)) { $alertParams[$k] = $PSBoundParameters[$k] }
    }
    if ($AlertStatePath) { $alertParams['StatePath'] = $AlertStatePath }
    if ($AlertEvidenceDir) { $alertParams['EvidenceDir'] = $AlertEvidenceDir }
    if ($HealthStatePath) { $alertParams['HealthStatePath'] = $HealthStatePath }
    if ($TransportEventsPath) { $alertParams['TransportEventsPath'] = $TransportEventsPath }
    if ($SelectorStatePath) { $alertParams['SelectorStatePath'] = $SelectorStatePath }
    if ($OutageAlertDryRun) { $alertParams['DryRun'] = $true }

    $alertStdout = (& $alertScript @alertParams | Out-String).TrimEnd()
    $alertExit = $LASTEXITCODE

    $alertObj = $null
    try { $alertObj = $alertStdout | ConvertFrom-Json } catch { }
    $checkerObj = $null
    try { $checkerObj = $checkerStdout | ConvertFrom-Json } catch { }

    if ($checkerObj -and $checkerObj.PSObject.Properties['checked_at']) {
        $combined = [ordered]@{ worker_outage_alert = $alertObj }
        foreach ($p in $checkerObj.PSObject.Properties) {
            if ($p.Name -ne 'worker_outage_alert') { $combined[$p.Name] = $p.Value }
        }
        Write-Output ($combined | ConvertTo-Json -Depth 25)
    } else {
        if ($checkerStdout) { Write-Output $checkerStdout }
        if ($alertStdout) { Write-Output $alertStdout }
    }

    if ($checkerExit -ne 0) { exit $checkerExit }
    if ($alertExit -ne 0) { exit $alertExit }
    exit 0
}
catch {
    Write-Error -ErrorRecord $_
    exit 1
}
