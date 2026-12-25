<#
.SYNOPSIS
    Offline test suite for tools\z-delegation-gate.ps1.

.DESCRIPTION
    Exercises default-disabled, refusal, enable/disable, corrupt state, custom
    -StatePath, and atomic/valid JSON writes against TEMP directories only. The
    real state file is never touched. Run with:
      powershell -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate-tests.ps1
      pwsh -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'z-delegation-gate.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

$exe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }

$work = Join-Path $env:TEMP ('z-delegation-gate-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Gate {
    param([string]$StatePath, [hashtable]$Extra = @{})
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$scriptPath,'-StatePath',$StatePath)
    foreach ($k in $Extra.Keys) {
        $v = $Extra[$k]
        if ($v -is [bool]) {
            if ($v) { $argList += ('-' + $k) }
        } else {
            $argList += ('-' + $k); $argList += [string]$v
        }
    }
    $out = & $exe @argList 2>&1
    return @{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
}

try {
    # T01 default disabled (absent file)
    Write-Host 'T01 default disabled (absent state file)'
    $sp = Join-Path $work 't01.json'
    $r = Invoke-Gate -StatePath $sp -Extra @{ Test = $true }
    Assert 'T01 -Test exits non-zero when absent' ($r.Code -ne 0) "got $($r.Code)"
    Assert 'T01 refusal message present' ($r.Output -match 'delegation dispatch refused: gate disabled') "out=$($r.Output)"

    # T02 -Status reports disabled
    Write-Host 'T02 -Status reports disabled'
    $r = Invoke-Gate -StatePath $sp -Extra @{ Status = $true }
    Assert 'T02 status says DISABLED' ($r.Output -match 'DISABLED') "out=$($r.Output)"

    # T03 enable requires confirmation
    Write-Host 'T03 enable requires confirmation'
    $sp3 = Join-Path $work 't03.json'
    $r = Invoke-Gate -StatePath $sp3 -Extra @{ Enable = $true }
    Assert 'T03 enable without confirm exits non-zero' ($r.Code -ne 0) "got $($r.Code)"
    Assert 'T03 no file created' (-not (Test-Path -LiteralPath $sp3))

    # T04 enable with -Reason
    Write-Host 'T04 enable with -Reason'
    $sp4 = Join-Path $work 't04.json'
    $r = Invoke-Gate -StatePath $sp4 -Extra @{ Enable = $true; Reason = 'owner authorised' }
    Assert 'T04 enable exit 0' ($r.Code -eq 0) "got $($r.Code)"
    $j = Get-Content -LiteralPath $sp4 -Raw | ConvertFrom-Json
    Assert 'T04 enabled=true' ($j.enabled -eq $true) "got $($j.enabled)"
    Assert 'T04 reason recorded' ($j.reason -eq 'owner authorised') "got $($j.reason)"
    Assert 'T04 updatedUtc present' (-not [string]::IsNullOrWhiteSpace($j.updatedUtc))

    # T05 -Test exits 0 when enabled
    Write-Host 'T05 -Test exits 0 when enabled'
    $r = Invoke-Gate -StatePath $sp4 -Extra @{ Test = $true }
    Assert 'T05 -Test exit 0' ($r.Code -eq 0) "got $($r.Code)"

    # T06 disable
    Write-Host 'T06 disable'
    $r = Invoke-Gate -StatePath $sp4 -Extra @{ Disable = $true }
    Assert 'T06 disable exit 0' ($r.Code -eq 0) "got $($r.Code)"
    $j = Get-Content -LiteralPath $sp4 -Raw | ConvertFrom-Json
    Assert 'T06 enabled=false' ($j.enabled -eq $false)

    # T07 refused again after disable
    Write-Host 'T07 refused again after disable'
    $r = Invoke-Gate -StatePath $sp4 -Extra @{ Test = $true }
    Assert 'T07 -Test non-zero after disable' ($r.Code -ne 0) "got $($r.Code)"

    # T08 enable with -Confirm
    Write-Host 'T08 enable with -Confirm switch'
    $sp8 = Join-Path $work 't08.json'
    $r = Invoke-Gate -StatePath $sp8 -Extra @{ Enable = $true; Confirm = $true }
    Assert 'T08 enable exit 0 with -Confirm' ($r.Code -eq 0) "got $($r.Code)"
    $j = Get-Content -LiteralPath $sp8 -Raw | ConvertFrom-Json
    Assert 'T08 enabled=true' ($j.enabled -eq $true)

    # T09 corrupt state fails closed
    Write-Host 'T09 corrupt state fails closed'
    $sp9 = Join-Path $work 't09.json'
    [System.IO.File]::WriteAllText($sp9, '{ not json', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Gate -StatePath $sp9 -Extra @{ Test = $true }
    Assert 'T09 -Test non-zero on corrupt' ($r.Code -ne 0) "got $($r.Code)"
    Assert 'T09 refusal message present' ($r.Output -match 'delegation dispatch refused: gate disabled') "out=$($r.Output)"
    $r = Invoke-Gate -StatePath $sp9 -Extra @{ Status = $true }
    Assert 'T09 status mentions corrupt' ($r.Output -match 'corrupt') "out=$($r.Output)"

    # T10 custom StatePath works + JSON valid
    Write-Host 'T10 custom StatePath + JSON validity'
    $customDir = Join-Path $work 'nested\deep'
    New-Item -ItemType Directory -Force -Path $customDir | Out-Null
    $sp10 = Join-Path $customDir 'custom-state.json'
    $r = Invoke-Gate -StatePath $sp10 -Extra @{ Enable = $true; Reason = 'custom path test' }
    Assert 'T10 enable exit 0' ($r.Code -eq 0) "got $($r.Code)"
    Assert 'T10 file exists at custom path' (Test-Path -LiteralPath $sp10)
    $raw = [System.IO.File]::ReadAllText($sp10)
    $parsed = $raw | ConvertFrom-Json
    Assert 'T10 valid JSON' ($null -ne $parsed)
    Assert 'T10 enabled=true' ($parsed.enabled -eq $true)

    # T11 atomic write: no leftover .tmp
    Write-Host 'T11 atomic write cleanup'
    $leftover = @(Get-ChildItem -LiteralPath $customDir -Filter '*.tmp' -ErrorAction SilentlyContinue)
    Assert 'T11 no leftover tmp files' ($leftover.Count -eq 0) "count=$($leftover.Count)"

    # T12 missing enabled field fails closed
    Write-Host 'T12 missing enabled field fails closed'
    $sp12 = Join-Path $work 't12.json'
    [System.IO.File]::WriteAllText($sp12, '{"reason":"x"}', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Gate -StatePath $sp12 -Extra @{ Test = $true }
    Assert 'T12 -Test non-zero' ($r.Code -ne 0) "got $($r.Code)"

    # T13 default action (no params) behaves as Status, exit 0
    Write-Host 'T13 default action is Status'
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$scriptPath,'-StatePath',$sp4)
    $out = & $exe @argList 2>&1
    $code = $LASTEXITCODE
    Assert 'T13 default exit 0' ($code -eq 0) "got $code"

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}