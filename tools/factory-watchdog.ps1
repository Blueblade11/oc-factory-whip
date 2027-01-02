#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-token factory watchdog (night-supervisor monitoring).

.DESCRIPTION
    Deterministic checks, no model inference. Promoted from the untracked live
    .harness/scripts/factory-watchdog.ps1 (T1151 / #1284). Writes
    <Project>\.harness\WATCHDOG.md, prints one line per finding and
    `ALERTS: <n>` at the end.

    Exit codes: 0 = clear, 2 = alerts found (a caller/automation acts only when
    needed).

    Checks:
      * host CPU / free memory (thresholds -CpuAlertPercent / -FreeMemAlertGB);
      * open PR queue: CLEAN + exact-head selftest green (app id 15368) but not
        merged, and merge cadence vs -MergeStaleMinutes while non-DIRTY PRs wait;
      * stack-queue log freshness (-StackQueueStaleMinutes);
      * orphaned shell candidates via tools/orphan-process-cleanup.ps1 -Audit
        (read-only);
      * session-store rate-limit/quota signals (tightened probe: synthetic
        background-result rows with state=error and limit keywords within
        -SessionStoreLookbackMinutes).

    Test hooks (hermetic tests inject fakes instead of live host/network/db):
      -CpuPercentOverride / -FreeMemGBOverride (>= 0 skips the live host probe),
      -GhCommand, -StackQueueLogPath, -SessionStoreDbPath, -PythonCommand,
      -OrphanAuditScript / -SkipOrphanCheck, -Repo, -Project.
#>
[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [int]$MergeStaleMinutes = 25,
    [int]$CpuAlertPercent = 95,
    [double]$FreeMemAlertGB = 1.5,
    [double]$CpuPercentOverride = -1,
    [double]$FreeMemGBOverride = -1,
    [string]$GhCommand = 'gh',
    [string]$StackQueueLogPath = '',
    [int]$StackQueueStaleMinutes = 20,
    [string]$SessionStoreDbPath = '',
    [int]$SessionStoreLookbackMinutes = 45,
    [string]$PythonCommand = 'python',
    [string]$OrphanAuditScript = '',
    [int]$OrphanMinAgeSeconds = 900,
    [switch]$SkipOrphanCheck
)

$ErrorActionPreference = 'Continue'

if ([string]::IsNullOrWhiteSpace($Project)) {
    $Project = Split-Path -Parent $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($StackQueueLogPath)) {
    $StackQueueLogPath = Join-Path (Join-Path $env:TEMP 'opencode') 'stack-queue.log'
}
if ([string]::IsNullOrWhiteSpace($SessionStoreDbPath)) {
    $SessionStoreDbPath = Join-Path (Join-Path (Join-Path $env:USERPROFILE '.local') 'share') (Join-Path 'opencode' 'opencode.db')
}
if ([string]::IsNullOrWhiteSpace($OrphanAuditScript)) {
    $OrphanAuditScript = Join-Path $PSScriptRoot 'orphan-process-cleanup.ps1'
}

$now = (Get-Date).ToUniversalTime()
$alerts = New-Object System.Collections.Generic.List[string]
$notes = New-Object System.Collections.Generic.List[string]
function Alert([string]$s) { $alerts.Add($s) }
function Note([string]$s) { $notes.Add($s) }

function Invoke-GhText {
    param([string[]]$Arguments)
    # Reset the exit code first: a script-command test double (& fake-gh.ps1)
    # leaves $LASTEXITCODE untouched when it returns normally.
    $global:LASTEXITCODE = 0
    $out = @(& $GhCommand @Arguments 2>$null)
    if ($global:LASTEXITCODE -ne 0) { throw "gh exited $global:LASTEXITCODE" }
    return (@($out | ForEach-Object { "$_" }) -join "`n")
}

# --- host ---
try {
    $cpu = $null
    $freeGB = $null
    if ($CpuPercentOverride -ge 0) { $cpu = [double]$CpuPercentOverride }
    else { $cpu = (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average }
    if ($FreeMemGBOverride -ge 0) { $freeGB = [double]$FreeMemGBOverride }
    else {
        $os = Get-CimInstance Win32_OperatingSystem
        $freeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
    }
    Note ("cpu={0}% freememGB={1}" -f [math]::Round($cpu, 0), $freeGB)
    if ($cpu -ge $CpuAlertPercent) { Alert ("CPU at {0}% (>= {1}%)" -f [math]::Round($cpu, 0), $CpuAlertPercent) }
    if ($freeGB -lt $FreeMemAlertGB) { Alert ("free memory {0} GB < {1} GB" -f $freeGB, $FreeMemAlertGB) }
}
catch { Note "host probe failed: $($_.Exception.Message)" }

# --- PR queue ---
try {
    $prText = Invoke-GhText -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'open', '--limit', '200', '--json', 'number,title,mergeStateStatus,isDraft,headRefOid')
    $prs = @()
    if (-not [string]::IsNullOrWhiteSpace($prText)) { $prs = @($prText | ConvertFrom-Json) }
    $g = @($prs | Group-Object mergeStateStatus | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' '
    Note ("open PRs = {0} ({1})" -f @($prs).Count, $g)
    $clean = @($prs | Where-Object { $_ -and $_.mergeStateStatus -eq 'CLEAN' -and -not $_.isDraft })
    foreach ($p in $clean) {
        $c = Invoke-GhText -Arguments @('api', "repos/$Repo/commits/$($p.headRefOid)/check-runs", '--jq', '[.check_runs[] | select(.name=="selftest" and .status=="completed" and .conclusion=="success" and (.app.id==15368))] | length')
        if ("$c".Trim() -eq '1') { Alert ("PR #$($p.number) is CLEAN + exact-head selftest green but not merged: $($p.title)") }
    }
    # merge cadence
    $mergedText = Invoke-GhText -Arguments @('pr', 'list', '--repo', $Repo, '--state', 'merged', '--limit', '20', '--json', 'number,mergedAt')
    $merged = @()
    if (-not [string]::IsNullOrWhiteSpace($mergedText)) { $merged = @($mergedText | ConvertFrom-Json) }
    $validMerged = @($merged | Where-Object { $_ -and $_.mergedAt } | Sort-Object mergedAt)
    $last = @($validMerged | Select-Object -Last 1)
    $lm = $null
    if ($last.Count -gt 0) {
        try { $lm = [datetime]::Parse($last[0].mergedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).ToUniversalTime() } catch { $lm = $null }
    }
    if ($last.Count -gt 0 -and $null -ne $lm) {
        $mins = [math]::Round(($now - $lm).TotalMinutes, 0)
        Note ("last merge #{0} {1} min ago" -f $last[0].number, $mins)
        $blockedOrClean = @($prs | Where-Object { $_ -and $_.mergeStateStatus -in @('CLEAN', 'BLOCKED', 'HAS_HOOKS', 'UNSTABLE') -and -not $_.isDraft })
        if ($mins -ge $MergeStaleMinutes -and $blockedOrClean.Count -gt 0) {
            Alert ("no merge for {0} min while {1} non-DIRTY PR(s) wait" -f $mins, $blockedOrClean.Count)
        }
    }
}
catch { Note "PR probe failed: $($_.Exception.Message)" }

# --- stack-queue log freshness ---
if (Test-Path -LiteralPath $StackQueueLogPath) {
    $age = [math]::Round(($now - (Get-Item -LiteralPath $StackQueueLogPath).LastWriteTimeUtc).TotalMinutes, 0)
    Note ("stack-queue.log last written $age min ago")
    if ($age -gt $StackQueueStaleMinutes) { Alert ("stack-queue.log stale: last written $age min ago") }
    $tail = @(Get-Content -LiteralPath $StackQueueLogPath -Tail 6 -ErrorAction SilentlyContinue)
    Note ("stack-queue tail: " + (($tail | Select-Object -Last 3) -join ' | '))
}
else { Alert ("stack-queue.log missing at $StackQueueLogPath") }

# --- orphaned shell candidates (read-only audit of tools/orphan-process-cleanup.ps1) ---
if (-not $SkipOrphanCheck) {
    if (Test-Path -LiteralPath $OrphanAuditScript) {
        try {
            $orphanOut = @(& $OrphanAuditScript -Audit -MinAgeSeconds $OrphanMinAgeSeconds 2>$null)
            $orphanText = (@($orphanOut | ForEach-Object { "$_" }) -join "`n")
            $om = [regex]::Match($orphanText, 'AUDIT candidates=(\d+)')
            if ($om.Success) {
                $oc = [int]$om.Groups[1].Value
                Note ("orphan audit candidates=$oc (read-only)")
                if ($oc -gt 0) { Alert ("$oc orphaned shell candidate(s) older than $OrphanMinAgeSeconds s (audit only; run tools/orphan-process-cleanup.ps1 -Audit)") }
            }
            else { Note 'orphan audit produced no candidate count' }
        }
        catch { Note "orphan audit failed: $($_.Exception.Message)" }
    }
    else { Note "orphan audit script not found: $OrphanAuditScript" }
}

# --- recent rate-limit / error signals in session store (read-only) ---
# Only real provider/subagent limit failures count: synthetic background-result rows with state=error.
# (Raw LIKE across all message data false-positives on diffs/logs that merely mention "429"/"quota".)
$py = @'
import sqlite3, sys
db = sys.argv[1]
since = int(sys.argv[2])
try:
    c = sqlite3.connect("file:" + db + "?mode=ro", uri=True)
    q = ("select count(*) from session_message where time_created > ? and type='synthetic' "
         "and data like '%\"state\":\"error\"%' and (lower(data) like '%usage limit%' or "
         "lower(data) like '%rate limit%' or lower(data) like '%quota%' or lower(data) like '%429%')")
    n = c.execute(q, (since,)).fetchone()[0]
    if n:
        print("kw=subagent-limit-error n=%d" % n)
except Exception as e:
    print("db-error: %s" % e)
'@
try {
    $sinceMs = [string]([DateTimeOffset]::new($now).ToUnixTimeMilliseconds() - ([int64]$SessionStoreLookbackMinutes * 60000))
    $pyOut = @($py | & $PythonCommand - $SessionStoreDbPath $sinceMs 2>$null)
    $outStr = ((@($pyOut | ForEach-Object { "$_" })) -join '; ').Trim()
    if ($outStr) {
        Note ("session-store limit/error signals ($($SessionStoreLookbackMinutes)m): $outStr")
        if ($outStr -match 'kw=') { Alert ("subagent limit/quota failures seen in session store ($($SessionStoreLookbackMinutes)m): $outStr") }
    }
}
catch { Note "session-store probe failed: $($_.Exception.Message)" }

# --- write markdown ---
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Watchdog - $($now.ToString('yyyy-MM-dd HH:mm'))Z")
[void]$md.AppendLine("")
[void]$md.AppendLine("Status: " + $(if ($alerts.Count -gt 0) { "**ALERTS: $($alerts.Count)**" } else { "clear" }))
[void]$md.AppendLine("")
if ($alerts.Count -gt 0) {
    [void]$md.AppendLine("## Alerts")
    foreach ($a in $alerts) { [void]$md.AppendLine("- $a") }
    [void]$md.AppendLine("")
}
[void]$md.AppendLine("## Notes")
foreach ($n in $notes) { [void]$md.AppendLine("- $n") }
$outMd = Join-Path $Project '.harness\WATCHDOG.md'
$outDir = Split-Path -Parent $outMd
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
Set-Content -LiteralPath $outMd -Value $md.ToString() -Encoding UTF8

foreach ($a in $alerts) { Write-Output ("ALERT: " + $a) }
foreach ($n in $notes) { Write-Output ("note: " + $n) }
Write-Output ("ALERTS: " + $alerts.Count)
if ($alerts.Count -gt 0) { exit 2 } else { exit 0 }
