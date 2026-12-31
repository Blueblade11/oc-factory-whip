#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/defender-forbidden-op-guard.ps1 (T1111 / #1087).

.DESCRIPTION
    Covers: every forbidden Defender stop/disable/process/protection pattern
    fires; documented allowed operations stay clean; defender-operations.md
    and windows-defender-guidance.md paths are exempt; test fixtures are
    skipped by default; CLI exit codes; check.ps1 preflight wiring.
#>
[CmdletBinding()]
param([string]$GuardPath = '')
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $GuardPath) { $GuardPath = Join-Path $scriptDir 'defender-forbidden-op-guard.ps1' }

. $GuardPath

$script:Passed = 0
$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:Passed++
        Write-Host "  PASS  $Name"
    }
    else {
        $script:Failed++
        Write-Host "  FAIL  $Name $Detail"
    }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$work = Join-Path $env:TEMP ('defender-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function Write-Script {
    param([string]$Root, [string]$Rel, [string]$Text)
    $p = Join-Path $Root $Rel
    $d = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [System.IO.File]::WriteAllText($p, $Text, $utf8)
    return $p
}

$hostExe = (Get-Process -Id $PID).Path

try {
    # P: each forbidden pattern must fire with the expected rule.
    $positives = @(
        @{ Name = 'Stop-Service -Name WinDefend'; Script = 'Stop-Service -Name WinDefend'; Rule = 'defender-service-stop' },
        @{ Name = 'Stop-Service positional WinDefend'; Script = 'Stop-Service WinDefend'; Rule = 'defender-service-stop' },
        @{ Name = 'Disable-Service -Name WinDefend'; Script = 'Disable-Service -Name WinDefend'; Rule = 'defender-service-stop' },
        @{ Name = 'Restart-Service -Name WinDefend'; Script = 'Restart-Service -Name WinDefend -Force'; Rule = 'defender-service-stop' },
        @{ Name = 'Set-Service -StartupType Disabled'; Script = 'Set-Service -Name WinDefend -StartupType Disabled'; Rule = 'defender-service-disable' },
        @{ Name = 'net stop WinDefend'; Script = 'net stop WinDefend'; Rule = 'defender-service-stop' },
        @{ Name = 'net stop Windows Defender display name'; Script = 'net.exe stop "Windows Defender Antivirus Service"'; Rule = 'defender-service-stop' },
        @{ Name = 'sc stop WinDefend'; Script = 'sc stop WinDefend'; Rule = 'defender-service-stop' },
        @{ Name = 'sc config WinDefend start= disabled'; Script = 'sc.exe config WinDefend start= disabled'; Rule = 'defender-service-disable' },
        @{ Name = 'Stop-Process MsMpEng'; Script = 'Stop-Process -Name MsMpEng -Force'; Rule = 'defender-process-stop' },
        @{ Name = 'taskkill MsMpEng'; Script = 'taskkill /IM MsMpEng.exe /F'; Rule = 'defender-process-stop' },
        @{ Name = 'Set-MpPreference -DisableRealtimeMonitoring'; Script = 'Set-MpPreference -DisableRealtimeMonitoring $true'; Rule = 'defender-realtime-disable' },
        @{ Name = 'pipeline Get-Service WinDefend | Stop-Service'; Script = 'Get-Service WinDefend | Stop-Service'; Rule = 'defender-service-stop' },
        @{ Name = 'variable-resolved service name'; Script = "`$svc = 'WinDefend'`nStop-Service -Name `$svc"; Rule = 'defender-service-stop' },
        @{ Name = 'Add-MpPreference shell ExclusionProcess'; Script = "Add-MpPreference -ExclusionProcess 'powershell.exe'"; Rule = 'defender-exclusion-process' },
        @{ Name = 'registry DisableAntiSpyware'; Script = "Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender' -Name DisableAntiSpyware -Value 1"; Rule = 'defender-registry-tamper' },
        @{ Name = 'Invoke-Expression forbidden command'; Script = "Invoke-Expression 'Stop-Service WinDefend'"; Rule = 'defender-invoke-expression' }
    )
    foreach ($p in $positives) {
        $r = Test-DefenderForbiddenScriptText -Text $p.Script -FileName 'fixture.ps1'
        $rules = @($r.Findings | ForEach-Object { $_.Rule })
        Assert ("P: " + $p.Name) ((-not $r.Ok) -and ($rules -contains $p.Rule)) ("rules=" + ($rules -join ',') + " parse=" + (@($r.ParseErrors) -join '; '))
    }

    # N: documented allowed operations must stay clean.
    $negatives = @(
        'Get-MpComputerStatus',
        'Get-MpPreference | Select-Object ExclusionPath',
        'Start-MpScan -ScanType QuickScan',
        'Update-MpSignature',
        "Add-MpPreference -ExclusionPath 'D:\build-cache\toolchain'",
        "Remove-MpPreference -ExclusionPath 'D:\build-cache\toolchain'",
        'Get-Service WinDefend',
        'Stop-Service -Name SomeOtherService',
        "Set-Service -Name Spooler -StartupType Disabled",
        'Stop-Process -Name notepad',
        '# Stop-Service WinDefend in a comment',
        "Write-Output 'Stop-Service WinDefend'",
        "Get-ScheduledTask -TaskName 'Windows Defender Scheduled Scan'",
        'Set-MpPreference -DisableRealtimeMonitoring $false'
    )
    foreach ($s in $negatives) {
        $r = Test-DefenderForbiddenScriptText -Text $s -FileName 'ok.ps1'
        Assert ("N: " + ($s -replace '\s+', ' ')) ($r.Ok) ((@($r.Findings | ForEach-Object { $_.Rule }) -join ',') + ' ' + (@($r.ParseErrors) -join '; '))
    }

    # E: documented Defender policy paths are exempt.
    $exRoot = Join-Path $work 'exempt'
    $null = Write-Script $exRoot 'orchestration/docs/workflow/defender-operations.md' "Stop-Service -Name WinDefend`nnet stop WinDefend`n"
    $null = Write-Script $exRoot 'docs/workflow/windows-defender-guidance.md' "Set-MpPreference -DisableRealtimeMonitoring `$true`n"
    $null = Write-Script $exRoot 'tools/rogue.ps1' 'Stop-Service -Name WinDefend'
    $res = Test-DefenderForbiddenOps -RepoRoot $exRoot
    $exemptText = (@($res.Exempt) -join '|')
    Assert 'E1 rogue script flagged in repo walk' ((-not $res.Ok) -and @($res.Findings).Count -eq 1 -and $res.Findings[0].Rule -eq 'defender-service-stop') ((@($res.Errors)) -join '; ')
    Assert 'E2 defender-operations.md path reported exempt' ($exemptText -match 'defender-operations\.md') $exemptText
    Assert 'E3 windows-defender-guidance.md path reported exempt' ($exemptText -match 'windows-defender-guidance\.md') $exemptText

    $exOnly = Join-Path $work 'exempt-only'
    $null = Write-Script $exOnly 'orchestration/docs/workflow/defender-operations.md' "Stop-Service -Name WinDefend`n"
    $res2 = Test-DefenderForbiddenOps -RepoRoot $exOnly
    Assert 'E4 doc-only tree passes with 0 scripts scanned' ($res2.Ok -and $res2.Scanned -eq 0 -and @($res2.Exempt).Count -eq 1) ((@($res2.Errors)) -join '; ')
    $res3 = Test-DefenderForbiddenOps -RepoRoot $exOnly -File 'orchestration/docs/workflow/defender-operations.md'
    Assert 'E5 explicit defender-operations.md path is exempt' ($res3.Ok -and @($res3.Exempt).Count -eq 1) ((@($res3.Errors)) -join '; ')

    # S: test fixtures are skipped in repo walks unless -IncludeTests.
    $skipRoot = Join-Path $work 'tests-skip'
    $null = Write-Script $skipRoot 'tools/rogue-tests.ps1' 'Stop-Service -Name WinDefend'
    $resSkip = Test-DefenderForbiddenOps -RepoRoot $skipRoot
    Assert 'S1 *-tests.ps1 skipped by default' ($resSkip.Ok -and $resSkip.Scanned -eq 0) ((@($resSkip.Errors)) -join '; ')
    $resInc = Test-DefenderForbiddenOps -RepoRoot $skipRoot -IncludeTests
    Assert 'S2 -IncludeTests scans test fixtures' ((-not $resInc.Ok) -and @($resInc.Findings).Count -eq 1) ((@($resInc.Errors)) -join '; ')

    # C: CLI exit codes.
    function Invoke-GuardCli {
        param([string[]]$ArgList)
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $GuardPath @ArgList 2>&1
        return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
    }
    $cleanRoot = Join-Path $work 'cli-clean'
    $null = Write-Script $cleanRoot 'tools/ok.ps1' 'Get-MpComputerStatus'
    $rClean = Invoke-GuardCli -ArgList @('-RepoRoot', $cleanRoot)
    Assert 'C1 CLI clean exits 0' ($rClean.Code -eq 0 -and $rClean.Out -match 'OK') ("exit=$($rClean.Code) out=$($rClean.Out)")
    $rBad = Invoke-GuardCli -ArgList @('-RepoRoot', $exRoot)
    Assert 'C2 CLI forbidden exits 1 and names rule' ($rBad.Code -eq 1 -and $rBad.Out -match 'defender-service-stop') ("exit=$($rBad.Code) out=$($rBad.Out)")
    $rDoc = Invoke-GuardCli -ArgList @('-RepoRoot', $exOnly, '-File', 'orchestration/docs/workflow/defender-operations.md')
    Assert 'C3 CLI exempt doc exits 0' ($rDoc.Code -eq 0) ("exit=$($rDoc.Code) out=$($rDoc.Out)")
    $rMissing = Invoke-GuardCli -ArgList @('-RepoRoot', (Join-Path $work 'does-not-exist'))
    Assert 'C4 CLI missing root exits 2' ($rMissing.Code -eq 2) ("exit=$($rMissing.Code) out=$($rMissing.Out)")

    # W: check.ps1 preflight wiring.
    $checkPath = Join-Path $scriptDir 'check.ps1'
    $wireRoot = Join-Path $work 'wire'
    $null = Write-Script $wireRoot 'tools/pass-tests.ps1' "Write-Host 'fake pass'; exit 0"
    $null = Write-Script $wireRoot 'tools/rogue.ps1' 'Stop-Service -Name WinDefend'
    $wireOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $checkPath -Root $wireRoot -Quiet 2>&1
    $wireCode = $LASTEXITCODE
    $wireText = (@($wireOut) -join "`n")
    Assert 'W1 check.ps1 preflight blocks forbidden script' ($wireCode -ne 0 -and $wireText -match 'defender-forbidden-op-guard') ("exit=$wireCode out=$wireText")

    $wireClean = Join-Path $work 'wire-clean'
    $null = Write-Script $wireClean 'tools/pass-tests.ps1' "Write-Host 'fake pass'; exit 0"
    $cleanOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $checkPath -Root $wireClean -Quiet 2>&1
    $cleanCode = $LASTEXITCODE
    Assert 'W2 check.ps1 clean fixture runs suites' ($cleanCode -eq 0) ("exit=$cleanCode out=" + (@($cleanOut) -join "`n"))
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
exit 0
