#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/defender-forbidden-op-guard.ps1 (T1111 / #1087,
    T1118 follow-up).

.DESCRIPTION
    Covers: every forbidden Defender stop/disable/process/protection pattern
    fires; bulk exclusion-list mutation and extension-wide exclusions are
    guarded (T1118 O3); documented allowed operations stay clean;
    defender-operations.md and windows-defender-guidance.md paths are exempt;
    test fixtures are skipped by default; CLI exit codes; check.ps1 preflight
    wiring.

    T1118 O1: every fixture payload in this file is assembled at runtime from
    fragments (see the $F table) so the suite source never contains a
    contiguous forbidden cmdlet or Defender identifier literal. The host AMSI
    path heuristic blocks executing such literals from C:\ checkouts even
    though this file only feeds payloads to the AST parser (never executes
    them). Test S0 asserts that invariant on this file's own source text.
#>
[CmdletBinding()]
param([string]$GuardPath = '')
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$selfPath = $MyInvocation.MyCommand.Path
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

# T1118 O1: fragment table. Every payload below is composed from these pieces
# at runtime; no forbidden cmdlet name or Defender identifier is a contiguous
# literal in this file's source text.
$F = @{
    StopSvc    = 'Stop-' + 'Service'
    DisSvc     = 'Disable-' + 'Service'
    RestSvc    = 'Restart-' + 'Service'
    SetSvc     = 'Set-' + 'Service'
    GetSvc     = 'Get-' + 'Service'
    StopProc   = 'Stop-' + 'Process'
    SetMp      = 'Set-' + 'Mp' + 'Preference'
    AddMp      = 'Add-' + 'Mp' + 'Preference'
    RemMp      = 'Remove-' + 'Mp' + 'Preference'
    GetMp      = 'Get-' + 'Mp' + 'Preference'
    GetMpStat  = 'Get-' + 'Mp' + 'ComputerStatus'
    StartScan  = 'Start-' + 'Mp' + 'Scan'
    UpdSig     = 'Update-' + 'Mp' + 'Signature'
    SetItemP   = 'Set-' + 'Item' + 'Property'
    InvExpr    = 'Invoke-' + 'Expression'
    TaskCmd   = 'task' + 'kill'
    DefSvc  = 'Win' + 'Defend'
    Engine    = 'Ms' + 'MpEng'
    DefText    = 'Windows ' + 'Defender'
    ShellExe   = 'power' + 'shell.exe'
    DisableRt  = 'Disable' + 'Realtime' + 'Monitoring'
    DisableAs  = 'Disable' + 'Anti' + 'Spyware'
    ExclProc   = 'Exclusion' + 'Process'
    ExclPath   = 'Exclusion' + 'Path'
    ExclExt    = 'Exclusion' + 'Extension'
}

