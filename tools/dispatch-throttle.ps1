#Requires -Version 5.1
<#
.SYNOPSIS
    Heavy-child throttle + wave cooldown policy for tools/dispatch-gate.ps1 (D-232 / #386).

.DESCRIPTION
    Dot-sourceable helper for the host-load-aware dispatch gate. It adds three
    advisory controls on top of the plain CPU/process-count thresholds:

      * heavy-child classification - known CPU/thread-heavy workloads (Godot
        headless 34-38 threads, pwsh harness trees 15-28 threads, opencode serve
        ~100% of a core) get a larger stagger multiplier and a longer cooldown
        lease before the next dispatch;
      * wave cooldown - dispatch timestamps/leases are persisted in a
        machine-local, git-ignored state file so consecutive dispatches are
        staggered even while the host still reports GO;
      * burst ramp-up detection - consecutive load samples are compared and a
        rapidly rising wave (thread/CPU delta inside a short window) recommends
        HOLD instead of adding another child to the burst;
      * memory-pressure detection (T447 / #541) - page-ins/sec, available/total
        physical memory and the Memory Compression working set are combined into
        a thrash signature (high paging AND low free memory) that holds the gate
        regardless of the CPU verdict;
      * sustained-load detection (T447 / #541) - N consecutive recent samples
        at/above the sustained CPU threshold, or a wave-threads : logical-CPU
        ratio at/above the saturation threshold, holds a saturated-but-steady
        host instead of GO at the 75% edge.

    Advisory only: nothing here kills processes or changes harness state, and
    the parallel cap stays the board maxParallel (shared resolver; T1396). The
    gate exits 2 on HOLD and 0
    on GO; callers decide whether to honour the recommendation.

    Memory / sustained defaults are tuned from the 2026-12-23 live evidence
    (gate said GO at cpu=71% with 102 wave threads / 28 logical CPUs, 6GB free
    of 32GB, \Memory\Pages Input/sec ~2283, Memory Compression 1.37GB,
    basalt.exe 10.7GB):
      * ThrashPageInPerSec   500  - idle paging is tens/sec; 500 is clearly
                                    above idle yet well below the observed 2283.
      * ThrashFreePercent    20   - 6GB/32GB = 18.75% free must count as low;
                                    idle hosts sit far above 20%.
      * ThrashFreeMB         4096 - absolute fallback when total memory is
                                    unknown (cannot compute a percentage).
      * ThrashCompressionMB  1024 - Memory Compression >= 1GB is real pressure
                                    (observed 1.37GB; idle is far lower).
      * SustainedSamples     3    - three consecutive edge samples.
      * SustainedCpuMargin   10   - sustained threshold = MaxLoadPercent - 10
                                    (65% by default), so repeated 65-74% holds.
      * MaxThreadsPerCpu     3.5  - 102/28 = 3.64 must hold; 2x stays moderate.

    Every probe input is injectable: CLI overrides on tools/dispatch-gate.ps1,
    additive -SnapshotPath fields (pagesInputPerSec, availableMB, totalMB,
    memoryCompressionMB) and an injectable -Now clock. Old snapshots without the
    memory fields evaluate to "not measured" (-1) and behave exactly as before.

    Every decision function takes its clock, load samples and state path as
    parameters, so tools/dispatch-gate-tests.ps1 drives every branch hermetically
    (no CIM reads, no wall-clock sleeps, no writes outside the temp state file).

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??, no
    -AsHashtable, no Join-Path -AdditionalChildPath).
#>

$script:DispatchThrottleSchemaVersion = 1
$script:DispatchSampleWindowSec = 120
$script:DispatchMaxSamples = 24
$script:DispatchCostRank = @{ light = 0; standard = 1; heavy = 2 }

# Per-child cost profiles. Threads are the observed process-tree sizes from the
# 22 Dec 2026 spikes (#386): Godot headless engine 34-38 threads, pwsh harness
# trees 15-28 threads, opencode serve ~100% of one core (few threads, high CPU).
# StaggerMultiplier scales the minimum stagger; CooldownSec is the advisory lease
# recorded after a dispatch so the next launch waits for the child to settle.
$script:DispatchChildCostProfiles = [ordered]@{
    light    = @{ CostClass = 'light';    Threads = 2;  StaggerMultiplier = 0.5; CooldownSec = 10 }
    standard = @{ CostClass = 'standard'; Threads = 16; StaggerMultiplier = 1.0; CooldownSec = 20 }
    harness  = @{ CostClass = 'heavy';    Threads = 24; StaggerMultiplier = 2.0; CooldownSec = 45 }
    serve    = @{ CostClass = 'heavy';    Threads = 12; StaggerMultiplier = 2.5; CooldownSec = 60 }
    godot    = @{ CostClass = 'heavy';    Threads = 38; StaggerMultiplier = 3.0; CooldownSec = 90 }
}

function ConvertTo-DispatchTime {
    # Normalise anything date-like to a UTC DateTimeOffset; $null when unparsable.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).ToUniversalTime() }
    if ($Value -is [DateTime]) {
        $d = [DateTime]$Value
        if ($d.Kind -eq [DateTimeKind]::Unspecified) { $d = [DateTime]::SpecifyKind($d, [DateTimeKind]::Utc) }
        return ([DateTimeOffset]$d).ToUniversalTime()
    }
    $s = [string]$Value
    if (-not $s.Trim()) { return $null }
    try { return [DateTimeOffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime() }
    catch { return $null }
}

function Format-DispatchTimestamp {
    # Stable UTC timestamp used in the state file and JSON output.
    param($Time)
    $t = ConvertTo-DispatchTime $Time
    if ($null -eq $t) { return $null }
    return $t.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-DispatchJsonFast {
    # PS7 fast path (-AsHashtable: measured 0.7 ms vs 18.9 ms for a 299-PID
    # baseline on PS7). PS5.1 keeps the PSCustomObject default (#623).
    param([string]$Raw)
    if ($PSEdition -eq 'Core') { return ($Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop) }
    return ($Raw | ConvertFrom-Json -ErrorAction Stop)
}

function Get-DispatchSortedPids {
    # Canonical PID set: numeric ascending, unique, ints only.
    param($Pids)
    $seen = @{}
    $out = @()
    foreach ($p in @($Pids)) {
        if ($null -eq $p) { continue }
        $n = 0
        try { $n = [int]$p } catch { continue }
        if (-not $seen.ContainsKey($n)) { $seen[$n] = $true; $out += $n }
    }
    return @($out | Sort-Object)
}

function Get-DispatchSortedWave {
    # Canonical diagnostic/top-wave ordering: ThreadCount desc, ProcessId asc.
    param($Wave)
    return @(@($Wave) | Where-Object { $_ } | Sort-Object -Property @{ Expression = { [int]$_.ThreadCount }; Descending = $true }, @{ Expression = { [int]$_.ProcessId }; Descending = $false })
}

function Get-DispatchEnvIgnorePids {
    # T541 / #695 item 2: parse the DISPATCH_GATE_IGNORE_PIDS environment
    # variable (comma/semicolon/whitespace-separated integer PIDs). Lets
    # callers that cannot pass -IgnorePids (e.g. the zero-token watcher, which
    # must also work against pre-T541 gate copies) exclude themselves from the
    # counted wave. Returns a sorted, unique PID list; empty when unset/invalid.
    $raw = $env:DISPATCH_GATE_IGNORE_PIDS
    if (-not $raw) { return @() }
    $out = @()
    foreach ($p in ($raw -split '[,;\s]+')) {
        if (-not $p) { continue }
        $n = 0
        if ([int]::TryParse($p, [ref]$n)) { $out += $n }
    }
    return @(Get-DispatchSortedPids $out)
}

function Split-DispatchWaveActivity {
    # T541 / #695 item 1+2: split a wave into ACTIVE vs IDLE process trees and
    # apply waiter/self exclusion. Fan-out risk is *active* threads, not idle
    # windows: a tree whose measured CPU delta over the sampling window is below
    # $IdleCpuFloorPercent of one core is idle (e.g. an idle Godot editor window
    # that accumulated 0.2-0.6s CPU over hours) and must not pin the gate HOLD.
    #
    # Classification contract (pure, hermetic - no CIM/wall-clock reads):
    #   * Entries WITHOUT a CpuDeltaMs annotation (snapshot/injected replays,
    #     -NoIdleFilter callers) stay ACTIVE: injected samples are complete and
    #     stay deterministic (back-compat with every existing test/snapshot).
    #   * Entries WITH CpuDeltaMs are ACTIVE when
    #         CpuDeltaMs >= (IdleCpuFloorPercent / 100) * 1000 * IdleSampleSec
    #       i.e. the tree consumed at least the floor fraction of one core over
    #       the sampling window; otherwise IDLE.
    #   * IdleSampleSec <= 0 disables the CPU filter (everything annotated or
    #     not stays ACTIVE) so callers/tests can opt out deterministically.
    #   * PIDs in $IgnorePids and the gate's own $GatePid (> 0) are excluded
    #     from BOTH buckets: the drain-waiter/poller must never pin the
    #     threshold it waits on (#695 item 2, self-referential deadlock).
    param(
        $Wave,
        [int]$IdleSampleSec = 1,
        [int]$IdleCpuFloorPercent = 1,
        [int[]]$IgnorePids = @(),
        [int]$GatePid = 0
    )
    $active = @()
    $idle = @()
    $thresholdMs = ([double]$IdleCpuFloorPercent / 100.0) * 1000.0 * [double]$IdleSampleSec
    foreach ($w in @($Wave)) {
        if (-not $w) { continue }
        $wPid = 0
        try { $wPid = [int]$w.ProcessId } catch { continue }
        if (($IgnorePids -contains $wPid) -or ($GatePid -gt 0 -and $wPid -eq $GatePid)) { continue }
        $hasDelta = $false
        $deltaMs = 0.0
        if ($w -is [System.Collections.IDictionary] -and $w.Contains('CpuDeltaMs')) { $hasDelta = $true; $deltaMs = [double]$w['CpuDeltaMs'] }
        elseif ($w.PSObject.Properties['CpuDeltaMs']) { $hasDelta = $true; $deltaMs = [double]$w.CpuDeltaMs }
        if (-not $hasDelta -or $IdleSampleSec -le 0 -or $deltaMs -ge $thresholdMs) { $active += $w }
        else { $idle += $w }
    }
    return [pscustomobject]@{
        Active = @(Get-DispatchSortedWave $active)
        Idle   = @(Get-DispatchSortedWave $idle)
    }
}

function ConvertTo-DispatchJsonValue {
    # Minimal canonical JSON serializer for deterministic cross-edition output.
    # Supports: null, bool, int/long/double/decimal, string, arrays, ordered dicts,
    # hashtables, PSCustomObject. Indentation: 2 spaces. LF line endings.
    param($Value, [int]$Depth = 8, [int]$Level = 0)
    $indent = '  ' * $Level
    $childIndent = '  ' * ($Level + 1)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint32] -or $Value -is [uint64]) { return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)) }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) { return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)) }
    if ($Value -is [string]) {
        $s = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`b", '\b').Replace("`f", '\f').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return '"' + $s + '"'
    }
    # DateTime/DateTimeOffset - should not appear (we normalize), but be safe
    if ($Value -is [DateTime] -or $Value -is [DateTimeOffset]) {
        return (ConvertTo-DispatchJsonValue -Value (Format-DispatchTimestamp $Value) -Depth $Depth -Level $Level)
    }
    if ($Depth -le 0) { return 'null' }
    # Array / enumerable (but not string/dict)
    $isDict = ($Value -is [System.Collections.IDictionary]) -or ($Value -is [System.Management.Automation.PSCustomObject])
    if (-not $isDict) {
        $isEnum = $false
        try { if ($Value -is [System.Collections.IEnumerable]) { $isEnum = $true } } catch { $isEnum = $false }
        if ($isEnum) {
            $items = @()
            foreach ($item in $Value) { $items += (ConvertTo-DispatchJsonValue -Value $item -Depth ($Depth - 1) -Level ($Level + 1)) }
            if ($items.Count -eq 0) { return '[]' }
            return "[`n" + ($childIndent + ($items -join (",`n" + $childIndent))) + "`n" + $indent + "]"
        }
    }
    # Object / dict
    $pairs = @()
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($k in $Value.Keys) {
            $pairs += ($childIndent + (ConvertTo-DispatchJsonValue -Value ([string]$k) -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-DispatchJsonValue -Value $Value[$k] -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    } else {
        foreach ($p in $Value.PSObject.Properties) {
            $pairs += ($childIndent + (ConvertTo-DispatchJsonValue -Value ([string]$p.Name) -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-DispatchJsonValue -Value $p.Value -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    }
    if ($pairs.Count -eq 0) { return '{}' }
    return "{`n" + ($pairs -join (",`n")) + "`n" + $indent + "}"
}

function ConvertTo-DispatchCanonicalJson {
    # Canonical JSON: deterministic serializer, 2-space indent, LF line endings, single trailing LF.
    # Callers are responsible for fixed key order via [ordered] objects.
    param($Object, [int]$Depth = 8)
    $json = ConvertTo-DispatchJsonValue -Value $Object -Depth $Depth -Level 0
    if ($null -eq $json) { $json = '' }
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    if (-not $json.EndsWith("`n")) { $json += "`n" }
    return $json
}

function Write-DispatchCanonicalText {
    # Deterministic file write: UTF-8 without BOM, LF line endings.
    param([string]$Path, [string]$Text)
    if (-not $Path) { throw 'dispatch path is required' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $t = [string]$Text
    $t = $t -replace "`r`n", "`n"
    $t = $t -replace "`r", "`n"
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $t, $enc)
}

function Read-DispatchSnapshot {
    # Read an injectable gate snapshot (for deterministic replay / tests).
    # Accepts cpuPercent/waveThreads/waveProcs/logicalCpus, baselinePids,
    # waveProcesses (or topWave) entries with ProcessId/Name/ThreadCount/MB, and
    # the additive memory fields pagesInputPerSec/availableMB/totalMB/
    # memoryCompressionMB (absent in old snapshots -> -1 = not measured).
    param([string]$Path)
    if (-not $Path) { throw 'snapshot path is required' }
    $raw = Get-Content -LiteralPath $Path -Raw
    $j = ConvertFrom-DispatchJsonFast -Raw $raw
    $wave = @()
    $rawWave = @()
    if ($null -ne $j.waveProcesses) { $rawWave = @($j.waveProcesses) }
    elseif ($null -ne $j.topWave) { $rawWave = @($j.topWave) }
    foreach ($w in $rawWave) {
        if (-not $w) { continue }
        $wave += [ordered]@{
            ProcessId   = [int]$w.ProcessId
            Name        = [string]$w.Name
            ThreadCount = [int]$w.ThreadCount
            MB          = [int]$w.MB
        }
    }
    $cpu = 0; $waveThreads = 0; $waveProcs = 0; $cores = 1; $basePids = @()
    if ($null -ne $j.cpuPercent) { $cpu = [int]$j.cpuPercent }
    if ($null -ne $j.waveThreads) { $waveThreads = [int]$j.waveThreads }
    if ($null -ne $j.waveProcs) { $waveProcs = [int]$j.waveProcs }
    if ($null -ne $j.logicalCpus) { $cores = [int]$j.logicalCpus }
    if ($null -ne $j.baselinePids) { $basePids = @(Get-DispatchSortedPids $j.baselinePids) }
    if ($wave.Count -gt 0 -and $null -eq $j.waveProcs) { $waveProcs = $wave.Count }
    if ($wave.Count -gt 0 -and $null -eq $j.waveThreads) {
        $sum = ($wave | Measure-Object -Property ThreadCount -Sum).Sum
        if ($null -eq $sum) { $sum = 0 }
        $waveThreads = [int]$sum
    }
    # Additive memory fields (T447 / #541): absent in old snapshots -> -1.
    $pagesIn = -1; $availMB = -1; $totalMB = -1; $compMB = -1
    if ($null -ne $j.pagesInputPerSec) { $pagesIn = [int]$j.pagesInputPerSec }
    if ($null -ne $j.availableMB) { $availMB = [int]$j.availableMB }
    if ($null -ne $j.totalMB) { $totalMB = [int]$j.totalMB }
    if ($null -ne $j.memoryCompressionMB) { $compMB = [int]$j.memoryCompressionMB }
    return [pscustomobject]@{
        CpuPercent          = $cpu
        WaveThreads         = $waveThreads
        WaveProcs           = $waveProcs
        LogicalCpus         = $cores
        BaselinePids        = @($basePids)
        Wave                = @(Get-DispatchSortedWave $wave)
        PagesInputPerSec    = $pagesIn
        AvailableMB         = $availMB
        TotalMB             = $totalMB
        MemoryCompressionMB = $compMB
    }
}

function Get-DispatchChildCostProfile {
    # Aggregate the cost profile of the child kinds about to be dispatched.
    # Known names (light/standard/harness/serve/godot) and plain thread counts
    # ("38") are accepted; an unknown name falls back to standard and is noted.
    param([string[]]$ChildKind)

    $kinds = @()
    foreach ($k in @($ChildKind)) {
        if ($null -ne $k -and ([string]$k).Trim()) { $kinds += ([string]$k).Trim().ToLowerInvariant() }
    }
    if ($kinds.Count -eq 0) { $kinds = @('standard') }

    $threads = 0
    $multiplier = 0.0
    $cooldown = 0
    $class = 'light'
    $notes = @()
    foreach ($k in $kinds) {
        $p = $null
        if ($script:DispatchChildCostProfiles.Contains($k)) {
            $p = $script:DispatchChildCostProfiles[$k]
        }
        elseif ($k -match '^\d+$') {
            $t = [int]$k
            if ($t -lt 8) { $p = @{ CostClass = 'light'; Threads = $t; StaggerMultiplier = 0.5; CooldownSec = 10 } }
            elseif ($t -lt 20) { $p = @{ CostClass = 'standard'; Threads = $t; StaggerMultiplier = 1.0; CooldownSec = 20 } }
            elseif ($t -lt 30) { $p = @{ CostClass = 'heavy'; Threads = $t; StaggerMultiplier = 2.0; CooldownSec = 45 } }
            else { $p = @{ CostClass = 'heavy'; Threads = $t; StaggerMultiplier = 3.0; CooldownSec = [Math]::Min(120, $t * 2) } }
        }
        else {
            $notes += "unknown child kind '$k' treated as standard"
            $p = $script:DispatchChildCostProfiles['standard']
        }
        $threads += [int]$p.Threads
        if ([double]$p.StaggerMultiplier -gt $multiplier) { $multiplier = [double]$p.StaggerMultiplier }
        if ([int]$p.CooldownSec -gt $cooldown) { $cooldown = [int]$p.CooldownSec }
        if ($script:DispatchCostRank[$p.CostClass] -gt $script:DispatchCostRank[$class]) { $class = $p.CostClass }
    }
    return [pscustomobject]@{
        Kinds             = @($kinds)
        Threads           = $threads
        CostClass         = $class
        StaggerMultiplier = $multiplier
        CooldownSec       = $cooldown
        Notes             = @($notes)
    }
}

# T946 / #873: dispatch task-weight classifier inputs. Pure and hermetic:
# task metadata (agent role, taskKind, verify stages, files, optional explicit
# resourceClass) + selected/requested model locality (selected_category,
# local-vs-remote, resident_conflict) -> predicted weight class. No gate
# verdict/threshold consumes it yet.
#
# Profiles reuse observed thread sizes (DispatchChildCostProfiles) + conservative
# RAM estimates (MB): light 2t/128MB, standard 16t/1024MB, heavy 24t/2048MB,
# harness 24t/2048MB, godot 38t/2048MB, serve 12t/512MB, local GPU model
# 24t/12288MB (basalt.exe observed 10.7GB, 2026-12-23 evidence).
#
# Fail-closed contract:
#   * heavy metadata signals (godot/harness files, godot/harness/serve/heavy
#     taskKind, local build/test/runtime verify stages 3/4/5) -> heavy;
#   * local model (selected_category local, local/gpu flags, llama-local/basalt/
#     qwen3.5 model tokens, resident_conflict) -> heavy;
#   * read-only/doc/plan metadata -> light (local model still wins heavy);
#   * coding metadata with no heavy build/test + remote model -> light;
#   * coding with unknown model locality -> standard (never light);
#   * unknown/ambiguous metadata -> standard (never light);
#   * explicit resourceClass can only RAISE the class; unknown floors at
#     standard; `light` never downgrades a computed standard/heavy task. There
#     is deliberately no -ChildKind parameter: a caller cannot claim light.
$script:DispatchTaskWeightProfiles = [ordered]@{
    light      = @{ CostClass = 'light';    Threads = 2;  RamMB = 128 }
    standard   = @{ CostClass = 'standard'; Threads = 16; RamMB = 1024 }
    heavy      = @{ CostClass = 'heavy';    Threads = 24; RamMB = 2048 }
    harness    = @{ CostClass = 'heavy';    Threads = 24; RamMB = 2048 }
    godot      = @{ CostClass = 'heavy';    Threads = 38; RamMB = 2048 }
    serve      = @{ CostClass = 'heavy';    Threads = 12; RamMB = 512 }
    localmodel = @{ CostClass = 'heavy';    Threads = 24; RamMB = 12288 }
}
$script:DispatchWeightReadOnlyRoles = @('explore', 'plan', 'documenter', 'doc', 'docs', 'review', 'reviewer')
$script:DispatchWeightCodingRoles = @('implementer', 'general', 'verifier', 'orchestrator', 'time-routed', 'code', 'coding', 'worker', 'developer')
$script:DispatchWeightDocKinds = @('doc-only', 'docs', 'doc', 'documentation', 'prose')
$script:DispatchWeightPlanKinds = @('plan', 'planning', 'read-only', 'readonly', 'explore', 'review')
$script:DispatchWeightCodingKinds = @('code', 'coding', 'implement', 'feature')
$script:DispatchWeightHeavyKinds = @('heavy', 'build', 'builds', 'test', 'tests', 'testing', 'integration', 'e2e', 'suite', 'suites')
$script:DispatchWeightLocalKinds = @('local', 'gpu', 'gpu-local', 'local-model')
$script:DispatchWeightRemoteProviders = @('opencode-go', 'commandcode', 'vercel', 'deepseek', 'anthropic', 'openai', 'openrouter', 'google', 'gemini', 'groq', 'mistral', 'fireworks', 'together', 'xai')

function Get-DispatchWeightField {
    # Case-insensitive field read over hashtable/IDictionary/PSCustomObject; $null when absent.
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return $null }
    if ($Object -is [string] -or $Object -is [ValueType]) { return $null }
    foreach ($n in @($Names)) {
        if ($Object -is [System.Collections.IDictionary]) {
            foreach ($k in @($Object.Keys)) {
                if ([string]$k -ieq $n) { return $Object[$k] }
            }
        } else {
            foreach ($p in @($Object.PSObject.Properties)) {
                if ($p.Name -ieq $n) { return $p.Value }
            }
        }
    }
    return $null
}

function ConvertTo-DispatchWeightList {
    # Normalise a scalar/array/list input (comma/semicolon or whitespace separated) to string[].
    param($Value, [string]$Separator = '[,;]+')
    $out = @()
    if ($null -eq $Value) { return @() }
    if ($Value -is [string]) {
        foreach ($tok in ($Value -split $Separator)) { if ($tok -and $tok.Trim()) { $out += $tok.Trim() } }
    } else {
        foreach ($item in @($Value)) {
            if ($null -eq $item) { continue }
            if ($item -is [string]) {
                foreach ($tok in ($item -split $Separator)) { if ($tok -and $tok.Trim()) { $out += $tok.Trim() } }
            } else { $out += ([string]$item).Trim() }
        }
    }
    return @($out)
}

function Test-DispatchWeightTruthy {
    # bool/string truthiness without [bool]'false' === $true pitfalls.
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [string]) {
        $s = $Value.Trim().ToLowerInvariant()
        if (-not $s) { return $false }
        return (-not (@('false', '0', 'no', 'none', 'null') -contains $s))
    }
    return [bool]$Value
}

function Test-DispatchWeightResidentConflict {
    # Resident-conflict signal: scalar true/truthy string, or an object with an
    # explicit conflict flag/reason. A full worker-model-select resident_conflict
    # probe (gpu_local_opt_in/excluded present) reports excluded local candidates
    # even when a remote model was selected - its reason alone is NOT a conflict
    # for the selected task model, so it is ignored here.
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool] -or $Value -is [string] -or $Value -is [ValueType]) { return (Test-DispatchWeightTruthy $Value) }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($n in @('conflict', 'blocked', 'active', 'swapped_local', 'swappedLocal', 'selected_local', 'local_fallback', 'fallback_to_local')) {
            $v = Get-DispatchWeightField -Object $Value -Names @($n)
            if ($null -ne $v -and (Test-DispatchWeightTruthy $v)) { return $true }
        }
        $reason = Get-DispatchWeightField -Object $Value -Names @('reason', 'message', 'detail')
        if ($null -ne $reason -and (Test-DispatchWeightTruthy $reason)) {
            $probeShape = (Get-DispatchWeightField -Object $Value -Names @('gpu_local_opt_in', 'excluded'))
            if ($null -eq $probeShape) { return $true }
        }
        return $false
    }
    return $false
}

