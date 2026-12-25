<#
.SYNOPSIS
    Opens a delegated task: validates the context package, persists task state,
    acquires the global GPU lock, unloads the primary model and waits until the
    GPU is free for the specialist.
.DESCRIPTION
    Part of the sequential context-aware delegation architecture. Run by the
    orchestrator (Qwen4) BEFORE launching a specialist subagent.

    Sequence performed:
      1. validate context package against registry schema
      2. register the project if new (project.json)
      3. create task state (tasks/<id>/task.json, package.json, events.jsonl)
      4. acquire the single global delegation lock (fails if one is held)
      5. unload the primary model (Basalt POST /v1/unload)
      6. wait until the model is unloaded and GPU memory is freed
      7. mark task 'ready' and print launch instructions

    On any failure after state creation the task is marked 'failed' with the
    reason recorded, the lock is released, and unfinished work is never
    silently discarded.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\New-DelegationTask.ps1 -ProjectId my-app -TaskId dele-001 `
        -PackageFile .\package.json -Specialist coder
    .\New-DelegationTask.ps1 -ProjectId my-app -TaskId dele-001 `
        -PackageFile .\package.json -Specialist light -SkipSwap   # state-only test
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ProjectId,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [Parameter(Mandatory = $true)][string]$PackageFile,
    [Parameter(Mandatory = $true)][ValidateSet('light', 'coder')][string]$Specialist,
    [string]$ProjectRoot = '',
    [string]$ParentSession = '',
    [string]$Objective = '',
    [switch]$SkipSwap
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')

$Registry = Get-Registry
$out = [ordered]@{ ok = $false; project_id = $ProjectId; task_id = $TaskId; specialist = $Specialist }

function Fail-Task { param([string]$Reason, [string]$Detail = '')
    Write-OrchEvent -Phase 'failed' -Detail $Detail
    if (Test-Path $taskFile) {
        $t = Read-JsonFile $taskFile
        $t.status = 'failed'
        $t.updated_utc = Get-UtcNow
        $t.error = $Reason
        $t.history += [ordered]@{ utc = (Get-UtcNow); event = 'failed'; detail = $Detail }
        Write-JsonAtomic -Path $taskFile -Object $t
    }
    if ($lockAcquired) { Release-GlobalLock -LockPath $lockPath }
    $script:out.ok = $false
    $script:out.error = $Reason
    $script:out.detail = $Detail
}

function Write-OrchEvent { param([string]$Phase, [string]$Detail = '')
    if (-not $script:taskDir) { return }
    Add-JsonlEvent -Path (Join-Path $script:taskDir 'events.jsonl') -Event @{
        utc = (Get-UtcNow); task_id = $TaskId; project_id = $ProjectId; phase = $Phase; detail = $Detail
    }
    Add-JsonlEvent -Path (Join-Path (Get-ProjectDir $ProjectId) 'ledger.jsonl') -Event @{
        utc = (Get-UtcNow); task_id = $TaskId; project_id = $ProjectId; event = $Phase; detail = $Detail
    }
}

