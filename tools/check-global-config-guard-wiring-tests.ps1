#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for check.ps1 global-config tamper guard wiring (T1397/#1410).

.DESCRIPTION
    Proves the wiring in tools/check.ps1:
      - absent manifest => SKIP note, check continues
      - manifest present + clean config => preflight PASS
      - manifest present + tampered config => preflight FAIL (fail closed)

    Uses OPENCODE_GLOBAL_CONFIG_ROOT to point the guard at a temp config dir.
    Never touches the real global config.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:Roots = @()

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; Write-Host "FAIL  $Name"; if ($Detail) { Write-Host "      $Detail" } }
}

$check = Join-Path $PSScriptRoot 'check.ps1'
$guard = Join-Path $PSScriptRoot 'global-config-tamper-guard.ps1'
if (-not (Test-Path -LiteralPath $check -PathType Leaf)) { Write-Host 'check.ps1 not found'; exit 2 }
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { Write-Host 'guard not found'; exit 2 }
$hostExe = (Get-Process -Id $PID).Path

function New-TmpRoot([string]$Label) {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("gc-wire-$Label-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $script:Roots += $root
    return $root
}

function New-ProbeSuite([string]$Root) {
    $suite = Join-Path $Root 'probe-tests.ps1'
    @'
Write-Host 'probe-tests: 1 passed, 0 failed'
exit 0
'@ | Set-Content -LiteralPath $suite -Encoding utf8
    return $suite
}

function Invoke-Check {
    param([string]$Root, [string]$ConfigRoot)
    $prev = $env:OPENCODE_GLOBAL_CONFIG_ROOT
    try {
        if ($null -ne $ConfigRoot) { $env:OPENCODE_GLOBAL_CONFIG_ROOT = $ConfigRoot } else { Remove-Item Env:OPENCODE_GLOBAL_CONFIG_ROOT -ErrorAction SilentlyContinue }
        $out = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $Root -Suites 'probe-tests.ps1' 2>&1)
        return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
    } finally {
        if ($null -ne $prev) { $env:OPENCODE_GLOBAL_CONFIG_ROOT = $prev } else { Remove-Item Env:OPENCODE_GLOBAL_CONFIG_ROOT -ErrorAction SilentlyContinue }
    }
}

try {
    # A: absent manifest => skip note, continues to suites
    $rootA = New-TmpRoot 'A'
    New-ProbeSuite -Root $rootA | Out-Null
    $r = Invoke-Check -Root $rootA -ConfigRoot $null
    Assert 'A1 absent manifest exits 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'A2 skip note printed' ($r.Out -match 'global-config-tamper-guard skipped \(no host snapshot manifest') "out=$($r.Out)"
    Assert 'A3 suite still ran' ($r.Out -match 'check: 1 passed') "out=$($r.Out)"

    # B: manifest present + clean config => pass
    $rootB = New-TmpRoot 'B'
    New-ProbeSuite -Root $rootB | Out-Null
    $cfgB = Join-Path $rootB 'cfg'; New-Item -ItemType Directory -Path $cfgB -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $cfgB 'AGENTS.md') -Value 'good' -Encoding utf8
    $snapB = Join-Path $rootB 'orchestration/state/global-config-snapshot/files'
    $manB = Join-Path $rootB 'orchestration/state/global-config-snapshot/manifest.json'
    $jourB = Join-Path $rootB 'orchestration/state/global-config-snapshot/journal.jsonl'
    $rRef = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode refresh -ConfigRoot $cfgB -SnapshotRoot $snapB -ManifestPath $manB -JournalPath $jourB 2>&1
    Assert 'B0 refresh exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE out=$(($rRef -join "`n"))"
    $r = Invoke-Check -Root $rootB -ConfigRoot $cfgB
    Assert 'B1 clean exits 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'B2 preflight ok printed' ($r.Out -match 'global-config-tamper-guard: OK' -or $r.Out -match 'OK  global-config-tamper-guard') "out=$($r.Out)"
    Assert 'B3 suite still ran' ($r.Out -match 'check: 1 passed') "out=$($r.Out)"

    # C: manifest present + tampered config => fail closed
    $rootC = New-TmpRoot 'C'
    New-ProbeSuite -Root $rootC | Out-Null
    $cfgC = Join-Path $rootC 'cfg'; New-Item -ItemType Directory -Path $cfgC -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $cfgC 'AGENTS.md') -Value 'good' -Encoding utf8
    $snapC = Join-Path $rootC 'orchestration/state/global-config-snapshot/files'
    $manC = Join-Path $rootC 'orchestration/state/global-config-snapshot/manifest.json'
    $jourC = Join-Path $rootC 'orchestration/state/global-config-snapshot/journal.jsonl'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode refresh -ConfigRoot $cfgC -SnapshotRoot $snapC -ManifestPath $manC -JournalPath $jourC 2>&1
    # tamper
    Set-Content -LiteralPath (Join-Path $cfgC 'AGENTS.md') -Value 'CLOBBERED' -Encoding utf8
    $r = Invoke-Check -Root $rootC -ConfigRoot $cfgC
    Assert 'C1 tamper exits non-zero' ($r.Code -ne 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'C2 fail preflight message' ($r.Out -match 'FAIL preflight global-config-tamper-guard') "out=$($r.Out)"
    Assert 'C3 tamper detected message' ($r.Out -match 'TAMPER DETECTED') "out=$($r.Out)"
    # restored by guard
    $restored = Get-Content -LiteralPath (Join-Path $cfgC 'AGENTS.md') -Raw
    Assert 'C4 config restored' ($restored -match 'good') "content=$restored"
    # suite must NOT have run (preflight failed before suites)
    Assert 'C5 suite did not run' ($r.Out -notmatch 'probe-tests: 1 passed') "out=$($r.Out)"

    Write-Host ""
    Write-Host "check-global-config-guard-wiring-tests: $script:Pass passed, $script:Fail failed"
}
finally {
    Remove-Item Env:OPENCODE_GLOBAL_CONFIG_ROOT -ErrorAction SilentlyContinue
    foreach ($r in @($script:Roots)) {
        if (Test-Path -LiteralPath $r) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if ($script:Fail -gt 0) { exit 1 }
exit 0
