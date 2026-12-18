<#
.SYNOPSIS
    Dispatch-time selector for worker model allocation (T075, #161).
#>
[CmdletBinding()]
param(
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$Now = $null,
    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [string]$WorkerUrl = 'http://127.0.0.1:8081',
    [int]$TimeoutSec = 5,
    [string]$ApiKeyFile = 'C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt',
    [string]$BasaltModelsFixturePath = $null,
    [string]$BasaltStatusFixturePath = $null,
    [string]$WorkerHealthFixturePath = $null,
    [string]$RecordPath = $null
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

if (-not [System.IO.Path]::IsPathRooted($RegistryDir)) { $RegistryDir = Join-Path (Get-Location).Path $RegistryDir }

$utc = Get-UtcNow
$checkedAt = Iso $utc

# load registries (fail closed on corrupt)
$infReg = $null
$cheapReg = $null
try {
    $raw = [System.IO.File]::ReadAllText((Join-Path $RegistryDir 'infinite-quota-registry.json'))
    $infReg = $raw | ConvertFrom-Json
} catch { $infReg = $null }
try {
    $raw = [System.IO.File]::ReadAllText((Join-Path $RegistryDir 'cheaper-models-audit.json'))
    $cheapReg = $raw | ConvertFrom-Json
} catch { $cheapReg = $null }

$maxAge = 7
if ($infReg -and $infReg.max_age_days) { $maxAge = [int]$infReg.max_age_days }
elseif ($cheapReg -and $cheapReg.max_age_days) { $maxAge = [int]$cheapReg.max_age_days }

$reasons = @()
$localSnapshot = [ordered]@{ basalt = $null; worker = $null }

# Tier 1: infinite quota fresh eligible
$tier1Candidate = $null
if ($infReg -and $infReg.entries) {
    foreach ($e in $infReg.entries) {
        if ($e.eligibility_status -ne 'eligible') { continue }
        $ts = $e.last_verified_at
        if (-not $ts) { $ts = $e.retrieved_at }
        $fresh = $false
        if ($ts) {
            try {
                $age = ($utc - [DateTime]::Parse($ts, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).TotalDays
                if ($age -le $maxAge) { $fresh = $true }
            } catch { $fresh = $false }
        }
        if ($fresh) { $tier1Candidate = $e; break }
    }
}

if ($tier1Candidate) {
    $selected = "opencode-go/$($tier1Candidate.model_id)"
    $result = [ordered]@{
        selected_model = $selected
        tier = 'infinite-quota'
        reasons = @("eligible+fresh infinite-quota entry: $($tier1Candidate.model_id)")
        registry_evidence_timestamps = [ordered]@{ infinite_quota = $tier1Candidate.last_verified_at }
        local_availability = $localSnapshot
        checked_at = $checkedAt
    }
    $json = $result | ConvertTo-Json -Depth 20
    Write-Output $json
    if ($RecordPath) {
        $dir = Split-Path -Parent $RecordPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value $json
    }
    exit 0
}
$reasons += 'no eligible+fresh infinite-quota entry'

# Tier 2: local availability (read-only probes)
$basaltAvailableModel = $null
try {
    if ($BasaltModelsFixturePath) {
        $bRaw = [System.IO.File]::ReadAllText($BasaltModelsFixturePath)
    } else {
        $key = $null
        if (Test-Path -LiteralPath $ApiKeyFile) { $key = ([System.IO.File]::ReadAllText($ApiKeyFile)).Trim() }
        $headers = @{}
        if ($key) { $headers['Authorization'] = "Bearer $key" }
        $bResp = Invoke-WebRequest -Uri "$BasaltUrl/v1/models" -Headers $headers -UseBasicParsing -TimeoutSec $TimeoutSec
        $bRaw = $bResp.Content
    }
    $bObj = $bRaw | ConvertFrom-Json
    $localSnapshot.basalt = [ordered]@{ reachable = $true; raw = $bRaw }
    # determine loaded model
    if ($BasaltStatusFixturePath -or -not $BasaltModelsFixturePath) {
        # try status endpoint if available (fixture or live)
        try {
            if ($BasaltStatusFixturePath) {
                $sRaw = [System.IO.File]::ReadAllText($BasaltStatusFixturePath)
            } else {
                $key = $null
                if (Test-Path -LiteralPath $ApiKeyFile) { $key = ([System.IO.File]::ReadAllText($ApiKeyFile)).Trim() }
                $headers = @{}
                if ($key) { $headers['Authorization'] = "Bearer $key" }
                $sResp = Invoke-WebRequest -Uri "$BasaltUrl/v1/status" -Headers $headers -UseBasicParsing -TimeoutSec $TimeoutSec
                $sRaw = $sResp.Content
            }
            $sObj = $sRaw | ConvertFrom-Json
            # find resident model field
            $res = $null
            foreach ($prop in 'model','resident_model','resident','loaded_model') {
                if ($sObj.$prop) { $res = $sObj.$prop; break }
            }
            if ($res) { $basaltAvailableModel = $res }
        } catch { }
    }
    if (-not $basaltAvailableModel -and $bObj.data) {
        foreach ($m in $bObj.data) {
            if ($m.status -eq 'loaded' -or $m.status -eq 'available' -or $m.loaded -eq $true) {
                $basaltAvailableModel = $m.id; break
            }
        }
    }
    if (-not $basaltAvailableModel -and $bObj.data -and $bObj.data.Count -gt 0 -and $BasaltModelsFixturePath) {
        # fixture without status: treat first as available for hermetic tests only if status present; else none
    }
} catch {
    $localSnapshot.basalt = [ordered]@{ reachable = $false; error = "$_" }
}

$workerHealthy = $false
try {
    if ($WorkerHealthFixturePath) {
        $wRaw = [System.IO.File]::ReadAllText($WorkerHealthFixturePath)
        # fixture may be empty/unreachable marker
        if ($wRaw -match 'UNREACHABLE') { throw 'unreachable' }
        $workerHealthy = $true
    } else {
        $wResp = Invoke-WebRequest -Uri "$WorkerUrl/health" -UseBasicParsing -TimeoutSec $TimeoutSec
        if ($wResp.StatusCode -ge 200 -and $wResp.StatusCode -lt 300) { $workerHealthy = $true }
    }
    $localSnapshot.worker = [ordered]@{ reachable = $workerHealthy }
} catch {
    $workerHealthy = $false
    $localSnapshot.worker = [ordered]@{ reachable = $false }
}

if ($basaltAvailableModel) {
    $selected = "basalt/$basaltAvailableModel"
    # normalize if already prefixed
    if ($basaltAvailableModel -match '/') { $selected = $basaltAvailableModel }
    $result = [ordered]@{
        selected_model = $selected
        tier = 'local'
        reasons = @("local Basalt model available: $basaltAvailableModel")
        registry_evidence_timestamps = [ordered]@{ infinite_quota = $null }
        local_availability = $localSnapshot
        checked_at = $checkedAt
    }
    $json = $result | ConvertTo-Json -Depth 20
    Write-Output $json
    if ($RecordPath) {
        $dir = Split-Path -Parent $RecordPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value $json
    }
    exit 0
}
if ($workerHealthy) {
    $result = [ordered]@{
        selected_model = 'llama-server/qwen3.5-4b'
        tier = 'local'
        reasons = @('local llama.cpp worker healthy')
        registry_evidence_timestamps = [ordered]@{ infinite_quota = $null }
        local_availability = $localSnapshot
        checked_at = $checkedAt
    }
    $json = $result | ConvertTo-Json -Depth 20
    Write-Output $json
    if ($RecordPath) {
        $dir = Split-Path -Parent $RecordPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value $json
    }
    exit 0
}
$reasons += 'no local model available'

# Tier 3: cheaper audited
$tier3Candidate = $null
if ($cheapReg -and $cheapReg.top_three) {
    foreach ($t in $cheapReg.top_three) {
        $ts = $t.audited_at
        if (-not $ts) { $ts = $cheapReg.audit_at }
        $fresh = $false
        if ($ts) {
            try {
                $age = ($utc - [DateTime]::Parse($ts, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).TotalDays
                if ($age -le $maxAge) { $fresh = $true }
            } catch { $fresh = $false }
        }
        if ($fresh) { $tier3Candidate = $t; break }
    }
}
if ($tier3Candidate) {
    $selected = "opencode-go/$($tier3Candidate.model_id)"
    $result = [ordered]@{
        selected_model = $selected
        tier = 'cheaper-audited'
        reasons = @("top cheaper audited model: $($tier3Candidate.model_id)")
        registry_evidence_timestamps = [ordered]@{ cheaper_audit = $tier3Candidate.audited_at }
        local_availability = $localSnapshot
        checked_at = $checkedAt
    }
    $json = $result | ConvertTo-Json -Depth 20
    Write-Output $json
    if ($RecordPath) {
        $dir = Split-Path -Parent $RecordPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value $json
    }
    exit 0
}
$reasons += 'no fresh cheaper-audited entry'

# none
$result = [ordered]@{
    selected_model = $null
    tier = 'none'
    reasons = $reasons + @('no eligible worker model - escalate to Oscar/owner')
    registry_evidence_timestamps = [ordered]@{}
    local_availability = $localSnapshot
    checked_at = $checkedAt
}
$json = $result | ConvertTo-Json -Depth 20
Write-Output $json
exit 1
