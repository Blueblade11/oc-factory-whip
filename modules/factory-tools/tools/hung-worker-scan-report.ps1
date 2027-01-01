#Requires -Version 5.1
<#
.SYNOPSIS
    Scheduled report-only hung-worker scan runner (T408 / #500).

.DESCRIPTION
    Zero-token deterministic wrapper around hung-worker-scanner.ps1 for a
    periodic scheduler entry (OpenCode shell cron, or the optional Windows
    Scheduled Task installed by hung-worker-scan-scheduler.ps1).

    Each run:
      1. executes the scanner in its deterministic report-only mode (-Json,
         no live process snapshot, no heuristic signals, no inference);
      2. writes the full scanner JSON report to <OutDir>\latest.json;
      3. appends one compact JSON evidence record to <OutDir>\history.jsonl
         (one JSON object per line: run_at, cadence, scanner verdict/exit,
         severity counts, suspects, input errors, findings, boundary flags);
      4. prints one summary line (or the evidence record with -Json).

    The runner never terminates processes, never interrupts sessions and never
    mutates the board, the budget ledger or the journal. The ONLY files it
    writes are latest.json and history.jsonl under -OutDir (nothing at all
    with -DryRun). No network, no gh, no model calls.

    Cadence is owned by the scheduler entry (config/cron-registry.json, cron
    name hung-worker-scan-report, every 15 minutes). -CadenceMinutes is recorded
    in each evidence record so consumers can reason about coverage gaps.

.PARAMETER Project
    Project/factory root containing .harness/ and orchestration/ (default:
    the root resolved from this script's dual layout: <root>\tools on a live
    install, <repo>\modules\factory-tools\tools in a checkout).

.PARAMETER HarnessDir
    Explicit .harness directory forwarded to the scanner.

.PARAMETER TasksPath
    Explicit tasks.json path forwarded to the scanner (fixtures/tests).

.PARAMETER JournalPath
    Explicit journal.jsonl path forwarded to the scanner (fixtures/tests).

.PARAMETER BudgetPath
    Explicit agent-budget state path forwarded to the scanner. Default:
    $env:AGENT_BUDGET_STATE_PATH, else <Project>\orchestration\state\agent-budget.json.

.PARAMETER OutDir
    Evidence directory (default: <Project>\.harness\evidence\hung-worker-scan).
    Relative paths resolve against -Project.

.PARAMETER Now
    ISO-8601 reference time forwarded to the scanner (deterministic output and
    ages). Default: current UTC time.

.PARAMETER CadenceMinutes
    Expected scheduler cadence in minutes (default 15, the cron registry value;
    issue range 10-15). Recorded only; the scheduler owns the actual cadence.

.PARAMETER AssignedStaleMinutes
    Forwarded to the scanner (default 60).

.PARAMETER InProgressStaleMinutes
    Forwarded to the scanner (default 180).

.PARAMETER JournalStaleMinutes
    Forwarded to the scanner (default 120).

.PARAMETER DryRun
    Run the scan and print the summary/record, but write no evidence files and
    create no directory.

.PARAMETER Json
    Print the compact evidence record as JSON to stdout instead of the summary
    line. Evidence files are still written unless -DryRun is also set.

.PARAMETER Quiet
    Suppress the stdout summary line.

.EXAMPLE
    pwsh -NoProfile -File tools/hung-worker-scan-report.ps1

.EXAMPLE
    pwsh -NoProfile -File tools/hung-worker-scan-report.ps1 -Project D:\fixture -DryRun -Json

.OUTPUTS
    Exit 0 = scan completed and evidence written (verdict ok/attention/suspected-hung).
    Exit 1 = scan completed and evidence written, but the scanner reported input-error.
    Exit 2 = fatal (scanner missing, unparsable scanner output, evidence write failed, bad arguments).

.NOTES
    Report-only and zero-inference by construction. Windows PowerShell 5.1 and
    PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$HarnessDir = '',
    [string]$TasksPath = '',
    [string]$JournalPath = '',
    [string]$BudgetPath = '',
    [string]$OutDir = '',
    [string]$Now = '',
    [int]$CadenceMinutes = 15,
    [int]$AssignedStaleMinutes = 60,
    [int]$InProgressStaleMinutes = 180,
    [int]$JournalStaleMinutes = 120,
    [switch]$DryRun,
    [switch]$Json,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-HwsrRepoRoot {
    # Dual layout, same heuristic as hung-worker-scanner.ps1:
    #   live install  : <root>\tools                       -> <root>
    #   module source : <repo>\modules\factory-tools\tools -> <repo>
    param([string]$ScriptRoot)
    $root = Split-Path -Parent $ScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'orchestration'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'orchestration')) { $root = $candidate }
    }
    return $root
}

function Resolve-HwsrPath {
    param([string]$Path, [string]$Base)
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path $Base $Path))
}

