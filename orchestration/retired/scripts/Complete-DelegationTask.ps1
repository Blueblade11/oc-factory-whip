<#
.SYNOPSIS
    Closes a delegated task: validates the specialist result, records it, stops
    the specialist model, releases the global lock and optionally reloads the
    primary model.
.DESCRIPTION
    Part of the sequential context-aware delegation architecture.

    Guards:
      - The task must be in status 'ready' or 'running'; a task that is already
        completed/failed/cancelled is NEVER overwritten (a specialist cannot
        clobber the primary task state).
      - The result file must validate against the registry schema; an incomplete
        or missing result marks the task 'failed' with the reason recorded
        (unfinished work is never silently discarded).
      - files_modified entries outside the package's allowed_paths are reported
        as scope violations on the task record.
      - The specialist model is always stopped (keep_alive=0) and its GPU memory
        release is VERIFIED (stabilization period + confirm readings) before the
        primary model is reloaded. If the release cannot be verified, the primary
        reload is skipped (no two models share the GPU) and recovery steps are
        printed. Inference servers are never terminated - models only.
      - The primary model is reloaded by default after a verified release
        (-NoReload skips this; the orchestrator's next inference would then
        trigger the reload automatically).

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\Complete-DelegationTask.ps1 -ProjectId my-app -TaskId dele-001
    .\Complete-DelegationTask.ps1 -ProjectId my-app -TaskId dele-001 -NoReload
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ProjectId,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$ResultFile = '',
    [switch]$NoReload
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')

$Registry = Get-Registry
$out = [ordered]@{ ok = $false; project_id = $ProjectId; task_id = $TaskId }

function Add-TaskEvent { param([string]$Phase, [string]$Detail = '')
    Add-JsonlEvent -Path (Join-Path $taskDir 'events.jsonl') -Event @{
        utc = (Get-UtcNow); task_id = $TaskId; project_id = $ProjectId; phase = $Phase; detail = $Detail
    }
    Add-JsonlEvent -Path (Join-Path (Get-ProjectDir $ProjectId) 'ledger.jsonl') -Event @{
        utc = (Get-UtcNow); task_id = $TaskId; project_id = $ProjectId; event = $Phase; detail = $Detail
    }
}

