# Compatibility shim (Factory module split, T068): the source now lives in the
# module tree; this forwards with the identical invocation contract (same
# arguments, same output, same exit code). Dot-sourcing is preserved for callers
# that load the script for its functions. A terminating error is never masked as
# success: it is written through and the shim exits non-zero.
#
# T333 (#402): the scheduled periodic check (this path) now also runs the
# outage-alert stage (tools/worker-outage-alert.ps1) after the cooldown check.
# The stage emits `worker_outage_alert` at the top of the JSON output and
# creates/updates/clears a single deduplicated `worker-outage` issue. Pass
# -NoOutageAlert for the unmodified module output, or -OutageAlertDryRun to
# rehearse trigger/dedupe/clear with zero live GitHub writes.
[CmdletBinding()]
param(
    [string]$CooldownStatePath = $null,
    [int]$CooldownMinutes = 60,
    [int]$LookbackMinutes = 15,
    [int]$TimeoutMinutes = 20,
    [string]$Now = $null,
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string]$DispatchLedgerPath = $null,
    [string[]]$MarkRateLimited = @(),
    [double]$MarkRetryAfterMs = 0,
    [string[]]$MarkTimeout = @(),
    [int]$MarkTimeoutMinutes = 5,
    [int]$WeeklyCapFallbackMinutes = 4320,   # T1148 (#1248): forwarded to the module source (weekly-cap fallback cooldown)
    [string]$RegistryDir = $null,
    [string]$RotationStatePath = $null,
    [string]$HostProfilePath = $null,
    [string]$SelectScript = $null,
    [switch]$ExcludeLocalModels,
    [switch]$SkipDetection,
    [switch]$NoNextSelection,
    [string]$RecordPath = $null,

    # T1089 (#1065): forwarded to the module source (off-canonical cooldown path guard)
    [switch]$StrictCooldownStatePath,
    [switch]$AllowOffCanonicalCooldownPath,

    # T333 outage-alert stage options (not forwarded to the module source)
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
$target = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\worker-rate-limit-check.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }
$alertScript = if ($OutageAlertScript) { $OutageAlertScript } else { Join-Path $PSScriptRoot 'worker-outage-alert.ps1' }
# T333 (#402) corrective fix A: default -HealthStatePath to the companion
# health-probe state so trigger #2 is wired into the unattended scheduled check.
if (-not $HealthStatePath) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $candidateHealth = Join-Path $repoRoot 'orchestration\state\worker-model-health.json'
    if (Test-Path -LiteralPath $candidateHealth) { $HealthStatePath = $candidateHealth }
}

if ($MyInvocation.InvocationName -eq '.') {
    if (Test-Path -LiteralPath $alertScript) { . $alertScript }
    . $target @args
}
else {
    try {
        $alertKeys = @('AlertStatePath', 'AlertEvidenceDir', 'HealthStatePath', 'TransportEventsPath', 'SelectorStatePath', 'OutageAlertScript', 'OutageAlertDryRun', 'NoOutageAlert')
        $forward = @{}
        foreach ($kv in $PSBoundParameters.GetEnumerator()) {
            if ($alertKeys -notcontains $kv.Key) { $forward[$kv.Key] = $kv.Value }
        }
        $checkerStdout = (& $target @forward | Out-String).TrimEnd()
        $checkerExit = $LASTEXITCODE

        if ($NoOutageAlert -or -not (Test-Path -LiteralPath $alertScript)) {
            if ($checkerStdout) { Write-Output $checkerStdout }
            exit $checkerExit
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
}
