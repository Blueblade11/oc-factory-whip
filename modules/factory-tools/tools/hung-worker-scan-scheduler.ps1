#Requires -Version 5.1
<#
.SYNOPSIS
    Install / remove / inspect the scheduled report-only hung-worker scan (T408 / #500).

.DESCRIPTION
    Registration helper for tools/hung-worker-scan-report.ps1. Two paths exist:

      * Preferred (this machine): OpenCode shell cron `hung-worker-scan-report`
        recorded in config/cron-registry.json (0 model tokens, hosted by the
        OpenCode service). -PrintCronPayload emits the exact Code Mode
        tools.automation.create snippet; the orchestrator registers it and
        records the returned id in the registry.
      * Legacy fallback (machines without the OpenCode cron service): a
        Windows Scheduled Task `Hung-Worker-Scan-Report` that runs
        tools/hung-worker-scan-report.ps1 every -CadenceMinutes (default 15;
        issue range 10-15) through the windowless tools/task-hidden-launcher.vbs
        when present, else pwsh.exe directly.

    Actions (mutually exclusive; default -Status):
      -Status            read-only: cron registry entry + Windows task state
      -Install           register the Windows Scheduled Task (refuses to
                         overwrite an existing task unless -Force)
      -Remove            unregister ONLY the exact named Windows Scheduled Task
                         (idempotent: absent task is a no-op)
      -PrintCronPayload  read-only: emit the Code Mode snippet for the
                         OpenCode shell cron

    -DryRun renders the exact commands/payload for -Install/-Remove/-Status
    without touching Task Scheduler (read-only registry lookups still run).

    The script never executes the scanner itself, never terminates processes,
    never interrupts sessions and never mutates the board, budget ledger or
    journal. Install/remove are never run automatically by tests or by
    repository changes.

.PARAMETER Root
    Factory root (default: root resolved from this script's dual layout:
    <root>\tools on a live install, <repo>\modules\factory-tools\tools in a checkout).

.PARAMETER TaskName
    Windows Scheduled Task name (default Hung-Worker-Scan-Report). Wildcard
    characters are rejected so -Remove can never match more than one task.

.PARAMETER CadenceMinutes
    Repetition interval in minutes for the Windows task and the printed cron
    expression (default 15; issue range 10-15). Windows task accepts 1-1440;
    -PrintCronPayload requires 1-59 (*/N * * * *).

.PARAMETER RunnerPath
    Runner script to schedule (default: <Root>\tools\hung-worker-scan-report.ps1,
    else <Root>\modules\factory-tools\tools\hung-worker-scan-report.ps1).

.PARAMETER PwshExe
    PowerShell 7 executable for the direct action (test seam; default: the
    current PowerShell 7 host path, else pwsh.exe on PATH).

.PARAMETER DryRun
    Render the plan/commands without creating, removing or querying any
    scheduled task. -Install/-Remove touch nothing on the machine.

.PARAMETER Force
    -Install may replace an existing task with the same name.

.PARAMETER Json
    -Status only: emit the status object as JSON.

.EXAMPLE
    pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Status
    pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Install -DryRun
    pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Install
    pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -Remove
    pwsh -NoProfile -File tools/hung-worker-scan-scheduler.ps1 -PrintCronPayload

.OUTPUTS
    Exit 0 = ok (installed / removed / already absent / status rendered).
    Exit 1 = blocked (task exists without -Force on install).
    Exit 2 = usage/IO error (bad parameters, runner missing, Task Scheduler unavailable).

.NOTES
    Read-only unless -Install or -Remove is given without -DryRun.
    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$TaskName = 'Hung-Worker-Scan-Report',
    [int]$CadenceMinutes = 15,
    [string]$RunnerPath = '',
    [string]$PwshExe = '',
    [switch]$Status,
    [switch]$Install,
    [switch]$Remove,
    [switch]$PrintCronPayload,
    [switch]$DryRun,
    [switch]$Force,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Get-HwssRepoRoot {
    # Dual layout, same heuristic as hung-worker-scanner.ps1.
    param([string]$ScriptRoot)
    $root = Split-Path -Parent $ScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'orchestration'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'orchestration')) { $root = $candidate }
    }
    return $root
}

