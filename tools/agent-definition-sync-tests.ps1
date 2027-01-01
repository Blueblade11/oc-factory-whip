#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/agent-definition-sync.ps1 (T417 / issue #524).

.DESCRIPTION
    S1  clean fixture tree -> exit 0, no errors/warnings
    S2  marker missing from live AGENTS.md AND live skill -> exit 1 MARKER-MISSING-LIVE
    S3  marker missing from canonical AGENTS.md AND canonical skill -> exit 1 MARKER-MISSING-CANONICAL
    S4  marker trimmed from live AGENTS.md but kept in the live skill -> exit 0 (no silent loss)
    S5  host pin in shipped AGENTS.md -> exit 1 SHIPPED-HOST-PIN
    S6  resident prompt over the cap -> exit 1 RESIDENT-CAP
    S7  live-only line with no canonical coverage -> exit 1 AGENTS-LIVE-ONLY
    S8  live-only host line is allowed -> exit 0
    S9  live-only line covered by canonical tokens is allowed -> exit 0
    S10 live-only skill line -> exit 1 SKILL-LIVE-ONLY
    S11 canonical-only skill line -> exit 1 SKILL-CANON-ONLY
    S12 live skill missing -> exit 1 SKILL-LIVE-MISSING
    S13 canonical skill missing -> exit 1 SKILL-SHIPPED-MISSING
    S14 read-only: every fixture file hash is unchanged after a run
    S15 -Json report parses and carries the expected shape
    S16 advisory marker missing canonically -> warning only, exit 0
    S17 missing live root -> exit 2 (usage/IO)
    S18 missing shipped AGENTS.md -> exit 2 (usage/IO)

    Every fixture lives under a fresh TEMP directory and is removed afterwards.
    Run with either edition:
      pwsh -NoProfile -File tools/agent-definition-sync-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/agent-definition-sync-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'agent-definition-sync.ps1'
if (-not (Test-Path -LiteralPath $tool)) { Write-Error "missing $tool"; exit 2 }

# Host identity fixture values come from tests/fixtures/host-adapter.json (T360 / #441).
$repoRoot = Split-Path -Parent $scriptDir
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$residentModel = [string]$hostAdapter.models.resident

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

$work = Join-Path $env:TEMP ('agent-definition-sync-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$baseAgents = @'
# Resident prompt

Hard invariants:
1. Never stop, disable or terminate resident services.
2. Stop-all interrupts every child session.
3. Shift-left files findings.
4. Dispatch-gate before dispatch.
5. Worker-model-select at dispatch time.
6. Independent verifier records stages 1-6.
7. Merges need G1-G8, merge-admission and PR merge API.
8. Owner decisions use the question tool.
9. Load the harness-rules skill on demand.
10. Worktree isolation for coding subagents.
11. Issue-first registration.
12. Credential-safe diagnostics.
13. Board state lives in tasks.json.
'@

$baseSkill = @'
# Harness rules

## Safety
Never stop, disable or terminate resident services. Stop-all interrupts every child session.

## Loop
Shift-left files findings. Dispatch-gate before dispatch. Worker-model-select at dispatch time.
Independent verifier records stages 1-6. Merges need G1-G8, merge-admission and PR merge API.
Owner decisions use the question tool. Load the harness-rules skill on demand.
Worktree isolation. Issue-first. Credential-safe diagnostics. tasks.json.
'@

$hostLine = ('Resident host model: {0}.' -f $residentModel)

function Write-Fixture {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Write-Fixture (Join-Path $root 'repo\config\AGENTS.md') $baseAgents
    Write-Fixture (Join-Path $root 'repo\skills\harness-rules\SKILL.md') $baseSkill
    Write-Fixture (Join-Path $root 'live\AGENTS.md') ($baseAgents + "`n" + $hostLine + "`n")
    Write-Fixture (Join-Path $root 'live\skills\harness-rules\SKILL.md') $baseSkill
    return $root
}

function Get-RepoPath { param($Root) return (Join-Path $Root 'repo') }
function Get-LivePath { param($Root) return (Join-Path $Root 'live') }

function Read-Fixture {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path)
}

function Edit-Fixture {
    param([string]$Path, [string]$Pattern, [string]$Replacement)
    $text = Read-Fixture $Path
    $new = $text -replace $Pattern, $Replacement
    if ($new -eq $text) { throw "fixture edit did not change $Path (pattern: $Pattern)" }
    Write-Fixture $Path $new
}

function Remove-FixtureLine {
    param([string]$Path, [string]$Pattern)
    $lines = (Read-Fixture $Path) -split "`r?`n"
    $kept = @($lines | Where-Object { $_ -notmatch $Pattern })
    if ($kept.Count -eq $lines.Count) { throw "fixture line removal did not change $Path (pattern: $Pattern)" }
    Write-Fixture $Path ($kept -join "`r`n")
}

