#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/root-module-drift-guard.ps1 (T526 / issue #685).
#>
[CmdletBinding()]
param([string]$GuardPath = '')
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $GuardPath) { $GuardPath = Join-Path $scriptDir 'root-module-drift-guard.ps1' }

. $GuardPath

$passed = 0; $failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}

$work = Join-Path $env:TEMP ('root-drift-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function New-CleanFixture {
    param([string]$RootName)
    $root = Join-Path $work $RootName
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $modRoot = Join-Path $root 'modules\foo'
    New-Item -ItemType Directory -Path $modRoot -Force | Out-Null
    $src = Join-Path $modRoot 'tool.ps1'
    [System.IO.File]::WriteAllText($src, "Write-Output 'ok'\n", (New-Object System.Text.UTF8Encoding($false)))
    $hash = Get-FactoryFileSha256 -Path $src
    $manifest = [ordered]@{
        name = 'foo'; version = '1.0.0'; schema = 1; kind = 'tools'
        install = [ordered]@{ target = 'either' }
        requires = @()
        files = @([ordered]@{ src = 'tool.ps1'; dest = 'tools/tool.ps1'; sha256 = $hash })
    }
    Set-Content -LiteralPath (Join-Path $modRoot 'manifest.json') -Value ($manifest | ConvertTo-Json -Depth 6) -Encoding UTF8
    $rootTool = Join-Path $root 'tools'
    New-Item -ItemType Directory -Path $rootTool -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination (Join-Path $rootTool 'tool.ps1') -Force
    return $root
}

try {
    # T1 clean
    $r = New-CleanFixture 'clean'
    $res = Test-RootModuleDrift -RepoRoot $r -CompatPairs @()
    Assert 'T1 clean passes' ($res.Ok) ((@($res.Errors) -join '; '))

    # T2 digest mismatch
    $r = New-CleanFixture 'mismatch'
    $mf = Join-Path $r 'modules\foo\manifest.json'
    $m = (Get-Content -LiteralPath $mf -Raw) | ConvertFrom-Json
    # rewrite sha256 to zeros
    $m.files[0].sha256 = '0' * 64
    $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $mf -Encoding UTF8
    $res = Test-RootModuleDrift -RepoRoot $r -CompatPairs @()
    Assert 'T2 digest mismatch fails' (-not $res.Ok)
    Assert 'T2 reports manifest error' ((@($res.Errors) -join ' ') -match '\[manifest\]')

    # T3 raw-CRLF misuse
    $r = New-CleanFixture 'rawmisuse'
    $src = Join-Path $r 'modules\foo\tool.ps1'
    [System.IO.File]::WriteAllText($src, "Write-Output 'ok'`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $rawHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    $lfHash = Get-FactoryFileSha256 -Path $src
    Assert 'T3 raw != lf' ($rawHash -ne $lfHash)
    $mf = Join-Path $r 'modules\foo\manifest.json'
    $m = (Get-Content -LiteralPath $mf -Raw) | ConvertFrom-Json
    $m.files[0].sha256 = $rawHash
    $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $mf -Encoding UTF8
    # mirror root copy
    Copy-Item -LiteralPath $src -Destination (Join-Path $r 'tools\tool.ps1') -Force
    $res = Test-RootModuleDrift -RepoRoot $r -CompatPairs @()
    Assert 'T3 raw-CRLF misuse fails' (-not $res.Ok)
    Assert 'T3 reports raw-hash' ((@($res.Errors) -join ' ') -match '\[raw-hash\]')

    # T4 compat-copy drift
    $r = New-CleanFixture 'drift'
    [System.IO.File]::WriteAllText((Join-Path $r 'tools\tool.ps1'), "Write-Output 'changed'\n", (New-Object System.Text.UTF8Encoding($false)))
    $pair = @(@{ Old = 'tools\tool.ps1'; New = 'modules\foo\tool.ps1' })
    $res = Test-RootModuleDrift -RepoRoot $r -CompatPairs $pair
    Assert 'T4 compat drift fails' (-not $res.Ok)
    Assert 'T4 reports compat-copy' ((@($res.Errors) -join ' ') -match '\[compat-copy\]')

    # T5 missing root copy
    $r = New-CleanFixture 'missing'
    Remove-Item -LiteralPath (Join-Path $r 'tools\tool.ps1') -Force
    $pair = @(@{ Old = 'tools\tool.ps1'; New = 'modules\foo\tool.ps1' })
    $res = Test-RootModuleDrift -RepoRoot $r -CompatPairs $pair
    Assert 'T5 missing root copy fails' (-not $res.Ok)

    # T6 CLI smoke
    $exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
    $raw = & $exe -NoProfile -ExecutionPolicy Bypass -File $GuardPath -Json 2>&1 | Out-String
    Assert 'T6 CLI clean exits 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE out=$raw"
    $obj = $raw.Trim() | ConvertFrom-Json
    Assert 'T6 CLI ok true' ($obj.Ok -eq $true)

    # T7 CLI drift exits 1
    $r = New-CleanFixture 'clidrift'
    [System.IO.File]::WriteAllText((Join-Path $r 'tools\tool.ps1'), "x", (New-Object System.Text.UTF8Encoding($false)))
    $raw = & $exe -NoProfile -ExecutionPolicy Bypass -File $GuardPath -RepoRoot $r 2>&1 | Out-String
    Assert 'T7 CLI drift exits 1' ($LASTEXITCODE -eq 1) "exit=$LASTEXITCODE"
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