function Test-DispatchWeightLocalModelText {
    # Local model/provider tokens (aligned with dispatch-gate Get-DispatchResidencyTarget
    # + worker-model-select local bucket: llama-local / llama-swap / basalt / qwen3.5).
    param([string]$Text)
    if (-not $Text) { return $false }
    $s = $Text.ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|llama\.cpp|lmstudio|ollama|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)|(^|[/#\s])local([/#\s]|$)') { return $true }
    return $false
}

function Test-DispatchWeightGpuLocalText {
    # GPU-spawning local model tokens: category local bucket + llama-local/qwen3.5/basalt.
    param([string]$Text)
    if (-not $Text) { return $false }
    $s = $Text.ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)') { return $true }
    return $false
}

function Get-DispatchTaskWeight {
    # T946 / #873: pure task-metadata + model-locality -> dispatch weight classifier.
    # Returns { class, predictedCpuThreads, predictedRamMB, gpuLocal, localModel, source }.
    # See the fail-closed contract above DispatchTaskWeightProfiles. No gate
    # verdict/threshold uses this yet (follow-up policy task).
    [CmdletBinding()]
    param(
        $Task = $null,
        [string]$Agent = '',
        [string]$TaskKind = '',
        $Verify = @(),
        $Files = @(),
        [string]$ResourceClass = '',
        $ModelLocality = $null,
        [string]$SelectedModel = '',
        [string]$SelectedCategory = '',
        [string]$ModelProvider = '',
        $LocalModel = $null,
        $GpuLocal = $null,
        $ResidentConflict = $null,
        [string]$Locality = ''
    )
    # --- task metadata ------------------------------------------------------
    if ($null -ne $Task) {
        if (-not $Agent) { $v = Get-DispatchWeightField $Task @('agent', 'assignedAgent', 'role'); if ($null -ne $v) { $Agent = [string]$v } }
        if (-not $TaskKind) { $v = Get-DispatchWeightField $Task @('taskKind', 'task_kind'); if ($null -ne $v) { $TaskKind = [string]$v } }
        if (@($Verify).Count -eq 0) { $v = Get-DispatchWeightField $Task @('verify', 'verifyStages', 'verify_stages'); if ($null -ne $v) { $Verify = $v } }
        if (@($Files).Count -eq 0) { $v = Get-DispatchWeightField $Task @('files', 'claimedFiles'); if ($null -ne $v) { $Files = $v } }
        if (-not $ResourceClass) { $v = Get-DispatchWeightField $Task @('resourceClass', 'resource_class', 'weightClass'); if ($null -ne $v) { $ResourceClass = [string]$v } }
    }
    # --- model locality (object/list output or explicit fields) -------------
    if ($ModelLocality -is [string]) {
        if (-not $Locality) { $Locality = [string]$ModelLocality }
    } elseif ($null -ne $ModelLocality) {
        if (-not $SelectedModel) { $v = Get-DispatchWeightField $ModelLocality @('selected_model', 'model', 'requested_model', 'requestedModel'); if ($null -ne $v) { $SelectedModel = [string]$v } }
        if (-not $SelectedCategory) { $v = Get-DispatchWeightField $ModelLocality @('selected_category', 'category'); if ($null -ne $v) { $SelectedCategory = [string]$v } }
        if (-not $ModelProvider) { $v = Get-DispatchWeightField $ModelLocality @('provider', 'selected_provider'); if ($null -ne $v) { $ModelProvider = [string]$v } }
        if ($null -eq $LocalModel) { $LocalModel = Get-DispatchWeightField $ModelLocality @('localModel', 'local_model', 'is_local', 'isLocal', 'local') }
        if ($null -eq $GpuLocal) { $GpuLocal = Get-DispatchWeightField $ModelLocality @('gpu_local', 'gpuLocal') }
        if ($null -eq $ResidentConflict) { $ResidentConflict = Get-DispatchWeightField $ModelLocality @('resident_conflict', 'residentConflict') }
        if (-not $Locality) { $v = Get-DispatchWeightField $ModelLocality @('locality', 'modelLocality', 'localityKind'); if ($null -ne $v) { $Locality = [string]$v } }
    }

    $role = ([string]$Agent).Trim().ToLowerInvariant()
    $kind = ([string]$TaskKind).Trim().ToLowerInvariant()
    $resourceRaw = ([string]$ResourceClass).Trim().ToLowerInvariant()

    $verifyStages = @()
    $verifyKnown = $false
    $verifyHeavy = $false
    $verifyTokens = @(ConvertTo-DispatchWeightList $Verify '[,\s]+')
    if ($verifyTokens.Count -gt 0) {
        $verifyKnown = $true
        foreach ($tok in $verifyTokens) {
            $n = 0
            if (($tok -match '^\d+$') -and [int]::TryParse($tok, [ref]$n) -and $n -ge 1 -and $n -le 6) {
                if (-not ($verifyStages -contains $n)) { $verifyStages += $n }
                if ($n -eq 3 -or $n -eq 4 -or $n -eq 5) { $verifyHeavy = $true }
            } else { $verifyKnown = $false }
        }
        $verifyStages = @($verifyStages | Sort-Object)
    }

    $fileTokens = @(ConvertTo-DispatchWeightList $Files '[,;]+')
    $heavyKeys = New-Object System.Collections.Generic.List[string]
    $sourceParts = New-Object System.Collections.Generic.List[string]
    $heavyFileGodot = $false
    $heavyFileHarness = $false
    $docFileCount = 0
    foreach ($fileRaw in $fileTokens) {
        $f = ([string]$fileRaw).Trim().ToLowerInvariant().Replace('\', '/')
        while ($f.StartsWith('./')) { $f = $f.Substring(2) }
        $isDocFile = ($f -match '\.(md|txt|rst)$')
        if ($isDocFile) { $docFileCount++ }
        if ($f -match '\.(gd|tscn|tres|godot|import|gdshader|shader)$' -or $f -match '(^|/)project\.godot$' -or ((-not $isDocFile) -and ($f -match '(^|/)addons/'))) {
            $heavyFileGodot = $true
        } elseif ($f -match '\.(ps1|psm1|psd1)$' -or ((-not $isDocFile) -and ($f -match '^(tools|orchestration)/' -or $f -match '^modules/factory-core/engine/' -or $f -match '^modules/factory-tools/tools/'))) {
            $heavyFileHarness = $true
        }
    }
    if ($heavyFileGodot) { $heavyKeys.Add('godot') }
    if ($heavyFileHarness) { $heavyKeys.Add('harness') }
    if ($verifyHeavy) { $heavyKeys.Add('harness') }

    $kindHeavyProfile = ''
    if ($kind) {
        if ($kind -eq 'godot') { $kindHeavyProfile = 'godot' }
        elseif ($kind -eq 'harness') { $kindHeavyProfile = 'harness' }
        elseif ($kind -eq 'serve') { $kindHeavyProfile = 'serve' }
        elseif ($script:DispatchWeightHeavyKinds -contains $kind) { $kindHeavyProfile = 'heavy' }
        elseif ($script:DispatchWeightLocalKinds -contains $kind) { $kindHeavyProfile = 'localmodel' }
    }
    if ($kindHeavyProfile) { $heavyKeys.Add($kindHeavyProfile) }

    $isReadOnlyRole = ($role -ne '' -and ($script:DispatchWeightReadOnlyRoles -contains $role))
    $isCodingRole = ($role -ne '' -and ($script:DispatchWeightCodingRoles -contains $role))
    $isDocKind = ($kind -ne '' -and ($script:DispatchWeightDocKinds -contains $kind))
    $isPlanKind = ($kind -ne '' -and ($script:DispatchWeightPlanKinds -contains $kind))
    $isCodingKind = ($kind -ne '' -and ($script:DispatchWeightCodingKinds -contains $kind))
    $kindRecognized = ($kind -eq '' -or $isDocKind -or $isPlanKind -or $isCodingKind -or ($kindHeavyProfile -ne ''))
    $roleRecognized = ($role -eq '' -or $isReadOnlyRole -or $isCodingRole)
    $allFilesDoc = ($fileTokens.Count -gt 0 -and $docFileCount -eq $fileTokens.Count)

    # --- model locality classification --------------------------------------
    $modelText = (([string]$SelectedModel) + ' ' + ([string]$ModelProvider)).Trim().ToLowerInvariant()
    $cat = ([string]$SelectedCategory).Trim().ToLowerInvariant()
    $loc = ([string]$Locality).Trim().ToLowerInvariant()
    $localExplicit = Test-DispatchWeightTruthy $LocalModel
    $gpuExplicit = Test-DispatchWeightTruthy $GpuLocal
    $conflictSignal = Test-DispatchWeightResidentConflict $ResidentConflict
    $isLocalModel = $false
    $isGpuLocal = $false
    $modelNote = ''
    if ($localExplicit) { $isLocalModel = $true; $modelNote = 'local-flag' }
    if ($gpuExplicit) { $isLocalModel = $true; $isGpuLocal = $true; $modelNote = 'gpu-local-flag' }
    if (@('local', 'gpu-local', 'gpu', 'on-prem', 'onprem', 'resident') -contains $loc) { $isLocalModel = $true; if ($loc -ne 'local') { $isGpuLocal = $true }; $modelNote = "locality=$loc" }
    if (@('local', 'gpu-local', 'gpu') -contains $cat) { $isLocalModel = $true; $isGpuLocal = $true; $modelNote = "selected_category=$cat" }
    if (Test-DispatchWeightLocalModelText $modelText) { $isLocalModel = $true; if (Test-DispatchWeightGpuLocalText $modelText) { $isGpuLocal = $true }; if (-not $modelNote) { $modelNote = 'model-token-local' } }
    if ($conflictSignal) { $isLocalModel = $true; $isGpuLocal = $true; $modelNote = 'resident-conflict' }
    $isRemoteModel = $false
    if (-not $isLocalModel) {
        if (@('remote', 'cloud', 'api', 'hosted') -contains $loc) { $isRemoteModel = $true; $modelNote = "locality=$loc" }
        if (@('free', 'cheap', 'remote', 'paid') -contains $cat) { $isRemoteModel = $true; if (-not $modelNote) { $modelNote = "selected_category=$cat" } }
        if (-not $isRemoteModel -and $modelText) {
            foreach ($prov in $script:DispatchWeightRemoteProviders) {
                if ($modelText -match ('(^|[\s/:#])' + [regex]::Escape($prov) + '([/\s:#]|$)')) { $isRemoteModel = $true; $modelNote = "provider=$prov"; break }
            }
        }
    }
    $modelKind = 'unknown'
    if ($isLocalModel) { $modelKind = 'local' }
    elseif ($isRemoteModel) { $modelKind = 'remote' }
    # --- class decision (fail closed) ---------------------------------------
    $inherentLight = ($isReadOnlyRole -or $isDocKind -or $isPlanKind -or $allFilesDoc)
    $codingEligible = ((-not $inherentLight) -and ($isCodingRole -or $isCodingKind) -and $kindRecognized -and $roleRecognized -and $verifyKnown -and (-not $verifyHeavy) -and ($heavyKeys.Count -eq 0))
    $class = 'standard'
    $classReason = 'fail-closed:unknown-metadata'
    if ($isLocalModel) {
        $class = 'heavy'
        $classReason = 'local-model'
        if (-not $heavyKeys.Contains('localmodel')) { $heavyKeys.Add('localmodel') }
    } elseif ($heavyKeys.Count -gt 0) {
        $class = 'heavy'
        $classReason = 'metadata-heavy'
    } elseif ($inherentLight) {
        $class = 'light'
        $classReason = 'read-only/doc/plan'
    } elseif ($codingEligible) {
        if ($modelKind -eq 'remote') { $class = 'light'; $classReason = 'remote-coding-no-local-build' }
        else { $class = 'standard'; $classReason = 'fail-closed:coding-model-locality-unknown' }
    }

    # --- optional explicit resourceClass: raise-only, unknown floors standard
    $explicitRank = -1
    $explicitProfile = ''
    $explicitUnknown = $false
    if ($resourceRaw) {
        if ($resourceRaw -eq 'light') { $explicitRank = 0 }
        elseif ($resourceRaw -eq 'standard') { $explicitRank = 1 }
        elseif ($resourceRaw -eq 'heavy') { $explicitRank = 2; $explicitProfile = 'heavy' }
        elseif ($resourceRaw -eq 'harness') { $explicitRank = 2; $explicitProfile = 'harness' }
        elseif ($resourceRaw -eq 'serve') { $explicitRank = 2; $explicitProfile = 'serve' }
        elseif ($resourceRaw -eq 'godot') { $explicitRank = 2; $explicitProfile = 'godot' }
        elseif (@('local', 'local-model', 'localmodel', 'gpu', 'gpu-local') -contains $resourceRaw) { $explicitRank = 2; $explicitProfile = 'localmodel' }
        else { $explicitRank = 1; $explicitProfile = 'standard'; $explicitUnknown = $true }
    }
    $curRank = [int]$script:DispatchCostRank[$class]
    if ($explicitRank -gt $curRank) {
        if ($explicitRank -ge 2) { $class = 'heavy' }
        elseif ($explicitRank -eq 1) { $class = 'standard' }
        else { $class = 'light' }
    }
    if ($explicitProfile -and $class -eq 'heavy') {
        if (-not $heavyKeys.Contains($explicitProfile)) { $heavyKeys.Add($explicitProfile) }
    }

    # --- predicted resources + source ---------------------------------------
    $threads = 0
    $ram = 0
    if ($class -eq 'light') {
        $p = $script:DispatchTaskWeightProfiles['light']
        $threads = [int]$p.Threads; $ram = [int]$p.RamMB
    } elseif ($class -eq 'standard') {
        $p = $script:DispatchTaskWeightProfiles['standard']
        $threads = [int]$p.Threads; $ram = [int]$p.RamMB
    } else {
        if ($heavyKeys.Count -eq 0) { $heavyKeys.Add('heavy') }
        foreach ($k in @($heavyKeys.ToArray())) {
            if ($script:DispatchTaskWeightProfiles.Contains($k)) {
                $p = $script:DispatchTaskWeightProfiles[$k]
                if ([int]$p.Threads -gt $threads) { $threads = [int]$p.Threads }
                if ([int]$p.RamMB -gt $ram) { $ram = [int]$p.RamMB }
            }
        }
    }
    if ($role) { $sourceParts.Add("agent=$role") } else { $sourceParts.Add('agent=unknown') }
    if ($kind) { $sourceParts.Add("taskKind=$kind") }
    if ($verifyKnown) { $sourceParts.Add("verify=$($verifyStages -join '+')") } else { $sourceParts.Add('verify=unknown') }
    if ($fileTokens.Count -gt 0) { $sourceParts.Add("files=$($fileTokens.Count)") }
    if ($heavyKeys.Count -gt 0) { $sourceParts.Add("heavy=$(@($heavyKeys.ToArray()) -join '+')") }
    if ($modelKind -eq 'unknown') { $sourceParts.Add('model=unknown') }
    else { $sourceParts.Add("model=$modelKind($modelNote)") }
    if ($resourceRaw) { $sourceParts.Add("resourceClass=$resourceRaw") }
    if ($explicitUnknown) { $sourceParts.Add('resourceClass-unknown-fail-closed') }
    $sourceParts.Add("rule=$classReason")
    return [pscustomobject][ordered]@{
        class               = $class
        predictedCpuThreads = $threads
        predictedRamMB      = $ram
        gpuLocal            = [bool]$isGpuLocal
        localModel          = [bool]$isLocalModel
        source              = ($sourceParts.ToArray() -join '; ')
    }
}

function Read-DispatchThrottleState {
    # Tolerant read: missing, empty or corrupt state is an empty state, never a
    # terminating error (the gate must keep deciding under partial data).
    param([string]$Path)
    $state = @{
        SchemaVersion  = $script:DispatchThrottleSchemaVersion
        LastDispatchAt = $null
        Leases         = @()
        Reservations   = @()
        Samples        = @()
        Corrupt        = $false
        Exists         = $false
    }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $state.Exists = $true
        try {
            $raw = Get-Content -LiteralPath $Path -Raw
            if ($raw -and $raw.Trim()) {
                $j = ConvertFrom-DispatchJsonFast -Raw $raw
                $state.LastDispatchAt = $j.lastDispatchAt
                $state.Leases = @($j.leases | Where-Object { $_ })
                $state.Reservations = @($j.reservations | Where-Object { $_ })
                $state.Samples = @($j.samples | Where-Object { $_ })
            }
        }
        catch {
            $state.Corrupt = $true
            $state.LastDispatchAt = $null
            $state.Leases = @()
            $state.Reservations = @()
            $state.Samples = @()
        }
    }
    return $state
}

