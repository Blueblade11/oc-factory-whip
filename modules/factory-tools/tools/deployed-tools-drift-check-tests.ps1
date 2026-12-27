#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/deployed-tools-drift-check.ps1 (T505 / issue #633).

.DESCRIPTION
    S1  all AGENTS.md-referenced tools present -> exit 0 PASS
    S2  referenced tool missing from deployed dir -> exit 1 FAIL missing-in-deployed
    S3  extra deployed file (no repo source) -> exit 0 WARN unexpected-in-deployed
    S4  -VerifyHashes detects byte drift (FAIL), off by default (PASS)
    S5  unset -DeployedToolsDir / env fails closed -> exit 2, no host path assumed
    S6  DEPLOYED_TOOLS_DIR env default works; invalid env path fails closed
    S7  -Json emits parseable machine-readable report
    S8  -RepoRoot auto-detect from script location; -AgentsPath override
    S9  usage errors (missing deployed dir, missing AGENTS.md) -> exit 2
    S10 read-only: every fixture file hash, size and timestamp unchanged after all cases

    Every fixture lives under a fresh TEMP directory and is removed afterwards.
    Run with either edition:
      pwsh -NoProfile -File tools/deployed-tools-drift-check-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/deployed-tools-drift-check-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure, 2 = harness error.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'deployed-tools-drift-check.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { Write-Error "missing $tool"; exit 2 }
$canonicalTool = $tool
if ($scriptDir -notmatch 'modules[\\/]factory-tools[\\/]tools$') {
    $moduleCandidate = Join-Path $scriptDir '..\modules\factory-tools\tools\deployed-tools-drift-check.ps1'
    if (Test-Path -LiteralPath $moduleCandidate -PathType Leaf) {
        $canonicalTool = [System.IO.Path]::GetFullPath($moduleCandidate)
    }
}

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()

function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('deployed-tools-drift-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$script:Fixtures = [System.Collections.Generic.List[object]]::new()

$agentsText = @'
# OpenCode - project AGENTS guide

Loop: before EVERY subagent dispatch run `tools/dispatch-gate.ps1`.
Credential-safe diagnostics: use `tools/secret-redaction.ps1`.
'@

function Write-Fixture {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Remove-Fixture {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
}

function Get-FixtureSnapshot {
    param([string]$Root)
    $map = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -Recurse)) {
        $rel = $f.FullName.Substring($Root.Length)
        $sha = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        $map[$rel] = "$sha|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
    }
    return $map
}

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'repo\config') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'repo\modules\factory-tools\tools') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'deployed') | Out-Null
    Write-Fixture (Join-Path $root 'repo\config\AGENTS.md') $agentsText
    foreach ($n in @('dispatch-gate.ps1', 'secret-redaction.ps1')) {
        $body = "# $n`nWrite-Output 'ok'`n"
        Write-Fixture (Join-Path $root "repo\modules\factory-tools\tools\$n") $body
        Write-Fixture (Join-Path $root "deployed\$n") $body
    }
    $script:Fixtures.Add([pscustomobject]@{ Name = $Name; Root = $root; Snapshot = (Get-FixtureSnapshot -Root $root) })
    return $root
}

