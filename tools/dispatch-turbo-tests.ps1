#Requires -Version 7.0
# Hermetic tests for T499 / #642 (turbo toggle, gate short-circuit, overnight Oscar).
# PowerShell 7+ only (PS7-only policy, T397/#489). Temp fixtures only; no live config or processes touched.
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$repoRoot = Split-Path -Parent $root
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$initialModel = [string]$hostAdapter.models.remoteFree
$localGpuProvider = [string]$hostAdapter.providers.localGpu
$localGpuAlt = [string]$hostAdapter.models.localGpuAlt
$localGpuAltId = ($localGpuAlt -split '/')[-1]
$managedRemoteModel = [string]$hostAdapter.models.managedRemote
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "t499-turbo-tests-$PID"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
# T569 (#748): default-on owner lease - the gate fails closed with verdict
# NO-OWNER (exit 2) when no live lease exists. Pin a hermetic live owner fixture
# matching the caller identity so the turbo short-circuit assertions below still
# exercise their branches (env restored in the finally block).
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $tmp 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'dispatch-turbo-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'dispatch-turbo-tests-suite'
$passed = 0
$failed = 0

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { $script:passed++; Write-Output "  PASS  $Name" }
    else { $script:failed++; Write-Output "  FAIL  $Name" }
}
function Run-Script {
    param([string]$Script, [string[]]$ArgsList)
    $exe = 'pwsh'
    $pre = @('-NoProfile', '-File')
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = (& $exe @pre $Script @ArgsList 2>&1 | Out-String) } finally { $ErrorActionPreference = $oldEap }
    return @{ exit = $LASTEXITCODE; out = $out }
}
function Read-JsonStrictSafe {
    param([string]$Path)
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

try {
    $policy = Join-Path $tmp 'dispatch-turbo.json'
    $turbo = Join-Path $root 'dispatch-turbo.ps1'
    $gate = Join-Path $root 'dispatch-gate.ps1'

    # 1. Default status is DISABLED
    $r = Run-Script $turbo @('-Status', '-PolicyPath', $policy)
    Assert-True 'default status DISABLED' ($r.exit -eq 0 -and $r.out -match 'DISABLED')

    # 2. Gate does not short-circuit when disabled (uses -Json with injected saturated sample)
    $r = Run-Script $gate @('-Json', '-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99', '-LogicalCpus', '28', '-NoRecord', '-TurboPolicyPath', $policy)
    Assert-True 'gate HOLD under saturation when turbo off' ($r.out -match '"verdict":\s*"HOLD"')

    # 3. Enable turbo
    $r = Run-Script $turbo @('-Enable', '-Reason', 'sleeping', '-PolicyPath', $policy)
    Assert-True 'enable turbo exits 0' ($r.exit -eq 0)
    $r = Run-Script $turbo @('-Status', '-PolicyPath', $policy)
    Assert-True 'status reports ENABLED + reason' ($r.out -match 'ENABLED' -and $r.out -match 'sleeping')

    # 4. Gate short-circuits to GO under saturation when turbo enabled
    $r = Run-Script $gate @('-Json', '-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99', '-LogicalCpus', '28', '-NoRecord', '-TurboPolicyPath', $policy)
    Assert-True 'gate GO under saturation when turbo on' ($r.exit -eq 0 -and $r.out -match '"verdict":\s*"GO"' -and $r.out -match '"turbo":\s*true')
    $r = Run-Script $gate @('-CpuPercent', '99', '-WaveThreads', '999', '-NoRecord', '-TurboPolicyPath', $policy)
    Assert-True 'gate prints TURBO banner' ($r.out -match '\[TURBO\]' -and $r.out -match '\[GO\]')

    # 5. Fail closed on malformed policy
    [System.IO.File]::WriteAllText($policy, '{broken', (New-Object System.Text.UTF8Encoding($false)))
    $r = Run-Script $gate @('-Json', '-CpuPercent', '99', '-NoRecord', '-TurboPolicyPath', $policy)
    Assert-True 'malformed turbo policy fails closed' ($r.exit -ne 0 -or $r.out -match 'malformed')
    $r = Run-Script $turbo @('-Status', '-PolicyPath', $policy)
    Assert-True 'malformed status fails closed' ($r.exit -ne 0)

    # 6. Disable restores normal gate behavior
    Remove-Item -LiteralPath $policy -Force
    $r = Run-Script $turbo @('-Disable', '-PolicyPath', $policy)
    Assert-True 'disable exits 0' ($r.exit -eq 0)
    $r = Run-Script $turbo @('-Status', '-PolicyPath', $policy)
    Assert-True 'status DISABLED after disable' ($r.out -match 'DISABLED')

    # 7. Overnight Oscar switcher (fixture config, no live config)
    $cfgPath = Join-Path $tmp 'opencode.json'
    $statePath = Join-Path $tmp 'overnight-oscar.json'
    $fixture = [ordered]@{
        model = $initialModel
        agents = [ordered]@{ orchestrator = [ordered]@{ model = $initialModel } }
        providers = [ordered]@{ $localGpuProvider = [ordered]@{ models = [ordered]@{ $localGpuAltId = [ordered]@{ name = 'Local Overnight Model' } } } }
    }
    [System.IO.File]::WriteAllText($cfgPath, ($fixture | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    $overnight = Join-Path $root 'overnight-oscar.ps1'
    $turboScript = Join-Path $tmp 'dispatch-turbo.ps1'
    Copy-Item -LiteralPath $turbo -Destination $turboScript -Force
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Status', '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    Assert-True 'overnight status DAYTIME initially' ($r.out -match 'DAYTIME')

    # Health-check refusal when unreachable (point at dead port)
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Enable', '-ConfigPath', $cfgPath, '-StatePath', $statePath, '-HealthUrl', 'http://127.0.0.1:1/v1/models')
    Assert-True 'overnight enable fails closed on unreachable llama-swap' ($r.exit -ne 0)
    $still = Read-JsonStrictSafe $cfgPath
    Assert-True 'config unchanged after failed enable' ($still.model -eq $initialModel)

    # Enable with -SkipHealthCheck (simulates healthy local probe)
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Enable', '-SkipHealthCheck', '-Model', $localGpuAlt, '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    $after = Read-JsonStrictSafe $cfgPath
    Assert-True 'enable switches top+orchestrator to local overnight model' ($r.exit -eq 0 -and $after.model -eq $localGpuAlt -and $after.agents.orchestrator.model -eq $localGpuAlt)
    $r = Run-Script $overnight @('-Status', '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    Assert-True 'overnight status OVERNIGHT' ($r.out -match 'OVERNIGHT')
    Assert-True 'backup created before edit' ((Get-ChildItem (Join-Path (Split-Path -Parent $cfgPath) 'backups\overnight-oscar') -ErrorAction SilentlyContinue).Count -ge 1)

    # Restore
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Restore', '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    $restored = Read-JsonStrictSafe $cfgPath
    Assert-True 'restore returns exact daytime models' ($r.exit -eq 0 -and $restored.model -eq $initialModel -and $restored.agents.orchestrator.model -eq $initialModel)

    # Undeclared target model refused
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Enable', '-SkipHealthCheck', '-Model', ($localGpuProvider + '/no-such-model'), '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    Assert-True 'undeclared target model refused' ($r.exit -ne 0)

    # Re-enable local overnight takeover for overnight-lock + escalation tests
    $r = Run-Script $overnight @('-TurboScriptPath', $turboScript, '-Enable', '-SkipHealthCheck', '-Model', $localGpuAlt, '-ConfigPath', $cfgPath, '-StatePath', $statePath)
    Assert-True 're-enable local overnight model for lock/escalation tests' ($r.exit -eq 0)

    # Overnight lock on cooldown-fallback cron
    $fallback = Join-Path $root 'orchestrator-cooldown-fallback.ps1'
    $r = Run-Script $fallback @('-ModelOverride', 'demo-provider/demo-model', '-ConfigPath', $cfgPath, '-OvernightStatePath', $statePath)
    Assert-True 'cooldown fallback respects overnight lock' ($r.out -match 'NO_CHANGE' -and $r.out -match 'overnight')
    $still = Read-JsonStrictSafe $cfgPath
    Assert-True 'overnight lock prevented model change' ($still.agents.orchestrator.model -eq $localGpuAlt)

    # Stuck-detection escalation + restore
    $esc = Join-Path $root 'orchestrator-escalate.ps1'
    $escState = Join-Path $tmp 'escalation.json'
    $r = Run-Script $esc @('-RecordFailure', '-Threshold', '2', '-ConfigPath', $cfgPath, '-StatePath', $escState)
    Assert-True 'failure 1 of 2 does not escalate' ($r.out -match 'recorded failure 1/2')
    $r = Run-Script $esc @('-RecordFailure', '-Threshold', '2', '-ConfigPath', $cfgPath, '-StatePath', $escState)
    $escCfg = Read-JsonStrictSafe $cfgPath
    Assert-True 'threshold reached escalates to higher-reasoning model' ($r.exit -eq 2 -and $escCfg.agents.orchestrator.model -eq $managedRemoteModel)
    $r = Run-Script $esc @('-Restore', '-ConfigPath', $cfgPath, '-StatePath', $escState)
    $restored2 = Read-JsonStrictSafe $cfgPath
    Assert-True 'escalate restore returns to local overnight model' ($r.exit -eq 0 -and $restored2.agents.orchestrator.model -eq $localGpuAlt)
    $r = Run-Script $esc @('-Escalate', '-EscalateModel', (('subq' + '-savant-model')), '-ConfigPath', $cfgPath, '-StatePath', $escState)
    Assert-True 'deprecated escalation model refused' ($r.exit -ne 0)

    Assert-True 'no temp residue from atomic writes' (-not (Get-ChildItem -LiteralPath $tmp -Filter '*.tmp.*' -ErrorAction SilentlyContinue))
} finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

function Read-JsonStrictSafe {
    param([string]$Path)
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

if ($failed -eq 0) { Write-Output "Results: $passed passed, 0 failed"; exit 0 }
Write-Output "Results: $passed passed, $failed failed"
exit 1
