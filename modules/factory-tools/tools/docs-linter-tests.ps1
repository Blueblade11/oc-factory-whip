#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for docs-linter.ps1 (T302, issue #346).

.DESCRIPTION
    Builds every fixture in a temporary directory (no repo files are read or
    written except the linter script itself). Covers size limits, stale-identifier
    threshold, historical-snapshot threshold, canonical-link requirement,
    canonical-record exclusion, -ExcludePath, -Json output and threshold overrides.

    Run with either edition:
      pwsh tools/docs-linter-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/docs-linter-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$linter = Join-Path $scriptDir 'docs-linter.ps1'
if (-not (Test-Path -LiteralPath $linter -PathType Leaf)) {
    Write-Error "docs-linter.ps1 not found: $linter"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('docs-linter-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-Fixture {
    param([string]$Name)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}
function Write-Md {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content)
}
function Invoke-Linter {
    param([string]$Root, [hashtable]$Params = @{})
    $out = & $linter -Root $Root @Params 2>&1 | Out-String -Width 4096
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}

try {
    Write-Host 'A. clean tree passes'
    $clean = New-Fixture 'clean'
    Write-Md (Join-Path $clean 'OSCAR_STATUS.md') "# Status`n`nCurrent repository state. See #346 and .harness/evidence/.`n"
    Write-Md (Join-Path $clean 'docs\guide.md') "# Guide`n`nLive guidance.`n"
    $r = Invoke-Linter $clean
    Assert 'A1 clean exit 0' ($r.Code -eq 0) $r.Output
    Assert 'A2 clean summary' ($r.Output -match '2 passed, 0 failed \(2 checked\)') $r.Output

    Write-Host 'B. byte size threshold'
    $bytes = New-Fixture 'bytes'
    Write-Md (Join-Path $bytes 'docs\big.md') ('# Big' + "`n" + ('x' * 25000))
    $r = Invoke-Linter $bytes
    Assert 'B1 over MaxBytes fails' ($r.Code -eq 1) $r.Output
    Assert 'B2 size violation reported' ($r.Output -match 'size \d+B > 24576B') $r.Output
    $r = Invoke-Linter $bytes @{ MaxBytes = 30000 }
    Assert 'B3 raised MaxBytes passes' ($r.Code -eq 0) $r.Output

    Write-Host 'C. line count threshold'
    $lines = New-Fixture 'lines'
    Write-Md (Join-Path $lines 'docs\tall.md') (('# H' + "`n") * 320)
    $r = Invoke-Linter $lines
    Assert 'C1 over MaxLines fails' ($r.Code -eq 1) $r.Output
    Assert 'C2 line violation reported' ($r.Output -match 'lines \d+ > 300') $r.Output

    Write-Host 'D. stale-identifier threshold and canonical-link requirement'
    $stale = New-Fixture 'stale'
    $body = "# Legacy`n`n" + ('swift-qwen4 ' * 5) + "`nSee #346 for canonical decision.`n"
    Write-Md (Join-Path $stale 'docs\legacy.md') $body
    $r = Invoke-Linter $stale
    Assert 'D1 stale refs over threshold fail' ($r.Code -eq 1) $r.Output
    Assert 'D2 stale violation reported' ($r.Output -match 'stale-refs 5 > 3') $r.Output
    $r = Invoke-Linter $stale @{ MaxStaleRefs = 5 }
    Assert 'D3 raised threshold passes with canonical link' ($r.Code -eq 0) $r.Output
    Write-Md (Join-Path $stale 'docs\nolink.md') "# Legacy`n`nswift-qwen4 note without any canonical reference.`n"
    $r = Invoke-Linter $stale @{ MaxStaleRefs = 5 }
    Assert 'D4 stale narration without canonical link fails' ($r.Code -eq 1 -and $r.Output -match 'without canonical link') $r.Output

    Write-Host 'E. historical snapshot markers'
    $snap = New-Fixture 'snap'
    $snapBody = "# Status`n`n## Historical snapshot - 2026-12-15`n`n## Historical snapshot - 2026-12-16`n`nSee https://github.com/Blueblade11/oc-factory-whip/issues/346.`n"
    Write-Md (Join-Path $snap 'STATUS.md') $snapBody
    $r = Invoke-Linter $snap
    Assert 'E1 multiple snapshots fail' ($r.Code -eq 1) $r.Output
    Assert 'E2 snapshot violation reported' ($r.Output -match 'snapshot-markers 2 > 1') $r.Output

    Write-Host 'F. canonical records are excluded and never failed'
    $canon = New-Fixture 'canon'
    $huge = '# Canonical' + "`n" + ('swift-qwen4 ollama ' * 100) + "`n## Historical snapshot`n## Historical snapshot`n"
    Write-Md (Join-Path $canon '.harness\DECISIONS.md') $huge
    Write-Md (Join-Path $canon '.harness\evidence\T001\record.json.md') $huge
    Write-Md (Join-Path $canon '.harness\journal.jsonl.md') $huge
    Write-Md (Join-Path $canon 'docs\DECISIONS.md') $huge
    Write-Md (Join-Path $canon 'docs\investigation\foo\DECISIONS.md') $huge
    Write-Md (Join-Path $canon 'orchestration\harness\HARNESS_AUDIT_REPORT.md') $huge
    # T1130 (#1133): archival canonical reference/deliverable records.
    Write-Md (Join-Path $canon 'docs\investigation\861-capability-matrix.md') $huge
    Write-Md (Join-Path $canon 'docs\workflow\worker-model-allocation.md') $huge
    Write-Md (Join-Path $canon 'docs\ok.md') "# OK`n"
    $r = Invoke-Linter $canon
    Assert 'F1 canonical records skipped, clean doc passes' ($r.Code -eq 0 -and $r.Output -match '1 passed, 0 failed \(1 checked\)') $r.Output
    Assert 'F2 T1130 archival reference records excluded (capability matrix, worker-model allocation)' ($r.Code -eq 0 -and $r.Output -notmatch '861-capability-matrix|worker-model-allocation') $r.Output

    Write-Host 'G. -ExcludePath and -Json'
    $ex = New-Fixture 'exclude'
    Write-Md (Join-Path $ex 'docs\skip.md') ('# Skip' + "`n" + ('x' * 25000))
    Write-Md (Join-Path $ex 'docs\keep.md') "# Keep`n"
    $r = Invoke-Linter $ex @{ ExcludePath = 'docs/skip.md' }
    Assert 'G1 -ExcludePath skips named file' ($r.Code -eq 0 -and $r.Output -match '1 passed, 0 failed \(1 checked\)') $r.Output
    $r = Invoke-Linter $ex @{ Json = $true }
    $parsed = $null
    try { $parsed = $r.Output | ConvertFrom-Json } catch { $parsed = $null }
    Assert 'G2 -Json parses with thresholds' ($null -ne $parsed -and $parsed.Thresholds.MaxBytes -eq 24576 -and $parsed.Failed -eq 1) $r.Output

    Write-Host 'H. missing root fails closed with exit 2'
    $r = Invoke-Linter (Join-Path $work 'does-not-exist')
    Assert 'H1 missing root exit 2' ($r.Code -eq 2) $r.Output
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("docs-linter-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
