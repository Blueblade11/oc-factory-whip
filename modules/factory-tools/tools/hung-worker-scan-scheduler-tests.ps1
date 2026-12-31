# hung-worker-scan-scheduler-tests.ps1 - hermetic tests for hung-worker-scan-scheduler.ps1
# (T408 / #500). Every action runs with -DryRun or -PrintCronPayload so NO
# Windows Scheduled Task is created, changed, queried or removed and no live
# state is touched. Temp fixtures only.
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/hung-worker-scan-scheduler-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/hung-worker-scan-scheduler-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$schedulerScript = Join-Path $PSScriptRoot 'hung-worker-scan-scheduler.ps1'
$runnerScript = Join-Path $PSScriptRoot 'hung-worker-scan-report.ps1'
$hostExe = (Get-Process -Id $PID).Path
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))

if (-not (Test-Path -LiteralPath $schedulerScript -PathType Leaf)) {
    Write-Error "hung-worker-scan-scheduler.ps1 not found: $schedulerScript"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('hwss-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Invoke-Scheduler {
    param([string[]]$CliArgs = @())
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $schedulerScript) + $CliArgs
    # PS5.1 turns redirected native stderr into a terminating error under Stop.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $hostExe @all 2>$null | Out-String; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $prev }
    return [ordered]@{ Out = $out; Code = $code }
}

function Invoke-SchedulerJson {
    param([string[]]$CliArgs = @())
    $r = Invoke-Scheduler $CliArgs
    $obj = $null
    try { $obj = $r.Out | ConvertFrom-Json } catch { $obj = $null }
    return [ordered]@{ Out = $r.Out; Code = $r.Code; Json = $obj }
}

