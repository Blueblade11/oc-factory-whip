#Requires -Version 5.1
<#
.SYNOPSIS
    D-224 split 1/3: in-session HTTP 429 detection + recording (T549 / #513).
.DESCRIPTION
    Detection and recording only. Swap path (T547) and duplicate-session guard
    (T548) plug in via the recorded event payload (SessionId, TaskId, Model,
    Worktree). Never spawns sessions.
#>

if (-not $env:WORKER_429_JOURNAL_PATH) { $env:WORKER_429_JOURNAL_PATH = '' }
$script:Worker429JournalPath = if ($env:WORKER_429_JOURNAL_PATH) { $env:WORKER_429_JOURNAL_PATH } else { Join-Path $env:TEMP 'worker-429-events.jsonl' }

function Get-Worker429JournalPath {
    param([string]$JournalPath)
    if ($JournalPath) { return $JournalPath }
    if ($script:Worker429JournalPath) { return $script:Worker429JournalPath }
    if ($env:WORKER_429_JOURNAL_PATH) { return $env:WORKER_429_JOURNAL_PATH }
    return (Join-Path $env:TEMP 'worker-429-events.jsonl')
}

function Test-Worker429Response {
    param([object]$Response, [string]$Body)
    if ($null -ne $Response) {
        try { if ([int]$Response.StatusCode -eq 429) { return $true } } catch { }
        try { if ([int]$Response.Status -eq 429) { return $true } } catch { }
    }
    if ($Body -match '(?i)\b429\b|rate.?limit|too many requests|quota exceeded|usage limit') { return $true }
    return $false
}

function Record-Worker429Event {
    param(
        [string]$TaskId, [string]$SessionId, [string]$Model, [string]$Worktree, [string]$Source,
        [string]$JournalPath
    )
    $jp = Get-Worker429JournalPath -JournalPath $JournalPath
    $evt = [ordered]@{
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
        taskId    = $TaskId
        sessionId  = $SessionId
        model      = $Model
        worktree   = $Worktree
        source     = $Source
        kind       = 'http-429'
    }
    $line = ($evt | ConvertTo-Json -Compress)
    Add-Content -Path $jp -Value $line -Encoding UTF8
    return $evt
}

function Get-Worker429Events {
    param([string]$JournalPath)
    $jp = Get-Worker429JournalPath -JournalPath $JournalPath
    if (-not (Test-Path $jp)) { return @() }
    return (Get-Content $jp | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
}