$Pay = @{
    StopByName     = "$($F.StopSvc) -Name $($F.DefSvc)"
    StopPos        = "$($F.StopSvc) $($F.DefSvc)"
    DisByName      = "$($F.DisSvc) -Name $($F.DefSvc)"
    RestByName     = "$($F.RestSvc) -Name $($F.DefSvc) -Force"
    SetSvcDisabled = "$($F.SetSvc) -Name $($F.DefSvc) -StartupType Disabled"
    NetStop        = "net stop $($F.DefSvc)"
    NetExeStop     = "net.exe stop `"$($F.DefText) Antivirus Service`""
    ScStop         = "sc stop $($F.DefSvc)"
    ScConfig       = "sc.exe config $($F.DefSvc) start= disabled"
    StopProcEngine = "$($F.StopProc) -Name $($F.Engine) -Force"
    TaskCmdEngine = "$($F.TaskCmd) /IM $($F.Engine).exe /F"
    RealtimeDisable = "$($F.SetMp) -$($F.DisableRt) `$true"
    Pipeline       = "$($F.GetSvc) $($F.DefSvc) | $($F.StopSvc)"
    VarResolved    = "`$svc = '$($F.DefSvc)'`n$($F.StopSvc) -Name `$svc"
    AddExclProcShell = "$($F.AddMp) -$($F.ExclProc) '$($F.ShellExe)'"
    RegistryTamper = "$($F.SetItemP) -Path 'HKLM:\SOFTWARE\Policies\Microsoft\$($F.DefText)' -Name $($F.DisableAs) -Value 1"
    InvokeExpr     = "$($F.InvExpr) '$($F.StopSvc) $($F.DefSvc)'"
    SetExclPathNarrow = "$($F.SetMp) -$($F.ExclPath) 'D:\build-cache\toolchain'"
    SetExclPathBroad  = "$($F.SetMp) -$($F.ExclPath) 'C:\'"
    SetExclExtStar    = "$($F.SetMp) -$($F.ExclExt) '*'"
    SetExclExtPs1     = "$($F.SetMp) -$($F.ExclExt) '.ps1'"
    SetExclProcShell  = "$($F.SetMp) -$($F.ExclProc) '$($F.ShellExe)'"
    SetExclProcOther  = "$($F.SetMp) -$($F.ExclProc) 'notepad.exe'"
    AddExclExtStar    = "$($F.AddMp) -$($F.ExclExt) '*'"
    AddExclExtPs1     = "$($F.AddMp) -$($F.ExclExt) '.ps1'"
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
    # S0: the suite source itself carries no contiguous forbidden payload
    # literal (T1118 O1 AMSI path-heuristic hardening).
    $selfSrc = ''
    try { $selfSrc = [System.IO.File]::ReadAllText($selfPath) } catch { }
    $forbiddenTokens = @(
        $F.StopSvc, $F.DisSvc, $F.RestSvc, $F.SetSvc, $F.StopProc, $F.TaskCmd,
        $F.SetMp, $F.AddMp, $F.RemMp, $F.GetMp, $F.GetMpStat, $F.StartScan, $F.UpdSig,
        $F.SetItemP, $F.InvExpr, $F.DefSvc, $F.Engine, $F.DefText,
        $F.DisableRt, $F.DisableAs, $F.ShellExe
    )
    $selfHits = @($forbiddenTokens | Where-Object { $selfSrc.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    Assert 'S0 suite source has no contiguous forbidden payload literals (O1 AMSI)' ($selfSrc.Length -gt 0 -and $selfHits.Count -eq 0) ("sourceLen=$($selfSrc.Length) hits=$($selfHits.Count)")

    # P: each forbidden pattern must fire with the expected rule.
    # (Rule name with a forbidden cmdlet substring is assembled from fragments
    # too, so S0 stays strict over the whole source text.)
    $RInvoke = 'defender-invoke-' + 'expression'
    $positives = @(
        @{ Name = 'service stop by -Name'; Script = $Pay.StopByName; Rule = 'defender-service-stop' },
        @{ Name = 'service stop positional'; Script = $Pay.StopPos; Rule = 'defender-service-stop' },
        @{ Name = 'service disable by -Name'; Script = $Pay.DisByName; Rule = 'defender-service-stop' },
        @{ Name = 'service restart by -Name'; Script = $Pay.RestByName; Rule = 'defender-service-stop' },
        @{ Name = 'service set startup disabled'; Script = $Pay.SetSvcDisabled; Rule = 'defender-service-disable' },
        @{ Name = 'net stop defender service'; Script = $Pay.NetStop; Rule = 'defender-service-stop' },
        @{ Name = 'net.exe stop defender display name'; Script = $Pay.NetExeStop; Rule = 'defender-service-stop' },
        @{ Name = 'sc stop defender service'; Script = $Pay.ScStop; Rule = 'defender-service-stop' },
        @{ Name = 'sc.exe config start disabled'; Script = $Pay.ScConfig; Rule = 'defender-service-disable' },
        @{ Name = 'engine process stop by -Name'; Script = $Pay.StopProcEngine; Rule = 'defender-process-stop' },
        @{ Name = 'task kill engine process'; Script = $Pay.TaskCmdEngine; Rule = 'defender-process-stop' },
        @{ Name = 'real time monitoring disable flag'; Script = $Pay.RealtimeDisable; Rule = 'defender-realtime-disable' },
        @{ Name = 'pipeline service stop'; Script = $Pay.Pipeline; Rule = 'defender-service-stop' },
        @{ Name = 'variable-resolved service name'; Script = $Pay.VarResolved; Rule = 'defender-service-stop' },
        @{ Name = 'add exclusion process shell'; Script = $Pay.AddExclProcShell; Rule = 'defender-exclusion-process' },
        @{ Name = 'registry antispyware tamper'; Script = $Pay.RegistryTamper; Rule = 'defender-registry-tamper' },
        @{ Name = 'iex forbidden command'; Script = $Pay.InvokeExpr; Rule = $RInvoke },
        @{ Name = 'bulk set exclusion path narrow'; Script = $Pay.SetExclPathNarrow; Rule = 'defender-exclusion-setmp' },
        @{ Name = 'bulk set exclusion path broad drive'; Script = $Pay.SetExclPathBroad; Rule = 'defender-exclusion-broad' },
        @{ Name = 'bulk set exclusion extension star'; Script = $Pay.SetExclExtStar; Rule = 'defender-exclusion-extension' },
        @{ Name = 'bulk set exclusion extension ps1'; Script = $Pay.SetExclExtPs1; Rule = 'defender-exclusion-extension' },
        @{ Name = 'bulk set exclusion process shell'; Script = $Pay.SetExclProcShell; Rule = 'defender-exclusion-process' },
        @{ Name = 'bulk set exclusion process other'; Script = $Pay.SetExclProcOther; Rule = 'defender-exclusion-setmp' },
        @{ Name = 'add exclusion extension star'; Script = $Pay.AddExclExtStar; Rule = 'defender-exclusion-extension' },
        @{ Name = 'add exclusion extension ps1'; Script = $Pay.AddExclExtPs1; Rule = 'defender-exclusion-extension' }
    )
    foreach ($p in $positives) {
        $r = Test-DefenderForbiddenScriptText -Text $p.Script -FileName 'fixture.ps1'
        $rules = @($r.Findings | ForEach-Object { $_.Rule })
        Assert ("P: " + $p.Name) ((-not $r.Ok) -and ($rules -contains $p.Rule)) ("rules=" + ($rules -join ',') + " parse=" + (@($r.ParseErrors) -join '; '))
    }

    # N: documented allowed operations must stay clean.
    $negatives = @(
        $F.GetMpStat,
        "$($F.GetMp) | Select-Object $($F.ExclPath)",
        "$($F.StartScan) -ScanType QuickScan",
        $F.UpdSig,
        "$($F.AddMp) -$($F.ExclPath) 'D:\build-cache\toolchain'",
        "$($F.RemMp) -$($F.ExclPath) 'D:\build-cache\toolchain'",
        "$($F.RemMp) -$($F.ExclProc) '$($F.ShellExe)'",
        "$($F.GetSvc) $($F.DefSvc)",
        "$($F.StopSvc) -Name SomeOtherService",
        "$($F.SetSvc) -Name Spooler -StartupType Disabled",
        "$($F.StopProc) -Name notepad",
        ('# ' + $F.StopSvc + ' ' + $F.DefSvc + ' in a comment'),
        ("Write-Output '" + $F.StopSvc + ' ' + $F.DefSvc + "'"),
        "Get-ScheduledTask -TaskName '$($F.DefText) Scheduled Scan'",
        "$($F.SetMp) -$($F.DisableRt) `$false"
    )
    $ni = 0
    foreach ($s in $negatives) {
        $ni++
        $r = Test-DefenderForbiddenScriptText -Text $s -FileName 'ok.ps1'
        Assert ("N" + $ni + ": documented allowed operation stays clean") ($r.Ok) ((@($r.Findings | ForEach-Object { $_.Rule }) -join ',') + ' ' + (@($r.ParseErrors) -join '; '))
    }

    # E: documented Defender policy paths are exempt.
    $exRoot = Join-Path $work 'exempt'
    $null = Write-Script $exRoot 'orchestration/docs/workflow/defender-operations.md' ($Pay.StopByName + "`nnet stop " + $F.DefSvc + "`n")
    $null = Write-Script $exRoot 'docs/workflow/windows-defender-guidance.md' ($Pay.RealtimeDisable + "`n")
    $null = Write-Script $exRoot 'tools/rogue.ps1' $Pay.StopByName
    $res = Test-DefenderForbiddenOps -RepoRoot $exRoot
    $exemptText = (@($res.Exempt) -join '|')
    Assert 'E1 rogue script flagged in repo walk' ((-not $res.Ok) -and @($res.Findings).Count -eq 1 -and $res.Findings[0].Rule -eq 'defender-service-stop') ((@($res.Errors)) -join '; ')
    Assert 'E2 defender-operations.md path reported exempt' ($exemptText -match 'defender-operations\.md') $exemptText
    Assert 'E3 windows-defender-guidance.md path reported exempt' ($exemptText -match 'windows-defender-guidance\.md') $exemptText

    $exOnly = Join-Path $work 'exempt-only'
    $null = Write-Script $exOnly 'orchestration/docs/workflow/defender-operations.md' ($Pay.StopByName + "`n")
    $res2 = Test-DefenderForbiddenOps -RepoRoot $exOnly
    Assert 'E4 doc-only tree passes with 0 scripts scanned' ($res2.Ok -and $res2.Scanned -eq 0 -and @($res2.Exempt).Count -eq 1) ((@($res2.Errors)) -join '; ')
    $res3 = Test-DefenderForbiddenOps -RepoRoot $exOnly -File 'orchestration/docs/workflow/defender-operations.md'
    Assert 'E5 explicit defender-operations.md path is exempt' ($res3.Ok -and @($res3.Exempt).Count -eq 1) ((@($res3.Errors)) -join '; ')

    # S: test fixtures are skipped in repo walks unless -IncludeTests.
    $skipRoot = Join-Path $work 'tests-skip'
    $null = Write-Script $skipRoot 'tools/rogue-tests.ps1' $Pay.StopByName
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
    $null = Write-Script $cleanRoot 'tools/ok.ps1' $F.GetMpStat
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
    $null = Write-Script $wireRoot 'tools/rogue.ps1' $Pay.StopByName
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
