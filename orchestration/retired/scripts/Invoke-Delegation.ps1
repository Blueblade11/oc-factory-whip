<#
.SYNOPSIS
    Single entry point for one full delegation cycle. Run by the orchestrator
    (Qwen4) as ONE tool call; it blocks until the delegated task is closed and
    the system is restored to: specialist stopped, primary model loaded, lock
    released. No orchestrator inference happens during the swap window, so two
    models never share the GPU.
.DESCRIPTION
    Cycle performed (server processes are NEVER terminated - models only):

      1. Open the task: validate package, persist state, acquire lock,
         unload Qwen4 (Basalt POST /v1/unload), verify GPU release
         (stabilization + confirm readings), load the specialist via Ollama.
      2. Start the exclusivity watchdog (counters external clients
         auto-reloading the primary during the window - Basalt has no
         Windows-side request gate; the native /sleep+/wake handover is
         Linux-only), then launch the delegated task as a child OpenCode
         session (opencode run --agent specialist-<role> --auto), blocking
         with a timeout. The child follows its specialist agent protocol: it
         re-verifies the primary is offline, works strictly inside
         allowed_paths, writes result.json and runs
         Complete-DelegationTask.ps1 (stop specialist -> verify release ->
         reload Qwen4 -> release lock).
      3. Guarantee pass (always runs, even if the child crashed or timed
         out): ensure the specialist is stopped, the GPU release verified,
         the task closed (Complete-DelegationTask), the lock released and
         the primary model loaded again. Reports the final residency state.

    Exit codes: 0 = full success; 1 = task failed/closed with errors (state
    preserved, recovery details printed); 2 = child timed out (killed - only
    the child OpenCode client process, never an inference server).

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\Invoke-Delegation.ps1 -ProjectId my-app -TaskId dele-0002 `
        -PackageFile .\package.json -Specialist coder -ProjectRoot D:\my-app
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ProjectId,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [Parameter(Mandatory = $true)][string]$PackageFile,
    [Parameter(Mandatory = $true)][ValidateSet('light', 'coder')][string]$Specialist,
    [string]$ProjectRoot = '',
    [string]$ParentSession = '',
    # Timeout for the child OpenCode session (seconds). Generous by default:
    # a hung child must not hold the lock forever, but real tasks take minutes.
    [int]$ChildTimeoutSec = 1800,
    [string]$ChildPrompt = '',
    # Exclusivity watchdog: counters external clients auto-reloading the primary
    # during the child window (Basalt has no Windows-side request gate; the
    # native /sleep+/wake handover is Linux-only). -NoWatchdog is for
    # controlled experiments only.
    [switch]$NoWatchdog
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$Registry = Get-Registry

$out = [ordered]@{
    ok = $false; project_id = $ProjectId; task_id = $TaskId; specialist = $Specialist
}
$taskDir = Get-TaskDir -ProjectId $ProjectId -TaskId $TaskId

# ---------------------------------------------------------------------------
# 1. Open the task (state + lock + unload primary + verify + load specialist)
# ---------------------------------------------------------------------------
$newTask = & (Join-Path $PSScriptRoot 'New-DelegationTask.ps1') `
    -ProjectId $ProjectId -TaskId $TaskId -PackageFile $PackageFile `
    -Specialist $Specialist -ProjectRoot $ProjectRoot -ParentSession $ParentSession 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    $out.error = 'task open failed (state preserved)'
    $out.detail = $newTask.Trim()
    $out | ConvertTo-Json -Depth 8
    exit 1
}
$out.task_open = ($newTask | ConvertFrom-Json)
Write-Host "[delegation $TaskId] task open: primary unloaded, GPU release verified, specialist loaded" -ForegroundColor DarkGray

# ---------------------------------------------------------------------------
# 2. Start the exclusivity watchdog, then launch the child session
# ---------------------------------------------------------------------------
# Basalt auto-loads the primary on ANY external request (auto_load=true) and
# offers no exclusive gate on Windows. The watchdog re-unloads the primary
# whenever an external client auto-reloads it during this window, draining
# in-flight requests first (never interrupting them). Stopped in the guarantee
# pass BEFORE the primary is reloaded - only the watchdog process is ever
# stopped, never an inference server.
$watchdog = $null
if (-not $NoWatchdog) {
    $wdScript = Join-Path $PSScriptRoot 'Invoke-ExclusivityWatchdog.ps1'
    $wdLog = Join-Path $taskDir 'watchdog-events.jsonl'
    $wdDuration = $ChildTimeoutSec + 300
    $watchdog = Start-Process -FilePath 'powershell' -PassThru -WindowStyle Hidden `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$wdScript`"",
            '-Model', $Registry.primary.model, '-DurationSec', $wdDuration,
            '-PollSec', $Registry.policy.swap.watchdog_poll_sec,
            '-MaxUnloads', $Registry.policy.swap.watchdog_max_unloads,
            '-DrainWaitSec', $Registry.policy.swap.watchdog_drain_wait_sec,
            '-LogFile', "`"$wdLog`"",
            '-TaskJson', "`"$taskDir\task.json`"")
    $out.watchdog = [ordered]@{ pid = $watchdog.Id; log = $wdLog; duration_sec = $wdDuration }
    # Confirm the watchdog really started before trusting it: a cold powershell.exe
    # host init takes ~1 s, and an instantly-dying child lets the guarantee pass kill
    # it before its first event write (observed on dele-0002). Best effort: if the
    # 'started' event never appears the window runs WITHOUT active enforcement and we
    # say so loudly instead of failing the delegation.
    $wdConfirmed = $false
    $wdConfirmDeadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $wdConfirmDeadline) {
        if (Test-Path $wdLog) {
            foreach ($line in @(Get-Content $wdLog -ErrorAction SilentlyContinue)) {
                try { $ev = $line | ConvertFrom-Json; if ($ev.phase -eq 'started') { $wdConfirmed = $true; break } } catch { }
            }
        }
        if ($wdConfirmed) { break }
        Start-Sleep -Milliseconds 500
    }
    $out.watchdog.confirmed = $wdConfirmed
    if ($wdConfirmed) {
        Write-Host "[delegation $TaskId] exclusivity watchdog started (PID $($watchdog.Id), confirmed)" -ForegroundColor DarkGray
    }
    else {
        Write-Host "[delegation $TaskId] WARNING: watchdog (PID $($watchdog.Id)) did not confirm startup within 8 s; window runs WITHOUT active exclusivity enforcement" -ForegroundColor Yellow
    }
}

$agentName = "specialist-$Specialist"
$specModel = $Registry.specialists.$Specialist.model
if ([string]::IsNullOrWhiteSpace($ChildPrompt)) {
    $ChildPrompt = @"
Execute delegated task $TaskId for project $ProjectId (specialist role: $Specialist; your model: $specModel).
Task directory: $taskDir
Read $taskDir\package.json (if it is not present yet, wait 10 seconds and retry, up to 18 times) and execute it exactly per your specialist agent protocol and its required_actions.
Write $taskDir\result.json per the package result_instructions, then run: powershell -NoProfile -File C:\Users\<user>\.config\opencode\orchestration\scripts\Complete-DelegationTask.ps1 -ProjectId $ProjectId -TaskId $TaskId
Then report your summary.
Hard rules: modify ONLY files under allowed_paths; never terminate the Basalt-Ada or Ollama server processes; if anything fails, record status failed or partial in result.json with details instead of improvising.
"@
}

# The child reads its full instructions from LAUNCH.md in the task directory;
# the command-line message stays short and quote-free for reliable passing.
$launchFile = Join-Path $taskDir 'LAUNCH.md'
[System.IO.File]::WriteAllText($launchFile, "# Delegation launch - $TaskId`r`n`r`n$ChildPrompt`r`n", (New-Object System.Text.UTF8Encoding($false)))

$message = "Execute delegated task $TaskId. Read $launchFile and follow it exactly."
$outFile = Join-Path $taskDir 'child-output.txt'
$errFile = Join-Path $taskDir 'child-error.txt'

$argList = @(
    'run',
    '--agent', $agentName,
    '--auto',
    '--title', "`"delegation-$TaskId`"",
    "`"$message`""
)

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$child = Start-Process -FilePath 'opencode' -ArgumentList $argList -NoNewWindow -PassThru `
    -RedirectStandardOutput $outFile -RedirectStandardError $errFile