function Resolve-HwssPath {
    param([string]$Path, [string]$Base)
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path $Base $Path))
}

function Get-HwssPwshExe {
    param([string]$Explicit)
    if ($Explicit) { return $Explicit }
    if ($PSVersionTable.PSEdition -eq 'Core') {
        try { return (Get-Process -Id $PID).Path } catch { }
    }
    $cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function Get-HwssRegistryEntry {
    param([string]$RepoRoot, [string]$Name)
    $path = Join-Path $RepoRoot 'config\cron-registry.json'
    $result = [ordered]@{
        path    = $path
        present = $false
        entry   = $null
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $result }
    $result.present = $true
    try {
        $reg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($c in @($reg.crons)) {
            if ($null -ne $c -and [string]$c.name -eq $Name) { $result.entry = $c; break }
        }
    }
    catch { $result.entry = $null }
    return $result
}

function Get-HwssTaskActionSpec {
    param([string]$FactoryRoot, [string]$Runner, [string]$Pwsh)
    $launcher = Join-Path $FactoryRoot 'tools\task-hidden-launcher.vbs'
    if (Test-Path -LiteralPath $launcher -PathType Leaf) {
        return [ordered]@{
            method  = 'hidden-launcher'
            execute = 'wscript.exe'
            argument = ('//B //NoLogo "{0}" pwsh -NoProfile -ExecutionPolicy Bypass -File "{1}"' -f $launcher, $Runner)
        }
    }
    return [ordered]@{
        method  = 'direct-pwsh'
        execute = $Pwsh
        argument = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $Runner)
    }
}

function Get-HwssCronExpression {
    param([int]$Cadence)
    if ($Cadence -lt 1 -or $Cadence -gt 59) { return $null }
    return ('*/{0} * * * *' -f $Cadence)
}

# ------------------------------------------------------------------ validation

$actionCount = 0
if ($Status) { $actionCount++ }
if ($Install) { $actionCount++ }
if ($Remove) { $actionCount++ }
if ($PrintCronPayload) { $actionCount++ }
if ($actionCount -gt 1) {
    [Console]::Error.WriteLine('hung-worker-scan-scheduler: choose only one of -Status, -Install, -Remove, -PrintCronPayload')
    exit 2
}
if ($actionCount -eq 0) { $Status = $true }

if ([string]::IsNullOrWhiteSpace($TaskName)) {
    [Console]::Error.WriteLine('hung-worker-scan-scheduler: -TaskName must not be empty')
    exit 2
}
if ($TaskName.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
    [Console]::Error.WriteLine(('hung-worker-scan-scheduler: -TaskName must not contain wildcard characters: {0}' -f $TaskName))
    exit 2
}
if ($CadenceMinutes -lt 1 -or $CadenceMinutes -gt 1440) {
    [Console]::Error.WriteLine('hung-worker-scan-scheduler: -CadenceMinutes must be between 1 and 1440')
    exit 2
}

$repoRoot = Get-HwssRepoRoot -ScriptRoot $PSScriptRoot
if ($Root) { $factoryRoot = Resolve-HwssPath -Path $Root -Base (Get-Location).Path }
else { $factoryRoot = $repoRoot }
if (-not (Test-Path -LiteralPath $factoryRoot -PathType Container)) {
    [Console]::Error.WriteLine(('hung-worker-scan-scheduler: root not found: {0}' -f $factoryRoot))
    exit 2
}

$runner = ''
if ($RunnerPath) { $runner = Resolve-HwssPath -Path $RunnerPath -Base $factoryRoot }
else {
    foreach ($candidate in @(
            (Join-Path $factoryRoot 'tools\hung-worker-scan-report.ps1'),
            (Join-Path $factoryRoot 'modules\factory-tools\tools\hung-worker-scan-report.ps1'))) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $runner = $candidate; break }
    }
}

# ------------------------------------------------------------------ PrintCronPayload

