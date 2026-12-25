#Requires -Version 5.1
<#
.SYNOPSIS
    Daily zero-token README drift check + issue-first handoff.

.DESCRIPTION
    Runs tools/docs-drift-check.ps1 deterministically (no inference).
    - CLEAN / MINOR: clears any pending handoff, exits 0 silently.
    - DRIFT: files a GitHub issue (issue-first policy), writes a compact
      .harness/docs-drift-pending.json handoff for the orchestrator to
      dispatch a documenter, and exits 1.

    The orchestrator picks up the pending handoff at the start of its loop,
    creates the linked board task, runs the dispatch gate, dispatches
    documenter with the compact brief, and gates completion via the
    independent verifier. No model tokens are spent on clean days.

.PARAMETER Root
    Repository root.

.PARAMETER DryRun
    Do not create a GitHub issue or write the handoff (report only).
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

$checker = Join-Path $PSScriptRoot 'docs-drift-check.ps1'
$handoff = Join-Path $Root '.harness/docs-drift-pending.json'
$reportPath = Join-Path $Root '.harness/docs-drift-report.json'

$raw = & pwsh -NoProfile -File $checker -Root $Root -Json -ReportPath $reportPath 2>&1
$code = $LASTEXITCODE
$text = ($raw | Out-String)
$jsonStart = $text.IndexOf('{')
if ($jsonStart -lt 0) {
    "ERROR: drift checker produced no JSON: $($text.Substring(0, [Math]::Min(500, $text.Length)))"
    exit 2
}
$report = $text.Substring($jsonStart) | ConvertFrom-Json

if ($report.verdict -ne 'DRIFT') {
    if (Test-Path -LiteralPath $handoff) { Remove-Item -LiteralPath $handoff -Force }
    exit 0
}

$summary = @($report.findings | ForEach-Object {
    "- [$($_.severity)/$($_.kind)] $($_.message) ($($_.evidence))"
}) -join "`n"
$title = 'README drift detected (daily check)'
$body = "Automated daily drift report (tools/docs-drift-check.ps1, verdict DRIFT, $($report.counts.high) high / $($report.counts.medium) medium):`n`n$summary`n`nAuto-refresh protocol: add linked board task, dispatch documenter with the compact report, gate via independent verifier."

$issueUrl = $null
if (-not $DryRun) {
    $bodyFile = Join-Path $Root '.harness/docs-drift-issue-body.md'
    Set-Content -LiteralPath $bodyFile -Value $body -Encoding UTF8
    $ghOut = & gh issue create --repo Blueblade11/oc-factory-whip --title $title --body-file $bodyFile 2>&1
    if ($LASTEXITCODE -ne 0) {
        "ERROR: gh issue create failed: $($ghOut | Out-String)"
        exit 2
    }
    $issueUrl = ($ghOut | Select-Object -Last 1).Trim()
    Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
}

$handoffObj = [ordered]@{
    createdAt = (Get-Date).ToUniversalTime().ToString('o')
    issueUrl = $issueUrl
    verdict = $report.verdict
    counts = $report.counts
    summary = $summary
    reportPath = $reportPath
    action = 'Add linked .harness board task, run tools/dispatch-gate.ps1, dispatch documenter with compact summary, gate via independent verifier (stages 1,2,6), then close issue.'
}
$handoffObj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $handoff -Encoding UTF8
"[DRIFT] $($report.counts.high) high / $($report.counts.medium) medium; issue=$issueUrl; handoff=$handoff"
exit 1
