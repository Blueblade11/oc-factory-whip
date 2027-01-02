<#
.SYNOPSIS
    Record a daily free-quota exhaustion in the worker model cooldown state (T1200/#1129).

.DESCRIPTION
    Parses worker/subagent error text for the daily free-quota exhaustion
    signature ("used all N free [provider] requests for today") plus the stated
    reset timestamp, then merges one entry into the durable cooldown state
    (default <repo>/orchestration/state/worker-model-cooldown.json):

        models.<Model>.rate_limited_at  = now (UTC)
        models.<Model>.cool_off_until   = reset (UTC)
        models.<Model>.quota_reset_at   = reset (UTC)
        models.<Model>.blocks_selection = true
        models.<Model>.source           = 'quota-exhaustion'
        models.<Model>.last_status      = 'quota-exhausted'
        models.<Model>.quota_used       = N (matched cap)

    Existing top-level state properties and OTHER models are preserved; only
    models.<Model> is replaced. The write is atomic (UTF-8 no BOM temp file then
    Move-Item -Force). Exit codes:
        0 = recorded
        2 = no exhaustion signature, or cap matched without a parseable reset
            timestamp, or existing state file unreadable/unparseable (fail closed)

    worker-model-select.ps1 reads cool_off_until/quota_reset_at/blocks_selection
    to exclude the model until the reset, then auto-re-include it after expiry.
#>
param(
    [Parameter(Mandatory)] [string] $Text,
    [Parameter(Mandatory)] [string] $Model,
    [string] $StatePath = $null
)

function Stop-QuotaRecord {
    param([string] $Message)
    Write-Error -Message $Message -ErrorAction Continue
    exit 2
}

# T1200 (#1129): case-insensitive signature regexes covering the real wordings:
#   "You have used all 1000 free requests for today (reset 2026-12-31T00:00Z)"
#   "used all 50 free opencode-go requests for today; quota resets at 2027-01-03T00:00:00Z"
$rxCap = [regex]::Match($Text, '(?i)\bused\s+all\s+(\d+)\s+free(?:\s+\S+)?\s+requests?\s+for\s+today\b')
if (-not $rxCap.Success) { Stop-QuotaRecord 'no exhaustion signature' }
$rxReset = [regex]::Match($Text, '(?i)\b(?:quota\s+resets?\s+at|resets?\s+at|resets?)\s*[:(]?\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2}))')
if (-not $rxReset.Success) { Stop-QuotaRecord 'exhaustion cap matched but reset timestamp missing (fail closed)' }
$resetUtc = $null
try {
    $resetUtc = [DateTimeOffset]::Parse($rxReset.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
} catch {
    Stop-QuotaRecord "exhaustion reset timestamp unparseable: $($rxReset.Groups[1].Value) (fail closed)"
}
$quotaUsed = 0
try { $quotaUsed = [int]$rxCap.Groups[1].Value } catch { $quotaUsed = 0 }

# Default state path resolution: <repo>/orchestration/state/worker-model-cooldown.json
# (module source layout: <repo>/modules/factory-tools/tools -> step up to <repo>;
# root shim layout: <repo>/tools -> parent is already <repo>).
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
if (-not $StatePath) { $StatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }

# --- load existing state (preserve top-level properties + other models) ---
$state = [ordered]@{}
$models = [ordered]@{}
if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
    try { $raw = [System.IO.File]::ReadAllText($StatePath) }
    catch { Stop-QuotaRecord "existing cooldown state unreadable: $StatePath ($($_.Exception.Message))" }
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        $obj = $null
        try { $obj = $raw | ConvertFrom-Json }
        catch { Stop-QuotaRecord "existing cooldown state is not valid JSON: $StatePath (fail closed)" }
        if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) {
            Stop-QuotaRecord "existing cooldown state is not a JSON object: $StatePath (fail closed)"
        }
        foreach ($p in $obj.PSObject.Properties) {
            if ($p.Name -eq 'models') {
                if ($null -eq $p.Value) { continue }
                if (-not ($p.Value -is [System.Management.Automation.PSCustomObject])) {
                    Stop-QuotaRecord "existing cooldown state models is not a JSON object: $StatePath (fail closed)"
                }
                foreach ($mp in $p.Value.PSObject.Properties) { $models[$mp.Name] = $mp.Value }
            } else {
                $state[$p.Name] = $p.Value
            }
        }
    }
}

$nowIso = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$resetIso = $resetUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$models[$Model] = [ordered]@{
    rate_limited_at  = $nowIso
    cool_off_until   = $resetIso
    quota_reset_at   = $resetIso
    blocks_selection = $true
    source           = 'quota-exhaustion'
    last_status      = 'quota-exhausted'
    quota_used       = $quotaUsed
}
$state['models'] = $models

# --- atomic write: UTF-8 (no BOM) temp + Move-Item -Force ---
$dir = Split-Path -Parent $StatePath
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
$tmp = "$StatePath.tmp-$PID"
$json = $state | ConvertTo-Json -Depth 10
try {
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
} catch {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    Stop-QuotaRecord "could not write cooldown state: $($_.Exception.Message)"
}
Write-Output "recorded $Model until $resetIso"
exit 0