$timedOut = $false
# WaitForExit(ms) both bounds the wait AND populates ExitCode (Wait-Process
# left child.ExitCode null - observed on dele-0003).
if (-not $child.WaitForExit($ChildTimeoutSec * 1000)) {
    $timedOut = $true
    try { $child.Kill(); $child.WaitForExit() } catch { }
}
else {
    try { $child.WaitForExit() } catch { }   # let redirected output streams drain
}
$sw.Stop()
$out.child = [ordered]@{
    agent         = $agentName
    model         = $specModel
    timed_out     = $timedOut
    duration_sec  = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    exit_code     = $(try { $child.ExitCode } catch { $null })
    output_file   = $outFile
}
$childTail = ''
if (Test-Path $outFile) {
    $lines = @(Get-Content $outFile)
    if ($lines.Count -gt 0) { $childTail = ($lines | Select-Object -Last 40) -join "`n" }
}
$out.child.output_tail = $childTail

# ---------------------------------------------------------------------------
# 3. Guarantee pass - always runs; restores the system to a clean state
# ---------------------------------------------------------------------------
# 3-0. Stop the exclusivity watchdog FIRST: it must never outlive the window
# or it would unload the primary right after the guarantee pass reloads it.
if ($null -ne $watchdog) {
    $wdStopped = $false
    try {
        Get-Process -Id $watchdog.Id -ErrorAction Stop | Out-Null
        Stop-Process -Id $watchdog.Id -Force -ErrorAction Stop
        $wdStopped = $true
    }
    catch {
        # Already exited on its own (e.g. stood down on terminal task status): counts as stopped.
        if (-not (Get-Process -Id $watchdog.Id -ErrorAction SilentlyContinue)) { $wdStopped = $true }
    }
    $wdSummary = [ordered]@{ stopped = $wdStopped; external_reloads = 0; re_unloads = 0 }
    if (Test-Path $out.watchdog.log) {
        foreach ($line in @(Get-Content $out.watchdog.log)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $ev = $line | ConvertFrom-Json
                if ($ev.phase -eq 'external-reload-detected') { $wdSummary.external_reloads++ }
                if ($ev.phase -eq 're-unloaded') { $wdSummary.re_unloads++ }
            }
            catch { }
        }
    }
    $out.guarantees_watchdog = $wdSummary
    Write-Host "[delegation $TaskId] watchdog stopped; external reloads seen: $($wdSummary.external_reloads), re-unloads: $($wdSummary.re_unloads)" -ForegroundColor DarkGray
}

