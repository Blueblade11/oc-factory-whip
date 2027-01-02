#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/agents-invariant-lint.ps1 (T1014 / #985).

.DESCRIPTION
    Builds a fixture repo under TEMP (never writes to the live repository).
    Covers: real-repo clean pass, mirror drift, each required invariant phrase,
    forbidden phrasing, decision-id resolution (valid + dangling), trigger doc
    resolution, mechanical hook presence, inference-server kill cmdlet scan,
    JSON output and missing-root usage error.

    Run with either edition:
      pwsh -NoProfile -File tools/agents-invariant-lint-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/agents-invariant-lint-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$lint = Join-Path $scriptDir 'agents-invariant-lint.ps1'
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
if (-not (Test-Path -LiteralPath $lint -PathType Leaf)) {
    Write-Error "agents-invariant-lint.ps1 not found: $lint"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Lint {
    param([hashtable]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $lint @Arguments 2>&1 6>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Output = $out; Json = $parsed }
}

function Get-Check {
    param($Result, [string]$Id)
    if ($null -eq $Result.Json) { return $null }
    return @($Result.Json.checks | Where-Object { $_.id -eq $Id } | Select-Object -First 1)
}

$work = Join-Path $env:TEMP ('agents-invariant-lint-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-Text {
    param([string]$Relative, [string]$Content)
    $full = Join-Path $work $Relative
    $dir = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    [System.IO.File]::WriteAllText($full, $Content, (New-Object System.Text.UTF8Encoding($false)))
    return $full
}

try {
    Write-Host 'agents-invariant-lint tests:'

    # A. real repo clean pass + JSON shape.
    $clean = Invoke-Lint @{ Root = $repoRoot; Json = $true }
    Assert 'A1 real repo passes' ($clean.Code -eq 0 -and $null -ne $clean.Json -and $clean.Json.status -eq 'PASS') $clean.Output
    $ids = @()
    if ($null -ne $clean.Json) { $ids = @($clean.Json.checks | ForEach-Object { $_.id }) }
    $missingIds = @('C1','C3','C4','C5','C6','C7','I1','I2','I3','I4','I5','I6','I7','I8','L1') | Where-Object { $ids -notcontains $_ }
    Assert 'A2 all check ids present' ($missingIds.Count -eq 0) ($missingIds -join ',')

    # Build clean fixture from the canonical AGENTS.md.
    $canonical = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'config/AGENTS.md'))
    Write-Text 'config/AGENTS.md' $canonical | Out-Null
    Write-Text 'modules/factory-config/config/AGENTS.md' $canonical | Out-Null
    # T1028/#991: harness-owner-lease.md is now named in a trigger line and
    # D-248 in invariant 8, so the fixture carries both.
    foreach ($doc in @('worker-model-allocation.md', 'autonomous-merge-policy.md', 'owner-decisions.md', 'harness-token-hygiene.md', 'context-budget.md', 'credential-safe-diagnostics.md', 'harness-owner-lease.md')) {
        Write-Text "docs/workflow/$doc" '# stub' | Out-Null
    }
    Write-Text 'docs/DECISIONS.md' ("## D-001 - stub decision`r`n## D-248 - stub decision") | Out-Null
    foreach ($hook in @('tools/context-budget-lint.ps1', 'tools/rules-token-audit.ps1', 'tools/root-module-drift-guard.ps1',
                        'tools/basalt-residency-guard.ps1', 'tools/config-edit-guard.ps1', 'tools/dispatch-gate.ps1',
                        'skills/harness-rules/SKILL.md', 'docs/workflow/windows-defender-guidance.md')) {
        Write-Text $hook '# stub' | Out-Null
    }
    $fixture = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'A3 clean fixture passes' ($fixture.Code -eq 0 -and $fixture.Json.status -eq 'PASS') $fixture.Output

    # B1: mirror drift fails C1.
    Write-Text 'modules/factory-config/config/AGENTS.md' ($canonical + "`r`nDRIFT") | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B1 mirror drift fails C1' ($r.Code -eq 1 -and (Get-Check $r 'C1').status -eq 'FAIL') $r.Output
    Write-Text 'modules/factory-config/config/AGENTS.md' $canonical | Out-Null

    # B2: removing a required invariant line fails I7 (and I1..I6, L1 stay PASS).
    $weakened = ($canonical -split "`r?`n" | Where-Object { $_ -notmatch '^\d+\. \*\*Owner presence' }) -join "`r`n"
    Write-Text 'config/AGENTS.md' $weakened | Out-Null
    Write-Text 'modules/factory-config/config/AGENTS.md' $weakened | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B2 deleted invariant 7 fails I7' ($r.Code -eq 1 -and (Get-Check $r 'I7').status -eq 'FAIL' -and (Get-Check $r 'I1').status -eq 'PASS') $r.Output

    # B2b: removing the conflict-contention invariant line fails I8 (T1376/#1376 supersedes lease-contention T1028/#991).
    $weakened8 = ($canonical -split "`r?`n" | Where-Object { $_ -notmatch '^\d+\. \*\*Conflict contention' }) -join "`r`n"
    Write-Text 'config/AGENTS.md' $weakened8 | Out-Null
    Write-Text 'modules/factory-config/config/AGENTS.md' $weakened8 | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B2b deleted invariant 8 fails I8' ($r.Code -eq 1 -and (Get-Check $r 'I8').status -eq 'FAIL' -and (Get-Check $r 'I7').status -eq 'PASS') $r.Output

    # B3: forbidden gate-bypass phrasing fails C3.
    $badPhrase = $weakened + "`r`nYou may bypass the dispatch gate.`r`n"
    Write-Text 'config/AGENTS.md' $badPhrase | Out-Null
    Write-Text 'modules/factory-config/config/AGENTS.md' $badPhrase | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B3 forbidden bypass phrasing fails C3' ($r.Code -eq 1 -and (Get-Check $r 'C3').status -eq 'FAIL') $r.Output

    # B4: decision-id references resolve (valid vs dangling).
    foreach ($id in @('D-001', 'D-99999')) {
        $withRef = $canonical + "`r`nSee $id for details.`r`n"
        Write-Text 'config/AGENTS.md' $withRef | Out-Null
        Write-Text 'modules/factory-config/config/AGENTS.md' $withRef | Out-Null
        $r = Invoke-Lint @{ Root = $work; Json = $true }
        $c4 = Get-Check $r 'C4'
        if ($id -eq 'D-001') {
            Assert 'B4a valid decision-id resolves' ($r.Code -eq 0 -and $c4.status -eq 'PASS') $r.Output
        }
        else {
            Assert 'B4b dangling decision-id fails C4' ($r.Code -eq 1 -and $c4.status -eq 'FAIL') $r.Output
        }
    }
    Write-Text 'config/AGENTS.md' $canonical | Out-Null
    Write-Text 'modules/factory-config/config/AGENTS.md' $canonical | Out-Null

    # B5: missing trigger doc fails C5.
    Remove-Item -LiteralPath (Join-Path $work 'docs/workflow/credential-safe-diagnostics.md') -Force
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B5 missing trigger doc fails C5' ($r.Code -eq 1 -and (Get-Check $r 'C5').status -eq 'FAIL') $r.Output
    Write-Text 'docs/workflow/credential-safe-diagnostics.md' '# stub' | Out-Null

    # B6: missing mechanical hook fails C6.
    Remove-Item -LiteralPath (Join-Path $work 'tools/dispatch-gate.ps1') -Force
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B6 missing mechanical hook fails C6' ($r.Code -eq 1 -and (Get-Check $r 'C6').status -eq 'FAIL') $r.Output
    Write-Text 'tools/dispatch-gate.ps1' '# stub' | Out-Null

    # B7: process-kill cmdlet targeting inference server fails C7.
    Write-Text 'tools/rogue.ps1' 'Stop-Process -Name Basalt-Ada -Force' | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B7 inference-server kill cmdlet fails C7' ($r.Code -eq 1 -and (Get-Check $r 'C7').status -eq 'FAIL') $r.Output
    Remove-Item -LiteralPath (Join-Path $work 'tools/rogue.ps1') -Force
    Write-Text 'tools/rogue2.ps1' 'Set-Service -Name WinDefend -StartupType Disabled' | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B7b Defender disable cmdlet fails C7' ($r.Code -eq 1 -and (Get-Check $r 'C7').status -eq 'FAIL') $r.Output
    Remove-Item -LiteralPath (Join-Path $work 'tools/rogue2.ps1') -Force

    # B11: narrow C7 exemption for the static forbidden-op detector (T1111/#1087).
    # Copy the real detector into the fixture: it must pass C7; a real
    # Stop-Process call in another shipped script must still fail C7.
    Copy-Item -LiteralPath (Join-Path $scriptDir 'defender-forbidden-op-guard.ps1') -Destination (Join-Path $work 'tools/defender-forbidden-op-guard.ps1') -Force
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B11a static forbidden-op detector passes C7' ($r.Code -eq 0 -and (Get-Check $r 'C7').status -eq 'PASS') $r.Output
    Write-Text 'tools/rogue3.ps1' 'Stop-Process -Name Basalt-Ada -Force' | Out-Null
    $r = Invoke-Lint @{ Root = $work; Json = $true }
    Assert 'B11b real Stop-Process still fails C7' ($r.Code -eq 1 -and (Get-Check $r 'C7').status -eq 'FAIL') $r.Output
    Remove-Item -LiteralPath (Join-Path $work 'tools/rogue3.ps1') -Force
    Remove-Item -LiteralPath (Join-Path $work 'tools/defender-forbidden-op-guard.ps1') -Force

    # B8: usage error on missing root.
    $r = Invoke-Lint @{ Root = (Join-Path $work 'does-not-exist'); Json = $true }
    Assert 'B8 missing root exits 2' ($r.Code -eq 2) $r.Output

    # B9: plain-text output includes summary.
    $r = Invoke-Lint @{ Root = $repoRoot }
    Assert 'B9 plain output summary' ($r.Code -eq 0 -and $r.Output -match 'agents-invariant-lint: PASS') $r.Output

    # B10: -FailOnFindings promotion (T1014 follow-up). Default is advisory:
    # a finding exits 0 with an ADVISORY line; with the switch it exits 1.
    Remove-Item -LiteralPath (Join-Path $work 'tools/dispatch-gate.ps1') -Force
    $r = Invoke-Lint @{ Root = $work }
    Assert 'B10a default is fail-closed on findings (exit 1)' ($r.Code -eq 1) $r.Code
    $r = Invoke-Lint @{ Root = $work; FailOnFindings = $true }
    Assert 'B10b -FailOnFindings fails closed on findings' ($r.Code -eq 1) $r.Code
    $r = Invoke-Lint @{ Root = $work; Advisory = $true }
    Assert 'B10c -Advisory burn-in exits 0 with ADVISORY line' ($r.Code -eq 0 -and ([string]$r.Output).Contains('ADVISORY')) ("code=$($r.Code) tail=" + [string]::Join('|', @($r.Output -split "`n" | Select-Object -Last 2)))
    $r = Invoke-Lint @{ Root = $work; Advisory = $true; Json = $true }
    Assert 'B10d -Advisory JSON stays valid and exit 0' ($r.Code -eq 0 -and $null -ne $r.Json -and (Get-Check $r 'C6').status -eq 'FAIL') $r.Output
    $r = Invoke-Lint @{ Root = $work; Advisory = $true; FailOnFindings = $true }
    Assert 'B10e -FailOnFindings wins over -Advisory' ($r.Code -eq 1) $r.Code
    Write-Text 'tools/dispatch-gate.ps1' '# stub' | Out-Null
    $r = Invoke-Lint @{ Root = $work; FailOnFindings = $true }
    Assert 'B10f -FailOnFindings passes clean root' ($r.Code -eq 0) $r.Code
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
