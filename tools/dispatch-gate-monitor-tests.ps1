#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $PSScriptRoot 'dispatch-gate-monitor.ps1'
$pass = 0; $fail = 0
function T($name,$cond){ if($cond){ $script:pass++ } else { $script:fail++; Write-Host "FAIL: $name" } }

$tmp = Join-Path $env:TEMP "dgmtest"
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$gate = Join-Path $tmp 'gate.ps1'
$state = Join-Path $tmp 'gstate.json'
$monstate = Join-Path $tmp 'mon.json'

# gate stub returning GO
Set-Content -LiteralPath $gate -Value 'param([switch]$Json); Write-Output "{""verdict"":""GO""}"; exit 0' -Encoding UTF8
# seed prior HOLD
@{ lastVerdict='HOLD'; holdStartedAt=(Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o'); emittedEvents=@() } | ConvertTo-Json | Set-Content -LiteralPath $monstate -Encoding UTF8
& pwsh -NoProfile -File $script -Once -Json -StatePath $monstate -GateScript $gate -GateStatePath $state | Out-Null
$s = Get-Content $monstate -Raw | ConvertFrom-Json
T 'HOLD->GO wake event' ($s.events | Where-Object { $_.type -eq 'wake' })

# sustained idle hold
Set-Content -LiteralPath $gate -Value 'param([switch]$Json); Write-Output "{""verdict"":""HOLD""}"; exit 2' -Encoding UTF8
@{ lastVerdict='HOLD'; holdStartedAt=(Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o'); emittedEvents=@() } | ConvertTo-Json | Set-Content -LiteralPath $monstate -Encoding UTF8
& pwsh -NoProfile -File $script -Once -Json -StatePath $monstate -GateScript $gate -GateStatePath $state -IdleHoldThresholdSec 60 | Out-Null
$s = Get-Content $monstate -Raw | ConvertFrom-Json
T 'sustained idle notify' ($s.events | Where-Object { $_.type -eq 'notify' })

# corrupt state -> HOLD
Set-Content -LiteralPath $state -Value '{bad' -Encoding UTF8
@{ lastVerdict='GO'; holdStartedAt=$null; emittedEvents=@() } | ConvertTo-Json | Set-Content -LiteralPath $monstate -Encoding UTF8
& pwsh -NoProfile -File $script -Once -Json -StatePath $monstate -GateScript $gate -GateStatePath $state | Out-Null
$s = Get-Content $monstate -Raw | ConvertFrom-Json
T 'corrupt gate => HOLD verdict' ($s.lastVerdict -eq 'HOLD')

# dry-run no state write
$before = (Get-Item $monstate).LastWriteTime
& pwsh -NoProfile -File $script -Once -DryRun -Json -StatePath $monstate -GateScript $gate -GateStatePath $state | Out-Null
$after = (Get-Item $monstate).LastWriteTime
T 'dry-run no write' ($before -eq $after)

Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 }