# 3a. Ensure the specialist is stopped (idempotent) and release verified.
$stopScript = Join-Path $PSScriptRoot 'Invoke-Ollama.ps1'
& $stopScript -Action stop -Model $specModel -Quiet | Out-Null

# State probes shared by the already-restored shortcut and the false-alarm guard.
function Test-SpecialistResident([string]$Model) {
    try {
        $psj = ((& (Join-Path $PSScriptRoot 'Invoke-Ollama.ps1') -Action ps) 2>&1 | Out-String) | ConvertFrom-Json
        foreach ($m in $psj.data.models) { if ($m.name -eq $Model) { return $true } }
    } catch { }
    return $false
}
function Test-PrimaryResident {
    try {
        $mj = ((& (Join-Path $PSScriptRoot 'Invoke-Basalt.ps1') -Action models) 2>&1 | Out-String) | ConvertFrom-Json
        foreach ($m in $mj.data.data) { if ($m.id -eq $Registry.primary.model -and ($m.status.value -eq 'loaded' -or $m.status.value -eq 'loading')) { return $true } }
    } catch { }
    return $false
}

$gpuReleased = $false
$releaseNote = $null
$rel = ''
if ((-not (Test-SpecialistResident $specModel)) -and (Test-PrimaryResident)) {
    # Already-restored shortcut (observed on dele-0006/dele-0008): the child's own
    # Complete call stopped the specialist AND reloaded the primary. Measuring GPU
    # against the specialist-release threshold would burn the full wait timeout
    # (~180 s) on the primary's legitimate footprint before failing. The release is
    # already evidenced (child's Complete verified it); record indirect verification.
    $gpuReleased = $true
    $rel = 'skipped: already-restored shortcut (specialist absent from Ollama API, primary resident)'
    $releaseNote = 'indirect: specialist absent from Ollama API and primary already resident (the child''s own Complete restored before the guarantee pass); VRAM threshold check skipped by design'
}
else {
    $rel = & $stopScript -Action wait-unloaded -Model $specModel `
        -WaitTimeoutSec $Registry.policy.swap.unload_timeout_sec `
        -StabilizeSec $Registry.policy.swap.stabilize_sec `
        -ConfirmReadings $Registry.policy.swap.vram_confirm_readings `
        -VramThresholdMib $Registry.policy.swap.vram_free_threshold_mib 2>&1 | Out-String
    $gpuReleased = ($LASTEXITCODE -eq 0)
    if (-not $gpuReleased) {
        # False-alarm guard: the primary may have been loaded between the probe and
        # the check (child Complete racing the guarantee pass). Re-probe: specialist
        # gone + primary resident => the release is effectively proven; the high VRAM
        # reading reflects the primary, not residual specialist memory.
        if ((-not (Test-SpecialistResident $specModel)) -and (Test-PrimaryResident)) {
            $gpuReleased = $true
            $releaseNote = 'indirect: specialist absent from Ollama API and primary resident (loaded during the guarantee pass); VRAM reading reflects the primary, not residual specialist memory'
        }
    }
}
$out.guarantees = [ordered]@{ gpu_release_verified = $gpuReleased }
if ($releaseNote) { $out.guarantees.gpu_release_note = $releaseNote }
if (-not $gpuReleased) { $out.guarantees.gpu_release_error = $rel.Trim() }

