#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only CI queue-wait telemetry probe (T1183).

.DESCRIPTION
    Reports per-run Actions runner queue latency vs longest job runtime so slow
    failures caused by runner queueing are visible before they eat the 45m heavy
    job timeout headroom (docs/workflow/ci-timeout-policy.md).

    Data sources (read-only):
      gh run list --limit N --json ...            run timestamps/conclusion
      gh api repos/{owner}/{repo}/actions/runs/<id>/jobs
                                                  per-job created/started/completed

    Per-run metrics:
      queue_sec        startedAt(run) - createdAt(run); for runs still queued
                       (startedAt null) the elapsed wait now - createdAt;
                       falls back to min(job started_at) - createdAt when the
                       run timestamp is unavailable.
      longest_job_sec  max(completed_at - started_at) over finished jobs.
      span_sec         queue_sec + longest_job_sec (projected wall time).
      headroom_pct     span_sec as a percentage of heavy_timeout_sec.
      queue_vs_job     queue_sec / longest_job_sec (null when job runtime is 0
                       or unknown).

    Flags (per run):
      slow_queue    queue_sec >= -WarnQueueSec (default 300s / 5m)
      queue_heavy   queue_sec > longest_job_sec (queueing dominates runtime)
      timeout_risk  span_sec >= heavy_timeout_sec - risk_margin_sec
                    (default 45m - 5m = 2400s)
      still_queued  run has no startedAt yet (status queued/waiting/pending)

    NEVER mutates anything: only `gh run list` and `gh api` GET requests; no
    mutating gh subcommands and no HTTP method overrides.
    Missing or failing gh fails soft (exit 0, gh_available=false, gh_error set),
    like tools/stale-open-pr-watchdog.ps1. -FailOnRisk makes findings exit 1.

    Dot-source to reuse the pure helpers without running the CLI.

.PARAMETER Limit
    Number of recent runs to inspect (passed to gh run list --limit). Default 20.

.PARAMETER Workflow
    Optional workflow name/id filter (passed to gh run list --workflow).

.PARAMETER Repo
    Optional owner/repo. Substituted into the gh api path and passed to
    gh run list --repo.

.PARAMETER WarnQueueSec
    Queue latency warning threshold in seconds. Default 300 (5m).

.PARAMETER HeavyTimeoutMin
    Heavy job timeout-minutes from docs/workflow/ci-timeout-policy.md. Default
    45; must match the policy value (asserted by tools/ci-timeout-tests.ps1).

.PARAMETER RiskMarginMin
    Minutes before the heavy timeout at which timeout_risk is raised. Default 5.

.PARAMETER Now
    Injectable UTC instant (ISO) for deterministic tests of still-queued runs.

.PARAMETER GhExe
    gh executable (test seam; default 'gh').

.PARAMETER Json
    Emit a single JSON document instead of the human report.

.PARAMETER FailOnRisk
    Exit 1 when at least one run is flagged (default: telemetry always exit 0).

.EXAMPLE
    pwsh tools/ci-wait-probe.ps1
    pwsh tools/ci-wait-probe.ps1 -Limit 30 -Workflow CI -Json
    pwsh tools/ci-wait-probe.ps1 -GhExe .\mock-gh.cmd -Json
#>
[CmdletBinding()]
param(
    [int]$Limit = 20,
    [string]$Workflow = '',
    [string]$Repo = '',
    [int]$WarnQueueSec = 300,
    [int]$HeavyTimeoutMin = 45,
    [int]$RiskMarginMin = 5,
    [string]$Now = '',
    [string]$GhExe = 'gh',
    [switch]$Json,
    [switch]$FailOnRisk
)

$ErrorActionPreference = 'Stop'

function ConvertTo-CiWaitUtcOrNull {
    <#
    .SYNOPSIS
        Parse an ISO timestamp (string or PS7-materialised DateTime) to UTC,
        returning $null when missing/unparseable.
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        return [DateTime]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch {
        return $null
    }
}

function Get-CiWaitProp {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    if ($Object.PSObject.Properties.Name -contains $Name) { return $Object.$Name }
    return $null
}