try {
    # ================================================================ 1. PrintCronPayload
    Write-Host '1. -PrintCronPayload emits the Code Mode shell-cron snippet (default 15 min)'
    $r = Invoke-Scheduler @('-PrintCronPayload', '-Root', $repoRoot)
    $out = [string]$r.Out
    Assert '1a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '1b calls tools.automation.create' ($out -match 'tools\.automation\.create')
    Assert '1c cron name hung-worker-scan-report' ($out -match 'name: "hung-worker-scan-report"')
    Assert '1d cron expression */15 UTC' ($out -match 'cron: "\*/15 \* \* \* \*"' -and $out -match 'tz: "UTC"')
    Assert '1e shell action 0 tokens' ($out -match 'type: "shell"' -and $out -match 'type: "cron"')
    Assert '1f command runs tools\hung-worker-scan-report.ps1 via pwsh' ($out -match 'pwsh -NoProfile -File' -and $out -match 'hung-worker-scan-report\.ps1')
    Assert '1g documents post-create registry update' ($out -match 'config/cron-registry\.json' -and $out -match 'automation id')
    Assert '1h no driver/model action' (-not ($out -match 'type: "prompt"'))

    $r10 = Invoke-Scheduler @('-PrintCronPayload', '-Root', $repoRoot, '-CadenceMinutes', '10')
    Assert '1i -CadenceMinutes 10 -> */10 cron' ($r10.Code -eq 0 -and [string]$r10.Out -match 'cron: "\*/10 \* \* \* \*"')

    $rBad0 = Invoke-Scheduler @('-PrintCronPayload', '-Root', $repoRoot, '-CadenceMinutes', '0')
    $rBad61 = Invoke-Scheduler @('-PrintCronPayload', '-Root', $repoRoot, '-CadenceMinutes', '61')
    Assert '1j cadence outside 1..59 rejected for cron payload' ($rBad0.Code -eq 2 -and $rBad61.Code -eq 2) "got=$($rBad0.Code)/$($rBad61.Code)"

    # ================================================================ 2. registry consistency
    Write-Host '2. config/cron-registry.json entry matches the automation contract'
    $registryPath = Join-Path $repoRoot 'config\cron-registry.json'
    if (Test-Path -LiteralPath $registryPath -PathType Leaf) {
        $reg = Get-Content -LiteralPath $registryPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $entry = @($reg.crons | Where-Object { [string]$_.name -eq 'hung-worker-scan-report' }) | Select-Object -First 1
        Assert '2a registry entry exists' ($null -ne $entry)
        Assert '2b cron */15 * * * *' ($null -ne $entry -and [string]$entry.cron -eq '*/15 * * * *') "got=$($entry.cron)"
        Assert '2c shell points at live-install runner path' ($null -ne $entry -and [string]$entry.shell -eq 'tools/hung-worker-scan-report.ps1') "got=$($entry.shell)"
        Assert '2d pending orchestrator registration with null id' ($null -ne $entry -and [string]$entry.status -eq 'pending-orchestrator-registration' -and $null -eq $entry.id) "status=$($entry.status) id=$($entry.id)"
        $docRel = if ($entry) { [string]$entry.doc } else { '' }
        Assert '2e registry doc exists' ($docRel -and (Test-Path -LiteralPath (Join-Path $repoRoot ($docRel -replace '/', '\')) -PathType Leaf)) "doc=$docRel"
        Assert '2f registry shell basename matches module source' ([System.IO.Path]::GetFileName([string]$entry.shell) -eq 'hung-worker-scan-report.ps1' -and (Test-Path -LiteralPath $runnerScript -PathType Leaf))
    }
    else {
        Write-Host '  SKIP  registry not present beside module source (standalone install)'
    }

    # ================================================================ 3. Install DryRun
    Write-Host '3. -Install -DryRun renders the Scheduled Task plan without touching Task Scheduler'
    $r = Invoke-Scheduler @('-Install', '-DryRun', '-Root', $repoRoot)
    $out = [string]$r.Out
    Assert '3a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '3b dry-run banner' ($out -match 'DRY-RUN: no scheduled task was created or changed')
    Assert '3c default task name' ($out -match 'task: Hung-Worker-Scan-Report')
    Assert '3d 15 minute repetition' ($out -match 'repeating every 15 minutes')
    Assert '3e Register-ScheduledTask command shown' ($out -match 'Register-ScheduledTask -TaskName ''Hung-Worker-Scan-Report''')
    Assert '3f runner path in argument' ($out -match 'hung-worker-scan-report\.ps1')
    Assert '3g report-only description, no destructive verbs' ($out -match 'Report-only' -and -not ($out -match 'Stop-Process|taskkill'))

    $r10 = Invoke-Scheduler @('-Install', '-DryRun', '-Root', $repoRoot, '-CadenceMinutes', '10')
    Assert '3h -CadenceMinutes 10 reflected' ($r10.Code -eq 0 -and [string]$r10.Out -match 'repeating every 10 minutes')

    $rBad = Invoke-Scheduler @('-Install', '-DryRun', '-Root', $repoRoot, '-CadenceMinutes', '0')
    Assert '3i invalid cadence rejected (exit 2)' ($rBad.Code -eq 2) "got=$($rBad.Code)"

    # ================================================================ 4. action spec branches
    Write-Host '4. action spec: hidden launcher when present, direct pwsh otherwise'
    $launcher = Join-Path $repoRoot 'tools\task-hidden-launcher.vbs'
    if (Test-Path -LiteralPath $launcher -PathType Leaf) {
        Assert '4a repo install uses hidden launcher' ([string]$r.Out -match 'action-method: hidden-launcher' -and [string]$r.Out -match 'wscript\.exe' -and [string]$r.Out -match 'task-hidden-launcher\.vbs')
    }
    $fakeRoot = Join-Path $work 'fake-root'
    $fakeDir = Join-Path $fakeRoot 'custom'
    New-Item -ItemType Directory -Force -Path $fakeDir | Out-Null
    $fakeRunner = Join-Path $fakeDir 'hung-worker-scan-report.ps1'
    [System.IO.File]::WriteAllText($fakeRunner, '# fixture runner placeholder', (New-Object System.Text.UTF8Encoding($true)))
    $rFake = Invoke-Scheduler @('-Install', '-DryRun', '-Root', $fakeRoot, '-RunnerPath', $fakeRunner)
    Assert '4b no launcher -> direct pwsh action' ($rFake.Code -eq 0 -and [string]$rFake.Out -match 'action-method: direct-pwsh' -and [string]$rFake.Out -match 'pwsh')
    Assert '4c explicit -RunnerPath used in argument' ([string]$rFake.Out -match 'hung-worker-scan-report\.ps1' -and [string]$rFake.Out.Contains($fakeRunner))

    # ================================================================ 5. Install missing runner
    Write-Host '5. -Install fails closed when the runner is missing'
    $emptyRoot = Join-Path $work 'empty-root'
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    $rMissing = Invoke-Scheduler @('-Install', '-DryRun', '-Root', $emptyRoot)
    Assert '5a exit 2' ($rMissing.Code -eq 2) "got=$($rMissing.Code)"

    # ================================================================ 6. Remove DryRun
    Write-Host '6. -Remove -DryRun renders the exact unregister command'
    $r = Invoke-Scheduler @('-Remove', '-DryRun', '-Root', $repoRoot)
    $out = [string]$r.Out
    Assert '6a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '6b dry-run banner' ($out -match 'DRY-RUN: scheduled task not queried or removed')
    Assert '6c exact task unregister shown' ($out -match 'Unregister-ScheduledTask -TaskName ''Hung-Worker-Scan-Report'' -Confirm:\$false')

    # ================================================================ 7. parameter validation
    Write-Host '7. parameter validation is fail-closed'
    $rWild = Invoke-Scheduler @('-Remove', '-DryRun', '-TaskName', 'Hung-*')
    Assert '7a wildcard task name rejected (exit 2)' ($rWild.Code -eq 2) "got=$($rWild.Code)"
    $rEmpty = Invoke-Scheduler @('-Remove', '-DryRun', '-TaskName', ' ')
    Assert '7b empty task name rejected (exit 2)' ($rEmpty.Code -eq 2) "got=$($rEmpty.Code)"
    $rBoth = Invoke-Scheduler @('-Install', '-Remove', '-DryRun')
    Assert '7c mutually exclusive actions rejected (exit 2)' ($rBoth.Code -eq 2) "got=$($rBoth.Code)"
    $rBadCad = Invoke-Scheduler @('-Status', '-DryRun', '-CadenceMinutes', '2000')
    Assert '7d cadence > 1440 rejected (exit 2)' ($rBadCad.Code -eq 2) "got=$($rBadCad.Code)"

    # ================================================================ 8. Status DryRun JSON
    Write-Host '8. -Status -DryRun -Json reports registry + dry-run task state'
    $sj = Invoke-SchedulerJson @('-Status', '-DryRun', '-Json', '-Root', $repoRoot)
    $s = $sj.Json
    Assert '8a exit 0 and parseable JSON' ($sj.Code -eq 0 -and $null -ne $s) "got=$($sj.Code)"
    Assert '8b tool/mode/dry_run' ($null -ne $s -and $s.tool -eq 'hung-worker-scan-scheduler' -and $s.dry_run -eq $true)
    Assert '8c task name and cadence' ($null -ne $s -and $s.task_name -eq 'Hung-Worker-Scan-Report' -and $s.cadence_minutes -eq 15 -and $s.cron_expression -eq '*/15 * * * *')
    Assert '8d runner resolved' ($null -ne $s -and [string]$s.runner -match 'hung-worker-scan-report\.ps1$')
    Assert '8e Task Scheduler not queried in dry-run' ($null -ne $s -and $s.windows_task.queried -eq $false -and [string]$s.windows_task.error -match 'dry-run')
    Assert '8f preferred path named' ($null -ne $s -and $s.preferred_path -eq 'opencode-shell-cron')
    if (Test-Path -LiteralPath $registryPath -PathType Leaf) {
        Assert '8g registry entry surfaced' ($null -ne $s -and $s.cron_registry.found -eq $true -and $s.cron_registry.name -eq 'hung-worker-scan-report' -and $s.cron_registry.cron -eq '*/15 * * * *' -and $s.cron_registry.status -eq 'pending-orchestrator-registration')
    }

    $sNoReg = Invoke-SchedulerJson @('-Status', '-DryRun', '-Json', '-Root', $fakeRoot, '-RunnerPath', $fakeRunner)
    Assert '8h missing registry reported, exit 0' ($sNoReg.Code -eq 0 -and $null -ne $sNoReg.Json -and $sNoReg.Json.cron_registry.present -eq $false -and $sNoReg.Json.cron_registry.found -eq $false)
    Assert '8i fake runner resolved' ($null -ne $sNoReg.Json -and [string]$sNoReg.Json.runner -eq $fakeRunner) "got=$($sNoReg.Json.runner)"

    # ================================================================ 9. Status DryRun human
    Write-Host '9. -Status -DryRun human output'
    $r = Invoke-Scheduler @('-Status', '-DryRun', '-Root', $repoRoot)
    $out = [string]$r.Out
    Assert '9a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '9b names preferred OpenCode cron' ($out -match 'preferred registration: OpenCode shell cron hung-worker-scan-report')
    Assert '9c cron registry line' ($out -match 'cron registry: .* found=True')
    Assert '9d dry-run task line' ($out -match 'windows task: not queried \(dry-run\)')

    # ================================================================ 10. static boundary
    Write-Host '10. scheduler source is bounded and exact-target'
    $src = Get-Content -LiteralPath $schedulerScript -Raw -Encoding UTF8
    Assert '10a unregister is exact-name Confirm:$false' ($src -match 'Unregister-ScheduledTask -TaskName \$TaskName -Confirm:\$false')
    Assert '10b no destructive process verbs' (-not ($src -match 'Stop-Process|taskkill|Stop-Computer'))
    Assert '10c dry-run returns before Task Scheduler cmdlets in install/remove' ($src -match 'if \(\$DryRun\) \{\s*Write-Output ''DRY-RUN: scheduled task not queried or removed''')
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('Results: {0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
