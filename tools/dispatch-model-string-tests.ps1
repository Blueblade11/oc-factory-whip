#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/dispatch-model-string.ps1.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'dispatch-model-string.ps1'
$script:Pass = 0; $script:Fail = 0
function Assert { param([string]$Name,[bool]$Condition,[string]$Detail='')
  if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" } else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Dms {
    param([string]$Model)
    try { $raw = & $scriptPath -Model $Model -Json 2>&1 | Out-String } catch { $raw = $_.Exception.Message }
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    return @{ exit = $code; raw = $raw; json = $json }
}

try {
    # Valid forms (neutral synthetic provider/model ids; T360 / #441)
    $r = Invoke-Dms 'demo-provider/demo-model'
    Assert 'V1 nested-style provider valid exit 0' ($r.exit -eq 0) "exit=$($r.exit) raw=$($r.raw)"
    Assert 'V1 normalized' ($r.json.normalized -eq 'demo-provider/demo-model') "got=$($r.json.normalized)"
    Assert 'V1 valid=true' ($r.json.valid -eq $true)

    $r = Invoke-Dms 'demo-provider/demo-model#low'
    Assert 'V2 variant#low valid' ($r.exit -eq 0 -and $r.json.valid -eq $true) "exit=$($r.exit)"

    $r = Invoke-Dms 'alt-provider/sub/alt-model#none'
    Assert 'V3 nested multi-segment#none valid' ($r.exit -eq 0 -and $r.json.valid -eq $true) "exit=$($r.exit)"

    $r = Invoke-Dms 'local-provider/local-model'
    Assert 'V4 local-shaped valid' ($r.exit -eq 0 -and $r.json.valid -eq $true) "exit=$($r.exit)"

    # Invalid forms
    $long = 'demo-provider/demo-model' + (' <parameter=model>' * 200)
    $r = Invoke-Dms $long
    Assert 'I1 long xml payload invalid' ($r.exit -ne 0 -and $r.json.valid -ne $true) "exit=$($r.exit)"

    $r = Invoke-Dms ''
    Assert 'I2 empty invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms 'foo bar/baz'
    Assert 'I3 spaces invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms "foo/bar`nbaz"
    Assert 'I4 newline invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms 'foo//bar'
    Assert 'I5 empty segment (double slash) invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms 'foo/bar/'
    Assert 'I6 trailing slash invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms 'foo/bar#extreme'
    Assert 'I7 unknown variant invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    $r = Invoke-Dms 'single'
    Assert 'I8 missing slash invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    # length boundary
    $ok120 = 'a/' + ('b' * 118)
    $r = Invoke-Dms $ok120
    Assert 'I9 120-char valid' ($r.exit -eq 0) "exit=$($r.exit) len=$($ok120.Length)"
    $bad121 = 'a/' + ('b' * 119)
    $r = Invoke-Dms $bad121
    Assert 'I10 121-char invalid' ($r.exit -ne 0) "exit=$($r.exit) len=$($bad121.Length)"
}
finally {
    Write-Host ''
    Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
    if ($script:Fail -gt 0) { exit 1 } else { exit 0 }
}
