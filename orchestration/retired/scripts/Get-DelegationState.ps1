<#
.SYNOPSIS
    Read-only inspection of delegation state (projects, tasks, audit trail, lock).
.EXAMPLE
    .\Get-DelegationState.ps1 -Action list-projects
    .\Get-DelegationState.ps1 -Action list-tasks -ProjectId my-app
    .\Get-DelegationState.ps1 -Action show-task -ProjectId my-app -TaskId dele-001
    .\Get-DelegationState.ps1 -Action audit -ProjectId my-app -Last 20
    .\Get-DelegationState.ps1 -Action check-lock
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('list-projects', 'list-tasks', 'show-task', 'audit', 'check-lock')]
    [string]$Action,
    [string]$ProjectId = '',
    [string]$TaskId = '',
    [string]$Status = '',
    [int]$Last = 50
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')

function Read-JsonlTail { param([string]$Path, [int]$Count)
    if (-not (Test-Path $Path)) { return @() }
    $lines = Get-Content $Path -Tail $Count
    $items = @()
    foreach ($l in $lines) {
        if ([string]::IsNullOrWhiteSpace($l)) { continue }
        try { $items += ($l | ConvertFrom-Json) } catch { $items += @{ corrupted_line = $l } }
    }
    return $items
}

$stateRoot = Get-StateRoot
switch ($Action) {
    'list-projects' {
        $projects = @()
        if (Test-Path $stateRoot) {
            Get-ChildItem $stateRoot -Directory | Where-Object { $_.Name -notlike '_*' } | ForEach-Object {
                $pf = Join-Path $_.FullName 'project.json'
                if (Test-Path $pf) { $projects += (Read-JsonFile $pf) }
            }
        }
        @{ ok = $true; action = $Action; count = $projects.Count; projects = $projects } | ConvertTo-Json -Depth 8
    }
    'list-tasks' {
        if (-not $ProjectId) { throw 'list-tasks requires -ProjectId' }
        $tasksDir = Join-Path (Get-ProjectDir $ProjectId) 'tasks'
        $tasks = @()
        if (Test-Path $tasksDir) {
            Get-ChildItem $tasksDir -Directory | ForEach-Object {
                $tf = Join-Path $_.FullName 'task.json'
                if (Test-Path $tf) {
                    $t = Read-JsonFile $tf
                    if (-not $Status -or $t.status -eq $Status) {
                        $tasks += [ordered]@{
                            task_id = $t.task_id; status = $t.status; specialist = $t.specialist
                            created_utc = $t.created_utc; updated_utc = $t.updated_utc
                            objective = $t.objective; error = $t.error
                        }
                    }
                }
            }
        }
        @{ ok = $true; action = $Action; project_id = $ProjectId; count = $tasks.Count; tasks = $tasks } | ConvertTo-Json -Depth 8
    }
    'show-task' {
        if (-not $ProjectId -or -not $TaskId) { throw 'show-task requires -ProjectId and -TaskId' }
        $taskDir = Get-TaskDir -ProjectId $ProjectId -TaskId $TaskId
        $tf = Join-Path $taskDir 'task.json'
        if (-not (Test-Path $tf)) { throw "no such task: $ProjectId/$TaskId" }
        $result = $null
        $rf = Join-Path $taskDir 'result.json'
        if (Test-Path $rf) { $result = Read-JsonFile $rf }
        @{
            ok      = $true
            action  = $Action
            task    = (Read-JsonFile $tf)
            package = (Read-JsonFile (Join-Path $taskDir 'package.json'))
            result  = $result
            events  = (Read-JsonlTail -Path (Join-Path $taskDir 'events.jsonl') -Count $Last)
        } | ConvertTo-Json -Depth 12
    }
    'audit' {
        if (-not $ProjectId) { throw 'audit requires -ProjectId' }
        @{
            ok      = $true
            action  = $Action
            project = (Read-JsonFile (Join-Path (Get-ProjectDir $ProjectId) 'project.json'))
            ledger  = (Read-JsonlTail -Path (Join-Path (Get-ProjectDir $ProjectId) 'ledger.jsonl') -Count $Last)
        } | ConvertTo-Json -Depth 12
    }
    'check-lock' {
        $lock = Get-GlobalLock
        $reg = Get-Registry
        $stale = $false; $age_minutes = $null
        if ($null -ne $lock -and -not $lock.corrupted -and $lock.acquired_utc) {
            try {
                $acquired = ConvertTo-UtcDateTime $lock.acquired_utc
                $age_minutes = [math]::Round(((Get-Date).ToUniversalTime() - $acquired).TotalMinutes, 1)
                $stale = $age_minutes -gt $reg.policy.lock.stale_after_minutes
            }
            catch { }
        }
        @{
            ok            = $true
            action        = $Action
            lock_present  = ($null -ne $lock)
            lock          = $lock
            age_minutes   = $age_minutes
            stale         = $stale
            gpu_used_mib  = (Get-GpuUsedMib)
        } | ConvertTo-Json -Depth 10
    }
}
