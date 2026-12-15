param(
  [Parameter(Mandatory = $true)][string]$Csv,
  [Parameter(Mandatory = $true)][string]$StopFile,
  [Parameter(Mandatory = $true)][string]$ApiKeyFile,
  [int]$IntervalMs = 300
)
# Attributes every TCP client of :8080/:8090 + Basalt model status, per cycle.
# First sighting of a PID is logged (with full command line) to <Csv>.pids.log.
$key = (Get-Content -Path $ApiKeyFile -Raw).Trim()
$bh = @{ Authorization = "Bearer $key" }
$pidsLog = "$Csv.pids.log"
"ts_ms,conns_8080,conns_8090,models" | Set-Content -Path $Csv -Encoding ASCII
if (Test-Path $pidsLog) { Remove-Item $pidsLog -Force }
$seen = @{}
while (-not (Test-Path $StopFile)) {
  $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $c8 = ''
  try {
    $c8 = (@(Get-NetTCPConnection -RemotePort 8080 -ErrorAction SilentlyContinue | ForEach-Object {
          "$($_.State):$($_.OwningProcess)"
        }) -join ';')
  }
  catch { $c8 = "ERR:$_" }
  $c9 = ''
  try {
    $c9 = (@(Get-NetTCPConnection -RemotePort 8090 -ErrorAction SilentlyContinue | ForEach-Object {
          "$($_.State):$($_.OwningProcess)"
        }) -join ';')
  }
  catch { $c9 = "ERR:$_" }
  $st = ''
  try {
    $m = Invoke-RestMethod -Uri 'http://127.0.0.1:8080/v1/models' -Headers $bh -UseBasicParsing -TimeoutSec 3
    $st = (@($m.data | ForEach-Object { "$($_.id)=$($_.status.value)" }) -join ',')
  }
  catch { $st = 'ERR' }
  "$ts,$c8,$c9,$st" | Add-Content -Path $Csv -Encoding ASCII
  # attribute any PID not seen before (command line captured once)
  $allPids = @()
  $allPids += [regex]::Matches($c8, ':(\d+)(?:$|;)') | ForEach-Object { $_.Groups[1].Value }
  $allPids += [regex]::Matches($c9, ':(\d+)(?:$|;)') | ForEach-Object { $_.Groups[1].Value }
  foreach ($p in ($allPids | Sort-Object -Unique)) {
    if ($p -eq '0' -or $seen.ContainsKey($p)) { continue }
    $seen[$p] = $true
    $cl = ''
    $nm = ''
    try {
      $wmi = Get-CimInstance Win32_Process -Filter "ProcessId=$p" -ErrorAction Stop
      $cl = $wmi.CommandLine
      $nm = $wmi.Name
    }
    catch { $cl = "<gone: $_>" }
    "[$((Get-Date -Format 'HH:mm:ss.fff'))] pid=$p name=$nm cmd=$cl" | Add-Content -Path $pidsLog -Encoding UTF8
  }
  Start-Sleep -Milliseconds $IntervalMs
}
