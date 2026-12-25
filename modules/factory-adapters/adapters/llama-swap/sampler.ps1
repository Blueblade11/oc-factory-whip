param(
  [Parameter(Mandatory = $true)][string]$Csv,
  [Parameter(Mandatory = $true)][string]$StopFile,
  [int]$IntervalMs = 400
)
# Process+VRAM sampler for the P1-P7 proof. Writes one CSV row per cycle until StopFile appears.
"ts_ms,router_pids,server_pids,engine_pids,worker_pids,mem_used_mib" | Set-Content -Path $Csv -Encoding ASCII
while (-not (Test-Path $StopFile)) {
  $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $procs = @()
  try { $procs = @(Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='llama-server.exe'" -ErrorAction SilentlyContinue) } catch { }
  $router = (@($procs | Where-Object { $_.Name -eq 'basalt.exe' -and $_.CommandLine -match 'serve --config' } | ForEach-Object { $_.ProcessId }) -join ';')
  $server = (@($procs | Where-Object { $_.Name -eq 'python.exe' -and $_.CommandLine -match 'serve\.server' } | ForEach-Object { $_.ProcessId }) -join ';')
  $engine = (@($procs | Where-Object { $_.Name -eq 'basalt.exe' -and $_.CommandLine -match '--serve --model' } | ForEach-Object { $_.ProcessId }) -join ';')
  $worker = (@($procs | Where-Object { $_.Name -eq 'llama-server.exe' } | ForEach-Object { $_.ProcessId }) -join ';')
  $mem = ''
  try { $mem = ((nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits) | Out-String).Trim() } catch { }
  "$ts,$router,$server,$engine,$worker,$mem" | Add-Content -Path $Csv -Encoding ASCII
  Start-Sleep -Milliseconds $IntervalMs
}