function Measure-CiWaitRun {
    <#
    .SYNOPSIS
        Pure metric computation for one run + its jobs.

    .DESCRIPTION
        Takes a run object (gh run list JSON: databaseId, workflowName,
        headBranch, event, status, conclusion, createdAt, startedAt, updatedAt)
        and the jobs array (gh api .../jobs JSON .jobs entries with created_at,
        started_at, completed_at, name). Returns an ordered metric object.

        Deterministic: no clock access when -NowUtc is supplied and the run has
        startedAt; NowUtc is only used for still-queued runs.
    #>
    [CmdletBinding()]
    param(
        $Run,
        $Jobs = @(),
        [datetime]$NowUtc,
        [int]$WarnQueueSec = 300,
        [int]$HeavyTimeoutSec = 2700,
        [int]$RiskMarginSec = 300
    )

    $created = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $Run 'createdAt')
    $started = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $Run 'startedAt')
    $status = ([string](Get-CiWaitProp $Run 'status')).ToLowerInvariant()
    $conclusion = [string](Get-CiWaitProp $Run 'conclusion')

    $jobList = @($Jobs)
    if ($jobList.Count -eq 1 -and $null -eq $jobList[0]) { $jobList = @() }

    # Per-job queue (created -> started) and runtime (started -> completed).
    $jobStarted = @()
    $jobRuntimeMax = $null
    $worstJob = ''
    $worstQueue = $null
    foreach ($j in $jobList) {
        $jc = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $j 'created_at')
        $js = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $j 'started_at')
        $jf = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $j 'completed_at')
        $jname = [string](Get-CiWaitProp $j 'name')
        if ($null -ne $js) {
            $jobStarted += $js
            if ($null -ne $jc) {
                $jq = [int][Math]::Round(($js - $jc).TotalSeconds)
                if ($jq -lt 0) { $jq = 0 }
                if ($null -eq $worstQueue -or $jq -gt $worstQueue) { $worstQueue = $jq }
            }
        }
        if ($null -ne $js -and $null -ne $jf) {
            $jr = [int][Math]::Round(($jf - $js).TotalSeconds)
            if ($jr -lt 0) { $jr = 0 }
            if ($null -eq $jobRuntimeMax -or $jr -gt $jobRuntimeMax) {
                $jobRuntimeMax = $jr
                $worstJob = $jname
            }
        }
    }

    # Queue latency: run created -> run started; still-queued elapsed; job fallback.
    $stillQueued = $false
    $queueSec = $null
    if ($null -ne $created -and $null -ne $started) {
        $queueSec = [int][Math]::Round(($started - $created).TotalSeconds)
        if ($queueSec -lt 0) { $queueSec = 0 }
    } elseif ($null -ne $created -and $null -ne $jobStarted -and @($jobStarted).Count -gt 0) {
        $firstJobStart = $jobStarted[0]
        foreach ($t in $jobStarted) { if ($t -lt $firstJobStart) { $firstJobStart = $t } }
        $queueSec = [int][Math]::Round(($firstJobStart - $created).TotalSeconds)
        if ($queueSec -lt 0) { $queueSec = 0 }
    } elseif ($null -ne $created -and $null -eq $started -and @('queued', 'waiting', 'pending', 'requested') -contains $status) {
        $stillQueued = $true
        $queueSec = [int][Math]::Round(($NowUtc - $created).TotalSeconds)
        if ($queueSec -lt 0) { $queueSec = 0 }
    }

    $spanSec = $null
    if ($null -ne $queueSec -and $null -ne $jobRuntimeMax) { $spanSec = $queueSec + $jobRuntimeMax }

    $headroomPct = $null
    if ($null -ne $spanSec -and $HeavyTimeoutSec -gt 0) {
        $headroomPct = [int][Math]::Round((100.0 * $spanSec) / $HeavyTimeoutSec)
    }

    $queueVsJob = $null
    if ($null -ne $queueSec -and $null -ne $jobRuntimeMax -and $jobRuntimeMax -gt 0) {
        $queueVsJob = [Math]::Round(([double]$queueSec) / ([double]$jobRuntimeMax), 2)
    }

    $flags = @()
    if ($null -ne $queueSec -and $queueSec -ge $WarnQueueSec) { $flags += 'slow_queue' }
    if ($null -ne $queueSec -and $null -ne $jobRuntimeMax -and $queueSec -gt $jobRuntimeMax) { $flags += 'queue_heavy' }
    if ($null -ne $spanSec -and $spanSec -ge ($HeavyTimeoutSec - $RiskMarginSec)) { $flags += 'timeout_risk' }
    if ($stillQueued) { $flags += 'still_queued' }

    $completed = ConvertTo-CiWaitUtcOrNull (Get-CiWaitProp $Run 'updatedAt')

    return [ordered]@{
        id               = (Get-CiWaitProp $Run 'databaseId')
        workflow         = [string](Get-CiWaitProp $Run 'workflowName')
        branch           = [string](Get-CiWaitProp $Run 'headBranch')
        event            = [string](Get-CiWaitProp $Run 'event')
        status           = [string](Get-CiWaitProp $Run 'status')
        conclusion       = $conclusion
        created_at       = $(if ($null -ne $created) { $created.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null })
        started_at       = $(if ($null -ne $started) { $started.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null })
        completed_at     = $(if ($null -ne $completed) { $completed.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null })
        job_count        = @($jobList).Count
        queue_sec        = $queueSec
        longest_job_sec  = $jobRuntimeMax
        span_sec         = $spanSec
        headroom_pct     = $headroomPct
        queue_vs_job     = $queueVsJob
        worst_job        = $worstJob
        worst_job_queue_sec = $worstQueue
        still_queued     = $stillQueued
        flags            = @($flags)
    }
}