function Invoke-Tool {
    param([hashtable]$Arguments)
    $splat = @{}
    foreach ($k in $Arguments.Keys) { $splat[$k] = $Arguments[$k] }
    $output = (& $tool @splat 2>&1 | Out-String)
    return [pscustomobject]@{ Out = $output; Code = $LASTEXITCODE }
}

try {
    # ---------------------------------------------------------------- S1
    Write-Host 'S1 clean fixture tree -> exit 0'
    $root = New-Fixture 'S1'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S1 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S1 no error finding' ($r.Out -notmatch '\[ERROR\]') $r.Out
    Assert 'S1 no warning finding' ($r.Out -notmatch '\[WARNING\]') $r.Out
    Assert 'S1 summary IN SYNC' ($r.Out -match 'IN SYNC') $r.Out

    # ---------------------------------------------------------------- S2
    Write-Host 'S2 marker missing live (AGENTS + skill) -> MARKER-MISSING-LIVE'
    $root = New-Fixture 'S2'
    Edit-Fixture (Join-Path $root 'live\AGENTS.md') 'Stop-all' 'Halted'
    Edit-Fixture (Join-Path $root 'live\skills\harness-rules\SKILL.md') 'Stop-all' 'Halted'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S2 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S2 MARKER-MISSING-LIVE' ($r.Out -match 'MARKER-MISSING-LIVE') $r.Out
    Assert 'S2 names R-STOP-ALL' ($r.Out -match 'R-STOP-ALL') $r.Out

    # ---------------------------------------------------------------- S3
    Write-Host 'S3 marker missing canonical (AGENTS + skill) -> MARKER-MISSING-CANONICAL'
    $root = New-Fixture 'S3'
    Edit-Fixture (Join-Path $root 'repo\config\AGENTS.md') 'Shift-left' 'Later'
    Edit-Fixture (Join-Path $root 'repo\skills\harness-rules\SKILL.md') 'Shift-left' 'Later'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S3 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S3 MARKER-MISSING-CANONICAL' ($r.Out -match 'MARKER-MISSING-CANONICAL') $r.Out
    Assert 'S3 names R-SHIFT-LEFT' ($r.Out -match 'R-SHIFT-LEFT') $r.Out

    # ---------------------------------------------------------------- S4
    Write-Host 'S4 marker trimmed from live AGENTS but kept in live skill -> exit 0'
    $root = New-Fixture 'S4'
    Remove-FixtureLine (Join-Path $root 'live\AGENTS.md') '^4\. Dispatch-gate'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S4 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S4 no MARKER-MISSING-LIVE' ($r.Out -notmatch 'MARKER-MISSING-LIVE') $r.Out

    # ---------------------------------------------------------------- S5
    Write-Host 'S5 host pin in shipped AGENTS -> SHIPPED-HOST-PIN'
    $root = New-Fixture 'S5'
    Add-Content -LiteralPath (Join-Path $root 'repo\config\AGENTS.md') -Value "Host path C:\Users\tester\secret"
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S5 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S5 SHIPPED-HOST-PIN' ($r.Out -match 'SHIPPED-HOST-PIN') $r.Out

    # ---------------------------------------------------------------- S6
    Write-Host 'S6 resident prompt over cap -> RESIDENT-CAP'
    $root = New-Fixture 'S6'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root); MaxResidentBytes = 10 }
    Assert 'S6 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S6 RESIDENT-CAP' ($r.Out -match 'RESIDENT-CAP') $r.Out

    # ---------------------------------------------------------------- S7
    Write-Host 'S7 live-only line with no canonical coverage -> AGENTS-LIVE-ONLY'
    $root = New-Fixture 'S7'
    Add-Content -LiteralPath (Join-Path $root 'live\AGENTS.md') -Value 'Zebra quantum banjo unicycle.'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S7 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S7 AGENTS-LIVE-ONLY' ($r.Out -match 'AGENTS-LIVE-ONLY') $r.Out

    # ---------------------------------------------------------------- S8
    Write-Host 'S8 live-only host line is allowed -> exit 0'
    $root = New-Fixture 'S8'
    Add-Content -LiteralPath (Join-Path $root 'live\AGENTS.md') -Value 'Server http://127.0.0.1:9999 for this host.'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S8 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S8 host line counted' ($r.Out -match 'host=\d+') $r.Out

    # ---------------------------------------------------------------- S9
    Write-Host 'S9 live-only line covered by canonical tokens -> exit 0'
    $root = New-Fixture 'S9'
    Add-Content -LiteralPath (Join-Path $root 'live\AGENTS.md') -Value 'Independent verifier records stages 1-6 before complete.'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S9 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S9 no AGENTS-LIVE-ONLY' ($r.Out -notmatch 'AGENTS-LIVE-ONLY') $r.Out

    # ---------------------------------------------------------------- S10
    Write-Host 'S10 live-only skill line -> SKILL-LIVE-ONLY'
    $root = New-Fixture 'S10'
    Add-Content -LiteralPath (Join-Path $root 'live\skills\harness-rules\SKILL.md') -Value 'Unversioned orphan rule xyzzy.'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S10 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S10 SKILL-LIVE-ONLY' ($r.Out -match 'SKILL-LIVE-ONLY') $r.Out

    # ---------------------------------------------------------------- S11
    Write-Host 'S11 canonical-only skill line -> SKILL-CANON-ONLY'
    $root = New-Fixture 'S11'
    Add-Content -LiteralPath (Join-Path $root 'repo\skills\harness-rules\SKILL.md') -Value 'Versioned orphan rule plugh.'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S11 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S11 SKILL-CANON-ONLY' ($r.Out -match 'SKILL-CANON-ONLY') $r.Out

    # ---------------------------------------------------------------- S12
    Write-Host 'S12 live skill missing -> SKILL-LIVE-MISSING'
    $root = New-Fixture 'S12'
    Remove-Item -LiteralPath (Join-Path $root 'live\skills\harness-rules\SKILL.md') -Force
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S12 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S12 SKILL-LIVE-MISSING' ($r.Out -match 'SKILL-LIVE-MISSING') $r.Out

    # ---------------------------------------------------------------- S13
    Write-Host 'S13 canonical skill missing -> SKILL-SHIPPED-MISSING'
    $root = New-Fixture 'S13'
    Remove-Item -LiteralPath (Join-Path $root 'repo\skills\harness-rules\SKILL.md') -Force
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S13 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S13 SKILL-SHIPPED-MISSING' ($r.Out -match 'SKILL-SHIPPED-MISSING') $r.Out

    # ---------------------------------------------------------------- S14
    Write-Host 'S14 read-only: fixture hashes unchanged'
    $root = New-Fixture 'S14'
    $files = @(
        (Join-Path $root 'repo\config\AGENTS.md'),
        (Join-Path $root 'repo\skills\harness-rules\SKILL.md'),
        (Join-Path $root 'live\AGENTS.md'),
        (Join-Path $root 'live\skills\harness-rules\SKILL.md')
    )
    $before = @{}
    foreach ($f in $files) { $before[$f] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
    $null = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    $unchanged = $true
    foreach ($f in $files) { if ((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -ne $before[$f]) { $unchanged = $false } }
    Assert 'S14 all four files byte-identical' $unchanged

    # ---------------------------------------------------------------- S15
    Write-Host 'S15 -Json report shape'
    $root = New-Fixture 'S15'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root); Json = $true }
    $jsonOk = $false
    $obj = $null
    try { $obj = $r.Out | ConvertFrom-Json; $jsonOk = $true } catch { $jsonOk = $false }
    Assert 'S15 output parses as JSON' $jsonOk $r.Out
    if ($jsonOk) {
        Assert 'S15 ok=true' ($obj.ok -eq $true) ($obj.ok | Out-String)
        Assert 'S15 readOnly=true' ($obj.readOnly -eq $true) ($obj.readOnly | Out-String)
        Assert 'S15 16 markers' (@($obj.markers).Count -eq 16) (@($obj.markers).Count | Out-String)
        Assert 'S15 agents drift=0' ($obj.agents.drift -eq 0) ($obj.agents.drift | Out-String)
        Assert 'S15 exitCode 0' ($obj.exitCode -eq 0) ($obj.exitCode | Out-String)
    }

    # ---------------------------------------------------------------- S16
    Write-Host 'S16 advisory marker missing canonically -> warning only, exit 0'
    $root = New-Fixture 'S16'
    Edit-Fixture (Join-Path $root 'repo\config\AGENTS.md') 'merge-admission and ' ''
    Edit-Fixture (Join-Path $root 'repo\skills\harness-rules\SKILL.md') 'merge-admission and ' ''
    Edit-Fixture (Join-Path $root 'live\skills\harness-rules\SKILL.md') 'merge-admission and ' ''
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S16 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S16 warning for R-MERGE-ADMISSION' ($r.Out -match 'MARKER-MISSING-CANONICAL' -and $r.Out -match 'R-MERGE-ADMISSION') $r.Out
    Assert 'S16 no error' ($r.Out -notmatch '\[ERROR\]') $r.Out

    # ---------------------------------------------------------------- S17
    Write-Host 'S17 missing live root -> exit 2'
    $root = New-Fixture 'S17'
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Join-Path $root 'does-not-exist') }
    Assert 'S17 exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'S17 error message' ($r.Out -match 'live root not found') $r.Out

    # ---------------------------------------------------------------- S18
    Write-Host 'S18 missing shipped AGENTS.md -> exit 2'
    $root = New-Fixture 'S18'
    Remove-Item -LiteralPath (Join-Path $root 'repo\config\AGENTS.md') -Force
    $r = Invoke-Tool @{ Check = $true; RepoRoot = (Get-RepoPath $root); LiveRoot = (Get-LivePath $root) }
    Assert 'S18 exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'S18 error message' ($r.Out -match 'shipped AGENTS.md not found') $r.Out
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ('Failures: ' + ($script:Failures -join ', '))
    exit 1
}
exit 0
