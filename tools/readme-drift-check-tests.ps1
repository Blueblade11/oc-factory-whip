#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/readme-drift-check.ps1 (T1137 / #1035).

.DESCRIPTION
    Builds minimal fixture repositories under TEMP; no repo files are written,
    no network and no inference are used. Covers:
    T1  clean fixture (modules/ layout named, all asserted paths exist) => PASS
    T2  missing asserted path => FAIL with README.md:<line> and the path
    T3  root-level `agents/` asserted as active => FAIL (retired layout)
    T4  README omits `modules/` as the active layout => FAIL
    T5  historical/retired mention of a missing path is not a finding
    T6  runtime state paths (.harness/tasks.json) are not findings
    T7  bounded output: -MaxFindings caps diagnostic lines, exit still 1
    T8  missing README.md => exit 2 (usage/IO error)
    T9  current repo README passes the check
    T10 -Json shape (ok/total/findings, file/line fields)

    Run with either edition:
      pwsh -NoProfile -File tools/readme-drift-check-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/readme-drift-check-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$checker = Join-Path $scriptDir 'readme-drift-check.ps1'
if (-not (Test-Path -LiteralPath $checker -PathType Leaf)) {
    Write-Error "readme-drift-check.ps1 not found: $checker"
    exit 2
}
$repoRoot = Split-Path -Parent $scriptDir

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$bt = [char]0x60  # markdown code-span backtick (avoids PS escape in double-quoted strings)
$work = Join-Path $env:TEMP ('readme-drift-check-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function New-Fixture {
    param(
        [string]$Name,
        [string]$Readme,
        [switch]$NoModulesDir,
        [switch]$NoReadme
    )
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    if (-not $NoModulesDir) {
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'modules\factory-core') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'modules\factory-agents\agents') | Out-Null
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'tools') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'docs\workflow') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'config') | Out-Null
    if (-not $NoReadme) {
        Write-File (Join-Path $root 'README.md') $Readme
    }
    return $root
}

function Invoke-Check {
    param([string]$Root, [int]$MaxFindings = 25, [switch]$Json)
    $args = @('-NoProfile', '-File', $checker, '-Root', $Root)
    if ($Json) { $args += '-Json' } else { $args += @('-MaxFindings', [string]$MaxFindings) }
    $out = & pwsh @args 2>&1 | ForEach-Object { $_.ToString() }
    return [pscustomobject]@{
        Code = $LASTEXITCODE
        Out  = ($out -join "`n")
        Json = $(if ($Json) { (($out -join "`n") | ConvertFrom-Json) } else { $null })
    }
}

$cleanReadme = @'
# Fixture

## Repository layout

Factory modules live under `modules/`.

| Path | Role |
|---|---|
| `modules/factory-core/` | engine |
| `tools/` | entry points |
| `docs/workflow/` | docs |
| `config/` | config |
'@