function Invoke-Check {
    param(
        [string]$Path,
        [hashtable]$Arguments,
        [hashtable]$EnvOverrides
    )
    $saved = @{}
    if ($EnvOverrides) {
        foreach ($k in $EnvOverrides.Keys) {
            $saved[$k] = [Environment]::GetEnvironmentVariable($k)
            [Environment]::SetEnvironmentVariable($k, $EnvOverrides[$k])
        }
    }
    try {
        $output = (& $Path @Arguments 2>&1 | Out-String)
        return [pscustomobject]@{ Out = $output; Code = $LASTEXITCODE }
    }
    finally {
        if ($EnvOverrides) {
            foreach ($k in $EnvOverrides.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
    }
}

try {
    # Make ambient env deterministic for every case; individual cases may override.
    $savedDeployed = [Environment]::GetEnvironmentVariable('DEPLOYED_TOOLS_DIR')
    $savedOpenCode = [Environment]::GetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR')
    [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $null)
    [Environment]::SetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR', $null)

    # ---------------------------------------------------------------- S1
    Write-Host 'S1 all-present -> exit 0 PASS'
    $r1 = New-Fixture 'S1'
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r1 'repo'); DeployedToolsDir = (Join-Path $r1 'deployed') }
    Assert 'S1 exit 0' ($res.Code -eq 0) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S1 SUMMARY PASS' ($res.Out -match 'SUMMARY verdict=PASS missing=0 unexpected=0 hash_drift=0') $res.Out
    Assert 'S1 no FAIL finding' ($res.Out -notmatch '  FAIL \[') $res.Out

    # ---------------------------------------------------------------- S2
    Write-Host 'S2 missing referenced tool -> exit 1 FAIL'
    $r2 = New-Fixture 'S2'
    Remove-Fixture (Join-Path $r2 'deployed\dispatch-gate.ps1')
    $script:Fixtures[$script:Fixtures.Count - 1].Snapshot = Get-FixtureSnapshot -Root $r2
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r2 'repo'); DeployedToolsDir = (Join-Path $r2 'deployed') }
    Assert 'S2 exit 1' ($res.Code -eq 1) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S2 FAIL missing-in-deployed names tool' ($res.Out -match 'FAIL \[missing-in-deployed\] tools/dispatch-gate\.ps1') $res.Out
    Assert 'S2 SUMMARY missing=1' ($res.Out -match 'SUMMARY verdict=FAIL missing=1') $res.Out

    # ---------------------------------------------------------------- S3
    Write-Host 'S3 extra deployed file -> exit 0 WARN'
    $r3 = New-Fixture 'S3'
    Write-Fixture (Join-Path $r3 'deployed\orphan-extra.ps1') "# orphan`n"
    $script:Fixtures[$script:Fixtures.Count - 1].Snapshot = Get-FixtureSnapshot -Root $r3
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r3 'repo'); DeployedToolsDir = (Join-Path $r3 'deployed') }
    Assert 'S3 exit 0 (WARN does not fail)' ($res.Code -eq 0) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S3 WARN unexpected-in-deployed' ($res.Out -match 'WARN \[unexpected-in-deployed\] tools/orphan-extra\.ps1') $res.Out
    Assert 'S3 no-repo-source reason' ($res.Out -match 'no repo source') $res.Out
    Assert 'S3 SUMMARY verdict=WARN unexpected=1' ($res.Out -match 'SUMMARY verdict=WARN missing=0 unexpected=1') $res.Out

    # ---------------------------------------------------------------- S4
    Write-Host 'S4 -VerifyHashes detects byte drift'
    $r4 = New-Fixture 'S4'
    $p4 = Join-Path $r4 'deployed\secret-redaction.ps1'
    Write-Fixture $p4 ((Get-Content -LiteralPath $p4 -Raw) + "# drift`n")
    $script:Fixtures[$script:Fixtures.Count - 1].Snapshot = Get-FixtureSnapshot -Root $r4
    $resOff = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r4 'repo'); DeployedToolsDir = (Join-Path $r4 'deployed') }
    Assert 'S4 without -VerifyHashes exit 0' ($resOff.Code -eq 0) "exit=$($resOff.Code) out=$($resOff.Out)"
    $resOn = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r4 'repo'); DeployedToolsDir = (Join-Path $r4 'deployed'); VerifyHashes = $true }
    Assert 'S4 with -VerifyHashes exit 1' ($resOn.Code -eq 1) "exit=$($resOn.Code) out=$($resOn.Out)"
    Assert 'S4 FAIL hash-drift names tool' ($resOn.Out -match 'FAIL \[hash-drift\] tools/secret-redaction\.ps1') $resOn.Out
    Assert 'S4 SUMMARY hash_drift=1' ($resOn.Out -match 'SUMMARY verdict=FAIL missing=0 unexpected=0 hash_drift=1') $resOn.Out

    # ---------------------------------------------------------------- S5
    Write-Host 'S5 unset deployed dir fails closed'
    $r5 = New-Fixture 'S5'
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r5 'repo') } -EnvOverrides @{ DEPLOYED_TOOLS_DIR = $null; OPENCODE_DEPLOYED_TOOLS_DIR = $null }
    Assert 'S5 exit 2' ($res.Code -eq 2) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S5 explains DEPLOYED_TOOLS_DIR' ($res.Out -match 'DEPLOYED_TOOLS_DIR') $res.Out
    Assert 'S5 no hardcoded host path' ($res.Out -notmatch 'C:\\Users\\<user>') $res.Out

    # ---------------------------------------------------------------- S6
    Write-Host 'S6 env var default'
    $r6 = New-Fixture 'S6'
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r6 'repo') } -EnvOverrides @{ DEPLOYED_TOOLS_DIR = (Join-Path $r6 'deployed') }
    Assert 'S6 env default exit 0' ($res.Code -eq 0) "exit=$($res.Code) out=$($res.Out)"
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r6 'repo') } -EnvOverrides @{ DEPLOYED_TOOLS_DIR = (Join-Path $r6 'missing-dir') }
    Assert 'S6 invalid env path exit 2' ($res.Code -eq 2) "exit=$($res.Code) out=$($res.Out)"

    # ---------------------------------------------------------------- S7
    Write-Host 'S7 -Json machine-readable report'
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r3 'repo'); DeployedToolsDir = (Join-Path $r3 'deployed'); Json = $true }
    Assert 'S7 exit 0' ($res.Code -eq 0) "exit=$($res.Code) out=$($res.Out)"
    $json = $null
    try { $json = $res.Out | ConvertFrom-Json } catch { }
    Assert 'S7 parses JSON' ($null -ne $json) $res.Out
    if ($null -ne $json) {
        Assert 'S7 verdict=WARN' ($json.verdict -eq 'WARN') $res.Out
        Assert 'S7 counts' ($json.counts.missing_in_deployed -eq 0 -and $json.counts.unexpected_in_deployed -eq 1 -and $json.counts.referenced -eq 2) $res.Out
        Assert 'S7 findings carry severity+kind' (@($json.findings | Where-Object { $_.kind -eq 'unexpected-in-deployed' -and $_.severity -eq 'WARN' }).Count -eq 1) $res.Out
    }

    # ---------------------------------------------------------------- S8
    Write-Host 'S8 auto-detect -RepoRoot from script location + -AgentsPath override'
    $r8 = New-Fixture 'S8'
    $copiedTool = Join-Path $r8 'repo\tools\deployed-tools-drift-check.ps1'
    Write-Fixture $copiedTool ([System.IO.File]::ReadAllText($canonicalTool))
    $script:Fixtures[$script:Fixtures.Count - 1].Snapshot = Get-FixtureSnapshot -Root $r8
    $res = Invoke-Check -Path $copiedTool -Arguments @{ DeployedToolsDir = (Join-Path $r8 'deployed') }
    Assert 'S8 auto-detect repo root exit 0' ($res.Code -eq 0) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S8 auto-detect found fixture AGENTS.md (referenced=2)' ($res.Out -match 'referenced=2') $res.Out
    $altAgents = Join-Path $r8 'alt-AGENTS.md'
    Write-Fixture $altAgents ($agentsText + "`nAlso run " + '`tools/not-deployed.ps1`' + ".`n")
    $script:Fixtures[$script:Fixtures.Count - 1].Snapshot = Get-FixtureSnapshot -Root $r8
    $res = Invoke-Check -Path $copiedTool -Arguments @{ DeployedToolsDir = (Join-Path $r8 'deployed'); AgentsPath = $altAgents }
    Assert 'S8 -AgentsPath override exit 1' ($res.Code -eq 1) "exit=$($res.Code) out=$($res.Out)"
    Assert 'S8 -AgentsPath names missing tool' ($res.Out -match 'FAIL \[missing-in-deployed\] tools/not-deployed\.ps1') $res.Out

    # ---------------------------------------------------------------- S9
    Write-Host 'S9 usage errors -> exit 2'
    $r9 = New-Fixture 'S9'
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r9 'repo'); DeployedToolsDir = (Join-Path $r9 'no-such-dir') }
    Assert 'S9 missing deployed dir exit 2' ($res.Code -eq 2) "exit=$($res.Code) out=$($res.Out)"
    $res = Invoke-Check -Path $tool -Arguments @{ RepoRoot = (Join-Path $r9 'repo'); DeployedToolsDir = (Join-Path $r9 'deployed'); AgentsPath = (Join-Path $r9 'no-such-AGENTS.md') }
    Assert 'S9 missing AGENTS.md exit 2' ($res.Code -eq 2) "exit=$($res.Code) out=$($res.Out)"

    # ---------------------------------------------------------------- S10
    Write-Host 'S10 read-only: no fixture writes'
    foreach ($fx in $script:Fixtures) {
        $after = Get-FixtureSnapshot -Root $fx.Root
        $before = $fx.Snapshot
        $same = ($before.Count -eq $after.Count)
        $detail = ''
        if ($same) {
            foreach ($k in $before.Keys) {
                if (-not $after.ContainsKey($k) -or $after[$k] -ne $before[$k]) { $same = $false; $detail = "changed: $k"; break }
            }
        }
        else { $detail = "count $($before.Count) -> $($after.Count)" }
        Assert "S10 $($fx.Name) fixture unchanged" $same $detail
    }
}
finally {
    [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $savedDeployed)
    [Environment]::SetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR', $savedOpenCode)
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    foreach ($f in $script:Failures) { Write-Host "  FAILED: $f" -ForegroundColor Red }
    exit 1
}
exit 0