function ConvertTo-DispatchCanonicalLease {
    param($Lease)
    if ($null -eq $Lease) { return $null }
    return [ordered]@{
        at        = (Format-DispatchTimestamp $Lease.at)
        expiresAt = (Format-DispatchTimestamp $Lease.expiresAt)
        childKind = [string]$Lease.childKind
        costClass = [string]$Lease.costClass
        threads   = [int]$Lease.threads
    }
}

function ConvertTo-DispatchCanonicalReservation {
    # T947 / #874: canonical heavy reservation record (fixed key order).
    param($Reservation)
    if ($null -eq $Reservation) { return $null }
    $gpu = $false
    try { $gpu = [bool]$Reservation.gpuLocal } catch { $gpu = $false }
    return [ordered]@{
        id        = [string]$Reservation.id
        at        = (Format-DispatchTimestamp $Reservation.at)
        expiresAt = (Format-DispatchTimestamp $Reservation.expiresAt)
        costClass = [string]$Reservation.costClass
        threads   = [int]$Reservation.threads
        ramMB     = [int]$Reservation.ramMB
        gpuLocal  = $gpu
        childKind = [string]$Reservation.childKind
    }
}

function ConvertTo-DispatchCanonicalSample {
    param($Sample)
    if ($null -eq $Sample) { return $null }
    return [ordered]@{
        at          = (Format-DispatchTimestamp $Sample.at)
        cpuPercent  = [int]$Sample.cpuPercent
        waveThreads = [int]$Sample.waveThreads
        waveProcs   = [int]$Sample.waveProcs
    }
}