function Format-CiWaitDuration {
    param([int]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $m = [int][Math]::Floor($Seconds / 60)
    $s = $Seconds % 60
    return ("{0}m{1:00}s" -f $m, $s)
}

function Invoke-CiWaitProbe {
    [CmdletBinding()]
    param(
        [int]$Limit = 20,
        [string]$Workflow = '',
        [string]$Repo = '',
        [int]$WarnQueueSec = 300,
        [int]$HeavyTimeoutMin = 45,
        [int]$RiskMarginMin = 5,
        [string]$Now = '',
        [string]$GhExe = 'gh'
    )

    if ($Limit -lt 1) { $Limit = 1 }
    if ($WarnQueueSec -lt 1) { $WarnQueueSec = 1 }
    if ($HeavyTimeoutMin -lt 1) { $HeavyTimeoutMin = 1 }
    if ($RiskMarginMin -lt 0) { $RiskMarginMin = 0 }
    if ($RiskMarginMin -ge $HeavyTimeoutMin) { $RiskMarginMin = $HeavyTimeoutMin - 1 }

    $heavyTimeoutSec = $HeavyTimeoutMin * 60
    $riskMarginSec = $RiskMarginMin * 60

    $nowUtc = $null
    if (-not [string]::IsNullOrWhiteSpace($Now)) {
        $nowUtc = ConvertTo-CiWaitUtcOrNull $Now
        if ($null -eq $nowUtc) { throw "invalid -Now timestamp: $Now" }
    } else {
        $nowUtc = (Get-Date).ToUniversalTime()
    }

    $ghAvailable = $false
    try {
        $null = & $GhExe --version 2>&1
        if ($LASTEXITCODE -eq 0) { $ghAvailable = $true }
    } catch { $ghAvailable = $false }

    $runs = @()
    $ghError = $null
    if ($ghAvailable) {
        try {
            $ghArgs = @('run', 'list', '--limit', [string]$Limit, '--json', 'databaseId,workflowName,headBranch,event,status,conclusion,createdAt,startedAt,updatedAt')
            if (-not [string]::IsNullOrWhiteSpace($Workflow)) { $ghArgs += @('--workflow', $Workflow) }
            if (-not [string]::IsNullOrWhiteSpace($Repo)) { $ghArgs += @('--repo', $Repo) }
            $raw = & $GhExe @ghArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                $ghError = ($raw -join ' ').Trim()
            } else {
                $txt = ($raw -join "`n").Trim()
                if ($txt) {
                    # -InputObject form: PS5.1 pipeline ConvertFrom-Json wraps the
                    # JSON array as a single object; PS7 enumerates it.
                    $parsed = ConvertFrom-Json -InputObject $txt
                    $runs = @($parsed)
                }
            }
        } catch {
            $ghError = $_.Exception.Message
        }
    }

    $apiRepo = '{owner}/{repo}'
    if (-not [string]::IsNullOrWhiteSpace($Repo) -and ($Repo -match '^[^/]+/[^/]+$')) { $apiRepo = $Repo }

    $results = @()
    foreach ($run in @($runs)) {
        if ($null -eq $run) { continue }
        $id = Get-CiWaitProp $run 'databaseId'
        $jobs = @()
        $jobsError = $null
        if ($ghAvailable -and ($null -ne $id) -and [string]$id -ne '') {
            try {
                $endpoint = 'repos/' + $apiRepo + '/actions/runs/' + [string]$id + '/jobs'
                $jraw = & $GhExe api $endpoint 2>&1
                if ($LASTEXITCODE -ne 0) {
                    $jobsError = ($jraw -join ' ').Trim()
                } else {
                    $jtxt = ($jraw -join "`n").Trim()
                    if ($jtxt) {
                        $jobj = ConvertFrom-Json -InputObject $jtxt
                        $jobs = @(Get-CiWaitProp $jobj 'jobs')
                    }
                }
            } catch {
                $jobsError = $_.Exception.Message
            }
        }

        $metrics = Measure-CiWaitRun -Run $run -Jobs $jobs -NowUtc $nowUtc -WarnQueueSec $WarnQueueSec -HeavyTimeoutSec $heavyTimeoutSec -RiskMarginSec $riskMarginSec
        $metrics['jobs_error'] = $jobsError
        $results += $metrics
    }

    $flagged = 0
    $slowQueue = 0
    $timeoutRisk = 0
    $queueHeavy = 0
    $stillQueuedCount = 0
    foreach ($r in $results) {
        $f = @($r.flags)
        if ($f.Count -gt 0) { $flagged++ }
        if ($f -contains 'slow_queue') { $slowQueue++ }
        if ($f -contains 'timeout_risk') { $timeoutRisk++ }
        if ($f -contains 'queue_heavy') { $queueHeavy++ }
        if ($f -contains 'still_queued') { $stillQueuedCount++ }
    }

    return [ordered]@{
        schema_version     = '1.0'
        generated_at       = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
        gh_available       = $ghAvailable
        gh_error           = $ghError
        thresholds         = [ordered]@{
            warn_queue_sec    = $WarnQueueSec
            heavy_timeout_min = $HeavyTimeoutMin
            heavy_timeout_sec = $heavyTimeoutSec
            risk_margin_min   = $RiskMarginMin
            risk_margin_sec   = $riskMarginSec
            limit             = $Limit
            workflow          = $Workflow
        }
        run_count          = @($results).Count
        flagged_count      = $flagged
        slow_queue_count   = $slowQueue
        timeout_risk_count = $timeoutRisk
        queue_heavy_count  = $queueHeavy
        still_queued_count = $stillQueuedCount
        runs               = @($results)
    }
}

# Dot-sourced: expose helpers only.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

$report = $null
try {
    $report = Invoke-CiWaitProbe -Limit $Limit -Workflow $Workflow -Repo $Repo -WarnQueueSec $WarnQueueSec -HeavyTimeoutMin $HeavyTimeoutMin -RiskMarginMin $RiskMarginMin -Now $Now -GhExe $GhExe
} catch {
    [Console]::Error.WriteLine("ci-wait-probe: ERROR " + $_.Exception.Message)
    exit 2
}

$exitCode = 0
if ($FailOnRisk -and [int]$report.flagged_count -gt 0) { $exitCode = 1 }

if ($Json) {
    Write-Output ($report | ConvertTo-Json -Depth 8)
    exit $exitCode
}

$t = $report.thresholds
Write-Host ("ci-wait-probe (read-only) - limit={0} warn_queue={1}s heavy_timeout={2}m risk_margin={3}m workflow={4}" -f $t.limit, $t.warn_queue_sec, $t.heavy_timeout_min, $t.risk_margin_min, $(if ($t.workflow) { $t.workflow } else { '(any)' }))
Write-Host ""
if (-not $report.gh_available) {
    Write-Host "WARNING: gh CLI unavailable; no run data." -ForegroundColor Yellow
} elseif ($report.gh_error) {
    Write-Host ("WARNING: gh run list failed: {0}" -f $report.gh_error) -ForegroundColor Yellow
}
Write-Host ("=== runs ({0}) ===" -f $report.run_count)
foreach ($r in @($report.runs)) {
    $queueTxt = $(if ($null -ne $r.queue_sec) { "{0} ({1}s)" -f (Format-CiWaitDuration -Seconds ([int]$r.queue_sec)), $r.queue_sec } else { 'n/a' })
    $jobTxt = $(if ($null -ne $r.longest_job_sec) { "{0} ({1}s)" -f (Format-CiWaitDuration -Seconds ([int]$r.longest_job_sec)), $r.longest_job_sec } else { 'n/a' })
    $headTxt = $(if ($null -ne $r.headroom_pct) { "$($r.headroom_pct)%" } else { 'n/a' })
    $ratioTxt = $(if ($null -ne $r.queue_vs_job) { "$($r.queue_vs_job)" } else { 'n/a' })
    Write-Host ("RUN {0} [{1}] branch={2} event={3} status={4} conclusion={5}" -f $r.id, $r.workflow, $r.branch, $r.event, $r.status, $r.conclusion)
    Write-Host ("     created={0} queue={1} longest-job={2} headroom={3} queue/job={4} worst-job={5} flags={6}" -f $r.created_at, $queueTxt, $jobTxt, $headTxt, $ratioTxt, $(if ($r.worst_job) { $r.worst_job } else { '(none)' }), $(if (@($r.flags).Count -gt 0) { (@($r.flags) -join ',') } else { 'ok' }))
    if ($r.jobs_error) { Write-Host ("     jobs-error: {0}" -f $r.jobs_error) -ForegroundColor Yellow }
}
Write-Host ""
Write-Host ("=== summary === slow_queue={0} queue_heavy={1} timeout_risk={2} still_queued={3} flagged={4}" -f $report.slow_queue_count, $report.queue_heavy_count, $report.timeout_risk_count, $report.still_queued_count, $report.flagged_count)
exit $exitCode