try {
    # ---- 1. validate package -------------------------------------------------
    if (-not (Test-Path $PackageFile)) { throw "package file not found: $PackageFile" }
    $Package = Read-JsonFile $PackageFile
    if ($null -eq $Package) { throw "package file is empty or unreadable: $PackageFile" }
    $pkgErrors = Validate-ContextPackage -Package $Package -Registry $Registry
    if ($pkgErrors.Count -gt 0) { throw "context package invalid:`n  - " + ($pkgErrors -join "`n  - ") }
    if ($Package.project_id -ne $ProjectId) { throw "package project_id ('$($Package.project_id)') does not match -ProjectId ('$ProjectId')" }
    if ($Package.task_id -ne $TaskId) { throw "package task_id ('$($Package.task_id)') does not match -TaskId ('$TaskId')" }

    # ---- 2. register project -------------------------------------------------
    $projectDir = Get-ProjectDir $ProjectId
    $projectFile = Join-Path $projectDir 'project.json'
    if (-not (Test-Path $projectFile)) {
        if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
            throw "project '$ProjectId' is not registered. Re-run with -ProjectRoot <absolute path> to register it."
        }
        if (-not (Test-Path $ProjectRoot)) { throw "-ProjectRoot does not exist: $ProjectRoot" }
        Ensure-Dir $projectDir
        Write-JsonAtomic -Path $projectFile -Object ([ordered]@{
                project_id  = $ProjectId
                root_path   = (Resolve-Path $ProjectRoot).Path
                created_utc = (Get-UtcNow)
                notes       = 'registered by New-DelegationTask.ps1'
            })
        Add-JsonlEvent -Path (Join-Path $projectDir 'ledger.jsonl') -Event @{
            utc = (Get-UtcNow); event = 'project-registered'; project_id = $ProjectId; detail = $ProjectRoot
        }
    }
    else {
        $proj = Read-JsonFile $projectFile
        if (-not [string]::IsNullOrWhiteSpace($ProjectRoot)) {
            $given = (Resolve-Path $ProjectRoot).Path
            if ($proj.root_path -ne $given) {
                throw "project '$ProjectId' is registered at '$($proj.root_path)' but -ProjectRoot points at '$given'. Refusing to mix project identities."
            }
        }
    }
    $projectRootResolved = (Read-JsonFile $projectFile).root_path

    # ---- 3. create task state ------------------------------------------------
    $taskDir = Get-TaskDir -ProjectId $ProjectId -TaskId $TaskId
    $taskFile = Join-Path $taskDir 'task.json'
    if (Test-Path $taskFile) {
        $existing = Read-JsonFile $taskFile
        if ($existing.status -in @('created', 'ready', 'running')) {
            throw "task '$TaskId' already exists in status '$($existing.status)'. Use Get-DelegationState.ps1 to inspect it; do not recreate live tasks."
        }
        # completed/failed/cancelled tasks may be re-opened only as a NEW task id
        throw "task '$TaskId' already exists (status '$($existing.status)'). Finished task ids are immutable; choose a new task id for a new delegation."
    }
    Ensure-Dir $taskDir
    $now = Get-UtcNow
    $task = [ordered]@{
        task_id        = $TaskId
        project_id     = $ProjectId
        specialist     = $Specialist
        status         = 'created'
        created_utc    = $now
        updated_utc    = $now
        ready_utc      = $null
        finished_utc   = $null
        attempts       = 1
        parent_session = $ParentSession
        objective      = $Objective
        error          = $null
        scope_violations = @()
        history        = @([ordered]@{ utc = $now; event = 'created'; detail = "specialist=$Specialist" })
    }
    Write-JsonAtomic -Path $taskFile -Object $task
    # persist the package inside the task dir (immutable copy)
    Write-JsonAtomic -Path (Join-Path $taskDir 'package.json') -Object $Package
    Write-OrchEvent -Phase 'created' -Detail "package validated; specialist=$Specialist"

    # ---- 4. acquire global lock ----------------------------------------------
    $lockPath = Get-LockPath
    $lockAcquired = Acquire-GlobalLock -LockPath $lockPath -Info ([ordered]@{
            project_id   = $ProjectId
            task_id      = $TaskId
            specialist   = $Specialist
            acquired_utc = $now
            owner        = $env:USERNAME
            pid          = $PID
        })
    if (-not $lockAcquired) {
        $held = Get-GlobalLock
        Write-OrchEvent -Phase 'lock-refused' -Detail ($held | ConvertTo-Json -Depth 6 -Compress)
        # The lock is the gate for task existence: a refused open must not leave a
        # zombie 'created' record behind (observed on iso-0002 / iso-c). The
        # lock-refused event above is persisted to the project ledger, which is
        # the durable audit trail; the task dir is removed so list-tasks stays clean.
        try { Remove-Item -Path $taskDir -Recurse -Force -ErrorAction Stop } catch { }
        $out.error = 'global delegation lock is held by another task'
        $out.lock_holder = $held
        $out | ConvertTo-Json -Depth 8
        exit 2
    }
    Write-OrchEvent -Phase 'lock-acquired'

    # ---- 5/6. unload primary and wait for GPU --------------------------------
    if ($SkipSwap) {
        Write-OrchEvent -Phase 'swap-skipped' -Detail 'state-only run (-SkipSwap); engines untouched'
        $t = Read-JsonFile $taskFile
        $t.status = 'ready'; $t.updated_utc = Get-UtcNow; $t.ready_utc = Get-UtcNow
        $t.history += [ordered]@{ utc = (Get-UtcNow); event = 'ready'; detail = 'swap skipped' }
        Write-JsonAtomic -Path $taskFile -Object $t
        $out.ok = $true
        $out.task_dir = $taskDir
        $out.package_path = (Join-Path $taskDir 'package.json')
        $out.swap = 'skipped'
        $out | ConvertTo-Json -Depth 8
        exit 0
    }

    $primaryModel = $Registry.primary.model
    Write-OrchEvent -Phase 'unloading-primary' -Detail "model=$primaryModel"
    $unloadScript = Join-Path $PSScriptRoot 'Invoke-Basalt.ps1'
    $unloadResult = & $unloadScript -Action unload -Model $primaryModel -TimeoutSec $Registry.policy.swap.unload_timeout_sec -BusyWaitSec $Registry.policy.swap.busy_wait_sec -QuiesceStableSec $Registry.policy.swap.quiesce_stable_sec -QuiesceMaxWaitSec $Registry.policy.swap.quiesce_max_wait_sec 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Fail-Task -Reason 'primary unload failed' -Detail $unloadResult.Trim()
        $out | ConvertTo-Json -Depth 8
        exit 1
    }
    Write-OrchEvent -Phase 'primary-unloaded'

    # Step 6: verify Qwen4 released its GPU memory (stabilization + confirm readings;
    # a successful unload API call alone is NOT accepted as proof).
    $waitResult = & $unloadScript -Action wait-offline -Model $primaryModel `
        -WaitTimeoutSec $Registry.policy.swap.unload_timeout_sec `
        -PollIntervalSec $Registry.policy.swap.poll_interval_sec `
        -StabilizeSec $Registry.policy.swap.stabilize_sec `
        -ConfirmReadings $Registry.policy.swap.vram_confirm_readings `
        -VramFreeThresholdMib $Registry.policy.swap.vram_free_threshold_mib 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Fail-Task -Reason 'GPU memory release not verified after unload - switching sequence stopped' -Detail $waitResult.Trim()
        $out | ConvertTo-Json -Depth 8
        exit 1
    }
    Write-OrchEvent -Phase 'gpu-release-verified' -Detail $waitResult.Trim()

    # Step 7: load the selected specialist through Ollama (explicit model load;
    # the Ollama server itself is never restarted). If this fails, do NOT
    # proceed: the task is marked failed, the lock released, state preserved.
    $specModel = $Registry.specialists.$Specialist.model
    $ollamaScript = Join-Path $PSScriptRoot 'Invoke-Ollama.ps1'
    Write-OrchEvent -Phase 'loading-specialist' -Detail "model=$specModel"
    $warmResult = & $ollamaScript -Action warm -Model $specModel `
        -KeepAliveMin $Registry.policy.swap.warm_keep_alive_min `
        -WarmTimeoutSec $Registry.policy.swap.warm_timeout_sec 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Fail-Task -Reason 'specialist model load failed - switching sequence stopped' -Detail $warmResult.Trim()
        $out | ConvertTo-Json -Depth 8
        exit 1
    }
    Write-OrchEvent -Phase 'specialist-loaded' -Detail $warmResult.Trim()

    # ---- 8. mark ready --------------------------------------------------------
    $t = Read-JsonFile $taskFile
    $t.status = 'ready'; $t.updated_utc = Get-UtcNow; $t.ready_utc = Get-UtcNow
    $t.history += [ordered]@{ utc = (Get-UtcNow); event = 'ready'; detail = 'primary unloaded + GPU verified free; specialist loaded' }
    Write-JsonAtomic -Path $taskFile -Object $t

    $out.ok = $true
    $out.task_dir = $taskDir
    $out.package_path = (Join-Path $taskDir 'package.json')
    $out.swap = [ordered]@{
        primary_unloaded    = $true
        gpu_release_verified = $true
        specialist_model    = $specModel
        specialist_loaded   = $true
        gpu_used_mib        = (( $waitResult | ConvertFrom-Json).data.gpu_used_mib)
    }
    $out | ConvertTo-Json -Depth 8
    exit 0
}
catch {
    $out.error = $_.Exception.Message
    # If state was already created, record the failure; otherwise just report.
    if ($taskDir -and (Test-Path (Join-Path $taskDir 'task.json'))) {
        try { Fail-Task -Reason 'exception' -Detail $_.Exception.Message } catch { }
    }
    $out | ConvertTo-Json -Depth 8
    exit 1
}
