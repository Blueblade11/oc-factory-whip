#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/advisory-ledger.ps1 + tools/advisory-action-guard.ps1
    (T1140 / #1152, bridge for #1095).

.DESCRIPTION
    Builds a fixture root under TEMP and drives both scripts as child
    processes. Covers: record writes (id, tool, payload_hash, ts), record is
    idempotent (no duplicate open entry), resolve requires action_ref or
    no_action_reason, resolve closes an entry, guard flags an open entry past
    TTL, guard passes for fresh/resolved/actioned entries, -CheckOnly/read
    leaves the ledger untouched (idempotent consumer), -Summary prints the
    actionable list, JSON output, and usage errors.

    Run with either edition:
      pwsh -NoProfile -File tools/advisory-action-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ledgerScript = Join-Path $scriptDir 'advisory-ledger.ps1'
$guardScript = Join-Path $scriptDir 'advisory-action-guard.ps1'

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Script {
    param([string]$Path, [hashtable]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $Path @Arguments 2>&1 6>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Output = $out; Json = $parsed }
}

$work = Join-Path $env:TEMP ('advisory-action-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    $ledger = Join-Path $work '.harness/state/advisory-ledger.json'

    # A1: record writes the entry fields (id, tool, payload_hash, ts).
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'record'; Tool = 'context-budget-lint'; PayloadHash = 'abc123def456789'; TtlHours = 24; Json = $true }
    Assert 'A1 record returns created' ($r.Code -eq 0 -and $r.Json.verdict -eq 'recorded' -and $r.Json.created -eq $true) $r.Output
    Assert 'A1b ledger file written' (Test-Path -LiteralPath $ledger -PathType Leaf) ''
    $raw = Get-Content -LiteralPath $ledger -Raw
    $doc = $raw | ConvertFrom-Json
    $e0 = @($doc.entries)[0]
    Assert 'A1c entry has id/tool/payload_hash/ts' (
        [string]$e0.id -eq 'context-budget-lint::abc123def456' -and
        [string]$e0.tool -eq 'context-budget-lint' -and
        [string]$e0.payload_hash -eq 'abc123def456789' -and
        -not [string]::IsNullOrWhiteSpace([string]$e0.ts) -and
        [string]$e0.status -eq 'open') $raw

    # A2: idempotent -- a second record of the same payload dedupes.
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'record'; Tool = 'context-budget-lint'; PayloadHash = 'abc123def456789'; TtlHours = 24; Json = $true }
    Assert 'A2 duplicate record dedupes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'dedupe' -and $r.Json.created -eq $false) $r.Output
    $doc = (Get-Content -LiteralPath $ledger -Raw) | ConvertFrom-Json
    Assert 'A2b no duplicate entry created' (@($doc.entries).Count -eq 1) ("count=" + @($doc.entries).Count)

    # A3: guard flags an open entry past its TTL.
    $nowPast = (Get-Date).ToUniversalTime().AddHours(48).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $r = Invoke-Script $guardScript @{ Root = $work; Now = $nowPast; Json = $true }
    Assert 'A3 guard flags overdue open entry' ($r.Code -eq 1 -and $r.Json.status -eq 'FAIL' -and @($r.Json.overdue).Count -eq 1) $r.Output

    # A4: guard passes when the entry is fresh (inside TTL).
    $r = Invoke-Script $guardScript @{ Root = $work; Json = $true }
    Assert 'A4 guard passes fresh entry' ($r.Code -eq 0 -and $r.Json.status -eq 'PASS') $r.Output

    # A5: resolve requires an action_ref or a no_action_reason (no silent close).
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'resolve'; Id = 'context-budget-lint::abc123def456'; Json = $true }
    Assert 'A5 resolve without action or reason fails' ($r.Code -eq 1 -and $r.Output -match 'requires -ActionRef or -NoActionReason') $r.Output

    # A6: guard is side-effect-free (idempotent consumer): -Summary never mutates the ledger.
    $before = [System.IO.File]::ReadAllText($ledger)
    $r = Invoke-Script $guardScript @{ Root = $work; Now = $nowPast; Summary = $true }
    $after = [System.IO.File]::ReadAllText($ledger)
    Assert 'A6 guard does not mutate the ledger' ($before -eq $after) ''
    Assert 'A6b guard -Summary prints actionable list' ($r.Code -eq 1 -and $r.Output -match 'ACTION REQUIRED') $r.Output

    # A7: resolve with action_ref closes the entry and the guard passes even past TTL.
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'resolve'; Id = 'context-budget-lint::abc123def456'; ActionRef = '#1152'; Json = $true }
    Assert 'A7 resolve with action_ref closes entry' ($r.Code -eq 0 -and $r.Json.verdict -eq 'resolved') $r.Output
    $r = Invoke-Script $guardScript @{ Root = $work; Now = $nowPast; Json = $true }
    Assert 'A7b resolved entry no longer overdue' ($r.Code -eq 0 -and $r.Json.status -eq 'PASS' -and $r.Json.resolved -eq 1) $r.Output

    # A8: resolve with no_action_reason also closes (explicit no-action + reason).
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'record'; Tool = 'rules-token-audit'; PayloadHash = 'fff000111222333'; TtlHours = 1; Json = $true }
    Assert 'A8 record second entry' ($r.Code -eq 0 -and $r.Json.created -eq $true) $r.Output
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'resolve'; Id = 'rules-token-audit::fff000111222'; NoActionReason = 'informational only; no drift'; Json = $true }
    Assert 'A8b resolve with no_action_reason closes entry' ($r.Code -eq 0 -and $r.Json.verdict -eq 'resolved') $r.Output

    # A9: missing ledger file -> guard passes (nothing overdue) and is read-only.
    $emptyRoot = Join-Path $work 'empty'
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    $r = Invoke-Script $guardScript @{ Root = $emptyRoot; Json = $true }
    Assert 'A9 absent ledger passes' ($r.Code -eq 0 -and $r.Json.status -eq 'PASS') $r.Output
    Assert 'A9b absent ledger not created' (-not (Test-Path -LiteralPath (Join-Path $emptyRoot '.harness/state/advisory-ledger.json'))) ''

    # A10: usage errors.
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'bogus' }
    Assert 'A10 unknown verb exits 1' ($r.Code -eq 1) $r.Output
    $r = Invoke-Script $ledgerScript @{ Root = $work; Verb = 'record'; Tool = 'x' }
    Assert 'A10b record without payload hash exits 1' ($r.Code -eq 1) $r.Output
    $r = Invoke-Script $guardScript @{ Root = (Join-Path $work 'does-not-exist') }
    Assert 'A10c missing root exits 2' ($r.Code -eq 2) $r.Output

    # A11: -DryRun record writes nothing.
    $dryRoot = Join-Path $work 'dry'
    New-Item -ItemType Directory -Force -Path $dryRoot | Out-Null
    $r = Invoke-Script $ledgerScript @{ Root = $dryRoot; Verb = 'record'; Tool = 'dry-demo'; PayloadHash = 'aaa111bbb222'; TtlHours = 1; DryRun = $true; Json = $true }
    Assert 'A11 -DryRun records without writing' ($r.Code -eq 0 -and $r.Json.verdict -eq 'recorded' -and -not (Test-Path -LiteralPath (Join-Path $dryRoot '.harness/state/advisory-ledger.json'))) $r.Output
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