try {
    $taskDir = Get-TaskDir -ProjectId $ProjectId -TaskId $TaskId
    $taskFile = Join-Path $taskDir 'task.json'
    if (-not (Test-Path $taskFile)) { throw "no such task: $ProjectId/$TaskId" }
    $task = Read-JsonFile $taskFile
    $Specialist = $task.specialist
    $out.specialist = $Specialist

    # ---- guard: state transitions --------------------------------------------
    if ($task.status -notin @('ready', 'running')) {
        $out.error = "task status is '$($task.status)'; refusing to overwrite finished task state"
        $out | ConvertTo-Json -Depth 8
        exit 2
    }

    # State-only tasks (-SkipSwap in New-DelegationTask) never touched the
    # engines: skip the GPU verification/reload steps for them (the primary
    # model is still resident; measuring a "release" would be meaningless).
    $swapSkipped = $false
    $eventsPath = Join-Path $taskDir 'events.jsonl'
    if (Test-Path $eventsPath) {
        foreach ($line in @(Get-Content $eventsPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $ev = $line | ConvertFrom-Json; if ($ev.phase -eq 'swap-skipped') { $swapSkipped = $true; break } } catch { }
        }
    }
    $out.swap_skipped = $swapSkipped

    # ---- read + validate result ------------------------------------------------
    if ([string]::IsNullOrWhiteSpace($ResultFile)) { $ResultFile = Join-Path $taskDir 'result.json' }
    $resultErrors = @()
    $Result = $null
    if (Test-Path $ResultFile) {
        try { $Result = Read-JsonFile $ResultFile }
        catch { $resultErrors += "result file corrupted: $($_.Exception.Message)" }
        if ($null -ne $Result) {
            if ($Result.PSObject.Properties['task_id'] -and $Result.task_id -ne $TaskId) {
                $resultErrors += "result task_id ('$($Result.task_id)') does not match ('$TaskId')"
            }
            $resultErrors += (Validate-ResultFile -Result $Result -Registry $Registry)
        }
    }
    else {
        $resultErrors += "result file missing: $ResultFile (specialist produced no deliverable record)"
    }

    $now = Get-UtcNow
    $scopeViolations = @()

    if ($resultErrors.Count -eq 0) {
        # ---- scope check -------------------------------------------------------
        $projectFile = Join-Path (Get-ProjectDir $ProjectId) 'project.json'
        $projectRoot = (Read-JsonFile $projectFile).root_path
        $package = Read-JsonFile (Join-Path $taskDir 'package.json')
        $allowed = @($package.allowed_paths) | ForEach-Object { [string]$_ }
        foreach ($fm in @($Result.files_modified)) {
            $p = [string]$fm
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $projectRoot $p }
            if (-not (Test-PathUnderAny -FilePath $p -AllowedPaths $allowed -ProjectRoot $projectRoot)) {
                $scopeViolations += $p
            }
        }
        $task.status = $(if ($Result.status -eq 'completed') { 'completed' } else { $Result.status })
        $out.result_status = $Result.status
        Add-TaskEvent -Phase "result-recorded" -Detail ($Result | ConvertTo-Json -Depth 8 -Compress)
    }
    else {
        $task.status = 'failed'
        $out.result_status = 'failed'
        Add-TaskEvent -Phase 'result-invalid' -Detail ($resultErrors -join '; ')
    }

    if ($scopeViolations.Count -gt 0) {
        $task.scope_violations = $scopeViolations
        Add-TaskEvent -Phase 'scope-violation' -Detail ($scopeViolations -join '; ')
        $out.scope_violations = $scopeViolations
    }

    $task.updated_utc = $now
    $task.finished_utc = $now
    $task.error = $(if ($resultErrors.Count -gt 0) { $resultErrors -join '; ' } else { $null })
    $task.history += [ordered]@{
        utc    = $now
        event  = $task.status
        detail = $(if ($resultErrors.Count -gt 0) { $task.error } else { "result recorded by Complete-DelegationTask" })
    }
    Write-JsonAtomic -Path $taskFile -Object $task
    Add-TaskEvent -Phase $task.status -Detail "task closed by orchestration layer"

    # ---- always stop the specialist and VERIFY the GPU was released -----------
    # (skipped for state-only tasks: the engines were never touched)
    if ($swapSkipped) {
        $gpuReleased = $true
        $out.specialist_stop = 'skipped-swap-skipped'
        $out.gpu_release_verified = 'skipped-swap-skipped'
        $out.primary_reload = 'skipped-swap-skipped'
        Add-TaskEvent -Phase 'gpu-steps' -Detail 'skipped: state-only task (-SkipSwap); engines were never touched'
    }
    else {
    $specialistModel = $Registry.specialists.$Specialist.model
    $stopScript = Join-Path $PSScriptRoot 'Invoke-Ollama.ps1'
    $stopOut = & $stopScript -Action stop -Model $specialistModel 2>&1 | Out-String
    $out.specialist_stop = ($LASTEXITCODE -eq 0)
    if ($LASTEXITCODE -ne 0) { $out.specialist_stop_error = $stopOut.Trim() }
    Add-TaskEvent -Phase 'specialist-stop' -Detail $stopOut.Trim()

    $waitOut = & $stopScript -Action wait-unloaded -Model $specialistModel `
        -WaitTimeoutSec $Registry.policy.swap.unload_timeout_sec `
        -PollIntervalSec $Registry.policy.swap.poll_interval_sec `
        -StabilizeSec $Registry.policy.swap.stabilize_sec `
        -ConfirmReadings $Registry.policy.swap.vram_confirm_readings `
        -VramThresholdMib $Registry.policy.swap.vram_free_threshold_mib 2>&1 | Out-String
    $gpuReleased = ($LASTEXITCODE -eq 0)
    $out.gpu_release_verified = $gpuReleased
    if (-not $gpuReleased) { $out.gpu_release_error = $waitOut.Trim() }
    Add-TaskEvent -Phase 'gpu-release-verification' -Detail $waitOut.Trim()

    # ---- reload the primary model (spec step 12) -------------------------------
    # Gated: if the specialist's memory was not verifiably released, do NOT load
    # the next model (two models would share the GPU). The lock is still released
    # so the orchestrator can recover; nothing is killed, servers stay up.
    if ($NoReload) {
        $out.primary_reload = 'skipped-by-request'
        Add-TaskEvent -Phase 'primary-reload' -Detail 'skipped (-NoReload)'
    }
    elseif (-not $gpuReleased) {
        $out.primary_reload = 'skipped-gpu-not-released'
        $out.recovery = 'Run Invoke-Ollama.ps1 -Action stop, then Invoke-Basalt.ps1 -Action load once VRAM is free. Servers were NOT terminated.'
        Add-TaskEvent -Phase 'primary-reload' -Detail 'SKIPPED: specialist GPU memory release not verified'
    }
    else {
        $loadScript = Join-Path $PSScriptRoot 'Invoke-Basalt.ps1'
        $loadOut = & $loadScript -Action load -Model $Registry.primary.model `
            -WaitTimeoutSec $Registry.policy.swap.load_timeout_sec 2>&1 | Out-String
        $out.primary_reload = ($LASTEXITCODE -eq 0)
        if ($LASTEXITCODE -ne 0) {
            $out.primary_reload_error = $loadOut.Trim()
            $out.recovery = 'Primary reload failed. The orchestrator''s next inference will retry the load automatically (Basalt retries twice). Servers were NOT terminated.'
        }
        Add-TaskEvent -Phase 'primary-reload' -Detail $loadOut.Trim()
    }
    }

    # ---- release lock -----------------------------------------------------------
    $lockPath = Get-LockPath
    $lock = Get-GlobalLock
    if ($null -ne $lock -and -not $lock.corrupted -and $lock.task_id -eq $TaskId) {
        Release-GlobalLock -LockPath $lockPath
        Add-TaskEvent -Phase 'lock-released'
    }
    elseif ($null -ne $lock -and $lock.corrupted) {
        Release-GlobalLock -LockPath $lockPath
        Add-TaskEvent -Phase 'lock-released' -Detail 'corrupt lock file removed'
    }

    if ($swapSkipped) { $out.ok = ($task.status -eq 'completed') }
    else { $out.ok = ($task.status -eq 'completed' -and $gpuReleased -and ($NoReload -or $out.primary_reload -eq $true)) }
    $out.task_status = $task.status
    $out.task_dir = $taskDir
    $out | ConvertTo-Json -Depth 8
    if ($out.ok) { exit 0 } else { exit 1 }
}
catch {
    $out.error = $_.Exception.Message
    # Best effort: still try to free the GPU and release the lock so the system recovers.
    try {
        $taskFile2 = Join-Path (Get-TaskDir -ProjectId $ProjectId -TaskId $TaskId) 'task.json'
        if (Test-Path $taskFile2) {
            $t2 = Read-JsonFile $taskFile2
            if ($t2.status -in @('ready', 'running')) {
                $t2.status = 'failed'; $t2.error = "completion exception: $($_.Exception.Message)"
                $t2.updated_utc = Get-UtcNow; $t2.finished_utc = Get-UtcNow
                Write-JsonAtomic -Path $taskFile2 -Object $t2
            }
        }
        $lock2 = Get-GlobalLock
        if ($null -ne $lock2 -and -not $lock2.corrupted -and $lock2.task_id -eq $TaskId) {
            Release-GlobalLock -LockPath (Get-LockPath)
        }
        elseif ($null -ne $lock2 -and $lock2.corrupted) { Release-GlobalLock -LockPath (Get-LockPath) }
    }
    catch { }
    $out | ConvertTo-Json -Depth 8
    exit 1
}