function Write-DispatchThrottleState {
    # Persist the state file (parent directory created on demand).
    # Canonical: fixed key order, LF line endings, UTF-8 no BOM.
    param([string]$Path, $State)
    if (-not $Path) { throw 'dispatch throttle state path is required' }
    $leases = @()
    foreach ($l in @($State.Leases)) { if ($l) { $leases += (ConvertTo-DispatchCanonicalLease $l) } }
    $reservations = @()
    if ($State -is [System.Collections.IDictionary]) {
        if ($State.Contains('Reservations')) { foreach ($r in @($State.Reservations)) { if ($r) { $reservations += (ConvertTo-DispatchCanonicalReservation $r) } } }
    } elseif ($null -ne $State.Reservations) {
        foreach ($r in @($State.Reservations)) { if ($r) { $reservations += (ConvertTo-DispatchCanonicalReservation $r) } }
    }
    $samples = @()
    foreach ($s in @($State.Samples)) { if ($s) { $samples += (ConvertTo-DispatchCanonicalSample $s) } }
    $lastDispatchAt = $null
    if ($null -ne $State.LastDispatchAt) { $lastDispatchAt = Format-DispatchTimestamp $State.LastDispatchAt }
    $out = [ordered]@{
        schemaVersion  = $script:DispatchThrottleSchemaVersion
        lastDispatchAt = $lastDispatchAt
        leases         = @($leases)
        reservations   = @($reservations)
        samples        = @($samples)
    }
    $json = ConvertTo-DispatchCanonicalJson -Object $out -Depth 8
    Write-DispatchCanonicalText -Path $Path -Text $json
}

