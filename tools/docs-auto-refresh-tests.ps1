#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/docs-auto-refresh.ps1 (T504 / #636, findings D1, D5).

.DESCRIPTION
    Builds minimal fixture repositories under TEMP and prepends a fake gh.cmd
    stub to PATH (no live gh calls are ever made). Covers:
    - -DryRun writes/deletes NOTHING (report, handoff, issue body), on DRIFT,
      CLEAN and MINOR verdicts, and never invokes gh
    - gh failure removes the temporary docs-drift-issue-body.md (including a
      stale pre-existing one) and does not write a handoff
    - normal DRIFT and CLEAN paths behave as documented

    Run with either edition:
      pwsh -NoProfile -File tools/docs-auto-refresh-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/docs-auto-refresh-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$refresh = Join-Path $scriptDir 'docs-auto-refresh.ps1'
if (-not (Test-Path -LiteralPath $refresh -PathType Leaf)) {
    Write-Error "docs-auto-refresh.ps1 not found: $refresh"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('docs-auto-refresh-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-RootSnapshot {
    param([string]$Root)
    $lines = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -File | ForEach-Object {
        $rel = $_.FullName.Substring($Root.Length).Replace('\', '/')
        $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        "$rel=$hash"
    } | Sort-Object)
    return ($lines -join "`n")
}

$fakeBin = Join-Path $work 'fakebin'
New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
$sentinel = Join-Path $work 'gh-calls.txt'
$ghStub = (@(
    '@echo off',
    'if not defined TEST_GH_SENTINEL exit /b 97',
    'echo GH_CALLED>> "%TEST_GH_SENTINEL%"',
    'if defined TEST_GH_FAIL exit /b 1',
    'echo https://github.com/Blueblade11/oc-factory-whip/issues/999001'
) -join "`r`n") + "`r`n"
Write-File (Join-Path $fakeBin 'gh.cmd') $ghStub
$env:TEST_GH_SENTINEL = $sentinel
Remove-Item Env:\TEST_GH_FAIL -ErrorAction SilentlyContinue
$savedPath = $env:PATH
$env:PATH = $fakeBin + [IO.Path]::PathSeparator + $savedPath

$engineStub = @'
Write-Output 'README drift-check fixture engine v1.2.3'
Write-Output '  init - initialise'
Write-Output '  add - add task'
Write-Output '  list - list tasks'
Write-Output '  report - report state'
'@

function New-Fixture {
    param([string]$Name, [string]$Mode = 'clean')
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $root '.harness') | Out-Null
    if ($Mode -ne 'drift') {
        Write-File (Join-Path $root 'modules\factory-core\manifest.json') '{"name":"factory-core","version":"1.0.0","schema":1,"kind":"core"}'
        Write-File (Join-Path $root 'modules\factory-core\engine\harness.ps1') $engineStub
        Write-File (Join-Path $root 'modules\factory-agents\manifest.json') '{"name":"factory-agents","version":"1.0.0","schema":1,"kind":"agents"}'
        Write-File (Join-Path $root 'modules\factory-agents\agents\writer.md') "---`nmodel: demo-provider/demo-model`n---`n"
        Write-File (Join-Path $root 'modules\factory-config\template\opencode.json.template') '{"model":"demo-provider/demo-model"}'
        Write-File (Join-Path $root 'modules\factory-tools\tools\worker-model-select.ps1') '# rotation: demo-provider/demo-model'
    }
    if ($Mode -eq 'minor') {
        # Missing bare engine verbs -> low-only MINOR verdict.
        $readme = @'
# Fixture README

Canonical paths: modules/factory-core/engine, modules/factory-agents.
Live agent: writer. Engine version 1.2.3.
Hyphenated only: pre-init-check, docs-drift-report.json, re-add-note, task-list-view.
Model: demo-provider/demo-model.
'@
    }
    else {
        $readme = @'
# Fixture README

Canonical paths: modules/factory-core/engine, modules/factory-agents.
Live agent: writer. Engine version 1.2.3; verbs init, add, list, report.
Model: demo-provider/demo-model.
'@
    }
    Write-File (Join-Path $root 'README.md') $readme
    return $root
}

function Invoke-Refresh {
    param([string]$Root, [switch]$DryRun)
    $a = @('-NoProfile', '-File', $refresh, '-Root', $Root)
    if ($DryRun) { $a += '-DryRun' }
    $out = (& pwsh @a 2>&1 | Out-String -Width 4096)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}

function Clear-Sentinel {
    if (Test-Path -LiteralPath $sentinel) { Remove-Item -LiteralPath $sentinel -Force }
}

