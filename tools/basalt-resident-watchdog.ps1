#Requires -Version 5.1
<#
.SYNOPSIS
    T588 / T900 (#785) read-only process-level resident-conflict watchdog.

.DESCRIPTION
    Detects a resident-conflict condition on the local inference host:
      (a) Basalt /v1/models reports an OCCUPIED model (status.value in the
          shared occupied set: loaded, loading, active, resident, running), AND
      (b) a llama-server process is running (process name llama-server /
          llama-server.exe, or a path ending in llama-server.exe).

    On conflict: writes an ALERT line to the log/evidence path and exits 2.
    Clean (no conflict): exits 0.
    Probe failure (cannot verify Basalt /v1/models or the process list):
    writes an UNKNOWN line to the log and exits 3 (fail closed report).

    STRICTLY READ-ONLY: detect -> alert -> report only. NEVER kills, stops,
    restarts or unloads any process or service; never calls any load/unload
    API; never changes model residency.

.PARAMETER BasaltUrl
    Basalt-Ada base URL (default http://127.0.0.1:8080). Read-only GET /v1/models.

.PARAMETER BasaltKeyFile
    Bearer key file (default %LOCALAPPDATA%\Basalt-Ada\api-key.txt); never logged.

.PARAMETER BasaltModelsFixturePath
    Hermetic test hook: JSON fixture shaped like GET /v1/models (no network).

.PARAMETER ProcessListFixturePath
    Hermetic test hook: process list fixture (JSON array or one name per line,
    optional path per line). When set, live Get-Process is skipped.

.PARAMETER LogPath
    Alert/evidence log file. Default:
    <repo>\.harness\evidence\T588\watchdog.log. Created on first alert.

.PARAMETER Json
    Emit a machine-readable JSON result object.

.PARAMETER TimeoutSec
    HTTP probe timeout in seconds (default 5).

.EXAMPLE
    pwsh -NoProfile -File tools/basalt-resident-watchdog.ps1
    pwsh -NoProfile -File tools/basalt-resident-watchdog.ps1 -Json
#>
[CmdletBinding()]
param(
    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [string]$BasaltKeyFile = '',
    [string]$BasaltModelsFixturePath = '',
    [string]$ProcessListFixturePath = '',
    [string]$LogPath = '',
    [switch]$Json,
    [int]$TimeoutSec = 5
)
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $scriptDir
if ([string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Join-Path $repoRoot '.harness\evidence\T588\watchdog.log'
}

function Write-WatchdogLine {
    param([string]$Line, [string]$Path)
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $Path -Value $Line -Encoding UTF8
        return $true
    } catch {
        return $false
    }
}

function Test-OccupiedStatus {
    # T588/T900 (#785): shared occupied-status set (guard, dispatch-gate, selector).
    param([string]$StatusValue)
    if ([string]::IsNullOrWhiteSpace($StatusValue)) { return $false }
    $v = $StatusValue.Trim().ToLowerInvariant()
    return (@('loaded', 'loading', 'active', 'resident', 'running') -contains $v)
}

function Test-LlamaServerProcessName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    return ($Name.Trim() -match '(?i)(^|[\\/])llama-server(\.exe)?$')
}

function Get-BasaltModelsStatus {
    param([string]$Url, [string]$KeyFile, [string]$FixturePath, [int]$Timeout)
    $out = @{ Ok = $false; Occupied = @(); Models = @(); Error = '' }
    $raw = $null
    if (-not [string]::IsNullOrWhiteSpace($FixturePath)) {
        try {
            if (-not (Test-Path -LiteralPath $FixturePath -PathType Leaf)) { throw "models fixture not found: $FixturePath" }
            $raw = Get-Content -LiteralPath $FixturePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $out.Error = "$($_.Exception.Message)"
            return $out
        }
    } else {
        if ([string]::IsNullOrWhiteSpace($KeyFile)) {
            $localApp = $env:LOCALAPPDATA
            if ([string]::IsNullOrWhiteSpace($localApp)) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
            $KeyFile = Join-Path $localApp 'Basalt-Ada\api-key.txt'
        }
        if (-not (Test-Path -LiteralPath $KeyFile -PathType Leaf)) {
            $out.Error = "api key file missing: $KeyFile"
            return $out
        }
        try {
            $key = ([System.IO.File]::ReadAllText($KeyFile)).Trim()
            if ([string]::IsNullOrWhiteSpace($key)) { throw 'api key file is empty' }
            $raw = Invoke-RestMethod -Method GET -Uri "$($Url.TrimEnd('/'))/v1/models" `
                -Headers @{ Authorization = "Bearer $key" } -TimeoutSec $Timeout -UseBasicParsing -ErrorAction Stop
        } catch {
            $out.Error = "$($_.Exception.Message)"
            return $out
        }
    }
    try {
        if ($null -eq $raw) { throw 'empty /v1/models response' }
        $all = New-Object System.Collections.Generic.List[string]
        $occ = New-Object System.Collections.Generic.List[string]
        $sawList = $false
        foreach ($listName in @('data', 'models')) {
            $listProp = $raw.PSObject.Properties[$listName]
            if ($listProp -and $null -ne $listProp.Value) {
                $sawList = $true
                foreach ($entry in @($listProp.Value)) {
                    if ($null -eq $entry) { continue }
                    $id = ''
                    try { $id = [string]$entry.id } catch { $id = '' }
                    if ([string]::IsNullOrWhiteSpace($id)) { continue }
                    if (-not $all.Contains($id)) { $all.Add($id) }
                    $statusVal = ''
                    try { $statusVal = [string]$entry.status.value } catch { $statusVal = '' }
                    if ((Test-OccupiedStatus $statusVal) -and -not $occ.Contains($id)) { $occ.Add($id) }
                }
            }
        }
        if (-not $sawList) {
            $loadedProp = $raw.PSObject.Properties['loaded']
            if ($loadedProp -and $null -ne $loadedProp.Value) {
                foreach ($lid in @($loadedProp.Value)) {
                    $ls = [string]$lid
                    if ([string]::IsNullOrWhiteSpace($ls)) { continue }
                    if (-not $all.Contains($ls)) { $all.Add($ls) }
                    if (-not $occ.Contains($ls)) { $occ.Add($ls) }
                }
            } else {
                throw 'no data, models or loaded field in /v1/models response'
            }
        }
        $out.Ok = $true
        $out.Models = @($all.ToArray())
        $out.Occupied = @($occ.ToArray())
    } catch {
        $out.Ok = $false
        $out.Error = "malformed /v1/models response: $($_.Exception.Message)"
    }
    return $out
}

function Get-RunningProcessNames {
    param([string]$FixturePath)
    $result = @{ Ok = $false; Names = @(); Error = '' }
    try {
        if (-not [string]::IsNullOrWhiteSpace($FixturePath)) {
            if (-not (Test-Path -LiteralPath $FixturePath -PathType Leaf)) { throw "process fixture not found: $FixturePath" }
            $rawText = [System.IO.File]::ReadAllText($FixturePath)
            $names = New-Object System.Collections.Generic.List[string]
            $trimmed = $rawText.Trim()
            if ($trimmed.StartsWith('[')) {
                foreach ($item in @($trimmed | ConvertFrom-Json -ErrorAction Stop)) {
                    $s = [string]$item
                    if (-not [string]::IsNullOrWhiteSpace($s)) { $names.Add($s.Trim()) }
                }
            } else {
                foreach ($line in ($rawText -split "`r?`n")) {
                    $s = [string]$line
                    if (-not [string]::IsNullOrWhiteSpace($s)) { $names.Add($s.Trim()) }
                }
            }
            $result.Ok = $true
            $result.Names = @($names.ToArray())
            return $result
        }
        $live = @()
        foreach ($p in @(Get-Process -ErrorAction Stop)) {
            $n = [string]$p.ProcessName
            if (-not [string]::IsNullOrWhiteSpace($n)) { $live += $n }
        }
        $result.Ok = $true
        $result.Names = @($live)
    } catch {
        $result.Ok = $false
        $result.Error = "$($_.Exception.Message)"
    }
    return $result
}

$basaltStatus = Get-BasaltModelsStatus -Url $BasaltUrl -KeyFile $BasaltKeyFile -FixturePath $BasaltModelsFixturePath -Timeout $TimeoutSec
$procStatus = Get-RunningProcessNames -FixturePath $ProcessListFixturePath
$ts = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')   # T1158: tz-immune UTC

function Exit-WatchdogResult {
    param([string]$Verdict, [string]$Reason, [string[]]$Occupied, [string[]]$Models, [string[]]$LlamaProcs, [int]$Code)
    $result = [ordered]@{
        at                     = $ts
        verdict                = $Verdict
        basalt_occupied        = @($Occupied)
        basalt_models          = @($Models)
        llama_server_processes = @($LlamaProcs)
        log_path               = $LogPath
        reason                 = $Reason
    }
    if ($Json) { Write-Output ($result | ConvertTo-Json -Depth 6) }
    exit $Code
}

if (-not $basaltStatus.Ok -or -not $procStatus.Ok) {
    $errText = @()
    if (-not $basaltStatus.Ok) { $errText += "basalt: $($basaltStatus.Error)" }
    if (-not $procStatus.Ok) { $errText += "processes: $($procStatus.Error)" }
    $reason = "cannot verify residency ($($errText -join '; '))"
    $line = "[$ts] [basalt-resident-watchdog] UNKNOWN $reason; read-only (no action taken)"
    [void](Write-WatchdogLine -Line $line -Path $LogPath)
    if ($Json) {
        Exit-WatchdogResult -Verdict 'UNKNOWN' -Reason $reason -Occupied @($basaltStatus.Occupied) -Models @($basaltStatus.Models) -LlamaProcs @() -Code 3
    }
    Write-Output $line
    exit 3
}

$occupied = @($basaltStatus.Occupied)
$allModels = @($basaltStatus.Models)
$llamaProcs = @($procStatus.Names | Where-Object { Test-LlamaServerProcessName $_ } | Sort-Object -Unique)

if (($occupied.Count -gt 0) -and ($llamaProcs.Count -gt 0)) {
    $firstId = [string]$occupied[0]
    $reason = "resident-conflict: Basalt '$firstId' is occupied on :8080 AND llama-server process running: $($llamaProcs -join ', '); one-model-resident invariant"
    $line = "[$ts] [basalt-resident-watchdog] ALERT $reason; read-only alert (no action taken)"
    [void](Write-WatchdogLine -Line $line -Path $LogPath)
    if ($Json) {
        Exit-WatchdogResult -Verdict 'ALERT' -Reason $reason -Occupied $occupied -Models $allModels -LlamaProcs $llamaProcs -Code 2
    }
    Write-Output $line
    exit 2
}

$occupiedText = if ($occupied.Count -gt 0) { $occupied -join ', ' } else { 'none' }
$okReason = "no resident-conflict (occupied=$occupiedText; llama-server processes=0)"
$okLine = "[$ts] [basalt-resident-watchdog] OK $okReason"
if ($Json) {
    Exit-WatchdogResult -Verdict 'OK' -Reason $null -Occupied $occupied -Models $allModels -LlamaProcs @() -Code 0
}
Write-Output $okLine
exit 0