if ($PrintCronPayload) {
    $cronExpr = Get-HwssCronExpression -Cadence $CadenceMinutes
    if (-not $cronExpr) {
        [Console]::Error.WriteLine('hung-worker-scan-scheduler: -PrintCronPayload requires -CadenceMinutes between 1 and 59')
        exit 2
    }
    $line1 = 'const root = ' + ($factoryRoot | ConvertTo-Json -Compress) + ';'
    $command = 'pwsh -NoProfile -File "' + (Join-Path $factoryRoot 'tools\hung-worker-scan-report.ps1') + '"'
    $line2 = 'await tools.automation.create({'
    $line3 = '  name: "hung-worker-scan-report",'
    $line4 = '  trigger: { type: "cron", cron: ' + ($cronExpr | ConvertTo-Json -Compress) + ', tz: "UTC" },'
    $line5 = '  action: { type: "shell", command: ' + ($command | ConvertTo-Json -Compress) + ' },'
    $line6 = '  timeout: "5 minutes"'
    $line7 = '});'
    Write-Output ($line1 + "`n" + $line2 + "`n" + $line3 + "`n" + $line4 + "`n" + $line5 + "`n" + $line6 + "`n" + $line7)
    Write-Output ''
    Write-Output ('# Record the returned automation id in config/cron-registry.json (cron name hung-worker-scan-report) and change its status to active.')
    exit 0
}

# ------------------------------------------------------------------ Install

if ($Install) {
    if (-not $runner -or -not (Test-Path -LiteralPath $runner -PathType Leaf)) {
        [Console]::Error.WriteLine('hung-worker-scan-scheduler: runner script not found (tools\hung-worker-scan-report.ps1)')
        exit 2
    }
    $pwsh = Get-HwssPwshExe -Explicit $PwshExe
    if (-not $pwsh) {
        [Console]::Error.WriteLine('hung-worker-scan-scheduler: PowerShell 7 (pwsh.exe) not found; pass -PwshExe')
        exit 2
    }
    $spec = Get-HwssTaskActionSpec -FactoryRoot $factoryRoot -Runner $runner -Pwsh $pwsh
    $description = ('Report-only hung-worker scan (T408 / #500): runs hung-worker-scan-report.ps1 every {0} min, writes JSON evidence under .harness\evidence\hung-worker-scan\. No destructive actions.' -f $CadenceMinutes)

    if ($DryRun) {
        Write-Output 'DRY-RUN: no scheduled task was created or changed'
        Write-Output ('task: {0}' -f $TaskName)
        Write-Output ('action-method: {0}' -f $spec.method)
        Write-Output ('execute: {0}' -f $spec.execute)
        Write-Output ('argument: {0}' -f $spec.argument)
        Write-Output ('working-directory: {0}' -f $factoryRoot)
        Write-Output ('trigger: once, then repeating every {0} minutes' -f $CadenceMinutes)
        Write-Output 'settings: MultipleInstances=IgnoreNew, ExecutionTimeLimit=5m, StartWhenAvailable, AllowStartIfOnBatteries'
        Write-Output ('register: Register-ScheduledTask -TaskName ''{0}'' -Action (New-ScheduledTaskAction -Execute ''{1}'' -Argument ''{2}'' -WorkingDirectory ''{3}'') -Trigger (New-ScheduledTaskTrigger -Once -RepetitionInterval (New-TimeSpan -Minutes {4})) -Settings (New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew) -Description ''{5}''' -f $TaskName, $spec.execute, $spec.argument, $factoryRoot, $CadenceMinutes, $description)
        exit 0
    }

    Import-Module ScheduledTasks -ErrorAction Stop
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing -and -not $Force) {
        Write-Output ('BLOCKED: scheduled task ''{0}'' already exists; pass -Force to replace it' -f $TaskName)
        exit 1
    }
    $action = New-ScheduledTaskAction -Execute $spec.execute -Argument $spec.argument -WorkingDirectory $factoryRoot
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes $CadenceMinutes)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Description $description -Force:$Force | Out-Null
    Write-Output ('installed: scheduled task ''{0}'' every {1} minute(s), action={2} -> {3}' -f $TaskName, $CadenceMinutes, $spec.method, $runner)
    exit 0
}

