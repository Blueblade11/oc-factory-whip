<#
.SYNOPSIS
    Offline tests for tools/pin-validate.ps1 (T464, #589).
.DESCRIPTION
    Hermetic: temp registry fixtures only, no network.
    Run with either edition:
      pwsh tools/pin-validate-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/pin-validate-tests.ps1
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'pin-validate.ps1'
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$providerRemote = [string]$hostAdapter.providers.remote
$remoteFallback = [string]$hostAdapter.models.remoteFallback
$remoteFallbackId = ($remoteFallback -split '/')[-1]
$remoteFree = [string]$hostAdapter.models.remoteFree
$remoteFreeId = ($remoteFree -split '/')[-1]
$localModel = [string]$hostAdapter.models.resident
$script:Pass = 0; $script:Fail = 0
function Assert { param([string]$Name,[bool]$Condition,[string]$Detail='')
  if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" } else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('pinv-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-RegistryDir {
    param([string]$Dir, [string[]]$Entries)
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $inf = @{ schema_version='1.0'; entries=@() }
    foreach ($e in $Entries) { $inf.entries += ($e | ConvertFrom-Json) }
    $inf | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $Dir 'infinite-quota-registry.json')
    @{ schema_version='1.0'; audit_at='2026-12-18T00:02:10Z'; max_age_days=7; top_three=@(); considered_count=0 } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $Dir 'cheaper-models-audit.json')
}

function Invoke-Pin {
    param([string[]]$PinArgs)
    $params = @{}
    $i=0
    while ($i -lt $PinArgs.Count) {
        $t=$PinArgs[$i]
        if ($t -match '^-(.+)$') {
            $k=$Matches[1]
            if (($i+1) -lt $PinArgs.Count -and $PinArgs[$i+1] -notmatch '^-') { $params[$k]=$PinArgs[$i+1]; $i+=2 } else { $params[$k]=$true; $i+=1 }
        } else { $i+=1 }
    }
    try { $raw = & $scriptPath @params 2>&1 | Out-String } catch { $raw = $_.Exception.Message; $code = 1; $json=$null; return @{ exit=$code; raw=$raw; json=$json } }
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json=$null }
    return @{ exit=$code; raw=$raw; json=$json }
}

try {
    # T1 valid pin
    $d = Join-Path $work 't1'; New-RegistryDir $d @(('{ "model_id":"' + $remoteFallbackId + '","provider":"' + $providerRemote + '","eligibility_status":"eligible","type":"chat" }'))
    $r = Invoke-Pin @('-Model',$remoteFallback,'-RegistryDir',$d)
    Assert 'T1 valid pin exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T1 valid=true' ($r.json.valid -eq $true)

    # T2 unknown pin exit 1
    $r = Invoke-Pin @('-Model',($providerRemote + '/unknown-model'),'-RegistryDir',$d)
    Assert 'T2 unknown pin exit 1' ($r.exit -eq 1) "exit=$($r.exit)"
    Assert 'T2 valid=false' ($r.json.valid -eq $false)

    # T3 local pin valid
    $r = Invoke-Pin @('-Model',$localModel,'-RegistryDir',$d)
    Assert 'T3 local pin exit 0' ($r.exit -eq 0) "exit=$($r.exit) raw=$($r.raw)"

    # T4 chain advances
    $d2 = Join-Path $work 't2'; New-RegistryDir $d2 @(('{ "model_id":"' + $remoteFallbackId + '","provider":"' + $providerRemote + '","eligibility_status":"eligible","type":"chat" }'))
    $r = Invoke-Pin @('-Chain',($providerRemote + '/unknown-a,' + $remoteFallback),'-RegistryDir',$d2)
    Assert 'T4 chain exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T4 selected registered fallback' ($r.json.selected_model -eq $remoteFallback) "got=$($r.json.selected_model)"
    Assert 'T4 dropped 1' ($r.json.dropped.Count -eq 1) "dropped=$($r.json.dropped.Count)"

    # T5 all invalid
    $r = Invoke-Pin @('-Chain',($providerRemote + '/nope1,' + $providerRemote + '/nope2'),'-RegistryDir',$d2)
    Assert 'T5 all invalid exit 1' ($r.exit -eq 1) "exit=$($r.exit)"
    Assert 'T5 all_invalid true' ($r.json.all_invalid -eq $true)

    # T6 deprecated marker
    $d3 = Join-Path $work 't3'; New-RegistryDir $d3 @(('{ "model_id":"bad-model","provider":"' + $providerRemote + '","eligibility_status":"eligible","type":"chat","deprecated":true }'))
    $r = Invoke-Pin @('-Model',($providerRemote + '/bad-model'),'-RegistryDir',$d3)
    Assert 'T6 deprecated exit 1' ($r.exit -eq 1) "exit=$($r.exit)"

    # T7 empty pin (usage error, non-zero)
    $r = Invoke-Pin @('-Model','   ','-RegistryDir',$d)
    Assert 'T7 blank pin invalid' ($r.exit -ne 0) "exit=$($r.exit)"

    # T8 paid model in cheaper audit - add to top_three
    $d4 = Join-Path $work 't4'; New-Item -ItemType Directory -Force -Path $d4 | Out-Null
    @{ schema_version='1.0'; entries=@() } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $d4 'infinite-quota-registry.json')
    @{ schema_version='1.0'; audit_at='2026-12-18T00:02:10Z'; max_age_days=7; top_three=@(@{model_id=$remoteFreeId;provider=$providerRemote}); considered_count=1 } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $d4 'cheaper-models-audit.json')
    $r = Invoke-Pin @('-Model',$remoteFree,'-RegistryDir',$d4)
    Assert 'T8 paid audit valid' ($r.exit -eq 0) "exit=$($r.exit) raw=$($r.raw)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }