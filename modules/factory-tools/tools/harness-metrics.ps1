#Requires -Version 5.1
<#
.SYNOPSIS
    Harness baseline metrics (T320 / #376, T306 section5.2 step 2): read-only
    derivation of swarm/flow metrics from an existing .harness journal.

.DESCRIPTION
    Reads <harness>/journal.jsonl (and tasks.json when present) and reports
    the baseline metrics defined in T306 Appendix B / section5.6. No new
    instrumentation; no writes; no engine changes.

    Metrics (per Appendix B):
      - Lead time:          complete.at - claim.at (fallback: start.at)
      - Implementation time: impl-done.at - start.at
      - Verification time:   last verify.at (any result) - impl-done.at
      - Integration time:    merge-admission/PR merge -> merged (N/A when not
                             journalled; board complete is not a merge endpoint)
      - Queue wait:          claim.at - ready time (deps' last complete, else
                             add.at). Approximated; engine does not record ready.
      - Rework:              count of fail + verify-fail + reopen per
                             completed cycle
      - Recovery incidents:  reap events where the task had a later verify
                             record or a merge event with an earlier timestamp
      - Coordinator chatter: not in journal (N/A; session-log proxy only)

    Reports medians with sample counts (not single runs). Caveats are printed
    because legacy events lack fields, timestamps are wall clock, and
    multi-agent interleaving makes attribution approximate.

.PARAMETER ProjectPath
    Project root (contains .harness/). Default: current directory.

.PARAMETER HarnessDir
    Explicit .harness directory. Overrides -ProjectPath.

.PARAMETER Json
    Emit a machine-readable JSON object instead of the text report.

.PARAMETER OutputPath
    Write the report (text or JSON) to this file (UTF-8). Also prints to stdout.

.EXAMPLE
    pwsh -NoProfile -File tools/harness-metrics.ps1 -ProjectPath D:\oc-factory-whip

.EXAMPLE
    pwsh -NoProfile -File tools/harness-metrics.ps1 -HarnessDir .\.harness -Json
#>
[CmdletBinding()]
param(
    [string]$ProjectPath = '.',
    [string]$HarnessDir = '',
    [switch]$Json,
    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'

function Resolve-HarnessDir {
    param([string]$ProjectPath, [string]$HarnessDir)
    if ($HarnessDir) {
        if (-not (Test-Path -LiteralPath $HarnessDir)) { throw "HarnessDir not found: $HarnessDir" }
        return (Resolve-Path -LiteralPath $HarnessDir).Path
    }
    $root = if (Test-Path -LiteralPath $ProjectPath) { (Resolve-Path -LiteralPath $ProjectPath).Path } else { throw "ProjectPath not found: $ProjectPath" }
    $h = Join-Path $root '.harness'
    if (-not (Test-Path -LiteralPath $h)) { throw "No .harness directory found under project: $root" }
    return (Resolve-Path -LiteralPath $h).Path
}

function Get-Median {
    param([double[]]$Values)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    $mid = [int][math]::Floor($n / 2)
    if ($n % 2 -eq 1) { return [double]$sorted[$mid] }
    return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

function Get-Percentile {
    param([double[]]$Values, [double]$Pct)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    if ($n -eq 1) { return [double]$sorted[0] }
    $rank = ($Pct / 100.0) * ($n - 1)
    $lo = [int][math]::Floor($rank)
    $hi = [int][math]::Ceiling($rank)
    if ($lo -eq $hi) { return [double]$sorted[$lo] }
    $frac = $rank - $lo
    return ([double]$sorted[$lo] * (1.0 - $frac)) + ([double]$sorted[$hi] * $frac)
}

function ConvertTo-UtcDate {
    param([string]$Text)
    if (-not $Text) { return $null }
    try {
        $dto = [DateTimeOffset]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
        return $dto.ToUniversalTime()
    } catch { return $null }
}

function Get-SecondsBetween {
    param($Start, $End)
    if ($null -eq $Start -or $null -eq $End) { return $null }
    $sec = ($End - $Start).TotalSeconds
    if ($sec -lt 0) { return $null }
    return [double]$sec
}

function Format-Duration {
    param([Nullable[double]]$Seconds)
    if ($null -eq $Seconds) { return 'n/a' }
    $s = [double]$Seconds
    if ($s -lt 120) { return ('{0:N1}s' -f $s) }
    if ($s -lt 7200) { return ('{0:N2}m' -f ($s / 60.0)) }
    return ('{0:N2}h' -f ($s / 3600.0))
}

function Read-HarnessJournal {
    param([string]$Path)
    $events = New-Object System.Collections.Generic.List[object]
    $bad = 0
    $lineNo = 0
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $lineNo++
        if (-not $line -or -not $line.Trim()) { continue }
        try {
            $obj = $line | ConvertFrom-Json
            $at = ConvertTo-UtcDate -Text ([string]$obj.at)
            $events.Add([pscustomobject]@{
                line = $lineNo
                at   = $at
                atRaw = [string]$obj.at
                cmd  = [string]$obj.cmd
                task = [string]$obj.task
                detail = [string]$obj.detail
            }) | Out-Null
        } catch { $bad++ }
    }
    return [pscustomobject]@{ Events = $events; BadLines = $bad }
}

function Read-HarnessTasks {
    param([string]$Path)
    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $result }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        $tasks = $null
        if ($null -ne $raw.tasks) { $tasks = @($raw.tasks) } else { $tasks = @() }
        foreach ($t in $tasks) {
            $id = [string]$t.id
            if (-not $id) { continue }
            $deps = @()
            if ($null -ne $t.deps) { $deps = @($t.deps | ForEach-Object { [string]$_ }) }
            $created = ConvertTo-UtcDate -Text ([string]$t.createdAt)
            $result[$id] = [pscustomobject]@{ id = $id; deps = $deps; createdAt = $created; status = [string]$t.status }
        }
    } catch {
        # tasks.json unreadable: metrics still run from journal only
        return @{}
    }
    return $result
}

function Get-DetailField {
    param([string]$Detail, [string]$Name)
    if (-not $Detail) { return $null }
    # matches key='value' or key="value" or key=value (token)
    $patterns = @(
        ($Name + "='([^']*)'"),
        ($Name + '="([^"]*)"'),
        ($Name + '=([^\s;]+)')
    )
    foreach ($p in $patterns) {
        $m = [regex]::Match($Detail, $p)
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return $null
}

function Get-HarnessMetrics {
    param([string]$HarnessDir)

    $journalPath = Join-Path $HarnessDir 'journal.jsonl'
    $tasksPath = Join-Path $HarnessDir 'tasks.json'
    if (-not (Test-Path -LiteralPath $journalPath)) { throw "journal.jsonl not found: $journalPath" }

    $journal = Read-HarnessJournal -Path $journalPath
    $events = @($journal.Events | Sort-Object @{ Expression = { if ($null -eq $_.at) { [DateTimeOffset]::MinValue } else { $_.at } } }, @{ Expression = { $_.line } })
    $taskMap = Read-HarnessTasks -Path $tasksPath

    # Index events by task
    $byTask = @{}
    foreach ($e in $events) {
        $tid = $e.task
        if (-not $tid) { continue }
        if (-not $byTask.ContainsKey($tid)) { $byTask[$tid] = New-Object System.Collections.Generic.List[object] }
        $byTask[$tid].Add($e) | Out-Null
    }

    # Build completion-time index per task (for dependency-ready approximation)
    $completeAt = @{}
    foreach ($e in $events) {
        if ($e.cmd -eq 'complete' -and $e.task -and $null -ne $e.at) {
            # keep last completion time
            $completeAt[$e.task] = $e.at
        }
    }
    $addAt = @{}
    foreach ($e in $events) {
        if ($e.cmd -eq 'add' -and $e.task -and $null -ne $e.at) {
            if (-not $addAt.ContainsKey($e.task)) { $addAt[$e.task] = $e.at }
        }
    }

    $leadSeconds = New-Object System.Collections.Generic.List[double]
    $implSeconds = New-Object System.Collections.Generic.List[double]
    $verifySeconds = New-Object System.Collections.Generic.List[double]
    $queueSeconds = New-Object System.Collections.Generic.List[double]
    $reworkCounts = New-Object System.Collections.Generic.List[double]
    $integrationSeconds = New-Object System.Collections.Generic.List[double]

    $completedCycles = 0
    $leadFallbackStart = 0
    $queueWaitApproximated = 0
    $queueWaitSkipped = 0
    $verifyFailEvents = 0
    $failEvents = 0
    $reopenEvents = 0
    $reapEvents = 0
    $recoveryIncidents = 0

    # For recovery incidents: check reaps against later verify or earlier merge-ish events
    foreach ($e in $events) {
        if ($e.cmd -eq 'reap' -and $e.task) { $reapEvents++ }
        if ($e.cmd -eq 'fail' -and $e.task) { $failEvents++ }
        if ($e.cmd -eq 'reopen' -and $e.task) { $reopenEvents++ }
        # Engine emits verification failures as cmd 'verify-fail' (Appendix B).
        if ($e.cmd -eq 'verify-fail' -and $e.task) { $verifyFailEvents++ }
        if ($e.cmd -eq 'verify' -and $e.task) {
            $res = Get-DetailField -Detail $e.detail -Name 'result'
            if (-not $res) {
                # fallback: look for "result=fail" token
                if ($e.detail -match '(?i)\bresult\s*=\s*fail\b') { $res = 'fail' }
            }
            if ($res -and $res.ToLowerInvariant() -eq 'fail') { $verifyFailEvents++ }
        }
    }

    # Recovery incidents per Appendix B
    # Recovery incidents per Appendix B
    $reapByTaskIds = @{}
    foreach ($e in $events) {
        if ($e.cmd -eq 'reap' -and $e.task) { $reapByTaskIds[[string]$e.task] = $true }
    }
    foreach ($tidKey in @($reapByTaskIds.Keys | Sort-Object)) {
        $taskEvents = @($events | Where-Object { [string]$_.task -eq $tidKey } | Sort-Object @{ Expression = { if ($null -eq $_.at) { [DateTimeOffset]::MinValue } else { $_.at } } }, @{ Expression = { $_.line } })
        $reapList = @($taskEvents | Where-Object { $_.cmd -eq 'reap' -and $null -ne $_.at })
        foreach ($reap in $reapList) {
            $suspicious = $false
            foreach ($te in $taskEvents) {
                if ($null -eq $te.at) { continue }
                # later verification record after reap (verify or verify-fail)
                if (($te.cmd -eq 'verify' -or $te.cmd -eq 'verify-fail') -and $te.at -gt $reap.at) { $suspicious = $true; break }
                # merge event with earlier timestamp than reap (best-effort; merge events are not standard in journal)
                if ($te.cmd -match '(?i)merge' -and $te.cmd -ne 'merge-admission' -and $te.at -lt $reap.at) { $suspicious = $true; break }
                if ($te.detail -match '(?i)\bmerged\b' -and $te.at -lt $reap.at) { $suspicious = $true; break }
            }
            if ($suspicious) { $recoveryIncidents++ }
        }
    }

    # Per-task cycle metrics based on complete events
    foreach ($tid in ($byTask.Keys | Sort-Object)) {
        $taskEvents = @($byTask[$tid] | Sort-Object @{ Expression = { if ($null -eq $_.at) { [DateTimeOffset]::MinValue } else { $_.at } } }, @{ Expression = { $_.line } })
        $completes = @($taskEvents | Where-Object { $_.cmd -eq 'complete' -and $null -ne $_.at })
        if ($completes.Count -eq 0) { continue }

        $prevCompleteAt = $null
        foreach ($comp in $completes) {
            $completedCycles++

            # window start: previous complete for this task (or MinValue)
            $windowStart = $prevCompleteAt
            $windowEvents = @($taskEvents | Where-Object {
                $afterStart = ($null -eq $windowStart -or ($null -ne $_.at -and $_.at -gt $windowStart))
                $beforeOrAtComp = ($null -ne $_.at -and $_.at -le $comp.at)
                return ($afterStart -and $beforeOrAtComp)
            })

            $claim = @($windowEvents | Where-Object { $_.cmd -eq 'claim' -and $null -ne $_.at } | Sort-Object @{ Expression = { $_.at } }, @{ Expression = { $_.line } } | Select-Object -Last 1)
            $start = @($windowEvents | Where-Object { $_.cmd -eq 'start' -and $null -ne $_.at } | Sort-Object @{ Expression = { $_.at } }, @{ Expression = { $_.line } } | Select-Object -Last 1)
            $implDone = @($windowEvents | Where-Object { $_.cmd -eq 'impl-done' -and $null -ne $_.at } | Sort-Object @{ Expression = { $_.at } }, @{ Expression = { $_.line } } | Select-Object -Last 1)
            $verifies = @($windowEvents | Where-Object { ($_.cmd -eq 'verify' -or $_.cmd -eq 'verify-fail') -and $null -ne $_.at } | Sort-Object @{ Expression = { $_.at } }, @{ Expression = { $_.line } })

            # Lead time: complete.at - claim.at (fallback start.at)
            $leadStart = $null
            if ($claim.Count -gt 0) { $leadStart = $claim[0].at }
            elseif ($start.Count -gt 0) { $leadStart = $start[0].at; $leadFallbackStart++ }
            $lead = Get-SecondsBetween -Start $leadStart -End $comp.at
            if ($null -ne $lead) { $leadSeconds.Add($lead) | Out-Null }

            # Implementation time: impl-done.at - start.at
            if ($start.Count -gt 0 -and $implDone.Count -gt 0) {
                $impl = Get-SecondsBetween -Start $start[0].at -End $implDone[0].at
                if ($null -ne $impl) { $implSeconds.Add($impl) | Out-Null }
            }

            # Verification time: last verify.at - impl-done.at
            if ($implDone.Count -gt 0 -and $verifies.Count -gt 0) {
                $lastVerify = $verifies[$verifies.Count - 1]
                $v = Get-SecondsBetween -Start $implDone[0].at -End $lastVerify.at
                if ($null -ne $v) { $verifySeconds.Add($v) | Out-Null }
            }

            # Queue wait: claim.at - ready time (deps last complete or add.at)
            if ($claim.Count -gt 0) {
                $readyAt = $null
                $depIds = @()
                if ($taskMap.ContainsKey($tid) -and $null -ne $taskMap[$tid].deps) { $depIds = @($taskMap[$tid].deps) }
                if ($depIds.Count -gt 0) {
                    $allDepsKnown = $true
                    $latestDep = $null
                    foreach ($dep in $depIds) {
                        if ($completeAt.ContainsKey($dep)) {
                            $depDone = $completeAt[$dep]
                            if ($null -eq $latestDep -or $depDone -gt $latestDep) { $latestDep = $depDone }
                        } else {
                            $allDepsKnown = $false
                        }
                    }
                    if ($null -ne $latestDep) { $readyAt = $latestDep; $queueWaitApproximated++ }
                    elseif (-not $allDepsKnown -and $addAt.ContainsKey($tid)) { $readyAt = $addAt[$tid]; $queueWaitApproximated++ }
                } else {
                    if ($addAt.ContainsKey($tid)) { $readyAt = $addAt[$tid]; $queueWaitApproximated++ }
                    elseif ($taskMap.ContainsKey($tid) -and $null -ne $taskMap[$tid].createdAt) { $readyAt = $taskMap[$tid].createdAt; $queueWaitApproximated++ }
                }

                if ($null -ne $readyAt) {
                    $qw = Get-SecondsBetween -Start $readyAt -End $claim[0].at
                    if ($null -ne $qw) { $queueSeconds.Add($qw) | Out-Null } else { $queueWaitSkipped++ }
                } else {
                    $queueWaitSkipped++
                }
            }

            # Rework: fail + verify(result=fail) + reopen in this cycle window
            $rework = 0
            foreach ($we in $windowEvents) {
                if ($we.cmd -eq 'fail' -or $we.cmd -eq 'reopen') { $rework++ }
                elseif ($we.cmd -eq 'verify-fail') { $rework++ }
                elseif ($we.cmd -eq 'verify') {
                    $res = Get-DetailField -Detail $we.detail -Name 'result'
                    if (-not $res -and $we.detail -match '(?i)\bresult\s*=\s*fail\b') { $res = 'fail' }
                    if ($res -and $res.ToLowerInvariant() -eq 'fail') { $rework++ }
                }
            }
            $reworkCounts.Add([double]$rework) | Out-Null

            # Integration time: merge-admission (or PR event) -> PR merge event
            # Journal does not carry merge timestamps; best-effort only.
            $mergeAdmission = @($windowEvents | Where-Object { $_.cmd -eq 'merge-admission' -and $null -ne $_.at } | Select-Object -First 1)
            $mergeEvent = @($windowEvents | Where-Object { $_.cmd -match '(?i)^merge$|^merged$|^pr-merge$' -and $null -ne $_.at } | Select-Object -First 1)
            if ($mergeAdmission.Count -gt 0 -and $mergeEvent.Count -gt 0) {
                $it = Get-SecondsBetween -Start $mergeAdmission[0].at -End $mergeEvent[0].at
                if ($null -ne $it) { $integrationSeconds.Add($it) | Out-Null }
            }

            $prevCompleteAt = $comp.at
        }
    }

    $metricSummary = [ordered]@{
        lead_time_seconds = [ordered]@{
            median = Get-Median -Values $leadSeconds.ToArray()
            p90    = Get-Percentile -Values $leadSeconds.ToArray() -Pct 90
            n      = $leadSeconds.Count
            note   = 'complete.at - claim.at; fallback to start.at when claim missing'
        }
        implementation_time_seconds = [ordered]@{
            median = Get-Median -Values $implSeconds.ToArray()
            p90    = Get-Percentile -Values $implSeconds.ToArray() -Pct 90
            n      = $implSeconds.Count
            note   = 'impl-done.at - start.at'
        }
        verification_time_seconds = [ordered]@{
            median = Get-Median -Values $verifySeconds.ToArray()
            p90    = Get-Percentile -Values $verifySeconds.ToArray() -Pct 90
            n      = $verifySeconds.Count
            note   = 'last verify.at - impl-done.at (any verify result)'
        }
        integration_time_seconds = [ordered]@{
            median = Get-Median -Values $integrationSeconds.ToArray()
            p90    = Get-Percentile -Values $integrationSeconds.ToArray() -Pct 90
            n      = $integrationSeconds.Count
            note   = 'merge-admission/PR-event -> merge event; N/A when journal lacks merge timestamps (board complete is not a merge endpoint)'
        }
        queue_wait_seconds = [ordered]@{
            median = Get-Median -Values $queueSeconds.ToArray()
            p90    = Get-Percentile -Values $queueSeconds.ToArray() -Pct 90
            n      = $queueSeconds.Count
            note   = 'claim.at - ready time (deps last complete, else add.at); approximated because engine does not record ready timestamp'
        }
        rework_per_completed_cycle = [ordered]@{
            median = Get-Median -Values $reworkCounts.ToArray()
            p90    = Get-Percentile -Values $reworkCounts.ToArray() -Pct 90
            n      = $reworkCounts.Count
            total_rework_events = ($failEvents + $verifyFailEvents + $reopenEvents)
            fail_events = $failEvents
            verify_fail_events = $verifyFailEvents
            reopen_events = $reopenEvents
            note   = 'count of fail + verify-fail + reopen per completed cycle'
        }
        recovery_incidents = [ordered]@{
            count = $recoveryIncidents
            reap_events = $reapEvents
            note  = 'reap where same task had a later verify record or an earlier merge event; merge-event detection is best-effort (journal rarely records merges)'
        }
        coordinator_chatter = [ordered]@{
            board_commands_per_completed = $null
            gh_calls_per_completed = $null
            n = 0
            note = 'N/A: journal does not record who invoked board/gh commands; use session logs for a proxy (Appendix B caveat)'
        }
    }

    $caveats = @(
        'Read-only derivation; no new instrumentation (T306 section5.2 step 2 / Appendix B).',
        'Legacy events may lack fields; malformed lines are skipped and counted.',
        'Timestamps are wall-clock; multi-agent interleaving makes attribution approximate.',
        'Lead time falls back to start.at when claim.at is missing (count reported).',
        'Queue wait is approximated (ready timestamp not recorded by engine); dependency-ready uses last known dep complete or add.at.',
        'Integration time is N/A unless merge-admission/merge events exist in the journal (current journals typically lack them).',
        'Recovery incidents are heuristic: verify-after-reap or merge-before-reap; silent rework can still be under-counted (step 1 guard is the fix).',
        'Report medians/p90 with sample counts, not single runs.'
    )

    return [pscustomobject]@{
        schema = 'harness-metrics/v1'
        generatedAt = ([DateTimeOffset]::UtcNow.ToString('o'))
        harnessDir = $HarnessDir
        journal = [ordered]@{
            path = $journalPath
            events = $events.Count
            badLines = $journal.BadLines
            tasksSeen = $byTask.Count
            completedCycles = $completedCycles
        }
        tasks = [ordered]@{
            path = $tasksPath
            present = (Test-Path -LiteralPath $tasksPath)
            records = $taskMap.Count
        }
        metrics = $metricSummary
        diagnostics = [ordered]@{
            leadTimeFallbackToStart = $leadFallbackStart
            queueWaitApproximated = $queueWaitApproximated
            queueWaitSkipped = $queueWaitSkipped
        }
        caveats = $caveats
    }
}

function Format-MetricLine {
    param([string]$Label, $Metric, [string]$Unit = 'duration')
    $n = [int]$Metric.n
    if ($Unit -eq 'count') {
        $med = if ($null -eq $Metric.median) { 'n/a' } else { '{0:N2}' -f [double]$Metric.median }
        $p90 = if ($null -eq $Metric.p90) { 'n/a' } else { '{0:N2}' -f [double]$Metric.p90 }
        return ('- {0}: median={1} p90={2} n={3}' -f $Label, $med, $p90, $n)
    }
    $med = Format-Duration -Seconds $Metric.median
    $p90 = Format-Duration -Seconds $Metric.p90
    return ('- {0}: median={1} p90={2} n={3}' -f $Label, $med, $p90, $n)
}

function Format-HarnessMetricsReport {
    param($Result)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# Harness baseline metrics (T306 Appendix B / section5.2 step 2)') | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add(('- generatedAt: {0}' -f $Result.generatedAt)) | Out-Null
    $lines.Add(('- harnessDir:  {0}' -f $Result.harnessDir)) | Out-Null
    $lines.Add(('- journal:     {0} ({1} events, {2} bad lines, {3} tasks seen, {4} completed cycles)' -f $Result.journal.path, $Result.journal.events, $Result.journal.badLines, $Result.journal.tasksSeen, $Result.journal.completedCycles)) | Out-Null
    $lines.Add(('- tasks.json:  {0} (present={1}, records={2})' -f $Result.tasks.path, $Result.tasks.present, $Result.tasks.records)) | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add('## Metrics (medians + p90, with sample counts)') | Out-Null
    $lines.Add((Format-MetricLine -Label 'Lead time (complete-claim/start)' -Metric $Result.metrics.lead_time_seconds)) | Out-Null
    $lines.Add((Format-MetricLine -Label 'Implementation time (impl-done-start)' -Metric $Result.metrics.implementation_time_seconds)) | Out-Null
    $lines.Add((Format-MetricLine -Label 'Verification time (last-verify-impl-done)' -Metric $Result.metrics.verification_time_seconds)) | Out-Null
    $lines.Add((Format-MetricLine -Label 'Integration time (admission->merge)' -Metric $Result.metrics.integration_time_seconds)) | Out-Null
    $lines.Add((Format-MetricLine -Label 'Queue wait (ready->claim, approx)' -Metric $Result.metrics.queue_wait_seconds)) | Out-Null
    $lines.Add((Format-MetricLine -Label 'Rework per completed cycle' -Metric $Result.metrics.rework_per_completed_cycle -Unit 'count')) | Out-Null
    $lines.Add(('- Recovery incidents (suspicious reaps): {0} (reap events={1})' -f $Result.metrics.recovery_incidents.count, $Result.metrics.recovery_incidents.reap_events)) | Out-Null
    $lines.Add('- Coordinator chatter: n/a (journal has no invoker identity; use session-log proxy)') | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add('## Diagnostics') | Out-Null
    $lines.Add(('- lead-time fallback to start.at: {0}' -f $Result.diagnostics.leadTimeFallbackToStart)) | Out-Null
    $lines.Add(('- queue-wait approximated: {0}, skipped: {1}' -f $Result.diagnostics.queueWaitApproximated, $Result.diagnostics.queueWaitSkipped)) | Out-Null
    $lines.Add(('- rework totals: fail={0} verify_fail={1} reopen={2} total={3}' -f $Result.metrics.rework_per_completed_cycle.fail_events, $Result.metrics.rework_per_completed_cycle.verify_fail_events, $Result.metrics.rework_per_completed_cycle.reopen_events, $Result.metrics.rework_per_completed_cycle.total_rework_events)) | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add('## Caveats') | Out-Null
    foreach ($c in $Result.caveats) { $lines.Add(('- ' + $c)) | Out-Null }
    return ($lines -join [Environment]::NewLine)
}

function Invoke-HarnessMetricsReport {
    param(
        [string]$ProjectPath = '.',
        [string]$HarnessDir = '',
        [switch]$Json,
        [string]$OutputPath = ''
    )
    $resolvedHarness = Resolve-HarnessDir -ProjectPath $ProjectPath -HarnessDir $HarnessDir
    $result = Get-HarnessMetrics -HarnessDir $resolvedHarness

    if ($Json) {
        $out = $result | ConvertTo-Json -Depth 8
    } else {
        $out = Format-HarnessMetricsReport -Result $result
    }

    if ($OutputPath) {
        $parent = Split-Path -Parent $OutputPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Set-Content -LiteralPath $OutputPath -Value $out -Encoding UTF8
    }

    return $out
}

# --- main ---
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-HarnessMetricsReport -ProjectPath $ProjectPath -HarnessDir $HarnessDir -Json:$Json -OutputPath $OutputPath
}
