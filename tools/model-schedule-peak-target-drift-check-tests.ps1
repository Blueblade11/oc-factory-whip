#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/model-schedule-peak-target-drift-check.ps1 (T1134 / #1142).

.DESCRIPTION
    Every test uses TEMP fixture switcher copies; no live config or
    factory-live file is read or written.

    Coverage:
      T01 PASS: repo and deployed peak targets agree -> exit 0
      T02 DRIFT: repo deepseek-v4.1-flash vs deployed glm-5.3-flash -> exit 1,
                 verdict DRIFT, ownerDecision names both values
      T03 DRIFT: reverse direction -> exit 1
      T04 -Json emits a single parseable JSON object on stdout (verdict DRIFT)
      T05 -File form / -CommandText-style PS 5.1 parse safety (no nested call
                 regression): the guard itself re-parses cleanly
      T06 missing deployed switcher -> exit 2
      T07 missing -PeakModel default in source -> exit 2
      T08 read-only: fixture bytes unchanged after every check

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$guard = Join-Path $scriptDir 'model-schedule-peak-target-drift-check.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { throw "guard not found: $guard" }

$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("peak-target-drift-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:passed = 0
$script:failed = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:passed++; Write-Host "  PASS  $Name" }
    else { $script:failed++; Write-Host "  FAIL  $Name  $Detail" }
}

function New-SwitcherFixture {
    param([string]$Name, [string]$Peak)
    $p = Join-Path $work $Name
    $text = @"
`$ErrorActionPreference = 'Stop'
[CmdletBinding()]
param(
    [string]`$OffPeakModel = 'commandcode/deepseek/deepseek-v4.1-flash',
    [string]`$PeakModel = '$Peak'
)
exit 0
"@
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($true)))
    return $p
}

function Invoke-Guard {
    param([string[]]$Extra)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard) + $Extra
    $errPath = Join-Path $work ("err-" + [guid]::NewGuid().ToString('N') + '.txt')
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
    return @{ Exit = $LASTEXITCODE; Out = $stdout }
}

try {
    # ---- T01 PASS -----------------------------------------------------------
    Write-Host 'T01 PASS: both peak targets agree'
    $dep = New-SwitcherFixture 'repo.ps1' -Peak 'commandcode/deepseek/deepseek-v4.1-flash'
    $live = New-SwitcherFixture 'live.ps1' -Peak 'commandcode/deepseek/deepseek-v4.1-flash'
    $hLive = [System.IO.File]::ReadAllBytes($live)
    $res = Invoke-Guard @('-RepoScriptPath', $dep, '-DeployedScriptPath', $live)
    Assert 'T01 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit)"
    Assert 'T01 PASS in output' ($res.Out -match 'PASS') "out=$($res.Out)"

    # ---- T02 DRIFT: deepseek vs glm ----------------------------------------
    Write-Host 'T02 DRIFT: repo deepseek vs deployed glm-5.3-flash'
    $liveGlm = New-SwitcherFixture 'live-glm.ps1' -Peak 'commandcode/z-ai/glm-5.3-flash'
    $hGlm = [System.IO.File]::ReadAllBytes($liveGlm)
    $res = Invoke-Guard @('-RepoScriptPath', $dep, '-DeployedScriptPath', $liveGlm)
    Assert 'T02 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    Assert 'T02 verdict DRIFT in output' ($res.Out -match 'DRIFT') "out=$($res.Out)"
    Assert 'T02 names repo peak' ($res.Out -match 'deepseek/deepseek-v4.1-flash') "out=$($res.Out)"
    Assert 'T02 names deployed peak' ($res.Out -match 'glm-5.3-flash') "out=$($res.Out)"
    Assert 'T02 states owner decision required' ($res.Out -match 'OWNER DECISION REQUIRED') "out=$($res.Out)"

    # ---- T03 reverse direction ---------------------------------------------
    Write-Host 'T03 DRIFT: reverse direction'
    $res = Invoke-Guard @('-RepoScriptPath', $liveGlm, '-DeployedScriptPath', $dep)
    Assert 'T03 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"

    # ---- T04 -Json ----------------------------------------------------------
    Write-Host 'T04 -Json single parseable object'
    $res = Invoke-Guard @('-RepoScriptPath', $dep, '-DeployedScriptPath', $liveGlm, '-Json')
    $parsed = $null
    try { $parsed = $res.Out | ConvertFrom-Json } catch { }
    Assert 'T04 -Json exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    Assert 'T04 JSON verdict DRIFT' ($null -ne $parsed -and $parsed.verdict -eq 'DRIFT') "out=$($res.Out)"
    Assert 'T04 JSON repoPeak' ($null -ne $parsed -and $parsed.repoPeak -eq 'commandcode/deepseek/deepseek-v4.1-flash') "out=$($res.Out)"
    Assert 'T04 JSON deployedPeak' ($null -ne $parsed -and $parsed.deployedPeak -eq 'commandcode/z-ai/glm-5.3-flash') "out=$($res.Out)"
    Assert 'T04 JSON ownerDecision non-empty' ($null -ne $parsed -and -not [string]::IsNullOrEmpty($parsed.ownerDecision)) "out=$($res.Out)"

    # ---- T05 guard parses cleanly in both hosts ----------------------------
    Write-Host 'T05 guard parses under the current host'
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseFile($guard, [ref]$null, [ref]$errs) | Out-Null
    Assert 'T05 guard AST parse clean' ($null -ne $errs -and $errs.Count -eq 0) "errs=$($errs -join '; ')"

    # ---- T06 missing deployed ----------------------------------------------
    Write-Host 'T06 missing deployed switcher -> exit 2'
    $res = Invoke-Guard @('-RepoScriptPath', $dep, '-DeployedScriptPath', (Join-Path $work 'nope.ps1'))
    Assert 'T06 exit 2' ($res.Exit -eq 2) "exit=$($res.Exit)"

    # ---- T07 missing -PeakModel default ------------------------------------
    Write-Host 'T07 source without -PeakModel default -> exit 2'
    $noPeak = Join-Path $work 'nopeak.ps1'
    [System.IO.File]::WriteAllText($noPeak, "param([string]`$AgentId = 'time-routed')", (New-Object System.Text.UTF8Encoding($true)))
    $res = Invoke-Guard @('-RepoScriptPath', $noPeak, '-DeployedScriptPath', $live)
    Assert 'T07 exit 2' ($res.Exit -eq 2) "exit=$($res.Exit)"

    # ---- T08 read-only ------------------------------------------------------
    Write-Host 'T08 read-only: fixture bytes unchanged'
    $nowLive = [System.IO.File]::ReadAllBytes($live)
    $nowGlm = [System.IO.File]::ReadAllBytes($liveGlm)
    $same = ($nowLive.Length -eq $hLive.Length -and $nowGlm.Length -eq $hGlm.Length)
    if ($same) { for ($i = 0; $i -lt $nowLive.Length; $i++) { if ($nowLive[$i] -ne $hLive[$i]) { $same = $false; break } } }
    Assert 'T08 fixture bytes unchanged' $same
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:passed, $script:failed)
exit $(if ($script:failed -eq 0) { 0 } else { 1 })
