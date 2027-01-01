#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/dispatch-telemetry.ps1 (T005 / #634, T006).

.DESCRIPTION
    Verifies fast telemetry probes, CIM fallback shape parity, short-TTL cache
    hit/miss/stale/corrupt/unwritable behaviour, and gate CLI wiring without
    touching live gate state. PowerShell 5.1 + 7 compatible.
#>
$ErrorActionPreference = 'Stop'
$helper = Join-Path $PSScriptRoot 'dispatch-telemetry.ps1'
. $helper

$pass = 0
$fail = 0
function Assert {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) {
        $script:pass++
        "  PASS  $Name"
    }
    else {
        $script:fail++
        "  FAIL  $Name $Detail"
    }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("dispatch-telemetry-tests-$PID")
New-Item -ItemType Directory -Path $work -Force | Out-Null
# T1160 (#665): hermetic home. The agent-pin override guard (D-254) resolves a
# DEFAULT config at <home>/.config/opencode/opencode.json when the caller passes
# no -AgentPinConfigPath; on a host with a local-model pin that hard-BLOCKS every
# gate CLI call. Point USERPROFILE at an empty temp home so the default config is
# absent -> "no agents => no pins => PASS" regardless of host pins (env restored
# in the finally block).
$prevUserProfile = $env:USERPROFILE
$fakeHome = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $fakeHome | Out-Null
$env:USERPROFILE = $fakeHome
# T569 (#748): default-on owner lease - pin a hermetic live owner fixture so
# the gate CLI wiring assertions below exercise their branches (env restored in
# the finally block).
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'dispatch-telemetry-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'dispatch-telemetry-tests-suite'
try {
    'A. fast live probes'
    $cpu = Get-DispatchTelemetryCpuPercent
    Assert 'A1 CPU percent in 0..1000' ($cpu -ge 0 -and $cpu -le 1000) "cpu=$cpu"
    $cores = Get-DispatchTelemetryLogicalCpus
    Assert 'A2 logical CPUs >= 1' ($cores -ge 1) "cores=$cores"
    $heavy = @(Get-DispatchTelemetryHeavyProcesses)
    $shapeOk = $true
    foreach ($h in $heavy) {
        if ($null -eq $h.ProcessId -or $null -eq $h.Name -or $null -eq $h.ThreadCount -or $null -eq $h.MB) { $shapeOk = $false }
        if ($h -is [System.Array]) { $shapeOk = $false }
    }
    Assert 'A3 heavy process rows flat and canonical' $shapeOk
    $pids = @(Get-DispatchTelemetryLivePids)
    Assert 'A4 live PIDs numeric and non-empty' ($pids.Count -gt 0 -and ($pids | Where-Object { $_ -isnot [int] }).Count -eq 0)
    $mem = Get-DispatchTelemetryMemoryLive
    Assert 'A5 memory probe returns all 4 fields' ($null -ne $mem.PagesInputPerSec -and $null -ne $mem.AvailableMB -and $null -ne $mem.TotalMB -and $null -ne $mem.MemoryCompressionMB)

    'B. short-TTL snapshot cache'
    $cp = Join-Path $work 'cache.json'
    Remove-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue
    Assert 'B1 missing cache -> miss' ($null -eq (Read-DispatchTelemetryCache -Path $cp -TtlSec 15))
    $snap = Get-DispatchHostSnapshot -TtlSec 15 -CachePath $cp -IncludeMemory
    Assert 'B2 snapshot miss probes live' (-not $snap.FromCache -and $snap.CpuPercent -ge 0 -and $snap.LogicalCpus -ge 1)
    Assert 'B3 cache file written' (Test-Path -LiteralPath $cp)
    $cachedObj = Get-Content -LiteralPath $cp -Raw | ConvertFrom-Json
    Assert 'B4 cached allHeavy is flat array' (@($cachedObj.allHeavy).Count -eq 0 -or @($cachedObj.allHeavy)[0] -isnot [System.Array])
    $hit = Get-DispatchHostSnapshot -TtlSec 15 -CachePath $cp -IncludeMemory
    Assert 'B5 cache hit reuses snapshot' ($hit.FromCache -and $hit.CpuPercent -eq $snap.CpuPercent)
    Assert 'B6 TTL 0 disables read' (-not (Get-DispatchHostSnapshot -TtlSec 0 -CachePath $cp -IncludeMemory).FromCache)
    [System.IO.File]::WriteAllText($cp, 'not-json', (New-Object System.Text.UTF8Encoding($false)))
    Assert 'B7 corrupt cache -> miss' ($null -eq (Read-DispatchTelemetryCache -Path $cp -TtlSec 15))
    Assert 'B8 corrupt cache never throws' (-not (Get-DispatchHostSnapshot -TtlSec 15 -CachePath $cp -IncludeMemory).FromCache)
    $stale = [ordered]@{
        capturedAtEpoch     = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 3600)
        cpuPercent          = 1
        logicalCpus         = 4
        allHeavy            = @()
        pagesInputPerSec    = -1
        availableMB         = -1
        totalMB             = -1
        memoryCompressionMB = -1
    }
    $json = $stale | ConvertTo-Json -Depth 6 -Compress
    [System.IO.File]::WriteAllText($cp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Assert 'B9 stale cache -> miss' ($null -eq (Read-DispatchTelemetryCache -Path $cp -TtlSec 15))
    Assert 'B10 unwritable cache path never throws' (-not (Get-DispatchHostSnapshot -TtlSec 15 -CachePath (Join-Path $work 'no-such-dir\cache.json') -IncludeMemory).FromCache)
    # D2 regression: a fresh cache written without memory probes (-1) must not
    # be accepted as a measured-memory hit.
    $noMem = [ordered]@{
        capturedAtEpoch     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        cpuPercent          = 7
        logicalCpus         = 4
        allHeavy            = @()
        pagesInputPerSec    = -1
        availableMB         = -1
        totalMB             = -1
        memoryCompressionMB = -1
    }
    [System.IO.File]::WriteAllText($cp, ($noMem | ConvertTo-Json -Depth 6 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    Assert 'B11 -1-poisoned cache rejected on -IncludeMemory' (-not (Get-DispatchHostSnapshot -TtlSec 15 -CachePath $cp -IncludeMemory).FromCache)
    Assert 'B12 -1 cache still usable without -IncludeMemory' ((Get-DispatchHostSnapshot -TtlSec 15 -CachePath $cp).FromCache)
    Assert 'B13 atomic write leaves no .tmp file' (@(Get-ChildItem -LiteralPath $work -Filter 'cache.json.*.tmp').Count -eq 0)
    Remove-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue

    'C. gate CLI wiring (hermetic injected sample, separate pwsh process)'
    $hostExe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
    $gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
    $isoState = Join-Path $work 'gate-state.json'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -Json -NoRecord `
        -CpuPercent 10 -WaveThreads 5 -WaveProcs 1 -LogicalCpus 12 `
        -StatePath $isoState -QueuePath (Join-Path $work 'queue.json') `
        -Now '2026-12-24T11:00:00Z' -TelemetryCacheTtlSec 15 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'C1 injected sample -> GO/0 (isolated state)' ($LASTEXITCODE -eq 0 -and $j.verdict -eq 'GO') "out=$out"
    Assert 'C1b isolated state untouched (-NoRecord)' (-not (Test-Path -LiteralPath $isoState))
    $out2 = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -ModelDriftGuardPath (Join-Path $env:TEMP 'no-such-guard.ps1') -Json -NoRecord `
        -DispatchExempt -StatePath $isoState 2>&1 | Out-String
    $j2 = $out2 | ConvertFrom-Json
    Assert 'C2 -DispatchExempt still GO/0 with zero host probe' ($LASTEXITCODE -eq 0 -and $j2.verdict -eq 'GO' -and $j2.cpuPercent -eq 0 -and $j2.taskAgnostic -eq $true) "out=$out2"

    "Results: $pass passed, $fail failed"
    if ($fail -gt 0) { exit 1 }
}
finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