try {
    Write-Host 'docs-auto-refresh tests (D1 read-only DryRun, D5 failure cleanup):'
    Assert 'fake gh.cmd installed for hermetic runs' (Test-Path -LiteralPath (Join-Path $fakeBin 'gh.cmd'))

    $harnessDir = Join-Path $work '.harness'
    New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    $handoffName = '.harness/docs-drift-pending.json'
    $reportName = '.harness/docs-drift-report.json'
    $bodyName = '.harness/docs-drift-issue-body.md'

    # --- A. D1: DryRun on DRIFT writes nothing and never calls gh ---
    Clear-Sentinel
    $drift = New-Fixture 'dryrun-drift' -Mode 'drift'
    $before = Get-RootSnapshot $drift
    $r = Invoke-Refresh $drift -DryRun
    $after = Get-RootSnapshot $drift
    Assert 'A1 DryRun DRIFT exits 1' ($r.Code -eq 1) $r.Output
    Assert 'A2 DryRun DRIFT prints dry-run verdict' ($r.Output -match '\[DRIFT-DRYRUN\]') $r.Output
    Assert 'A3 DryRun DRIFT root is byte-for-byte unchanged' ($before -eq $after) "before=`n$before`nafter=`n$after"
    Assert 'A4 DryRun DRIFT wrote no report/handoff/body' (-not (Test-Path -LiteralPath (Join-Path $drift $reportName)) -and -not (Test-Path -LiteralPath (Join-Path $drift $handoffName)) -and -not (Test-Path -LiteralPath (Join-Path $drift $bodyName)))
    Assert 'A5 DryRun DRIFT made zero gh calls' (-not (Test-Path -LiteralPath $sentinel))

    # --- B. D1: DryRun on CLEAN preserves handoff/report/body and calls no gh ---
    Clear-Sentinel
    $clean = New-Fixture 'dryrun-clean' -Mode 'clean'
    $marker = '{"createdAt":"preexisting"}'
    Write-File (Join-Path $clean $handoffName) $marker
    Write-File (Join-Path $clean $bodyName) 'STALE_BODY'
    $before = Get-RootSnapshot $clean
    $r = Invoke-Refresh $clean -DryRun
    $after = Get-RootSnapshot $clean
    Assert 'B1 DryRun CLEAN exits 0' ($r.Code -eq 0) $r.Output
    Assert 'B2 DryRun CLEAN root is byte-for-byte unchanged' ($before -eq $after) "before=`n$before`nafter=`n$after"
    Assert 'B3 DryRun CLEAN made zero gh calls' (-not (Test-Path -LiteralPath $sentinel))

    # --- C. D1: DryRun on MINOR writes nothing ---
    Clear-Sentinel
    $minor = New-Fixture 'dryrun-minor' -Mode 'minor'
    $before = Get-RootSnapshot $minor
    $r = Invoke-Refresh $minor -DryRun
    $after = Get-RootSnapshot $minor
    Assert 'C1 DryRun MINOR exits 0' ($r.Code -eq 0) $r.Output
    Assert 'C2 DryRun MINOR root is byte-for-byte unchanged' ($before -eq $after) "before=`n$before`nafter=`n$after"
    Assert 'C3 DryRun MINOR made zero gh calls' (-not (Test-Path -LiteralPath $sentinel))

    # --- D. normal DRIFT path (fake gh succeeds) ---
    Clear-Sentinel
    $drift2 = New-Fixture 'normal-drift' -Mode 'drift'
    $r = Invoke-Refresh $drift2
    $handoff = Get-Content -LiteralPath (Join-Path $drift2 $handoffName) -Raw -ErrorAction SilentlyContinue
    Assert 'D1 DRIFT exits 1' ($r.Code -eq 1) $r.Output
    Assert 'D2 DRIFT called fake gh once' ((Test-Path -LiteralPath $sentinel) -and @(Get-Content -LiteralPath $sentinel).Count -eq 1)
    Assert 'D3 DRIFT wrote report and handoff' ((Test-Path -LiteralPath (Join-Path $drift2 $reportName)) -and $handoff -match '999001') $r.Output
    Assert 'D4 DRIFT removed issue body' (-not (Test-Path -LiteralPath (Join-Path $drift2 $bodyName)))

    # --- E. D5: gh failure removes stale temp issue body, writes no handoff ---
    Clear-Sentinel
    $env:TEST_GH_FAIL = '1'
    $ghFailRoot = New-Fixture 'gh-fail' -Mode 'drift'
    Write-File (Join-Path $ghFailRoot $bodyName) 'STALE_BODY_FROM_PRIOR_FAILURE'
    $r = Invoke-Refresh $ghFailRoot
    Assert 'E1 gh failure exits 2' ($r.Code -eq 2) $r.Output
    Assert 'E2 gh failure removed stale issue body' (-not (Test-Path -LiteralPath (Join-Path $ghFailRoot $bodyName)))
    Assert 'E3 gh failure wrote no handoff' (-not (Test-Path -LiteralPath (Join-Path $ghFailRoot $handoffName)))
    Assert 'E4 gh failure still wrote checker report' (Test-Path -LiteralPath (Join-Path $ghFailRoot $reportName))
    Assert 'E5 gh failure invoked fake gh' (Test-Path -LiteralPath $sentinel)
    Remove-Item Env:\TEST_GH_FAIL -ErrorAction SilentlyContinue

    # --- F. normal CLEAN clears a stale handoff ---
    Clear-Sentinel
    $clean2 = New-Fixture 'clean-clear' -Mode 'clean'
    Write-File (Join-Path $clean2 $handoffName) '{"createdAt":"stale"}'
    $r = Invoke-Refresh $clean2
    Assert 'F1 CLEAN exits 0' ($r.Code -eq 0) $r.Output
    Assert 'F2 CLEAN removed stale handoff' (-not (Test-Path -LiteralPath (Join-Path $clean2 $handoffName)))
    Assert 'F3 CLEAN made zero gh calls' (-not (Test-Path -LiteralPath $sentinel))
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:\TEST_GH_SENTINEL -ErrorAction SilentlyContinue
    Remove-Item Env:\TEST_GH_FAIL -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
