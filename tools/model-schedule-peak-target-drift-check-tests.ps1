#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/model-schedule-peak-target-drift-check.ps1 (T1134 / #1142).

.DESCRIPTION
    Every test uses TEMP fixture switcher copies; no live config or
    factory-live file is read or written.

    Coverage:
      T01 PASS: repo and deployed peak targets agree -> exit 0
      T02 DRIFT: owner-approved repo target vercel-1214 vs deployed glm-5.3-flash
                 (or old commandcode deepseek) -> exit 1, verdict DRIFT,
                 ownerDecision names the owner-approved target and the deployed value
      T03 DRIFT: reverse direction -> exit 1
      T04 -Json emits a single parseable JSON object on stdout (verdict DRIFT)
      T05 -File form / -CommandText-style PS 5.1 parse safety (no nested call
                 regression): the guard itself re-parses cleanly
      T06 missing deployed switcher -> exit 2
      T07 missing -PeakModel default in source -> exit 2
      T08 read-only: fixture bytes unchanged after every check
      T09 the repo switcher's real -PeakModel default IS the owner-approved
                 target vercel/deepseek/deepseek-v4.1-flash-1214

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

    # ---- T09 owner-approved repo default (2026-12-31) ----------------------
    # The guard compares against the REPO -PeakModel default; the repo switcher
    # itself must carry the owner-approved target vercel/deepseek/deepseek-v4.1-flash-1214.
    Write-Host 'T09 repo switcher default is the owner-approved peak target (vercel-1214)'
    # Resolve the repo switcher by walking up to the repo root (this test file is
    # run from both tools\ and modules\factory-tools\tools\ compat copies).
    $repoRoot = $scriptDir
    while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration')) -and -not (Test-Path -LiteralPath (Join-Path $repoRoot '.git'))) {
        $parent = Split-Path -Parent $repoRoot
        if (-not $parent -or $parent -eq $repoRoot) { $repoRoot = ''; break }
        $repoRoot = $parent
    }
    $repoSwitcher = Join-Path $repoRoot 'modules\factory-tools\tools\model-schedule\set-time-routed-model.ps1'
    $repoPeakText = [System.IO.File]::ReadAllText($repoSwitcher)
    $repoPeakMatch = [regex]::Match($repoPeakText, '\[\s*string\s*\]\s*\$PeakModel\s*=\s*''([^'']*)''')
    Assert 'T09 repo switcher -PeakModel default = vercel/deepseek/deepseek-v4.1-flash-1214' (
        $repoPeakMatch.Success -and $repoPeakMatch.Groups[1].Value -eq 'vercel/deepseek/deepseek-v4.1-flash-1214') "got '$($repoPeakMatch.Groups[1].Value)'"
    $repoOffMatch = [regex]::Match($repoPeakText, '\[\s*string\s*\]\s*\$OffPeakModel\s*=\s*''([^'']*)''')
    Assert 'T09 repo switcher -OffPeakModel default = commandcode/deepseek/deepseek-v4.1-flash' (
        $repoOffMatch.Success -and $repoOffMatch.Groups[1].Value -eq 'commandcode/deepseek/deepseek-v4.1-flash') "got '$($repoOffMatch.Groups[1].Value)'"
    # A fixture repo target of the owner-approved value vs a deployed old
    # commandcode-deepseek copy: DRIFT, and the finding names the owner-approved target.
    $depNew = New-SwitcherFixture 'repo-new.ps1' -Peak 'vercel/deepseek/deepseek-v4.1-flash-1214'
    $oldDep = New-SwitcherFixture 'live-old.ps1' -Peak 'commandcode/deepseek/deepseek-v4.1-flash'
    $res = Invoke-Guard @('-RepoScriptPath', $depNew, '-DeployedScriptPath', $oldDep)
    Assert 'T09 DRIFT exit 1 (owner-approved vercel-1214 vs old commandcode deepseek)' ($res.Exit -eq 1) "exit=$($res.Exit)"
    Assert 'T09 DRIFT names owner-approved target vercel-1214' ($res.Out -match 'vercel/deepseek/deepseek-v4\.1-flash-1214') "out=$($res.Out)"
    Assert 'T09 DRIFT names deployed old commandcode deepseek' ($res.Out -match 'commandcode/deepseek/deepseek-v4\.1-flash') "out=$($res.Out)"
    # And PASS when both carry the owner-approved target.
    $res = Invoke-Guard @('-RepoScriptPath', $depNew, '-DeployedScriptPath', $depNew)
    Assert 'T09 PASS exit 0 (both at owner-approved vercel-1214)' ($res.Exit -eq 0) "exit=$($res.Exit)"
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:passed, $script:failed)
exit $(if ($script:failed -eq 0) { 0 } else { 1 })