function Get-HwsrIso {
    # Normalizes a JSON timestamp back to round-trip ISO UTC. PS7
    # ConvertFrom-Json materializes ISO strings as [datetime], so a plain
    # [string] cast would emit a culture-formatted value; PS5.1 keeps strings.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        $dt = [datetime]$Value
        if ($dt.Kind -eq [System.DateTimeKind]::Utc) { return $dt.ToString('o') }
        if ($dt.Kind -eq [System.DateTimeKind]::Local) { return $dt.ToUniversalTime().ToString('o') }
        return [datetime]::SpecifyKind($dt, [System.DateTimeKind]::Utc).ToString('o')
    }
    return [string]$Value
}

function New-HwsrBoundary {
    return [ordered]@{
        report_only         = $true
        board_mutation      = $false
        budget_mutation     = $false
        journal_mutation    = $false
        session_interrupt   = $false
        process_termination = $false
    }
}

function Write-HwsrEvidence {
    # Writes only inside the evidence directory: latest.json (full report
    # snapshot) plus one appended JSONL line in history.jsonl.
    param([string]$Dir, $Record, [string]$LatestJson)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    }
    if ($LatestJson) {
        [System.IO.File]::WriteAllText((Join-Path $Dir 'latest.json'), $LatestJson, $script:Utf8NoBom)
    }
    $line = ($Record | ConvertTo-Json -Depth 8 -Compress)
    [System.IO.File]::AppendAllText((Join-Path $Dir 'history.jsonl'), $line + "`n", $script:Utf8NoBom)
}

function New-HwsrEvidenceRecord {
    param($Report, [int]$ScannerExitCode, [int]$Cadence, [bool]$IsDryRun)
    $findings = New-Object 'System.Collections.Generic.List[object]'
    foreach ($f in @($Report.findings)) {
        if ($null -eq $f) { continue }
        $findings.Add([ordered]@{
            code       = [string]$f.code
            severity   = [string]$f.severity
            confidence = [string]$f.confidence
            subject    = [string]$f.subject
            task       = [string]$f.task
            slot       = [string]$f.slot
            message    = [string]$f.message
        }) | Out-Null
    }
    $verdict = [string]$Report.summary.verdict
    $runAt = Get-HwsrIso $Report.as_of
    $record = [ordered]@{
        schema         = 1
        tool           = 'hung-worker-scan-report'
        mode           = 'report-only'
        dry_run        = $IsDryRun
        run_at         = $runAt
        cadence_minutes = $Cadence
        scanner        = [ordered]@{
            tool             = [string]$Report.tool
            schema           = [int]$Report.schema
            verdict          = $verdict
            exit_code        = $ScannerExitCode
            as_of            = $runAt
            process_snapshot = [bool]$Report.settings.process_snapshot
        }
        active_tasks   = [int]$Report.summary.active_tasks
        findings_count = [int]$Report.summary.findings
        by_severity    = [ordered]@{
            info     = [int]$Report.summary.by_severity.info
            warning  = [int]$Report.summary.by_severity.warning
            critical = [int]$Report.summary.by_severity.critical
        }
        suspects       = @($Report.summary.suspects)
        input_errors   = @($Report.summary.input_errors)
        findings       = $findings.ToArray()
        report_file    = $(if ($IsDryRun) { $null } else { 'latest.json' })
        boundary       = (New-HwsrBoundary)
        exit_code      = $(if ($verdict -eq 'input-error') { 1 } else { 0 })
    }
    return $record
}

