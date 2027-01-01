#Requires -Version 7.0
<#
.SYNOPSIS
    Active guard preventing Basalt-Ada from loading qwen4-local (or any model)
    while llama-swap has another model resident in RAM (T499 / #642).

.DESCRIPTION
    Hard invariant: never terminate or restart Basalt-Ada processes. All
    control uses the documented /v1/unload and /v1/status API endpoints only.

    -Check  : single read-only evaluation. Probes llama-swap (/v1/models) and
              Basalt (/v1/status). Emits VERDICT RESIDENT_CONFLICT / OK /
              UNKNOWN and exits 2 on conflict, 0 on OK, 1 on probe failure
              (fail closed - never assumes safe).
    -Watch  : loops every -IntervalSec, calling /v1/unload via API whenever
              llama-swap is resident AND Basalt reports loaded/loading.
              Stops after -MaxCycles (default unlimited until Ctrl+C) or
              -DurationSec if set.
    -UnloadOnce : performs one enforcement action (API /v1/unload) if conflict.

    llama-swap residency detection: GET <LlamaSwapUrl>/v1/models returns
    {data:[...]}; a non-empty data array means a model is resident/loaded.
    Basalt status: GET <BasaltUrl>/v1/status returns {loaded,loading,model}.
    API key is read from -BasaltKeyFile at run time and never printed.
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$UnloadOnce,
    [switch]$Watch,
    [int]$IntervalSec = 30,
    [int]$MaxCycles = 0,
    [int]$DurationSec = 0,
    [string]$LlamaSwapUrl = 'http://127.0.0.1:8090/v1/models',
    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [string]$BasaltKeyFile = (Join-Path $env:LOCALAPPDATA 'Basalt-Ada\api-key.txt'),
    [int]$TimeoutSec = 8
)
$ErrorActionPreference = 'Stop'

function Get-LlamaSwapResident {
    param([string]$Url, [int]$Timeout)
    try {
        $r = Invoke-RestMethod -Uri $Url -TimeoutSec $Timeout
        $models = @()
        if ($null -ne $r -and $null -ne $r.data) { $models = @($r.data) }
        # llama-swap exposes currently loaded model(s); non-empty => resident.
        return @{ ok = $true; resident = ($models.Count -gt 0); count = $models.Count; ids = @($models | ForEach-Object { [string]$_.id }) }
    } catch {
        return @{ ok = $false; resident = $false; count = 0; ids = @(); error = $_.Exception.Message }
    }
}

function Get-BasaltStatus {
    param([string]$Base, [string]$KeyFile, [int]$Timeout)
    if (-not (Test-Path -LiteralPath $KeyFile)) { return @{ ok = $false; error = "key file missing: $KeyFile" } }
    $key = (Get-Content -LiteralPath $KeyFile -Raw).Trim()
    try {
        $r = Invoke-RestMethod -Uri "$Base/v1/status" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec $Timeout
        return @{ ok = $true; loaded = [bool]$r.loaded; loading = [bool]$r.loading; model = [string]$r.model }
    } catch {
        # Connection refused = Basalt down for maintenance = no residency.
        if ($_.Exception.Message -match 'refused|No connection') { return @{ ok = $true; loaded = $false; loading = $false; model = ''; down = $true } }
        return @{ ok = $false; error = $_.Exception.Message }
    }
}

function Invoke-BasaltUnloadApi {
    param([string]$Base, [string]$KeyFile, [int]$Timeout)
    $key = (Get-Content -LiteralPath $KeyFile -Raw).Trim()
    $r = Invoke-RestMethod -Uri "$Base/v1/unload" -Method Post -Headers @{ Authorization = "Bearer $key" } -ContentType 'application/json' -Body '{}' -TimeoutSec $Timeout
    return @{ loaded = [bool]$r.loaded; status = [string]$r.status; model = [string]$r.model }
}

$modeCount = @($Check, $UnloadOnce, $Watch | Where-Object { $_ }).Count
if ($modeCount -eq 0) { $Check = $true }
elseif ($modeCount -ne 1) { throw 'Specify exactly one of -Check, -UnloadOnce, -Watch' }

function Invoke-Evaluation {
    $llama = Get-LlamaSwapResident -Url $LlamaSwapUrl -Timeout $TimeoutSec
    $basalt = Get-BasaltStatus -Base $BasaltUrl -KeyFile $BasaltKeyFile -Timeout $TimeoutSec
    if (-not $llama.ok) { return @{ verdict = 'UNKNOWN'; llama = $llama; basalt = $basalt; conflict = $false } }
    if (-not $basalt.ok) { return @{ verdict = 'UNKNOWN'; llama = $llama; basalt = $basalt; conflict = $false } }
    $conflict = ($llama.resident -and ($basalt.loaded -or $basalt.loading))
    $verdict = if ($conflict) { 'RESIDENT_CONFLICT' } else { 'OK' }
    return @{ verdict = $verdict; llama = $llama; basalt = $basalt; conflict = $conflict }
}

if ($Check -or $UnloadOnce) {
    $e = Invoke-Evaluation
    $msg = "[basalt-guard] verdict=$($e.verdict) llama_resident=$($e.llama.resident) llama_models=$($e.llama.ids -join ',') basalt_loaded=$($e.basalt.loaded) basalt_loading=$($e.basalt.loading) basalt_model=$($e.basalt.model)"
    if ($e.verdict -eq 'UNKNOWN') {
        Write-Warning "$msg (probe error: llama='$($e.llama.error)' basalt='$($e.basalt.error)') - fail closed, no action"
        exit 1
    }
    if ($e.conflict -and $UnloadOnce) {
        $u = Invoke-BasaltUnloadApi -Base $BasaltUrl -KeyFile $BasaltKeyFile -Timeout $TimeoutSec
        Write-Warning "[basalt-guard] ENFORCED API /v1/unload status=$($u.status) loaded=$($u.loaded) (llama-swap resident; Basalt must not load)"
        Write-Output $msg
        exit 2
    }
    if ($e.conflict) { Write-Warning $msg } else { Write-Output $msg }
    if ($e.verdict -eq 'UNKNOWN') { exit 1 }
    if ($e.conflict) { exit 2 }
    exit 0
}

# -Watch
$start = Get-Date
$cycle = 0
Write-Output "[basalt-guard] WATCH start interval=${IntervalSec}s maxCycles=$MaxCycles durationSec=$DurationSec"
while ($true) {
    $cycle++
    $e = Invoke-Evaluation
    $ts = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')   # T1158: tz-immune UTC
    if ($e.verdict -eq 'UNKNOWN') {
        Write-Warning "[$ts] [basalt-guard] UNKNOWN - no action (llama='$($e.llama.error)' basalt='$($e.basalt.error)')"
    } elseif ($e.conflict) {
        $u = Invoke-BasaltUnloadApi -Base $BasaltUrl -KeyFile $BasaltKeyFile -Timeout $TimeoutSec
        Write-Warning "[$ts] [basalt-guard] RESIDENT_CONFLICT -> API /v1/unload status=$($u.status) loaded=$($u.loaded)"
    } else {
        Write-Output "[$ts] [basalt-guard] OK llama_resident=$($e.llama.resident) basalt_loaded=$($e.basalt.loaded)"
    }
    if ($MaxCycles -gt 0 -and $cycle -ge $MaxCycles) { break }
    if ($DurationSec -gt 0 -and ((Get-Date) - $start).TotalSeconds -ge $DurationSec) { break }
    Start-Sleep -Seconds $IntervalSec
}
Write-Output "[basalt-guard] WATCH end cycles=$cycle"
