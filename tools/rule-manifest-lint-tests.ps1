$ErrorActionPreference='Stop'
$root = Split-Path $PSScriptRoot -Parent
$lint = Join-Path $PSScriptRoot 'rule-manifest-lint.ps1'
# valid manifest pass
& $lint; if ($LASTEXITCODE -ne 0) { Write-Host "FAIL: valid manifest did not pass"; exit 1 }
Write-Host "PASS: valid manifest"
# invalid manifest -> exit 2
$backup = Get-Content (Join-Path $PSScriptRoot 'rule-manifest.json') -Raw
Set-Content (Join-Path $PSScriptRoot 'rule-manifest.json') '{bad json'
& $lint; $rc=$LASTEXITCODE
Set-Content (Join-Path $PSScriptRoot 'rule-manifest.json') $backup
if ($rc -ne 2) { Write-Host "FAIL: invalid manifest exit $rc"; exit 1 }
Write-Host "PASS: invalid manifest exit 2"
Write-Host "ALL TESTS PASS"
exit 0