# ---- T947 / #874: atomic state lock + class-scoped heavy reservations ------
# A sibling lock file (FileMode.CreateNew = atomic create-if-absent, stale lock
# broken after StaleSec) serialises read-modify-write of the state file across
# concurrent gate invocations so heavy reservations are atomic. The lock is
# always removed in a finally block.
$script:DispatchStateLockStaleSec = 30
function Enter-DispatchStateLock {
    param([string]$Path, [int]$TimeoutMs = 5000, [int]$StaleSec = 30)
    if (-not $Path) { throw 'dispatch state lock path is required' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Force -Path $dir) }
    $lockPath = "$Path.lock"
    $deadline = [DateTime]::UtcNow.AddMilliseconds([Math]::Max(1, $TimeoutMs))
    while ($true) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes(("pid={0};at={1}" -f $PID, (Format-DispatchTimestamp ([DateTimeOffset]::UtcNow))))
                $fs.Write($bytes, 0, $bytes.Length)
            } finally { $fs.Dispose() }
            return [pscustomobject]@{ Path = $lockPath; Acquired = $true }
        } catch {
            if (Test-Path -LiteralPath $lockPath) {
                try {
                    $age = ([DateTime]::UtcNow - [System.IO.File]::GetLastWriteTimeUtc($lockPath)).TotalSeconds
                    if ($age -gt $StaleSec) { Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue; continue }
                } catch { }
            }
            if ([DateTime]::UtcNow -ge $deadline) { throw "dispatch state lock timeout after ${TimeoutMs}ms: $lockPath" }
            Start-Sleep -Milliseconds 25
        }
    }
}
function Exit-DispatchStateLock {
    param($Lock)
    if ($Lock -and $Lock.Path) { Remove-Item -LiteralPath $Lock.Path -Force -ErrorAction SilentlyContinue }
}

function Release-DispatchReservation {
    # T947 / #874: atomically release a heavy reservation by id (caller or
    # agent-budget slot release). Also prunes expired reservations; TTL-based.
    param([string]$Path, [string]$Id, $Now, [int]$LockTimeoutMs = 5000)
    if (-not $Path) { throw 'dispatch state path is required' }
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $lock = Enter-DispatchStateLock -Path $Path -TimeoutMs $LockTimeoutMs
    try {
        $state = Read-DispatchThrottleState -Path $Path
        $removed = 0
        $kept = @()
        $activeThreads = 0
        foreach ($r in @($state.Reservations)) {
            if ($null -eq $r) { continue }
            $exp = ConvertTo-DispatchTime $r.expiresAt
            if ($null -ne $exp -and $exp -le $nowT) { continue }
            if (([string]$r.id) -eq $Id) { $removed++; continue }
            $kept += $r
            $activeThreads += [int]$r.threads
        }
        $state.Reservations = $kept
        Write-DispatchThrottleState -Path $Path -State $state
        return [pscustomobject]@{
            Released             = ($removed -gt 0)
            Id                   = $Id
            Removed              = $removed
            ActiveReservations   = @($kept).Count
            ActiveHeavyThreads   = [int]$activeThreads
            StateWriteError      = $null
        }
    }
    finally { Exit-DispatchStateLock $lock }
}

function Read-DispatchBaseline {
    # Read the idle-host PID snapshot (tools/dispatch-baseline.json).
    param([string]$Path)
    $b = @{ CapturedAt = $null; Pids = @(); Exists = $false; Corrupt = $false }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $b.Exists = $true
        try {
            $raw = Get-Content -LiteralPath $Path -Raw
            if ($raw -and $raw.Trim()) {
                $j = ConvertFrom-DispatchJsonFast -Raw $raw
                $b.CapturedAt = ConvertTo-DispatchTime $j.capturedAt
                $b.Pids = @(Get-DispatchSortedPids $j.baselinePids)
            }
        }
        catch {
            $b.Corrupt = $true
            $b.CapturedAt = $null
            $b.Pids = @()
        }
    }
    return [pscustomobject]$b
}

function Write-DispatchBaseline {
    # Write the idle-host PID snapshot (explicit capture or a safe refresh).
    # Canonical: sorted PIDs (numeric asc, unique), normalized timestamp, LF + UTF-8 no BOM.
    param([string]$Path, [int[]]$Pids, $Now)
    if (-not $Path) { throw 'dispatch baseline path is required' }
    $at = ConvertTo-DispatchTime $Now
    if ($null -eq $at) { $at = [DateTimeOffset]::UtcNow }
    $obj = [ordered]@{
        capturedAt   = (Format-DispatchTimestamp $at)
        baselinePids = @(Get-DispatchSortedPids $Pids)
    }
    $json = ConvertTo-DispatchCanonicalJson -Object $obj -Depth 4
    Write-DispatchCanonicalText -Path $Path -Text $json
    return $obj
}

function Get-DispatchBaselineRefresh {
    # Decide whether the baseline needs a refresh and whether it is safe now:
    # refreshing while an ACTIVE wave is running would bake the wave into "idle"
    # and permanently hide it from the gate, so it is deferred until the wave
    # drains.
    #
    # T541 / #695 item 3 breaks the circularity: an idle-but-open window set
    # (e.g. an owner's Godot editor left open overnight) is exactly what a
    # refresh must clear, but those trees ARE the counted wave. When the caller
    # reports the wave as idle-dominated ($WaveIdleDominant: every counted tree
    # below the CPU-activity floor, measured via Split-DispatchWaveActivity),
    # refreshing is safe - there is no active fan-out to bake in. $Force is the
    # owner-authorized override for the residual cases (skips the safety check).
    param(
        [string]$Path,
        [int]$WaveProcs = 0,
        [int]$MaxAgeMin = 1440,
        $Now,
        [bool]$WaveIdleDominant = $false,
        [switch]$Force
    )
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $b = Read-DispatchBaseline -Path $Path
    $ageMin = $null
    $needed = $true
    $reason = 'missing'
    if ($b.Exists -and -not $b.Corrupt -and $null -ne $b.CapturedAt) {
        $ageMin = [int][Math]::Floor(($nowT - $b.CapturedAt).TotalMinutes)
        if ($ageMin -le $MaxAgeMin) { $needed = $false; $reason = 'fresh' }
        else { $reason = "stale (${ageMin}m > ${MaxAgeMin}m)" }
    }
    elseif ($b.Corrupt) { $reason = 'corrupt' }
    $safe = ($WaveProcs -le 0) -or $WaveIdleDominant -or $Force.IsPresent
    if ($needed -and -not $safe) { $reason = "$reason; wave active ($WaveProcs process trees) - refresh deferred" }
    elseif ($needed -and $WaveIdleDominant -and $WaveProcs -gt 0) {
        $reason = "$reason; wave idle-dominated ($WaveProcs idle trees, 0 active) - refresh allowed (#695)"
    }
    elseif ($needed -and $Force.IsPresent -and $WaveProcs -gt 0) {
        $reason = "$reason; forced refresh (owner-authorized, #695)"
    }
    return [pscustomobject]@{
        Needed        = $needed
        Safe          = $safe
        ShouldRefresh = ($needed -and $safe)
        AgeMinutes    = $ageMin
        Reason        = $reason
        IdleDominant  = [bool]$WaveIdleDominant
        Forced         = [bool]$Force.IsPresent
    }
}

