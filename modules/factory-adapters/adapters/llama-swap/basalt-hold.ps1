#Requires -Version 5.1
<#
basalt-hold.ps1 - llama-swap adapter for Basalt-Ada (issue #53, Phase 0/1 design)

Verbs:
  serve -Model <profile>   Ensure loaded race-safely (status-first, sentinel-guarded,
                           compensating unload if a stop lands mid-load), verify
                           status=loaded, then keep-alive until the sentinel drops.
  sleep -Model <profile>   POST /v1/unload, drop the exit sentinel, exit.

Safety: HTTP API only. Never touches the Basalt-Ada server process.
Exit codes: 0 = success, 1 = fatal (llama-swap marks start/stop failed; client retries).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('serve', 'sleep')][string]$Verb,
  [Parameter(Mandatory = $true)][string]$Model,
  [string]$Upstream = 'http://127.0.0.1:8080',
  [Parameter(Mandatory = $true)][string]$ApiKeyFile,
  [int]$CallTimeoutSec = 280,
  [int]$Retries = 4
)
$ErrorActionPreference = 'Stop'

$HoldLogFile = "$env:USERPROFILE\llama-swap\basalt-hold.log"
function Write-Log([string]$msg) {
  $line = "[$(Get-Date -Format 'HH:mm:ss.fff')] [pid $PID] [basalt-hold $Verb] $msg"
  Write-Output $line
  $line | Add-Content -Path $HoldLogFile -Encoding UTF8
}

$key = (Get-Content -Path $ApiKeyFile -Raw).Trim()
$headers = @{ Authorization = "Bearer $key" }

function Invoke-Basalt {
  param([string]$Method, [string]$Path, [hashtable]$Body = $null)
  $p = @{ Uri = "$Upstream$Path"; Method = $Method; Headers = $headers; TimeoutSec = $CallTimeoutSec; UseBasicParsing = $true }
  if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Compress); $p.ContentType = 'application/json' }
  try {
    $r = Invoke-RestMethod @p
    return @{ ok = $true; data = $r; code = 200 }
  }
  catch {
    $resp = $_.Exception.Response
    if ($null -ne $resp) {
      $code = 0
      try { $code = [int]$resp.StatusCode } catch { }
      return @{ ok = $false; code = $code; error = "$($_.Exception.Message)" }
    }
    return @{ ok = $false; code = -1; error = "$($_.Exception.Message)" }
  }
}

function Get-ModelStatus([string]$name) {
  $r = Invoke-Basalt -Method GET -Path '/v1/models'
  if (-not $r.ok) { return $null }
  $entry = $r.data.data | Where-Object { $_.id -eq $name }
  if ($null -eq $entry) { return $null }
  return $entry.status.value
}

$ExitFile = "$env:USERPROFILE\llama-swap\hold-exit-$Model.flag"

if ($Verb -eq 'serve') {
  if (Test-Path $ExitFile) { Remove-Item $ExitFile -Force }   # clear stale sentinel from a prior cycle
  # Race-safe load phase (run-6 forensics: a blind /v1/load retry raced the swap's
  # /v1/unload and reloaded the profile during the worker window). Rules:
  #   1. never load what is already loaded (status check first);
  #   2. never start a load attempt while a stop is pending (sentinel check);
  #   3. if a stop lands during our blocking load, compensate with /v1/unload.
  $st = Get-ModelStatus $Model
  Write-Log "initial status '$st'"
  if ($st -ne 'loaded') {
    $loaded = $false
    for ($i = 1; $i -le $Retries; $i++) {
      if (Test-Path $ExitFile) { Write-Log "exit sentinel present before attempt ${i} - swap in progress; terminating without loading"; exit 0 }
      $st = Get-ModelStatus $Model
      if ($st -eq 'loaded') { Write-Log "status 'loaded' before attempt ${i} - skipping load"; $loaded = $true; break }
      $r = Invoke-Basalt -Method POST -Path '/v1/load' -Body @{ model = $Model }
      if ($r.ok) { Write-Log "load attempt ${i}: HTTP $($r.code)"; $loaded = $true; break }
      if ($r.code -eq 409) {
        # busy: serving a request or another load in flight - recheck, don't blind-retry
        $st = Get-ModelStatus $Model
        Write-Log "load attempt ${i}: HTTP 409 busy; status now '$st'"
        if ($st -eq 'loaded') { $loaded = $true; break }
        if ($st -eq 'loading') {
          $w = 0
          while ($w -lt $CallTimeoutSec) {
            if (Test-Path $ExitFile) { break }
            Start-Sleep -Seconds 2; $w += 2
            $st = Get-ModelStatus $Model
            if ($st -eq 'loaded') { $loaded = $true; break }
            if ($st -ne 'loading') { break }
          }
          if ($loaded) { break }
        }
      }
      Write-Log "load attempt ${i} failed (HTTP $($r.code)): $($r.error) - retrying in 3s"
      Start-Sleep -Seconds 3
    }
    if (-not $loaded) { Write-Log "FATAL: could not load '$Model'"; exit 1 }
  }
  if (Test-Path $ExitFile) {
    Write-Log "exit sentinel appeared during load phase - compensating unload of '$Model', then exiting"
    $u = Invoke-Basalt -Method POST -Path '/v1/unload' -Body @{ model = $Model }
    Write-Log "compensating unload: HTTP $($u.code)$(if (-not $u.ok) { " ($($u.error))" })"
    exit 0
  }
  $st = Get-ModelStatus $Model
  if ($st -ne 'loaded') { Write-Log "FATAL: status after load = '$st' (expected 'loaded')"; exit 1 }
  Write-Log "'$Model' status=loaded - holding (exit sentinel: $ExitFile)"
  # Keep-alive with graceful exit: the sleep verb (cmdStop) drops the sentinel after a
  # successful /v1/unload so this process exits promptly and llama-swap's Stop() does
  # not wait out its full timeout before force-killing.
  while ($true) {
    if (Test-Path $ExitFile) { Write-Log "exit sentinel observed - terminating cleanly"; exit 0 }
    Start-Sleep -Seconds 2
  }
}
else {
  Write-Log "unloading '$Model' (POST /v1/unload, up to $Retries attempts)"
  $done = $false
  for ($i = 1; $i -le $Retries; $i++) {
    $r = Invoke-Basalt -Method POST -Path '/v1/unload' -Body @{ model = $Model }
    if ($r.ok) { Write-Log "unload attempt ${i}: HTTP $($r.code)"; $done = $true; break }
    Write-Log "unload attempt ${i} failed (HTTP $($r.code)): $($r.error) - retrying in 3s"
    Start-Sleep -Seconds 3
  }
  if (-not $done) { Write-Log "FATAL: could not unload '$Model'"; exit 1 }
  # Drop the exit sentinel so the serve process terminates promptly (avoids llama-swap
  # Stop() waiting out its full timeout on a keep-alive loop).
  if (-not (Test-Path $ExitFile)) { New-Item -ItemType File -Path $ExitFile -Force | Out-Null; Write-Log "exit sentinel created" }
  # Informational only: an external client may reload the profile right after our
  # unload succeeded; the /v1/unload 200 is the contract, not the observed status.
  $st = Get-ModelStatus $Model
  Write-Log "'$Model' unload API returned success; observed status now '$st' (informational); exiting"
  exit 0
}