function Format-HwsrSummary {
    param($Record, [string]$EvidenceLabel)
    return ('hung-worker-scan-report: verdict={0} suspects={1} findings={2} (warning={3}, critical={4}) input_errors={5} run_at={6} cadence={7}m evidence={8}' -f `
        $Record.scanner.verdict, @($Record.suspects).Count, $Record.findings_count,
        $Record.by_severity.warning, $Record.by_severity.critical, @($Record.input_errors).Count,
        $Record.run_at, $Record.cadence_minutes, $EvidenceLabel)
}

# ------------------------------------------------------------------ main

if ($CadenceMinutes -lt 1 -or $CadenceMinutes -gt 1440) {
    [Console]::Error.WriteLine('hung-worker-scan-report: -CadenceMinutes must be between 1 and 1440')
    exit 2
}

$repoRoot = Get-HwsrRepoRoot -ScriptRoot $PSScriptRoot
if ($Project) { $projectRoot = Resolve-HwsrPath -Path $Project -Base (Get-Location).Path }
else { $projectRoot = $repoRoot }
if (-not (Test-Path -LiteralPath $projectRoot -PathType Container)) {
    [Console]::Error.WriteLine(('hung-worker-scan-report: project root not found: {0}' -f $projectRoot))
    exit 2
}

$scannerPath = $null
foreach ($candidate in @(
        (Join-Path $PSScriptRoot 'hung-worker-scanner.ps1'),
        (Join-Path $projectRoot 'tools\hung-worker-scanner.ps1'),
        (Join-Path $projectRoot 'modules\factory-tools\tools\hung-worker-scanner.ps1'))) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $scannerPath = $candidate; break }
}
if (-not $scannerPath) {
    [Console]::Error.WriteLine('hung-worker-scan-report: hung-worker-scanner.ps1 not found')
    exit 2
}

if ($OutDir) { $evidenceRoot = Resolve-HwsrPath -Path $OutDir -Base $projectRoot }
else { $evidenceRoot = Join-Path $projectRoot '.harness\evidence\hung-worker-scan' }

if ($BudgetPath) { $resolvedBudget = Resolve-HwsrPath -Path $BudgetPath -Base $projectRoot }
elseif ($env:AGENT_BUDGET_STATE_PATH) { $resolvedBudget = $env:AGENT_BUDGET_STATE_PATH }
else { $resolvedBudget = Join-Path $projectRoot 'orchestration\state\agent-budget.json' }

$hostExe = (Get-Process -Id $PID).Path
$scanArgs = @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scannerPath, '-Json',
    '-ProjectPath', $projectRoot,
    '-BudgetPath', $resolvedBudget,
    '-AssignedStaleMinutes', [string]$AssignedStaleMinutes,
    '-InProgressStaleMinutes', [string]$InProgressStaleMinutes,
    '-JournalStaleMinutes', [string]$JournalStaleMinutes
)
if ($HarnessDir) { $scanArgs += @('-HarnessDir', (Resolve-HwsrPath -Path $HarnessDir -Base $projectRoot)) }
if ($TasksPath) { $scanArgs += @('-TasksPath', (Resolve-HwsrPath -Path $TasksPath -Base $projectRoot)) }
if ($JournalPath) { $scanArgs += @('-JournalPath', (Resolve-HwsrPath -Path $JournalPath -Base $projectRoot)) }
if ($Now) { $scanArgs += @('-Now', $Now) }

$raw = ''
$scannerCode = -1
$prevEap = $ErrorActionPreference
try {
    # Windows PowerShell 5.1 turns redirected native stderr into a terminating
    # error under 'Stop'; keep stderr out of the JSON stdout without that.
    $ErrorActionPreference = 'Continue'
    $raw = (& $hostExe @scanArgs 2>$null | Out-String)
    $scannerCode = [int]$LASTEXITCODE
}
catch {
    $raw = ''
    $scannerCode = -1
}
finally {
    $ErrorActionPreference = $prevEap
}

$report = $null
if (-not [string]::IsNullOrWhiteSpace($raw)) {
    try { $report = $raw | ConvertFrom-Json } catch { $report = $null }
}
$valid = ($null -ne $report) -and ($null -ne $report.PSObject.Properties['tool']) -and ([string]$report.tool -eq 'hung-worker-scanner') -and ($null -ne $report.PSObject.Properties['summary'])

if (-not $valid) {
    $errorText = ('scanner produced no parsable JSON report (exit {0})' -f $scannerCode)
    $errorRecord = [ordered]@{
        schema          = 1
        tool            = 'hung-worker-scan-report'
        mode            = 'report-only'
        dry_run         = [bool]$DryRun
        run_at          = ((Get-Date).ToUniversalTime().ToString('o'))
        cadence_minutes = $CadenceMinutes
        scanner         = [ordered]@{
            tool             = 'hung-worker-scanner'
            schema           = $null
            verdict          = 'error'
            exit_code        = $scannerCode
            as_of            = $null
            process_snapshot = $false
        }
        active_tasks    = 0
        findings_count  = 0
        by_severity     = [ordered]@{ info = 0; warning = 0; critical = 0 }
        suspects        = @()
        input_errors    = @($errorText)
        findings        = @()
        error           = $errorText
        report_file     = $null
        boundary        = (New-HwsrBoundary)
        exit_code       = 2
    }
    if (-not $DryRun) {
        try { Write-HwsrEvidence -Dir $evidenceRoot -Record $errorRecord -LatestJson '' } catch { }
    }
    [Console]::Error.WriteLine(('hung-worker-scan-report: {0}' -f $errorText))
    exit 2
}

$record = New-HwsrEvidenceRecord -Report $report -ScannerExitCode $scannerCode -Cadence $CadenceMinutes -IsDryRun ([bool]$DryRun)
$latestJson = $raw.Trim()

if (-not $DryRun) {
    try {
        Write-HwsrEvidence -Dir $evidenceRoot -Record $record -LatestJson $latestJson
    }
    catch {
        [Console]::Error.WriteLine(('hung-worker-scan-report: evidence write failed: {0}' -f $_.Exception.Message))
        exit 2
    }
}

$evidenceLabel = if ($DryRun) { 'dry-run' } else { $evidenceRoot }
if ($Json) { Write-Output ($record | ConvertTo-Json -Depth 8) }
elseif (-not $Quiet) { Write-Output (Format-HwsrSummary -Record $record -EvidenceLabel $evidenceLabel) }

exit ([int]$record.exit_code)