function Get-DispatchMemoryPressure {
    # Memory-pressure evaluation (T447 / #541). Pure function: every input is an
    # injectable sample and -1 means "not measured", so callers/snapshots without
    # memory data keep the previous behaviour exactly (no memory verdict).
    #
    # Thrash signature = low free physical memory AND (high page-in rate OR a
    # large Memory Compression working set). Paging alone with ample free memory
    # is normal file I/O; low free memory alone can be a healthy cache. Together
    # they indicate real paging pressure, which is why the gate holds regardless
    # of the CPU verdict.
    param(
        [int]$PagesInputPerSec = -1,
        [int]$AvailableMB = -1,
        [int]$TotalMB = -1,
        [int]$MemoryCompressionMB = -1,
        [int]$ThrashPageInPerSec = 500,
        [int]$ThrashFreePercent = 20,
        [int]$ThrashFreeMB = 4096,
        [int]$ThrashCompressionMB = 1024
    )
    $freePercent = -1
    $lowFree = $false
    if ($AvailableMB -ge 0) {
        if ($TotalMB -gt 0) {
            $freePercent = [int][Math]::Round((100.0 * $AvailableMB) / $TotalMB)
            $lowFree = ($AvailableMB -lt (($TotalMB * $ThrashFreePercent) / 100.0))
        }
        else {
            $lowFree = ($AvailableMB -lt $ThrashFreeMB)
        }
    }
    $highPageIn = ($PagesInputPerSec -ge 0 -and $PagesInputPerSec -ge $ThrashPageInPerSec)
    $highCompression = ($MemoryCompressionMB -ge 0 -and $MemoryCompressionMB -ge $ThrashCompressionMB)
    $thrash = ($lowFree -and ($highPageIn -or $highCompression))
    $reason = ''
    if ($thrash) {
        $parts = @()
        if ($AvailableMB -ge 0) {
            $parts += "available ${AvailableMB}MB"
            if ($freePercent -ge 0) { $parts += "${freePercent}% of ${TotalMB}MB free" }
        }
        if ($highPageIn) { $parts += "page-ins ${PagesInputPerSec}/s >= ${ThrashPageInPerSec}/s" }
        if ($highCompression) { $parts += "memory compression ${MemoryCompressionMB}MB >= ${ThrashCompressionMB}MB" }
        $reason = 'memory pressure thrash: ' + ($parts -join ', ')
    }
    return [pscustomobject]@{
        PagesInputPerSec    = $PagesInputPerSec
        AvailableMB         = $AvailableMB
        TotalMB             = $TotalMB
        FreePercent         = $freePercent
        MemoryCompressionMB = $MemoryCompressionMB
        LowFree             = $lowFree
        HighPageIn          = $highPageIn
        HighCompression     = $highCompression
        Thrash              = $thrash
        Reason              = $reason
    }
}

function Get-DispatchSustainedLoad {
    # Sustained-load evaluation (T447 / #541). Pure function over the persisted
    # sample history plus the current reading:
    #   * sustained hold - the current CPU reading and the N-1 most recent
    #     in-window samples are all at/above the sustained threshold (default
    #     MaxLoadPercent - 10, i.e. 65%), so a host parked just under the hard
    #     75% cutoff keeps holding instead of alternating GO/edge samples;
    #   * ratio hold - wave threads per logical CPU at/above the saturation
    #     threshold (102/28 = 3.64 in the 2026-12-23 evidence; 2x stays the
    #     existing "moderate" stagger, not a hold).
    # The current reading must itself be high: stale history after load drops
    # must not hold. 0 disables either term.
    param(
        $Samples,
        $Now,
        [int]$CpuPercent = 0,
        [int]$WaveThreads = 0,
        [int]$LogicalCpus = 1,
        [int]$MaxLoadPercent = 75,
        [int]$SustainedSamples = 3,
        [int]$SustainedCpuPercent = -1,
        [int]$WindowSec = 120,
        [double]$MaxThreadsPerCpu = 3.5
    )
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    if ($LogicalCpus -lt 1) { $LogicalCpus = 1 }
    $threshold = $SustainedCpuPercent
    if ($threshold -lt 0) { $threshold = [Math]::Max(0, $MaxLoadPercent - 10) }
    $history = @()
    $windowStart = $nowT.AddSeconds(-1 * $WindowSec)
    foreach ($s in @($Samples)) {
        if ($null -eq $s) { continue }
        $at = ConvertTo-DispatchTime $s.at
        if ($null -eq $at -or $at -gt $nowT -or $at -lt $windowStart) { continue }
        $history += [pscustomobject]@{ At = $at; Cpu = [int]$s.cpuPercent }
    }
    $sorted = @($history | Sort-Object -Property At)
    $consecutive = 0
    if ($CpuPercent -ge $threshold) {
        $consecutive = 1
        for ($i = $sorted.Count - 1; $i -ge 0; $i--) {
            if ($sorted[$i].Cpu -ge $threshold) { $consecutive++ } else { break }
        }
    }
    $sustainedHold = ($SustainedSamples -gt 0 -and $consecutive -ge $SustainedSamples)
    $ratioRaw = $WaveThreads / [double]$LogicalCpus
    $ratioHold = ($MaxThreadsPerCpu -gt 0 -and $ratioRaw -ge $MaxThreadsPerCpu)
    return [pscustomobject]@{
        SustainedCpuPercent = $threshold
        ConsecutiveHigh     = $consecutive
        SustainedHold       = $sustainedHold
        ThreadsPerCpu       = [Math]::Round($ratioRaw, 2)
        RatioHold           = $ratioHold
    }
}