# 3b. Ensure the task is closed (child may have crashed before Complete).
#     Complete refuses to overwrite finished tasks (exit 2 = already closed).
$completeScript = Join-Path $PSScriptRoot 'Complete-DelegationTask.ps1'
$completeOut = & $completeScript -ProjectId $ProjectId -TaskId $TaskId -NoReload 2>&1 | Out-String
$completeExit = $LASTEXITCODE
$out.guarantees.complete_exit = $completeExit
if ($completeExit -notin @(0, 2)) { $out.guarantees.complete_error = $completeOut.Trim() }

# 3c. Ensure the lock is released.
$lock = Get-GlobalLock
if ($null -ne $lock -and ((-not $lock.corrupted -and $lock.task_id -eq $TaskId) -or $lock.corrupted)) {
    & (Join-Path $PSScriptRoot 'Reset-DelegationLock.ps1') -Reason "Invoke-Delegation guarantee pass for $TaskId" -Force | Out-Null
    $out.guarantees.lock_forcibly_released = $true
}

# 3d. Ensure the primary model is loaded again (only if GPU release verified).
$basaltScript = Join-Path $PSScriptRoot 'Invoke-Basalt.ps1'
$modelsOut = & $basaltScript -Action models 2>&1 | Out-String
$primaryLoaded = $false
try {
    $mj = $modelsOut | ConvertFrom-Json
    foreach ($m in $mj.data.data) { if ($m.id -eq $Registry.primary.model -and ($m.status.value -eq 'loaded' -or $m.status.value -eq 'loading')) { $primaryLoaded = $true } }
}
catch { }
if ($primaryLoaded) {
    $out.guarantees.primary_reload = 'already-loaded'
}
elseif ($gpuReleased) {
    $loadOut = & $basaltScript -Action load -Model $Registry.primary.model `
        -WaitTimeoutSec $Registry.policy.swap.load_timeout_sec 2>&1 | Out-String
    $out.guarantees.primary_reload = ($LASTEXITCODE -eq 0)
    if ($LASTEXITCODE -ne 0) { $out.guarantees.primary_reload_error = $loadOut.Trim() }
}
else {
    $out.guarantees.primary_reload = 'skipped-gpu-not-released'
    $out.guarantees.recovery = 'GPU release not verified; primary NOT reloaded. Stop the specialist manually, verify VRAM, then: Invoke-Basalt.ps1 -Action load. Servers were NOT terminated.'
}

# 3e. Final residency verdict.
$resOut = & (Join-Path $PSScriptRoot 'Test-SingleModelResidency.ps1') -TimeoutSec 15 2>&1 | Out-String
try { $out.guarantees.final_residency = ($resOut | ConvertFrom-Json) } catch { $out.guarantees.final_residency_raw = $resOut }

# ---------------------------------------------------------------------------
# 4. Verdict
# ---------------------------------------------------------------------------
$taskFile = Join-Path $taskDir 'task.json'
if (Test-Path $taskFile) {
    $t = Read-JsonFile $taskFile
    $out.task_status = $t.status
    $out.task_error = $t.error
}
# Type-explicit: PowerShell coerces a non-empty string to [bool] when the left
# operand is bool (observed: $true -ne 'skipped-gpu-not-released' => False),
# which inverted the verdict on dele-0003. Compare explicitly by type.
$pr = $out.guarantees.primary_reload
$reloadOk = if ($pr -is [string]) { $pr -ne 'skipped-gpu-not-released' } else { [bool]$pr }
$out.ok = ($out.task_status -eq 'completed') -and (-not $timedOut) -and $reloadOk
if ($out.guarantees_watchdog -and [int]$out.guarantees_watchdog.external_reloads -gt 0) {
    $out.contention_note = "External Basalt client(s) reloaded the primary model $([int]$out.guarantees_watchdog.external_reloads)x during the child window; the watchdog re-unloaded it $([int]$out.guarantees_watchdog.re_unloads)x. See watchdog-events.jsonl. The final residency verdict is authoritative."
}
$out | ConvertTo-Json -Depth 12
if ($timedOut) { exit 2 }
if ($out.ok) { exit 0 } else { exit 1 }
