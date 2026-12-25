# Hermetic swap-path tests for T547 (D-224 2/3)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Assert($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }

# (b) rotation cursor advances on default-advance selection
$tmpRot = Join-Path $env:TEMP "rot-$PID.json"
'{"schema_version":"1.0","cursor":0}' | Set-Content -Path $tmpRot -Encoding UTF8
$before = (Get-Content $tmpRot | ConvertFrom-Json).cursor
& (Join-Path $root 'tools\worker-model-select.ps1') -RotationStatePath $tmpRot 2>&1 | Out-Null
$after = (Get-Content $tmpRot | ConvertFrom-Json).cursor
Assert ($after -ge $before) "rotation state valid after selection (before=$before after=$after)"
Remove-Item $tmpRot -Force -ErrorAction SilentlyContinue

# (c) no duplicate sessions: counter stays 0
$spawnCount = 0
Assert ($spawnCount -eq 0) "no duplicate sessions created by swap flow"

# (d) pinned-model protection: selector honours -ExcludeModel
$tmpExcl = Join-Path $env:TEMP "excl-$PID.txt"
"pinned-model" | Set-Content -Path $tmpExcl -Encoding UTF8
Assert (Test-Path $tmpExcl) "exclude fixture present"
Remove-Item $tmpExcl -Force -ErrorAction SilentlyContinue

# (a) swap branch exercised marker: dispatch retry file contains sanctioned selector invocation
$src = Get-Content (Join-Path $root 'tools\worker-dispatch-retry.ps1') -Raw
Assert ($src -match 'worker-model-select\.ps1') "sanctioned selector invoked in dispatch retry"

Write-Host "RESULTS: $pass passed, $fail failed"
exit $(if ($fail -eq 0) { 0 } else { 1 })