function Invoke-DispatchThrottleDecision {
    # Core decision: combine host load, wave size, burst ramp-up, the heavy-child
    # profile and the persisted wave cooldown into one advisory verdict.
    #
    # When StatePath is given and -NoRecord is not set, the call records the load
    # sample (always) and a dispatch lease (GO only) in that file - the only file
    # this helper ever writes.
    [CmdletBinding()]
    param(
        [int]$CpuPercent = 0,
        [int]$WaveProcs = 0,
        [int]$WaveThreads = 0,
        [int]$LogicalCpus = 1,
        [string[]]$ChildKind = @(),
        [int]$MaxLoadPercent = 75,
        [int]$MaxWaveProcs = 6,
        [int]$StaggerSec = 8,
        [int]$HoldDelaySec = 30,
        [int]$RampWindowSec = 30,
        [int]$RampCpuDelta = 15,
        [int]$RampThreadsDelta = 20,
        # ---- memory pressure (T447 / #541): -1 = not measured ----
        [int]$PagesInputPerSec = -1,
        [int]$AvailableMB = -1,
        [int]$TotalMB = -1,
        [int]$MemoryCompressionMB = -1,
        [int]$ThrashPageInPerSec = 500,
        [int]$ThrashFreePercent = 20,
        [int]$ThrashFreeMB = 4096,
        [int]$ThrashCompressionMB = 1024,
        [int]$ThrashHoldDelaySec = 30,
        # ---- sustained load (T447 / #541) ----
        [int]$SustainedSamples = 3,
        [int]$SustainedCpuPercent = -1,
        [int]$SustainedWindowSec = 120,
        [double]$MaxThreadsPerCpu = 3.5,
        [int]$SustainedHoldDelaySec = 20,
        [int]$RatioHoldDelaySec = 20,
        [string]$StatePath,
        $Now,
        [switch]$NoRecord,
        [switch]$Lightweight,
        [switch]$DispatchExempt,
        # ---- T947 / #874: class-aware admission ----
        # Optional classifier output from Get-DispatchTaskWeight. Absent/unknown
        # => 'standard' legacy path (fail closed, never light).
        $TaskWeight = $null,
        [string]$ReservationId = '',
        [int]$ReservationTtlSec = 300,
        [int]$HeavyReserveRamMB = 2048,
        [double]$HeavyThreadFactor = 2.0,
        [double]$HeavyThreadHardFactor = 3.5,
        [int]$LightExtremeCpuPercent = 95,
        [int]$LightSafetyFreeMB = 1024,
        [double]$LightSafetyFreePercent = 5,
        [int]$LightStaggerSec = 1,
        [int]$LockTimeoutMs = 5000
    )
    # D-238 / T394: deterministic, task-agnostic always-GO exception, scoped
    # to deterministic-test dispatches (2026-12-27 owner decision, T949/#876).
    # Depends ONLY on -DispatchExempt / tools/dispatch-exempt.json policy;
    # never inspects task id, ticket, brief, priority, queue, agent role,
    # child kind, cost class, or file claims. No state/lease writes, no kills.
    $policyPath = Join-Path $PSScriptRoot 'dispatch-exempt.json'
    $policyExempt = $false
    if (Test-Path -LiteralPath $policyPath) {
        try {
            $pj = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
            $policyExempt = ($null -ne $pj -and $pj.dispatch_exempt -eq $true)
        } catch { $policyExempt = $false }
    }
    if ($DispatchExempt -or $policyExempt) {
        return [pscustomobject]@{
            At                  = Format-DispatchTimestamp $nowT
            Verdict             = 'GO'
            RecommendedDelaySec = 0
            Reason              = 'dispatch-exempt: D-238 deterministic-test exemption (task-agnostic; cap from board maxParallel via agent-budget; 2026-12-27 policy; host load ignored)'
            CpuPercent          = $CpuPercent
            WaveThreads         = $WaveThreads
            WaveProcs           = $WaveProcs
            LogicalCpus         = $LogicalCpus
            RampUp              = $false
            CooldownRemainingSec = 0
            PagesInputPerSec    = $PagesInputPerSec
            AvailableMB         = $AvailableMB
            TotalMB             = $TotalMB
            FreeMemoryPercent   = -1
            MemoryCompressionMB = $MemoryCompressionMB
            MemoryThrash        = $false
            ThreadsPerCpu       = 0
            ConsecutiveHighSamples = 0
            SustainedHold       = $false
            RatioHold           = $false
            StateWriteError     = $null
        }
    }
    if ($LogicalCpus -lt 1) { $LogicalCpus = 1 }
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    # T947 / #874: classify by task weight; absent/unknown fails closed to
    # 'standard' (legacy host-load policy, never light).
    $loadClass = 'standard'
    $weightThreads = 0
    $weightRamMB = 0
    $weightGpuLocal = $false
    $weightSource = ''
    if ($null -ne $TaskWeight) {
        $wc = ([string](Get-DispatchWeightField $TaskWeight @('class', 'costClass'))).Trim().ToLowerInvariant()
        if ($wc -eq 'light') { $loadClass = 'light' } elseif ($wc -eq 'heavy') { $loadClass = 'heavy' }
        $tv = 0
        $v = Get-DispatchWeightField $TaskWeight @('predictedCpuThreads', 'predicted_cpu_threads', 'threads')
        if ($null -ne $v -and [int]::TryParse([string]$v, [ref]$tv)) { $weightThreads = $tv }
        $rv = 0
        $v = Get-DispatchWeightField $TaskWeight @('predictedRamMB', 'predicted_ram_mb', 'ramMB')
        if ($null -ne $v -and [int]::TryParse([string]$v, [ref]$rv)) { $weightRamMB = $rv }
        $weightGpuLocal = Test-DispatchWeightTruthy (Get-DispatchWeightField $TaskWeight @('gpuLocal', 'gpu_local'))
        $v = Get-DispatchWeightField $TaskWeight @('source')
        if ($null -ne $v) { $weightSource = [string]$v }
    }
    $lock = $null
    $lockError = $null
    if ($StatePath -and -not $NoRecord) {
        try { $lock = Enter-DispatchStateLock -Path $StatePath -TimeoutMs $LockTimeoutMs }
        catch { $lockError = $_.Exception.Message }
    }
    if ($null -ne $lockError) {
        # fail closed: without the atomic state lock no reservation can be made.
        return [pscustomobject]@{
            At = (Format-DispatchTimestamp $nowT); Verdict = 'HOLD'; RecommendedDelaySec = 30; Reason = "gate state lock unavailable: $lockError"
            CpuPercent = $CpuPercent; WaveThreads = $WaveThreads; WaveProcs = $WaveProcs; LogicalCpus = $LogicalCpus; RampUp = $false; CooldownRemainingSec = 0
            PagesInputPerSec = $PagesInputPerSec; AvailableMB = $AvailableMB; TotalMB = $TotalMB; FreeMemoryPercent = -1; MemoryCompressionMB = $MemoryCompressionMB
            MemoryThrash = $false; ThreadsPerCpu = 0; ConsecutiveHighSamples = 0; SustainedHold = $false; RatioHold = $false; StateWriteError = $null
            RampDeltaThreads = 0; RampDeltaCpu = 0
            ChildKinds = @(); ChildThreads = 0; CostClass = 'standard'; TaskClass = $loadClass; PredictedCpuThreads = 0; PredictedRamMB = 0; GpuLocal = $false
            TaskWeightSource = ''; ReservationId = ''; ReservationExpiresAt = $null; ActiveHeavyReservations = 0; ActiveHeavyThreads = 0
            HeavyThreadHeadroomCap = [double]($LogicalCpus * $HeavyThreadFactor); HeavyThreadHardCap = [double]($LogicalCpus * $HeavyThreadHardFactor)
            StatePath = $StatePath; StateCorrupt = $false
        }
    }
    try {
    $profile = Get-DispatchChildCostProfile -ChildKind $ChildKind
    $state = Read-DispatchThrottleState -Path $StatePath

    # Wave cooldown is class-scoped (T947): light ignores every lease; heavy
    # honours only heavy leases (a godot/harness lease never blocks light, and
    # standard keeps the legacy all-lease behaviour).
    $cooldownRemaining = 0
    foreach ($lease in @($state.Leases)) {
        $expires = ConvertTo-DispatchTime $lease.expiresAt
        if ($null -eq $expires) { continue }
        if ($loadClass -eq 'light') { continue }
        if ($loadClass -eq 'heavy') {
            $leaseClass = ([string]$lease.costClass).Trim().ToLowerInvariant()
            if ($leaseClass -ne 'heavy') { continue }
        }
        $remaining = [int][Math]::Ceiling(($expires - $nowT).TotalSeconds)
        if ($remaining -gt $cooldownRemaining) { $cooldownRemaining = $remaining }
    }

    # Burst ramp-up: latest sample inside the window vs the current reading.
    $prev = $null
    $windowStart = $nowT.AddSeconds(-1 * $RampWindowSec)
    foreach ($s in @($state.Samples)) {
        $at = ConvertTo-DispatchTime $s.at
        if ($null -eq $at) { continue }
        if ($at -lt $windowStart -or $at -gt $nowT) { continue }
        if ($null -eq $prev -or $at -ge $prev.At) {
            $prev = [pscustomobject]@{ At = $at; Cpu = [int]$s.cpuPercent; Threads = [int]$s.waveThreads }
        }
    }
    $deltaThreads = 0
    $deltaCpu = 0
    $rampUp = $false
    if ($null -ne $prev) {
        $deltaThreads = $WaveThreads - $prev.Threads
        $deltaCpu = $CpuPercent - $prev.Cpu
        if ($WaveProcs -gt 0 -and ($deltaThreads -ge $RampThreadsDelta -or $deltaCpu -ge $RampCpuDelta)) { $rampUp = $true }
    }

    # Memory pressure and sustained load (T447 / #541): pure evaluations over
    # injectable inputs; both are inert when their inputs are not measured.
    $memory = Get-DispatchMemoryPressure -PagesInputPerSec $PagesInputPerSec -AvailableMB $AvailableMB -TotalMB $TotalMB `
        -MemoryCompressionMB $MemoryCompressionMB -ThrashPageInPerSec $ThrashPageInPerSec -ThrashFreePercent $ThrashFreePercent `
        -ThrashFreeMB $ThrashFreeMB -ThrashCompressionMB $ThrashCompressionMB
    $sustained = Get-DispatchSustainedLoad -Samples $state.Samples -Now $nowT -CpuPercent $CpuPercent -WaveThreads $WaveThreads `
        -LogicalCpus $LogicalCpus -MaxLoadPercent $MaxLoadPercent -SustainedSamples $SustainedSamples `
        -SustainedCpuPercent $SustainedCpuPercent -WindowSec $SustainedWindowSec -MaxThreadsPerCpu $MaxThreadsPerCpu

    # Active heavy reservations (T947): TTL-pruned, summed for admission.
    $activeReservations = @()
    $activeResvThreads = 0
    foreach ($r in @($state.Reservations)) {
        if ($null -eq $r) { continue }
        $exp = ConvertTo-DispatchTime $r.expiresAt
        if ($null -eq $exp -or $exp -le $nowT) { continue }
        $activeReservations += $r
        $activeResvThreads += [int]$r.threads
    }
    $activeResvCount = @($activeReservations).Count
    $heavySoftCap = [double]($LogicalCpus * $HeavyThreadFactor)
    $heavyHardCap = [double]($LogicalCpus * $HeavyThreadHardFactor)
    $newThreads = 0
    $newRam = 0
    $projectedThreads = 0
    $effectiveHeavyTrees = $activeResvCount
    $recordedReservationId = ''
    $recordedReservationExpiresAt = $null

    $baseDelay = [Math]::Max(2, [int]($StaggerSec / 2))
    $moderate = ($CpuPercent -ge ($MaxLoadPercent - 20)) -or ($WaveThreads -ge ($LogicalCpus * 2))
    if ($moderate) { $baseDelay = $StaggerSec }
    $scaledBase = [int][Math]::Ceiling($baseDelay * $profile.StaggerMultiplier)

    $verdict = 'GO'
    $delay = [Math]::Max($cooldownRemaining, $scaledBase)
    $reason = ''
    if ($loadClass -eq 'light') {
        # T947 light: ignore CPU/wave-procs/ramp/ratio/sustained/cooldown HOLDs;
        # emergency backstop only (memory thrash, extreme CPU, free-RAM floor).
        $safetyHit = $false
        $safetyReason = ''
        if ($AvailableMB -ge 0) {
            if ($AvailableMB -lt $LightSafetyFreeMB) {
                $safetyHit = $true
                $safetyReason = "available ${AvailableMB}MB < safety floor ${LightSafetyFreeMB}MB"
            }
            if ($TotalMB -gt 0) {
                $freePct = [Math]::Round((100.0 * $AvailableMB) / $TotalMB, 1)
                if ($freePct -lt $LightSafetyFreePercent) {
                    $safetyHit = $true
                    if (-not $safetyReason) { $safetyReason = "available ${AvailableMB}MB ($freePct% of ${TotalMB}MB) < safety floor ${LightSafetyFreePercent}%" }
                }
            }
        }
        $lightStagger = [Math]::Max(0, $LightStaggerSec)
        if ($memory.Thrash) {
            $verdict = 'HOLD'
            $delay = $ThrashHoldDelaySec
            $reason = "light-class emergency backstop: $($memory.Reason)"
        }
        elseif ($CpuPercent -ge $LightExtremeCpuPercent) {
            $verdict = 'HOLD'
            $delay = 30
            $reason = "light-class emergency backstop: extreme CPU saturation $CpuPercent% >= ${LightExtremeCpuPercent}%"
        }
        elseif ($safetyHit) {
            $verdict = 'HOLD'
            $delay = 30
            $reason = "light-class emergency backstop: free memory below safety floor ($safetyReason)"
        }
        else {
            $delay = $lightStagger
            $reason = "light/remote free in parallel (2026-12-27 policy): light class: CPU/wave-procs/cooldown/ratio HOLDs ignored (host $CpuPercent%, $WaveProcs wave trees); emergency backstop armed (CPU >= ${LightExtremeCpuPercent}%, thrash, free RAM floor); bounded only by agent-budget caps -> stagger ${lightStagger}s"
        }
    }
    elseif ($loadClass -eq 'heavy') {
        # T947 heavy: headroom admission from atomic reservations + existing
        # host-saturation checks; GPU-local residency BLOCK stays in the gate.
        $newThreads = $weightThreads
        if ($newThreads -lt 1) { $newThreads = [Math]::Max(1, [int]$profile.Threads) }
        if ($weightRamMB -gt 0) { $newRam = $weightRamMB }
        $projectedThreads = $activeResvThreads + $newThreads
        $effectiveHeavyTrees = [Math]::Max($activeResvCount, $WaveProcs)
        if ($memory.Thrash) {
            $verdict = 'HOLD'
            $delay = [Math]::Max($ThrashHoldDelaySec, $cooldownRemaining)
            $reason = "$($memory.Reason) (held regardless of CPU verdict $CpuPercent%)"
        }
        elseif ($CpuPercent -ge $MaxLoadPercent) {
            $verdict = 'HOLD'
            $delay = 30
            $reason = "CPU load $CpuPercent% >= threshold $MaxLoadPercent% (wave saturation risk)"
        }
        elseif ($rampUp) {
            $verdict = 'HOLD'
            $delay = [Math]::Max(15, $cooldownRemaining)
            $reason = "burst ramp-up: +$deltaThreads wave threads / +$deltaCpu% CPU within ${RampWindowSec}s (thresholds $RampThreadsDelta threads / $RampCpuDelta%)"
        }
        elseif ($effectiveHeavyTrees -ge $MaxWaveProcs) {
            $verdict = 'HOLD'
            $delay = 20
            $reason = "heavy admission: $effectiveHeavyTrees active heavy trees (reservations $activeResvCount, live wave $WaveProcs) >= MaxWaveProcs $MaxWaveProcs"
        }
        elseif ($projectedThreads -gt $heavyHardCap) {
            $verdict = 'HOLD'
            $delay = 30
            $reason = "heavy admission: reserved+predicted threads $projectedThreads > hard cap $heavyHardCap (${HeavyThreadHardFactor}x $LogicalCpus CPUs; active $activeResvThreads + new $newThreads)"
        }
        elseif ($projectedThreads -gt $heavySoftCap) {
            $verdict = 'HOLD'
            $delay = 20
            $reason = "heavy admission: reserved+predicted threads $projectedThreads > headroom $heavySoftCap (${HeavyThreadFactor}x $LogicalCpus CPUs; active $activeResvThreads + new $newThreads)"
        }
        elseif ($AvailableMB -ge 0 -and (($newRam + $HeavyReserveRamMB) -gt $AvailableMB)) {
            $verdict = 'HOLD'
            $delay = 20
            $reason = "heavy admission: free RAM ${AvailableMB}MB < predicted ${newRam}MB + reserve ${HeavyReserveRamMB}MB"
        }
        elseif ($cooldownRemaining -gt $HoldDelaySec) {
            $verdict = 'HOLD'
            $delay = $cooldownRemaining
            $reason = "heavy-child cooldown ${cooldownRemaining}s remaining (> ${HoldDelaySec}s hold threshold; last child $($profile.CostClass)-class lease)"
        }
        elseif ($sustained.SustainedHold) {
            $verdict = 'HOLD'
            $delay = [Math]::Max($SustainedHoldDelaySec, $cooldownRemaining)
            $reason = "sustained load: $($sustained.ConsecutiveHigh) consecutive samples >= $($sustained.SustainedCpuPercent)% CPU (need $SustainedSamples); saturated-but-steady host"
        }
        elseif ($sustained.RatioHold) {
            $verdict = 'HOLD'
            $delay = [Math]::Max($RatioHoldDelaySec, $cooldownRemaining)
            $reason = "wave thread saturation: $WaveThreads threads / $LogicalCpus logical CPUs = $($sustained.ThreadsPerCpu) threads/CPU >= $MaxThreadsPerCpu"
        }
        elseif ($moderate) {
            $reason = "heavy admission ok ($activeResvThreads+$newThreads=$projectedThreads <= ${heavySoftCap} threads, $effectiveHeavyTrees heavy trees); moderate load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs) -> stagger ${scaledBase}s"
        }
        else {
            $reason = "local-heavy queued by headroom (2026-12-27 policy): heavy admission ok ($activeResvThreads+$newThreads=$projectedThreads <= ${heavySoftCap} threads, $effectiveHeavyTrees heavy trees); low load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs) -> minimum stagger ${scaledBase}s"
        }
        if ($verdict -eq 'GO' -and $cooldownRemaining -gt 0) {
            $reason = "cooldown ${cooldownRemaining}s from a recent dispatch; $reason"
        }
    }
    else {
    if ($memory.Thrash) {
        $verdict = 'HOLD'
        $delay = [Math]::Max($ThrashHoldDelaySec, $cooldownRemaining)
        $reason = "$($memory.Reason) (held regardless of CPU verdict $CpuPercent%)"
    }
    elseif ($CpuPercent -ge $MaxLoadPercent) {
        $verdict = 'HOLD'
        $delay = 30
        $reason = "CPU load $CpuPercent% >= threshold $MaxLoadPercent% (wave saturation risk)"
    }
    elseif ($rampUp) {
        $verdict = 'HOLD'
        $delay = [Math]::Max(15, $cooldownRemaining)
        $reason = "burst ramp-up: +$deltaThreads wave threads / +$deltaCpu% CPU within ${RampWindowSec}s (thresholds $RampThreadsDelta threads / $RampCpuDelta%)"
    }
    elseif ($WaveProcs -ge $MaxWaveProcs) {
        $verdict = 'HOLD'
        $delay = 20
        $reason = "$WaveProcs new heavy process trees >= threshold $MaxWaveProcs (thread fan-out risk)"
    }
    elseif ($cooldownRemaining -gt $HoldDelaySec) {
        $verdict = 'HOLD'
        $delay = $cooldownRemaining
        $reason = "heavy-child cooldown ${cooldownRemaining}s remaining (> ${HoldDelaySec}s hold threshold; last child $($profile.CostClass)-class lease)"
    }
    elseif ($sustained.SustainedHold) {
        $verdict = 'HOLD'
        $delay = [Math]::Max($SustainedHoldDelaySec, $cooldownRemaining)
        $reason = "sustained load: $($sustained.ConsecutiveHigh) consecutive samples >= $($sustained.SustainedCpuPercent)% CPU (need $SustainedSamples); saturated-but-steady host"
    }
    elseif ($sustained.RatioHold) {
        $verdict = 'HOLD'
        $delay = [Math]::Max($RatioHoldDelaySec, $cooldownRemaining)
        $reason = "wave thread saturation: $WaveThreads threads / $LogicalCpus logical CPUs = $($sustained.ThreadsPerCpu) threads/CPU >= $MaxThreadsPerCpu"
    }
    elseif ($moderate) {
        $reason = "moderate load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs); child $($profile.CostClass) -> stagger ${scaledBase}s"
    }
    else {
        $reason = "low load ($CpuPercent%, $WaveThreads wave threads / $LogicalCpus logical CPUs); child $($profile.CostClass) -> minimum stagger ${scaledBase}s"
    }
    if ($verdict -eq 'GO' -and $cooldownRemaining -gt 0) {
        $reason = "cooldown ${cooldownRemaining}s from a recent dispatch; $reason"
    }

    # Lightweight read-only verifier exemption (D-234; qualified 2026-12-27:
    # light/remote free in parallel): when -Lightweight is set and
    # the only blockers are wave-proc count or cooldown (NOT CPU saturation, ramp-up,
    # memory thrash or sustained/ratio saturation), allow GO with minimal delay and
    # record NO heavy-child lease.
    if ($Lightweight -and $profile.CostClass -eq 'light' -and $profile.Threads -lt 8 -and $verdict -eq 'HOLD' -and $CpuPercent -lt $MaxLoadPercent -and -not $rampUp -and -not $memory.Thrash -and -not $sustained.SustainedHold -and -not $sustained.RatioHold) {
        $verdict = 'GO'
        $delay = 1
        $reason = "lightweight verifier exemption: $reason (no heavy child lease recorded)"
    }
    }
    # Record the sample (always) and a lease (GO only); prune expired entries.
    $stateWriteError = $null
    if (-not $NoRecord -and $StatePath) {
        try {
            $samples = @($state.Samples)
            $samples += [ordered]@{
                at          = (Format-DispatchTimestamp $nowT)
                cpuPercent  = $CpuPercent
                waveThreads = $WaveThreads
                waveProcs   = $WaveProcs
            }
            $keepSamples = @()
            foreach ($s in $samples) {
                $at = ConvertTo-DispatchTime $s.at
                if ($null -ne $at -and $at -ge $nowT.AddSeconds(-1 * $script:DispatchSampleWindowSec) -and $at -le $nowT) {
                    $keepSamples += $s
                }
            }
            if ($keepSamples.Count -gt $script:DispatchMaxSamples) {
                $keepSamples = @($keepSamples | Select-Object -Last $script:DispatchMaxSamples)
            }
            $state.Samples = $keepSamples

            $leases = @()
            foreach ($l in @($state.Leases)) {
                $exp = ConvertTo-DispatchTime $l.expiresAt
                if ($null -ne $exp -and $exp -gt $nowT) { $leases += $l }
            }
            if ($verdict -eq 'GO' -and -not $Lightweight -and $loadClass -ne 'light') {
                $leaseSec = [Math]::Max([int]$profile.CooldownSec, [int][Math]::Ceiling($StaggerSec * $profile.StaggerMultiplier))
                $leases += [ordered]@{
                    at        = (Format-DispatchTimestamp $nowT)
                    expiresAt = (Format-DispatchTimestamp $nowT.AddSeconds($leaseSec))
                    childKind = (@($profile.Kinds) -join '+')
                    costClass = $(if ($loadClass -eq 'heavy') { 'heavy' } else { $profile.CostClass })
                    threads   = [Math]::Max([int]$profile.Threads, $(if ($loadClass -eq 'heavy' -and $newThreads -gt 0) { $newThreads } else { 0 }))
                }
                $state.LastDispatchAt = Format-DispatchTimestamp $nowT
            }
            $state.Leases = $leases
            # T947: heavy GO reserves predicted threads/RAM atomically (lock
            # held); light/standard never reserve and prune expired entries.
            $reservations = @($activeReservations)
            if ($loadClass -eq 'heavy' -and $verdict -eq 'GO') {
                $resId = $ReservationId
                if (-not $resId) { $resId = "hr-{0}-{1}" -f $nowT.UtcDateTime.ToString('yyyyMMddHHmmss'), ($activeResvCount + 1) }
                $ttl = [Math]::Max(1, $ReservationTtlSec)
                $expTs = Format-DispatchTimestamp $nowT.AddSeconds($ttl)
                $reservations += [ordered]@{
                    id        = $resId
                    at        = (Format-DispatchTimestamp $nowT)
                    expiresAt = $expTs
                    costClass = 'heavy'
                    threads   = $newThreads
                    ramMB     = $newRam
                    gpuLocal  = [bool]$weightGpuLocal
                    childKind = (@($profile.Kinds) -join '+')
                }
                $recordedReservationId = $resId
                $recordedReservationExpiresAt = $expTs
            }
            $state.Reservations = @($reservations)
            Write-DispatchThrottleState -Path $StatePath -State $state
        }
        catch { $stateWriteError = $_.Exception.Message }
    }
    }
    finally { Exit-DispatchStateLock $lock }

    return [pscustomobject]@{
        At                  = Format-DispatchTimestamp $nowT
        Verdict             = $verdict
        CpuPercent          = $CpuPercent
        LogicalCpus         = $LogicalCpus
        WaveProcs           = $WaveProcs
        WaveThreads         = $WaveThreads
        ChildKinds          = @($profile.Kinds)
        ChildThreads        = $profile.Threads
        CostClass           = $profile.CostClass
        RecommendedDelaySec = [int]$delay
        CooldownRemainingSec = [int]$cooldownRemaining
        RampUp              = $rampUp
        RampDeltaThreads    = [int]$deltaThreads
        RampDeltaCpu        = [int]$deltaCpu
        PagesInputPerSec    = [int]$memory.PagesInputPerSec
        AvailableMB         = [int]$memory.AvailableMB
        TotalMB             = [int]$memory.TotalMB
        FreeMemoryPercent   = [int]$memory.FreePercent
        MemoryCompressionMB = [int]$memory.MemoryCompressionMB
        MemoryThrash        = [bool]$memory.Thrash
        ThreadsPerCpu       = [double]$sustained.ThreadsPerCpu
        ConsecutiveHighSamples = [int]$sustained.ConsecutiveHigh
        SustainedHold       = [bool]$sustained.SustainedHold
        RatioHold           = [bool]$sustained.RatioHold
        TaskClass           = $loadClass
        PredictedCpuThreads = [int]$weightThreads
        PredictedRamMB      = [int]$weightRamMB
        GpuLocal            = [bool]$weightGpuLocal
        TaskWeightSource    = [string]$weightSource
        ReservationId       = [string]$recordedReservationId
        ReservationExpiresAt = $recordedReservationExpiresAt
        ActiveHeavyReservations = [int]$activeResvCount
        ActiveHeavyThreads  = [int]$activeResvThreads
        HeavyThreadHeadroomCap = [double]$heavySoftCap
        HeavyThreadHardCap  = [double]$heavyHardCap
        StatePath           = $StatePath
        StateCorrupt        = [bool]$state.Corrupt
        StateWriteError     = $stateWriteError
        Reason              = $reason
    }
}