try {
    # --- T1 clean fixture ---------------------------------------------------
    $r1 = Invoke-Check -Root (New-Fixture 'clean' $cleanReadme)
    Assert 'T1 clean fixture passes (exit 0)' ($r1.Code -eq 0 -and $r1.Out -match 'PASS') $r1.Out

    # --- T2 missing asserted path ------------------------------------------
    $missingReadme = $cleanReadme + "`nSee " + $bt + "tools/ghost-tool.ps1" + $bt + " for details.`n"
    $r2 = Invoke-Check -Root (New-Fixture 'missing-path' $missingReadme)
    Assert 'T2 missing asserted path fails (exit 1)' ($r2.Code -eq 1) $r2.Out
    Assert 'T2 reports file:line' ($r2.Out -match 'README\.md:\d+: \[active-path\]') $r2.Out
    Assert 'T2 names the missing path' ($r2.Out -match 'tools/ghost-tool\.ps1') $r2.Out

    # --- T3 retired root-level agents/ asserted as active ------------------
    $agentsReadme = $cleanReadme + "`n| " + $bt + "agents/" + $bt + " | Custom agent definitions |`n"
    $r3 = Invoke-Check -Root (New-Fixture 'root-agents' $agentsReadme)
    Assert 'T3 root agents/ fails (exit 1)' ($r3.Code -eq 1) $r3.Out
    Assert 'T3 reports root-agents kind with file:line' ($r3.Out -match 'README\.md:\d+: \[root-agents\]') $r3.Out

    # --- T3b modules/factory-agents/ is allowed ----------------------------
    $modularReadme = $cleanReadme + "`n| " + $bt + "modules/factory-agents/agents/" + $bt + " | Modular agents |`n"
    $r3b = Invoke-Check -Root (New-Fixture 'modular-agents' $modularReadme)
    Assert 'T3b modules/factory-agents/ agents path is allowed' ($r3b.Code -eq 0) $r3b.Out

    # --- T4 README omits modules/ as the active layout ---------------------
    $noModulesReadme = @"
# Fixture

## Repository layout

| Path | Role |
|---|---|
| ``tools/`` | entry points |
| ``docs/workflow/`` | docs |
| ``config/`` | config |
"@
    $r4 = Invoke-Check -Root (New-Fixture 'no-modules' $noModulesReadme)
    Assert 'T4 omitted modules/ layout fails (exit 1)' ($r4.Code -eq 1) $r4.Out
    Assert 'T4 reports modules-layout kind' ($r4.Out -match '\[modules-layout\]') $r4.Out

    # --- T5 historical/retired mention of a missing path is allowed --------
    $histReadme = $cleanReadme + "`nThe old " + $bt + "orchestration/legacy-stack/" + $bt + " is retired and immutable history.`n"
    $r5 = Invoke-Check -Root (New-Fixture 'historical' $histReadme)
    Assert 'T5 retired mention of missing path is not a finding' ($r5.Code -eq 0) $r5.Out

    # --- T6 runtime state paths are not findings ---------------------------
    $stateReadme = $cleanReadme + "`nBoard: " + $bt + ".harness/tasks.json" + $bt + " is the local mirror.`n"
    $r6 = Invoke-Check -Root (New-Fixture 'runtime-state' $stateReadme)
    Assert 'T6 .harness/tasks.json mirror is not a finding' ($r6.Code -eq 0) $r6.Out

    # --- T7 bounded output -------------------------------------------------
    $many = $cleanReadme
    for ($i = 1; $i -le 40; $i++) { $many += "`nMissing " + $bt + "tools/ghost-$i.ps1" + $bt + ".`n" }
    $r7 = Invoke-Check -Root (New-Fixture 'bounded' $many) -MaxFindings 5
    $diagLines = @($r7.Out -split "`n" | Where-Object { $_ -match '\[active-path\]' })
    Assert 'T7 exit 1 with 40 findings' ($r7.Code -eq 1) $r7.Out
    Assert 'T7 output bounded to MaxFindings diagnostics' ($diagLines.Count -eq 5) ("got $($diagLines.Count)")
    Assert 'T7 suppressed count reported' ($r7.Out -match '35 more finding') $r7.Out

    # --- T8 missing README.md => exit 2 ------------------------------------
    $r8 = Invoke-Check -Root (New-Fixture 'no-readme' '' -NoReadme)
    Assert 'T8 missing README.md exits 2' ($r8.Code -eq 2) $r8.Out

    # --- T9 current repo README passes -------------------------------------
    $r9 = Invoke-Check -Root $repoRoot
    Assert 'T9 current repo README passes' ($r9.Code -eq 0) $r9.Out

    # --- T10 -Json shape ---------------------------------------------------
    $r10 = Invoke-Check -Root (New-Fixture 'json' $missingReadme) -Json
    Assert 'T10 -Json exits 1 and ok=false' ($r10.Code -eq 1 -and $null -ne $r10.Json -and $r10.Json.ok -eq $false) $r10.Out
    Assert 'T10 -Json total matches findings' ($null -ne $r10.Json -and $r10.Json.total -ge 1) $r10.Out
    Assert 'T10 -Json finding has file/line' ($null -ne $r10.Json -and $r10.Json.findings[0].file -eq 'README.md' -and $r10.Json.findings[0].line -ge 1) $r10.Out
}
finally {
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host ("readme-drift-check-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
