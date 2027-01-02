#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'lint-audit-findings-to-issues.ps1'
$tmp = New-TemporaryFile
@{ findings = @(@{ rule='X1'; severity='warning'; file='a.ps1'; message='msg' }) } | ConvertTo-Json -Depth 5 | Set-Content $tmp
$r = & pwsh -File $script -InputJson $tmp.FullName -DryRun
$payloads = $r | ConvertFrom-Json
if ($payloads.Count -ne 1) { throw "expected 1 payload got $($payloads.Count)" }
if ($payloads[0].action -ne 'dry-run') { throw "expected dry-run got $($payloads[0].action)" }
if (-not $payloads[0].title) { throw "missing title" }
Write-Host "PASS: 1 finding -> dry-run payload"