# ------------------------------------------------------------------ Remove

if ($Remove) {
    if ($DryRun) {
        Write-Output 'DRY-RUN: scheduled task not queried or removed'
        Write-Output ('task: {0}' -f $TaskName)
        Write-Output ('remove: Unregister-ScheduledTask -TaskName ''{0}'' -Confirm:$false' -f $TaskName)
        exit 0
    }
    Import-Module ScheduledTasks -ErrorAction Stop
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Output ('not registered: scheduled task ''{0}'' not found (nothing to remove)' -f $TaskName)
        exit 0
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output ('removed: scheduled task ''{0}''' -f $TaskName)
    exit 0
}

# ------------------------------------------------------------------ Status

$registry = Get-HwssRegistryEntry -RepoRoot $factoryRoot -Name 'hung-worker-scan-report'
$regInfo = [ordered]@{
    path    = $registry.path
    present = [bool]$registry.present
    found   = ($null -ne $registry.entry)
    name    = $(if ($registry.entry) { [string]$registry.entry.name } else { $null })
    id      = $(if ($registry.entry) { $registry.entry.id } else { $null })
    cron    = $(if ($registry.entry) { [string]$registry.entry.cron } else { $null })
    shell   = $(if ($registry.entry) { [string]$registry.entry.shell } else { $null })
    status  = $(if ($registry.entry) { [string]$registry.entry.status } else { $null })
}

$taskInfo = [ordered]@{
    queried      = $false
    registered   = $null
    state        = $null
    last_run     = $null
    last_result  = $null
    next_run     = $null
    error        = $null
}

if ($DryRun) {
    $taskInfo.error = 'dry-run: Task Scheduler not queried'
}
else {
    try {
        Import-Module ScheduledTasks -ErrorAction Stop
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $taskInfo.queried = $true
        if ($task) {
            $taskInfo.registered = $true
            $taskInfo.state = [string]$task.State
            $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($info) {
                $taskInfo.last_run = $(if ($info.LastRunTime) { $info.LastRunTime.ToUniversalTime().ToString('o') } else { $null })
                $taskInfo.last_result = $info.LastTaskResult
                $taskInfo.next_run = $(if ($info.NextRunTime) { $info.NextRunTime.ToUniversalTime().ToString('o') } else { $null })
            }
        }
        else { $taskInfo.registered = $false }
    }
    catch {
        $taskInfo.error = $_.Exception.Message
    }
}

$statusObj = [ordered]@{
    schema              = 1
    tool                = 'hung-worker-scan-scheduler'
    mode                = 'report-only-registration-helper'
    dry_run             = [bool]$DryRun
    root                = $factoryRoot
    runner              = $runner
    task_name           = $TaskName
    cadence_minutes     = $CadenceMinutes
    cron_expression     = (Get-HwssCronExpression -Cadence $CadenceMinutes)
    cron_registry       = $regInfo
    windows_task        = $taskInfo
    preferred_path      = 'opencode-shell-cron'
}

if ($Json) {
    Write-Output ($statusObj | ConvertTo-Json -Depth 6)
    exit 0
}

Write-Output ('hung-worker-scan-scheduler: root={0}' -f $factoryRoot)
Write-Output ('runner: {0}' -f $(if ($runner) { $runner } else { 'NOT FOUND' }))
Write-Output 'preferred registration: OpenCode shell cron hung-worker-scan-report'
Write-Output ('cron registry: file={0} found={1} name={2} cron={3} status={4} id={5}' -f $regInfo.path, $regInfo.found, $regInfo.name, $regInfo.cron, $regInfo.status, $regInfo.id)
if ($DryRun) { Write-Output 'windows task: not queried (dry-run)' }
elseif ($taskInfo.error) { Write-Output ('windows task: query error: {0}' -f $taskInfo.error) }
elseif ($taskInfo.registered) { Write-Output ('windows task: {0} state={1} last_result={2} next_run={3}' -f $TaskName, $taskInfo.state, $taskInfo.last_result, $taskInfo.next_run) }
else { Write-Output ('windows task: {0} not registered' -f $TaskName) }
exit 0
