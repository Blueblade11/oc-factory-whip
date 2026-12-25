#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$tmp = Join-Path $env:TEMP "ddg-$(Get-Random)"
New-Item -ItemType Directory -Path $tmp | Out-Null
$sp = Join-Path $tmp 'inflight.json'
try {
    # first dispatch allowed
    & "$PSScriptRoot\duplicate-dispatch-guard.ps1" -TaskId T1 -StatePath $sp | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "first dispatch not allowed" }
    # duplicate refused
    & "$PSScriptRoot\duplicate-dispatch-guard.ps1" -TaskId T1 -StatePath $sp 2>$null
    if ($LASTEXITCODE -ne 2) { throw "duplicate not refused" }
    # queue path
    & "$PSScriptRoot\duplicate-dispatch-guard.ps1" -TaskId T1 -StatePath $sp -Queue | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "queue failed" }
    Write-Host "PASS: duplicate-dispatch-guard-tests (3/0)"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}