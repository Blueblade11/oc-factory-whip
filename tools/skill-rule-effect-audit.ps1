#Requires -Version 7.0
<#
.SYNOPSIS
    Deterministic signals per skill/rule window: token delta, verify-fail/reopen/revert counts, gate-hit counts (T005 / #1094).

.DESCRIPTION
    Reads a JSON window report (schema skill-rule-effect/v1) and emits per-skill/rule
    deterministic signals. Rules showing no measurable effect are pruning candidates,
    but only via owner-reviewed issue/PR with safety classification recorded.
    Never auto-deletes guardrails: stop-all, G7, human-auth, lease.

    Exit codes:
      0 = report emitted, no prune candidates
      1 = prune candidates found
      2 = usage / IO / parse / schema error
#>
[CmdletBinding()]
param(
    [string]$WindowPath = '',
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Schema = 'skill-rule-effect/v1'
$script:Guardrails = @('stop-all','G7','human-auth','lease')

if ([string]::IsNullOrWhiteSpace($WindowPath)) {
    Write-Host 'skill-rule-effect-audit: FAIL - -WindowPath is required'
    exit 2
}
if (-not (Test-Path -LiteralPath $WindowPath)) {
    Write-Host "skill-rule-effect-audit: FAIL - window file not found: $WindowPath"
    exit 2
}

try {
    $raw = Get-Content -LiteralPath $WindowPath -Raw
    $doc = $raw | ConvertFrom-Json
} catch {
    Write-Host "skill-rule-effect-audit: FAIL - parse error: $_"
    exit 2
}
if ($null -eq $doc -or [string]$doc.schema -ne $script:Schema) {
    Write-Host "skill-rule-effect-audit: FAIL - expected schema $($script:Schema)"
    exit 2
}

$entries = @($doc.entries)
$report = @()
$candidates = @()
foreach ($e in $entries) {
    $name = [string]$e.name
    $tokenDelta = [int]$e.tokenDelta
    $verifyFail = [int]$e.verifyFailCount
    $reopen = [int]$e.reopenCount
    $revert = [int]$e.revertCount
    $gateHit = [int]$e.gateHitCount
    $effect = ($tokenDelta -ne 0) -or ($verifyFail -gt 0) -or ($reopen -gt 0) -or ($revert -gt 0) -or ($gateHit -gt 0)
    $guardrail = $script:Guardrails -contains $name
    $candidate = (-not $effect) -and (-not $guardrail)
    if ($candidate) { $candidates += $name }
    $report += [ordered]@{
        name = $name
        tokenDelta = $tokenDelta
        verifyFailCount = $verifyFail
        reopenCount = $reopen
        revertCount = $revert
        gateHitCount = $gateHit
        hasEffect = $effect
        guardrail = $guardrail
        pruneCandidate = $candidate
    }
}

if ($Json) {
    $out = [ordered]@{
        schema = $script:Schema
        window = [string]$doc.window
        entries = @($report)
        pruneCandidates = @($candidates)
    }
    Write-Output ($out | ConvertTo-Json -Depth 6)
    if ($candidates.Count -gt 0) { exit 1 }
    exit 0
}

Write-Host "skill-rule-effect-audit: window $([string]$doc.window) ($($entries.Count) entries)"
foreach ($r in $report) {
    Write-Host "  $($r.name): tokenDelta=$($r.tokenDelta) verifyFail=$($r.verifyFailCount) reopen=$($r.reopenCount) revert=$($r.revertCount) gateHit=$($r.gateHitCount) effect=$($r.hasEffect) candidate=$($r.pruneCandidate)"
}
if ($candidates.Count -gt 0) {
    Write-Host "skill-rule-effect-audit: $($candidates.Count) prune candidate(s): $($candidates -join ', ')"
    exit 1
}
Write-Host 'skill-rule-effect-audit: OK - no prune candidates'
exit 0