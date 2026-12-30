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

function Get-WorkerSwapErrorClass {
    # D-224 (#1064): swap-eligible provider error classes (same path as HTTP
    # 429): rate-limit, provider.go-active, provider.rejected,
    # provider.unavailable, provider.health-probe-skipped. Returns the class
    # string or $null for non-swap-eligible errors.
    param([string]$ErrType = '', [string]$ErrStatus = '', [string]$ErrMessage = '')
    $t = [string]$ErrType
    $s = [string]$ErrStatus
    $m = [string]$ErrMessage
    if ($s -eq '429' -or $t -match '(?i)rate.?limit' -or $m -match '(?i)\b429\b|rate.?limit|too many requests|quota exceeded|usage limit') { return 'rate-limit' }
    if ($t -match '(?i)go-active' -or $m -match '(?i)opencode\s+go\s+is\s+active') { return 'provider.go-active' }
    if ($m -match '(?i)provider\s+rejected\s+this\s+request') { return 'provider.rejected' }
    if ($m -match '(?i)upstream\s+model\s+provider\s+is\s+temporarily\s+unavailable') { return 'provider.unavailable' }
    if ($m -match '(?i)provider\s+health\s+probe\s+skipped') { return 'provider.health-probe-skipped' }
    return $null
}

function Test-Worker429Response {
    param([object]$Response, [string]$Body)
    $status = ''
    $type = ''
    $message = [string]$Body
    if ($null -ne $Response) {
        try { if ([int]$Response.StatusCode -eq 429) { return $true } } catch { }
        try { if ([int]$Response.Status -eq 429) { return $true } } catch { }
        try { if ($Response.Status) { $status = [string]$Response.Status } } catch { }
        try { if ($Response.type) { $type = [string]$Response.type } } catch { }
        try { if ($Response.message) { $message = "$message $([string]$Response.message)" } } catch { }
        try { if ($Response.error) { $message = "$message $([string]$Response.error)" } } catch { }
    }
    if ($null -ne (Get-WorkerSwapErrorClass -ErrType $type -ErrStatus $status -ErrMessage $message)) { return $true }
    return $false
}

function Record-Worker429Event {
    param(
        [string]$TaskId, [string]$SessionId, [string]$Model, [string]$Worktree, [string]$Source,
        [string]$JournalPath, [string]$ErrorClass = 'rate-limit'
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
        errorClass = $ErrorClass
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
