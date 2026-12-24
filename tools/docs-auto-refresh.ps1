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

    -DryRun is strictly read-only: it never writes or removes any file
    (including the JSON report and handoff) and never invokes gh.

    The orchestrator picks up the pending handoff at the start of its loop,
    creates the linked board task, runs the dispatch gate, dispatches
    documenter with the compact brief, and gates completion via the
    independent verifier. No model tokens are spent on clean days.

.PARAMETER Root
    Repository root.

.PARAMETER DryRun
    Report only: do not write any file or invoke gh.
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
$bodyFile = Join-Path $Root '.harness/docs-drift-issue-body.md'

# -DryRun omits -ReportPath so the checker does not create the report file.
$checkArgs = @('-NoProfile', '-File', $checker, '-Root', $Root, '-Json')
if (-not $DryRun) { $checkArgs += @('-ReportPath', $reportPath) }
$raw = & pwsh @checkArgs 2>&1
$text = ($raw | Out-String)
$jsonStart = $text.IndexOf('{')
if ($jsonStart -lt 0) {
    "ERROR: drift checker produced no JSON: $($text.Substring(0, [Math]::Min(500, $text.Length)))"
    exit 2
}
$report = $text.Substring($jsonStart) | ConvertFrom-Json

if ($report.verdict -ne 'DRIFT') {
    if (-not $DryRun -and (Test-Path -LiteralPath $handoff)) { Remove-Item -LiteralPath $handoff -Force }
    exit 0
}

$summary = @($report.findings | ForEach-Object {
    "- [$($_.severity)/$($_.kind)] $($_.message) ($($_.evidence))"
}) -join "`n"
$title = 'README drift detected (daily check)'
$body = "Automated daily drift report (tools/docs-drift-check.ps1, verdict DRIFT, $($report.counts.high) high / $($report.counts.medium) medium):`n`n$summary`n`nAuto-refresh protocol: add linked board task, dispatch documenter with the compact report, gate via independent verifier."

if ($DryRun) {
    "[DRIFT-DRYRUN] $($report.counts.high) high / $($report.counts.medium) medium; read-only (no files written, no gh calls)"
    exit 1
}

$issueUrl = $null
$ghFailed = $false
try {
    # Remove any leftover issue body from a previous interrupted run.
    Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath $bodyFile -Value $body -Encoding UTF8
    $ghOut = & gh issue create --repo Blueblade11/oc-factory-whip --title $title --body-file $bodyFile 2>&1
    if ($LASTEXITCODE -ne 0) {
        "ERROR: gh issue create failed: $($ghOut | Out-String)"
        $ghFailed = $true
    }
    else {
        $issueUrl = ($ghOut | Select-Object -Last 1).Trim()
    }
}
finally {
    # D5: always remove the temporary issue body, including on gh failure.
    Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
}
if ($ghFailed) { exit 2 }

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
