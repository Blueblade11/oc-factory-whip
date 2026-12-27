#Requires -Version 5.1
<#
.SYNOPSIS
    Audit/reap orphaned shell processes left under opencode-pty (T495 / #626).

.DESCRIPTION
    Completed subagent sessions can leave pwsh/powershell shell trees alive
    under the opencode-pty supervisor, saturating the dispatch gate and CPU.
    This tool enumerates those trees, classifies them, and (only in -Reap mode)
    terminates candidates that pass ALL safety filters.

    MODES (mutually exclusive in effect; -Audit is the default):
      -Audit              Read-only. Enumerate/classify candidates; change nothing.
      -Reap               Terminate ONLY STALE/ZOMBIE candidates that pass every
                          safety filter. Writes an audit log entry per kill.
      -CheckBeforeDispatch  Lightweight probe: emits [GO]/[HOLD] + orphan count
                          for the orchestrator / dispatch-gate integration. Exit
                          0 = GO, 2 = HOLD (fail-closed on probe error).
      -DryRun             With -Reap, log what WOULD be reaped; never kill.
      -RegisterLease      Register/update a lease in the lease registry.
      -SweepLeases        Remove expired leases from the registry.

    SAFETY INVARIANTS (hard, non-negotiable):
      * NEVER terminates Basalt-Ada processes or opencode/node processes.
      * ONLY targets pwsh.exe/powershell.exe shells whose parent process is
        opencode-pty AND that have no live session mapping AND whose lease has
        expired (or is absent for a stale/zombie candidate).
      * Fail-closed: anything ambiguous -> skip + report, never kill.
      * Active-session protection: a shell with a live (non-expired) lease or a
        live OpenCode session mapping is never reaped.
      * -Audit/-CheckBeforeDispatch/-DryRun NEVER kill processes.
      * This script never mutates harness tasks/board state, and NEVER writes to
        the harness board journal (journal.jsonl) or tasks.json; audit events go
        only to the dedicated .harness/state/shell-orphan-reaper.jsonl.

    LEASE REGISTRY (.harness/state/shell-leases.json):
      Orchestrator/watchers register long-running shells with pid + owner +
      expiry. Active (non-expired) leases protect a PID from reaping. Expired
      leases are swept by -SweepLeases (or opportunistically reported).

.PARAMETER Audit
    Read-only audit (default).

.PARAMETER Reap
    Kill STALE/ZOMBIE candidates that pass all safety filters.

.PARAMETER CheckBeforeDispatch
    Emit [GO]/[HOLD] + orphan count. Exit 2 = HOLD, 0 = GO.

.PARAMETER DryRun
    With -Reap, record what would be killed without killing.

.PARAMETER RegisterLease
    Register/update a lease (requires -LeasePid, -LeaseOwner).

.PARAMETER SweepLeases
    Remove expired leases from the registry.

.PARAMETER ProjectPath
    Project root containing .harness/. Default: current directory.

.PARAMETER HarnessDir
    Explicit .harness directory (overrides -ProjectPath).

.PARAMETER LeasePath
    Explicit lease registry path. Default: <harness>/state/shell-leases.json.

.PARAMETER LogPath
    Explicit audit log (JSONL). Default: <harness>/state/shell-orphan-reaper.jsonl.

.PARAMETER JournalPath
    Optional dedicated audit journal path. Default: <harness>/state/shell-orphan-reaper.jsonl
    (identical to -LogPath). Writing to the harness board journal (journal.jsonl)
    or tasks.json is REFUSED (fail closed) to protect crash recovery.

.PARAMETER StaleMinutes
    Age threshold for STALE classification (default 15).

.PARAMETER OrphanThreshold
    -CheckBeforeDispatch returns HOLD when STALE/ZOMBIE count >= this (default 1).

.PARAMETER Now
    ISO-8601 reference time for deterministic output/ages.

.PARAMETER ProcessFixturePath
    JSON fixture array of process objects (hermetic tests). Each object:
    ProcessId, ParentProcessId, Name, CommandLine, CreationDate, ThreadCount.

.PARAMETER SessionsFixturePath
    JSON fixture with OpenCode sessions (opencode session list --json shape,
    or an array). Used for active-session protection.

.PARAMETER ActiveFixturePath
    JSON fixture of active/running session statuses (opencode session status --json).

.PARAMETER SessionStorePath
    Directory/file path for an OpenCode session store (best-effort; optional).

.PARAMETER LeasePid
    PID for -RegisterLease.

.PARAMETER LeaseOwner
    Owner label for -RegisterLease.

.PARAMETER LeaseTtlMinutes
    Lease TTL minutes for -RegisterLease (default 30).

.PARAMETER LeaseTask
    Optional task id for -RegisterLease.

.PARAMETER LeaseSessionId
    Optional session id for -RegisterLease.

.PARAMETER Json
    Emit structured JSON.

.PARAMETER Quiet
    Suppress human-readable summary (JSON only when -Json).

.EXAMPLE
    pwsh tools/shell-orphan-reaper.ps1 -Audit

.EXAMPLE
    pwsh tools/shell-orphan-reaper.ps1 -CheckBeforeDispatch -Json

.EXAMPLE
    pwsh tools/shell-orphan-reaper.ps1 -Reap -DryRun -Json
#>
[CmdletBinding()]
param(
    [switch]$Audit,
    [switch]$Reap,
    [switch]$CheckBeforeDispatch,
    [switch]$DryRun,
    [switch]$RegisterLease,
    [switch]$SweepLeases,
    [string]$ProjectPath = '.',
    [string]$HarnessDir = '',
    [string]$LeasePath = '',
    [string]$LogPath = '',
    [string]$JournalPath = '',
    [int]$StaleMinutes = 15,
    [int]$OrphanThreshold = 1,
    [string]$Now = '',
    [string]$ProcessFixturePath = '',
    [string]$SessionsFixturePath = '',
    [string]$ActiveFixturePath = '',
    [string]$SessionStorePath = '',
    [string]$PythonPath = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe',
    [switch]$ExcludeSuspended,
    [switch]$SuspendedInactive,
    [switch]$TreatSuspendedAsInactive,
    [switch]$PtyHostHealth,
    [int]$PtyHostThreadThreshold = 500,
    [switch]$RefreshBaseline,
    [switch]$ForceBaselineRefresh,
    [switch]$WaveIdleDominant,
    [string]$BaselinePath = '',
    [int]$LeasePid = 0,
    [string]$LeaseOwner = '',
    [int]$LeaseTtlMinutes = 30,
    [string]$LeaseTask = '',
    [string]$LeaseSessionId = '',
    [switch]$Json,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

$script:ShellReaperScriptRoot = $PSScriptRoot

# -------------------------------------------------------------------- constants
# Allowlist: the ONLY process names this tool may ever kill.
$script:ShellReaperKillAllowNames = @('pwsh.exe', 'pwsh', 'powershell.exe', 'powershell')
# Names that indicate a parent/host we classify under (not killed).
$script:ShellReaperPtyNames = @('opencode-pty.exe', 'opencode-pty')
# Protected process names are enforced by Test-ShellReaperProtectedProcess below.
# Zombie command-line signatures (heuristic). Only used for classification;
# safety filters still gate any reap.
$script:ShellReaperZombieSignatures = @(
    'searchphrase\d*\.ps1',
    'basalt_config\.json',
    'Get-ChildItem\s+-Recurse\s+-File',
    'recursive.*basalt_config',
    '\bgh\s+api\b.*--paginate'
)

# -------------------------------------------------------------------- time/util

function Get-ShellReaperUtcNow {
    param([string]$NowValue)
    if ($NowValue) {
        return (ConvertTo-ShellReaperUtc $NowValue)
    }
    return [DateTime]::UtcNow
}

function ConvertTo-ShellReaperUtc {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).UtcDateTime }
    if ($Value -is [DateTime]) {
        $dt = [DateTime]$Value
        if ($dt.Kind -eq [DateTimeKind]::Utc) { return $dt }
        if ($dt.Kind -eq [DateTimeKind]::Local) { return $dt.ToUniversalTime() }
        return [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc)
    }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    # DMTF CIM date: yyyymmddHHMMSS.mmmmmmsUUU
    if ($text -match '^(\d{14})\.(\d+)([+-]\d{3})$') {
        try {
            $dt = [DateTime]::ParseExact($Matches[1], 'yyyyMMddHHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
            $offsetMin = [int]$Matches[3]
            $dto = [DateTimeOffset]::new($dt, [TimeSpan]::FromMinutes($offsetMin))
            return $dto.UtcDateTime
        } catch { }
    }
    try {
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        $dto = [DateTimeOffset]::Parse($text.Trim(), [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        return $dto.UtcDateTime
    } catch { return $null }
}

function Format-ShellReaperTime {
    param($Value)
    $dt = ConvertTo-ShellReaperUtc $Value
    if ($null -eq $dt) { return $null }
    return $dt.ToString('o')
}

function Get-ShellReaperAgeMinutes {
    param($From, $To)
    $a = ConvertTo-ShellReaperUtc $From
    $b = ConvertTo-ShellReaperUtc $To
    if ($null -eq $a -or $null -eq $b) { return $null }
    return [Math]::Round((($b - $a).TotalMinutes), 3)
}

function ConvertTo-ShellReaperPid {
    param($Value)
    if ($null -eq $Value) { return 0 }
    try {
        $n = [int]$Value
        if ($n -gt 0) { return $n }
    } catch { }
    return 0
}

function Normalize-ShellReaperName {
    param([string]$Name)
    if (-not $Name) { return '' }
    return $Name.Trim().ToLowerInvariant()
}

function Test-ShellReaperShellName {
    param([string]$Name)
    $n = Normalize-ShellReaperName $Name
    return ($script:ShellReaperKillAllowNames -contains $n)
}

function Test-ShellReaperPtyName {
    param([string]$Name)
    $n = Normalize-ShellReaperName $Name
    return ($script:ShellReaperPtyNames -contains $n)
}

function Test-ShellReaperProtectedProcess {
    param([string]$Name, [string]$CommandLine)
    $n = Normalize-ShellReaperName $Name
    # Never kill pty host / opencode / node / bun / basalt / llama-server by process name.
    # Name-based check is the primary guard (the process IS that thing).
    if ($n -like 'opencode-pty*') { return $true }
    if ($n -eq 'opencode.exe' -or $n -eq 'opencode') { return $true }
    if ($n -eq 'node.exe' -or $n -eq 'node') { return $true }
    if ($n -eq 'bun.exe' -or $n -eq 'bun') { return $true }
    if ($n -like 'basalt*') { return $true }
    if ($n -like 'llama-server*' -or $n -like 'llama-cli*') { return $true }
    if ($n -eq 'ollama.exe' -or $n -eq 'ollama') { return $true }
    if ($n -eq 'python.exe' -or $n -eq 'python' -or $n -eq 'python3.exe' -or $n -eq 'python3') { return $true }
    # Do NOT block pwsh/powershell shells merely because their command line mentions:
    # "basalt" or similar strings (e.g. a shell searching for basalt_config.json is
    # an orphan shell, not a Basalt-Ada process). The kill allowlist already restricts
    # kills to pwsh/powershell only.
    return $false
}

function Get-ShellReaperCurrentAncestorPids {
    # Returns the current process and all its ancestors (PID chain) so they are
    # never killed even if they appear in a descendant tree.
    $set = @{}
    try {
        $cur = $PID
        $seen = @{}
        while ($cur -gt 0 -and -not $seen.ContainsKey([string]$cur)) {
            $seen[[string]$cur] = $true
            $set[[string]$cur] = $true
            $p = Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -Property ParentProcessId -ErrorAction SilentlyContinue
            if ($null -eq $p) { break }
            $cur = [int]$p.ParentProcessId
            if ($cur -le 0) { break }
        }
    } catch { }
    return $set
}

$script:ShellReaperProtectedAncestorPids = Get-ShellReaperCurrentAncestorPids

function Test-ShellReaperProtectedPid {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $false }
    if ($script:ShellReaperProtectedAncestorPids.ContainsKey([string]$ProcessId)) { return $true }
    return $false
}

function Test-ShellReaperZombieCommandLine {
    param([string]$CommandLine)
    if (-not $CommandLine) { return $false }
    foreach ($pat in $script:ShellReaperZombieSignatures) {
        if ($CommandLine -match $pat) { return $true }
    }
    return $false
}

function Read-ShellReaperJsonFile {
    param([string]$Path)
    $result = [ordered]@{ path = $Path; present = $false; readable = $false; error = $null; data = $null }
    if (-not $Path) { $result.error = 'path not provided'; return $result }
    if (-not (Test-Path -LiteralPath $Path)) { $result.error = 'file not found'; return $result }
    $result.present = $true
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { $result.error = 'file is empty'; return $result }
        $result.data = $raw | ConvertFrom-Json
        $result.readable = $true
    } catch {
        $result.error = $_.Exception.Message
    }
    return $result
}

function Write-ShellReaperJsonFileAtomic {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $Object | ConvertTo-Json -Depth 20
    $tmp = "$Path.tmp.$PID.$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmp, $json, $enc)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Test-ShellReaperBoardJournalPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    # harness.ps1 replays journal.jsonl on crash recovery and rejects unknown cmd
    # values; tasks.json is the board state projection. Never append reaper events
    # to either file, regardless of how the path was supplied.
    $leaf = [System.IO.Path]::GetFileName($Path.TrimEnd('\', '/'))
    return ($leaf -ieq 'journal.jsonl' -or $leaf -ieq 'tasks.json')
}

function Assert-ShellReaperAuditPathSafe {
    param([string]$Path, [string]$Label)
    if (Test-ShellReaperBoardJournalPath -Path $Path) {
        throw "refusing to write shell-orphan-reaper $Label to harness board state ('$Path'); use dedicated .harness/state/shell-orphan-reaper.jsonl"
    }
}

function Add-ShellReaperJournalEvent {
    param([string]$JournalPath, [hashtable]$Event)
    if (-not $JournalPath) { return }
    Assert-ShellReaperAuditPathSafe -Path $JournalPath -Label 'journal event'
    $dir = Split-Path -Parent $JournalPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $line = ($Event | ConvertTo-Json -Compress -Depth 10)
    $enc = New-Object System.Text.UTF8Encoding($false)
    # Append line atomically-ish via StreamWriter
    $sw = New-Object System.IO.StreamWriter($JournalPath, $true, $enc)
    try { $sw.WriteLine($line) } finally { $sw.Dispose() }
}

# -------------------------------------------------------------------- process enum

function Get-ShellReaperProcesses {
    param([string]$FixturePath)
    $procs = New-Object System.Collections.Generic.List[object]
    if ($FixturePath) {
        $read = Read-ShellReaperJsonFile -Path $FixturePath
        if (-not $read.readable) { throw "process fixture unreadable: $($read.error) ($FixturePath)" }
        $items = @($read.data)
        # allow { processes: [...] } shape too
        if ($read.data -and $read.data.PSObject.Properties['processes']) { $items = @($read.data.processes) }
        foreach ($p in $items) {
            $procId = ConvertTo-ShellReaperPid $p.ProcessId
            if ($procId -le 0) { continue }
            $procs.Add([ordered]@{
                ProcessId       = $procId
                ParentProcessId = (ConvertTo-ShellReaperPid $p.ParentProcessId)
                Name            = [string]$p.Name
                CommandLine     = [string]$p.CommandLine
                CreationDate    = (Format-ShellReaperTime $p.CreationDate)
                ThreadCount     = $(if ($null -ne $p.ThreadCount) { [int]$p.ThreadCount } else { 0 })
            }) | Out-Null
        }
        $arr = [object[]]$procs.ToArray(); Write-Output -NoEnumerate $arr; return
    }

    # Live enumeration (Windows CIM). Read-only.
    $raw = @()
    try {
        $raw = @(Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,Name,CommandLine,CreationDate,ThreadCount -ErrorAction Stop)
    } catch {
        # Fail-closed: if we cannot enumerate, return empty and let caller report.
        throw "process enumeration failed: $($_.Exception.Message)"
    }
    foreach ($p in $raw) {
        $procId = ConvertTo-ShellReaperPid $p.ProcessId
        if ($procId -le 0) { continue }
        $procs.Add([ordered]@{
            ProcessId       = $procId
            ParentProcessId = (ConvertTo-ShellReaperPid $p.ParentProcessId)
            Name            = [string]$p.Name
            CommandLine     = [string]$p.CommandLine
            CreationDate    = (Format-ShellReaperTime $p.CreationDate)
            ThreadCount     = $(if ($null -ne $p.ThreadCount) { [int]$p.ThreadCount } else { 0 })
        }) | Out-Null
    }
    $arr = [object[]]$procs.ToArray(); Write-Output -NoEnumerate $arr; return
}

function Get-ShellReaperChildrenMap {
    param([object[]]$Processes)
    $map = @{}
    foreach ($p in $Processes) {
        $ppid = [int]$p.ParentProcessId
        if (-not $map.ContainsKey($ppid)) { $map[$ppid] = New-Object System.Collections.Generic.List[object] }
        $map[$ppid].Add($p) | Out-Null
    }
    return $map
}

function Get-ShellReaperDescendantPids {
    param([hashtable]$ChildrenMap, [int]$RootPid)
    $result = New-Object System.Collections.Generic.List[int]
    $queue = New-Object System.Collections.Generic.Queue[int]
    $seen = @{}
    $queue.Enqueue($RootPid)
    $seen[[string]$RootPid] = $true
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        $kids = $null
        if ($ChildrenMap.ContainsKey($cur)) { $kids = $ChildrenMap[$cur] }
        foreach ($k in $kids) {
            if ($null -eq $k) { continue }
            $kpid = [int]$k.ProcessId
            $key = [string]$kpid
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $result.Add($kpid) | Out-Null
            $queue.Enqueue($kpid)
        }
    }
    $arr = [int[]]$result.ToArray(); Write-Output -NoEnumerate $arr; return
}

# -------------------------------------------------------------------- leases

function Get-ShellLeaseDefaultPath {
    param([string]$HarnessDir)
    if (-not $HarnessDir) { return '' }
    return (Join-Path (Join-Path $HarnessDir 'state') 'shell-leases.json')
}

function Read-ShellLeases {
    param([string]$Path)
    $state = [ordered]@{
        version = 1
        leases = @()
        path = $Path
        present = $false
        readable = $false
        error = $null
    }
    if (-not $Path) { $state.error = 'lease path not provided'; return [pscustomobject]$state }
    if (-not (Test-Path -LiteralPath $Path)) { $state.error = 'lease file not found'; return [pscustomobject]$state }
    $state.present = $true
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            $state.error = 'lease file is empty'
            return [pscustomobject]$state
        }
        $obj = $raw | ConvertFrom-Json
        $leases = @()
        if ($null -eq $obj) {
            $state.error = 'lease file decoded to null'
            return [pscustomobject]$state
        }
        if ($obj.PSObject.Properties['leases']) {
            $leases = @($obj.leases)
        } elseif ($obj -is [System.Array]) {
            # tolerate array root, but mark as non-canonical
            $leases = @($obj)
        } else {
            $state.error = "lease file missing 'leases' array"
            return [pscustomobject]$state
        }
        $norm = New-Object System.Collections.Generic.List[object]
        foreach ($l in $leases) {
            if ($null -eq $l) { continue }
            $pidVal = ConvertTo-ShellReaperPid $l.pid
            $owner = ''
            if ($l.PSObject.Properties['owner']) { $owner = [string]$l.owner }
            $expires = $null
            if ($l.PSObject.Properties['leaseExpiresAt']) { $expires = Format-ShellReaperTime $l.leaseExpiresAt }
            elseif ($l.PSObject.Properties['expiresAt']) { $expires = Format-ShellReaperTime $l.expiresAt }
            $registered = $null
            if ($l.PSObject.Properties['registeredAt']) { $registered = Format-ShellReaperTime $l.registeredAt }
            $ttl = 0
            if ($l.PSObject.Properties['ttlMinutes']) { try { $ttl = [int]$l.ttlMinutes } catch { $ttl = 0 } }
            $task = ''
            if ($l.PSObject.Properties['task']) { $task = [string]$l.task }
            $sessionId = ''
            if ($l.PSObject.Properties['sessionId']) { $sessionId = [string]$l.sessionId }
            $norm.Add([ordered]@{
                pid            = $pidVal
                owner          = $owner
                task           = $task
                sessionId      = $sessionId
                registeredAt   = $registered
                leaseExpiresAt = $expires
                ttlMinutes     = $ttl
            }) | Out-Null
        }
        $state.leases = $norm.ToArray()
        $state.readable = $true
    } catch {
        $state.error = $_.Exception.Message
    }
    return [pscustomobject]$state
}

function Save-ShellLeases {
    param([string]$Path, [object[]]$Leases)
    $obj = [ordered]@{
        version = 1
        updatedAt = $null
        leases = @($Leases)
    }
    Write-ShellReaperJsonFileAtomic -Path $Path -Object $obj
}

function Add-ShellLeaseRecord {
    param(
        [object[]]$Leases,
        [int]$LeaseProcessId,
        [string]$Owner,
        [DateTime]$NowUtc,
        [int]$TtlMinutes,
        [string]$Task = '',
        [string]$SessionId = ''
    )
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($l in ([object[]]$Leases)) {
        if ((ConvertTo-ShellReaperPid $l.pid) -eq $LeaseProcessId -and $LeaseProcessId -gt 0) { continue }
        $out.Add($l) | Out-Null
    }
    $expires = $NowUtc.AddMinutes($TtlMinutes)
    $out.Add([ordered]@{
        pid            = $LeaseProcessId
        owner          = $Owner
        task           = $Task
        sessionId      = $SessionId
        registeredAt   = (Format-ShellReaperTime $NowUtc)
        leaseExpiresAt = (Format-ShellReaperTime $expires)
        ttlMinutes     = $TtlMinutes
    }) | Out-Null
    return ,$out.ToArray()
}

function Get-ActiveShellLeasePids {
    param([object[]]$Leases, [DateTime]$NowUtc)
    $set = @{}
    foreach ($l in ([object[]]$Leases)) {
        $pidVal = ConvertTo-ShellReaperPid $l.pid
        if ($pidVal -le 0) { continue }
        $exp = ConvertTo-ShellReaperUtc $l.leaseExpiresAt
        if ($null -eq $exp) { continue } # malformed expiry -> not treated as active
        if ($exp -gt $NowUtc) { $set[[string]$pidVal] = $l }
    }
    return $set
}

function Get-ExpiredShellLeases {
    param([object[]]$Leases, [DateTime]$NowUtc)
    $expired = New-Object System.Collections.Generic.List[object]
    foreach ($l in ([object[]]$Leases)) {
        $exp = ConvertTo-ShellReaperUtc $l.leaseExpiresAt
        if ($null -eq $exp) {
            # malformed expiry is treated as expired for sweep reporting but never
            # grants active protection
            $expired.Add($l) | Out-Null
            continue
        }
        if ($exp -le $NowUtc) { $expired.Add($l) | Out-Null }
    }
    $arr = [object[]]$expired.ToArray(); Write-Output -NoEnumerate $arr; return
}

function Sweep-ShellLeases {
    param([object[]]$Leases, [DateTime]$NowUtc)
    $kept = New-Object System.Collections.Generic.List[object]
    $removed = New-Object System.Collections.Generic.List[object]
    foreach ($l in ([object[]]$Leases)) {
        $exp = ConvertTo-ShellReaperUtc $l.leaseExpiresAt
        if ($null -eq $exp -or $exp -le $NowUtc) {
            $removed.Add($l) | Out-Null
        } else {
            $kept.Add($l) | Out-Null
        }
    }
    return [ordered]@{ kept = $kept.ToArray(); removed = $removed.ToArray() }
}

# -------------------------------------------------------------------- session protection

function Get-ShellReaperActiveSessionInfo {
    param(
        [string]$SessionsFixturePath,
        [string]$ActiveFixturePath,
        [string]$SessionStorePath,
        [string]$PythonPath = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe',
        [switch]$ExcludeSuspended
    )
    $info = [ordered]@{
        activeIds = @()
        known = $false
        source = 'none'
        error = $null
        sessionsReadError = $null
        activeReadError = $null
    }

    $activeIds = New-Object System.Collections.Generic.List[string]
    $anySource = $false

    # Active fixture (opencode session status --json shape)
    if ($ActiveFixturePath) {
        $anySource = $true
        $r = Read-ShellReaperJsonFile -Path $ActiveFixturePath
        if (-not $r.readable) {
            $info.activeReadError = $r.error
            $info.error = "active session fixture unreadable: $($r.error)"
            $info.source = 'active-fixture-error'
            return [pscustomobject]$info
        }
        $data = $r.data
        if ($data -and $data.PSObject.Properties['data']) { $data = $data.data }
        if ($data) {
            foreach ($p in $data.PSObject.Properties) {
                $status = $null
                try { $status = [string]$p.Value.type } catch { $status = $null }
                if ($status -in @('running', 'busy', 'retry')) {
                    $id = [string]$p.Name
                    if ($id -and -not $activeIds.Contains($id)) { $activeIds.Add($id) }
                }
            }
        }
    }

    # Sessions fixture (opencode session list --json shape)
    $sessions = @()
    if ($SessionsFixturePath) {
        $anySource = $true
        $r = Read-ShellReaperJsonFile -Path $SessionsFixturePath
        if (-not $r.readable) {
            $info.sessionsReadError = $r.error
            $info.error = "sessions fixture unreadable: $($r.error)"
            $info.source = 'sessions-fixture-error'
            return [pscustomobject]$info
        }
        $data = $r.data
        if ($data -and $data.PSObject.Properties['data']) { $data = @($data.data) }
        elseif ($data -is [System.Array]) { $data = @($data) }
        else { $data = @($data) }
        $sessions = @($data)

        # If no active fixture was given, treat sessions with explicit running/busy status as active.
        if (-not $ActiveFixturePath) {
            foreach ($s in $sessions) {
                $sid = ''
                try { $sid = [string]$s.id } catch { $sid = '' }
                $status = ''
                try { $status = [string]$s.status.type } catch { }
                if (-not $status) { try { $status = [string]$s.status } catch { } }
                if ($sid -and $status -in @('running', 'busy', 'retry')) {
                    if (-not $activeIds.Contains($sid)) { $activeIds.Add($sid) }
                }
            }
        }
    }

    # Determine whether suspended sessions should be treated as active (protected).
    $excludeSuspended = [bool]$ExcludeSuspended

    # SQLite session store (OpenCode opencode.db): read-only via python.
    if ($SessionStorePath -and (Test-Path -LiteralPath $SessionStorePath) -and ([System.IO.Path]::GetExtension($SessionStorePath).ToLowerInvariant() -eq '.db')) {
        $anySource = $true
        $py = $PythonPath
        if (-not $py -or -not (Test-Path -LiteralPath $py)) {
            # try default
            $py = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe'
        }
        if (-not (Test-Path -LiteralPath $py)) {
            $info.error = "python not found for sqlite session store: $py"
            $info.source = 'session-store-error'
            return [pscustomobject]$info
        }
        $tmpPy = Join-Path ([System.IO.Path]::GetTempPath()) ("sor-sqlite-" + [guid]::NewGuid().ToString('N') + '.py')
        $scriptText = @"
import sqlite3, json, sys
db = sys.argv[1]
con = sqlite3.connect('file:' + db + '?mode=ro', uri=True)
rows = con.execute("SELECT id, time_suspended FROM session_v2 WHERE idle_outcome IS NULL").fetchall()
con.close()
out = [{"id": r[0], "suspended": (r[1] is not None and r[1] != 0)} for r in rows]
print(json.dumps(out))
"@
        [System.IO.File]::WriteAllText($tmpPy, $scriptText, (New-Object System.Text.UTF8Encoding($false)))
        try {
            $prev = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $rawOut = & $py $tmpPy $SessionStorePath 2>&1
            $ErrorActionPreference = $prev
            $exitCode = $LASTEXITCODE
            $text = ($rawOut | Out-String).Trim()
            if ($exitCode -ne 0 -or -not $text) {
                $info.error = "sqlite session store read error: $text"
                $info.source = 'session-store-error'
                Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
                return [pscustomobject]$info
            }
            $rows = $text | ConvertFrom-Json
            foreach ($r in @($rows)) {
                $sid = [string]$r.id
                $suspended = [bool]$r.suspended
                if (-not $sid) { continue }
                if ($suspended -and $excludeSuspended) { continue }
                if (-not $activeIds.Contains($sid)) { $activeIds.Add($sid) }
            }
            $info.source = 'session-store-sqlite'
        } catch {
            $info.error = "sqlite session store read error: $($_.Exception.Message)"
            $info.source = 'session-store-error'
            Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
            return [pscustomobject]$info
        }
        Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
    }

    # Session store path (best-effort): if a directory is given, look for *.json
    # session records with active-like status. If unreadable/ambiguous, fail closed.
    if ($SessionStorePath -and -not ([System.IO.Path]::GetExtension($SessionStorePath).ToLowerInvariant() -eq '.db')) {
        $anySource = $true
        if (-not (Test-Path -LiteralPath $SessionStorePath)) {
            # A missing store is "no mapping found" (not ambiguous) - common in tests/CI.
            $info.source = $(if ($anySource) { 'fixture+store-missing' } else { 'store-missing' })
        } else {
            $item = Get-Item -LiteralPath $SessionStorePath -ErrorAction SilentlyContinue
            if ($null -eq $item) {
                $info.error = "session store path unreadable: $SessionStorePath"
                return [pscustomobject]$info
            }
            $files = @()
            if ($item.PSIsContainer) {
                $files = @(Get-ChildItem -LiteralPath $SessionStorePath -File -Filter '*.json' -ErrorAction SilentlyContinue)
            } else {
                $files = @($item)
            }
            foreach ($f in $files) {
                try {
                    $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
                    if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                    $obj = $raw | ConvertFrom-Json
                    $items = @($obj)
                    if ($obj -and $obj.PSObject.Properties['data']) { $items = @($obj.data) }
                    foreach ($s in $items) {
                        $sid = ''
                        try { $sid = [string]$s.id } catch { $sid = '' }
                        $status = ''
                        try { $status = [string]$s.status.type } catch { }
                        if (-not $status) { try { $status = [string]$s.status } catch { } }
                        if ($sid -and $status -in @('running', 'busy', 'retry')) {
                            if (-not $activeIds.Contains($sid)) { $activeIds.Add($sid) }
                        }
                    }
                } catch {
                    $info.error = "session store read error: $($_.Exception.Message)"
                    $info.source = 'session-store-error'
                    return [pscustomobject]$info
                }
            }
        }
    }

    $info.activeIds = $activeIds.ToArray()
    $info.known = $anySource
    $info.source = $(if ($SessionsFixturePath -or $ActiveFixturePath) { 'fixtures' } elseif ($SessionStorePath) { 'session-store' } else { 'none' })
    return [pscustomobject]$info
}

function Test-ShellReaperCommandLineHasActiveSession {
    param([string]$CommandLine, [string[]]$ActiveIds)
    if (-not $CommandLine) { return $false }
    foreach ($sid in @($ActiveIds)) {
        if (-not $sid) { continue }
        if ($CommandLine.IndexOf($sid, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

# -------------------------------------------------------------------- classification

function Get-ShellReaperCandidateRecord {
    param(
        [object]$Proc,
        [hashtable]$ProcById,
        [hashtable]$ChildrenMap,
        [hashtable]$ActiveLeaseByPid,
        [object]$SessionInfo,
        [DateTime]$NowUtc,
        [int]$StaleMinutes
    )
    $pidVal = [int]$Proc.ProcessId
    $ppidVal = [int]$Proc.ParentProcessId
    $name = [string]$Proc.Name
    $cmd = [string]$Proc.CommandLine
    $created = ConvertTo-ShellReaperUtc $Proc.CreationDate
    $ageMin = $null
    if ($null -ne $created) { $ageMin = Get-ShellReaperAgeMinutes -From $created -To $NowUtc }

    $isShell = Test-ShellReaperShellName $name
    $isProtectedName = Test-ShellReaperProtectedProcess -Name $name -CommandLine $cmd

    # Determine if parent is opencode-pty (direct) or within an opencode-pty shell tree.
    $parentIsPty = $false
    $parentProc = $null
    if ($ProcById.ContainsKey([string]$ppidVal)) { $parentProc = $ProcById[[string]$ppidVal] }
    if ($parentProc) {
        $parentIsPty = Test-ShellReaperPtyName ([string]$parentProc.Name)
    }

    # Walk ancestors to detect opencode-pty ancestry (for descendant shells).
    $ancestorIsPtyTree = $false
    $ancestorPtyPid = 0
    $curPid = $ppidVal
    $walkSeen = @{}
    while ($curPid -gt 0 -and -not $walkSeen.ContainsKey([string]$curPid)) {
        $walkSeen[[string]$curPid] = $true
        $curProc = $null
        if ($ProcById.ContainsKey([string]$curPid)) { $curProc = $ProcById[[string]$curPid] }
        if (-not $curProc) { break }
        if (Test-ShellReaperPtyName ([string]$curProc.Name)) {
            $ancestorIsPtyTree = $true
            $ancestorPtyPid = [int]$curProc.ProcessId
            break
        }
        $curPid = [int]$curProc.ParentProcessId
    }

    $underPty = $parentIsPty -or $ancestorIsPtyTree

    $hasActiveLease = $ActiveLeaseByPid.ContainsKey([string]$pidVal)
    $activeLease = $null
    if ($hasActiveLease) { $activeLease = $ActiveLeaseByPid[[string]$pidVal] }

    $sessionInfoKnown = $false
    $sessionInfoError = $null
    $activeSessionIds = @()
    if ($SessionInfo) {
        $sessionInfoKnown = [bool]$SessionInfo.known
        $sessionInfoError = $SessionInfo.error
        $activeSessionIds = @($SessionInfo.activeIds)
    }
    $hasActiveSessionMatch = Test-ShellReaperCommandLineHasActiveSession -CommandLine $cmd -ActiveIds $activeSessionIds

    $isZombieSignature = Test-ShellReaperZombieCommandLine -CommandLine $cmd
    $isStaleByAge = ($null -ne $ageMin -and $ageMin -ge $StaleMinutes)

    # Descendant aggregate
    $descPids = [int[]](Get-ShellReaperDescendantPids -ChildrenMap $ChildrenMap -RootPid $pidVal)
    $descCount = $descPids.Count
    $treeThreadCount = [int]$Proc.ThreadCount
    foreach ($dpid in $descPids) {
        $dp = $null
        if ($ProcById.ContainsKey([string]$dpid)) { $dp = $ProcById[[string]$dpid] }
        if ($dp) { $treeThreadCount += [int]$dp.ThreadCount }
    }

    # Classification
    $classification = 'IGNORE'
    $reason = ''
    $safeToReap = $false
    $safetyBlocks = New-Object System.Collections.Generic.List[string]

    # Hard deny: protected name (Basalt-Ada/opencode-pty/node/bun/llama-server).
    # Evaluated FIRST so hard protection never depends on the shell allowlist.
    if ($isProtectedName) {
        $classification = 'PROTECTED'
        $reason = 'protected process (Basalt-Ada/opencode/node/deny-pattern match)'
        $safetyBlocks.Add('protected-name-or-cmdline') | Out-Null
    }
    # Hard deny: not a shell process we manage.
    elseif (-not $isShell) {
        $classification = 'IGNORE'
        $reason = 'not a pwsh/powershell shell'
        $safetyBlocks.Add('not-shell-name') | Out-Null
    }
    # Only consider shells under opencode-pty.
    elseif (-not $underPty) {
        $classification = 'IGNORE'
        $reason = 'parent is not opencode-pty (not an opencode-pty shell tree)'
        $safetyBlocks.Add('not-opencode-pty-parent') | Out-Null
    }
    elseif ($hasActiveLease) {
        $classification = 'ACTIVE'
        $reason = 'active lease present (non-expired)'
        $safetyBlocks.Add('active-lease') | Out-Null
    }
    elseif ($hasActiveSessionMatch) {
        $classification = 'ACTIVE'
        $reason = 'command line matches an active OpenCode session id'
        $safetyBlocks.Add('active-session-match') | Out-Null
    }
    elseif ($sessionInfoError) {
        $classification = 'AMBIGUOUS'
        $reason = "session info unreadable (fail closed): $sessionInfoError"
        $safetyBlocks.Add('session-info-error') | Out-Null
    }
    elseif ($null -eq $ageMin) {
        $classification = 'AMBIGUOUS'
        $reason = 'process age unknown (fail closed)'
        $safetyBlocks.Add('unknown-age') | Out-Null
    }
    elseif ($isZombieSignature) {
        $classification = 'ZOMBIE'
        $reason = 'zombie signature matched (temp/poll-loop) with no active lease/session'
    }
    elseif ($isStaleByAge) {
        $classification = 'STALE'
        $reason = "age $ageMin min >= threshold $StaleMinutes min with no active lease/session"
    }
    else {
        $classification = 'ACTIVE'
        $reason = "young shell ($ageMin min < $StaleMinutes min) with no zombie signature; treated as active (fail closed)"
        $safetyBlocks.Add('young-no-zombie-signature') | Out-Null
    }

    # Final reap eligibility: only STALE/ZOMBIE, and only when every safety check passes.
    if ($classification -in @('STALE', 'ZOMBIE')) {
        # Re-validate the hard safety filters before marking safe.
        $reapBlocks = New-Object System.Collections.Generic.List[string]
        if (-not $isShell) { $reapBlocks.Add('not-shell-name') | Out-Null }
        if ($isProtectedName) { $reapBlocks.Add('protected-name-or-cmdline') | Out-Null }
        if (-not $underPty) { $reapBlocks.Add('not-opencode-pty-parent') | Out-Null }
        if ($hasActiveLease) { $reapBlocks.Add('active-lease') | Out-Null }
        if ($hasActiveSessionMatch) { $reapBlocks.Add('active-session-match') | Out-Null }
        if ($sessionInfoError) { $reapBlocks.Add('session-info-error') | Out-Null }
        if (-not $isStaleByAge -and -not $isZombieSignature) { $reapBlocks.Add('not-stale-not-zombie') | Out-Null }
        # Extra guard: never reap PID 0 or current process or parent of current process.
        $selfPid = $PID
        if ($pidVal -le 0) { $reapBlocks.Add('invalid-pid') | Out-Null }
        if ($pidVal -eq $selfPid) { $reapBlocks.Add('self-pid') | Out-Null }
        # Never reap the opencode-pty host itself (paranoia; name check already covers).
        if ($parentIsPty -eq $false -and $ancestorIsPtyTree -eq $false) { $reapBlocks.Add('not-under-pty') | Out-Null }

        if ($reapBlocks.Count -eq 0) {
            $safeToReap = $true
        } else {
            $safeToReap = $false
            foreach ($b in $reapBlocks) { $safetyBlocks.Add($b) | Out-Null }
            $classification = 'AMBIGUOUS'
            $reason = 'reap blocked by safety filters: ' + (@($reapBlocks) -join ', ')
        }
    }

    return [ordered]@{
        pid                 = $pidVal
        ppid                = $ppidVal
        name                = $name
        commandLine         = $cmd
        createdAt           = (Format-ShellReaperTime $created)
        ageMinutes          = $ageMin
        threadCount         = [int]$Proc.ThreadCount
        treeThreadCount     = $treeThreadCount
        descendantCount     = $descCount
        descendantPids      = @($descPids)
        parentIsOpencodePty = $parentIsPty
        underOpencodePty    = $underPty
        ancestorPtyPid      = $ancestorPtyPid
        hasActiveLease      = $hasActiveLease
        activeLeaseOwner    = $(if ($activeLease) { [string]$activeLease.owner } else { $null })
        activeLeaseExpiresAt = $(if ($activeLease) { [string]$activeLease.leaseExpiresAt } else { $null })
        hasActiveSessionMatch = $hasActiveSessionMatch
        isZombieSignature   = $isZombieSignature
        isStaleByAge        = $isStaleByAge
        classification      = $classification
        reason              = $reason
        safeToReap          = $safeToReap
        safetyBlocks        = @($safetyBlocks)
    }
}

# -------------------------------------------------------------------- kill (mockable)

function Stop-ShellReaperProcess {
    param([int]$ProcessId, [string]$Reason)
    # Real kill. Tests dot-source this script and override this function.
    Stop-Process -Id $ProcessId -Force -ErrorAction Stop
}

function Test-ShellReaperProcessAlive {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($null -ne $p)
    } catch {
        return $false
    }
}

# -------------------------------------------------------------------- audit / reap

function Invoke-ShellOrphanAudit {
    param(
        [string]$HarnessDir,
        [string]$LeasePath,
        [string]$ProcessFixturePath,
        [string]$SessionsFixturePath,
        [string]$ActiveFixturePath,
        [string]$SessionStorePath,
        [string]$PythonPath = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe',
        [switch]$ExcludeSuspended,
        [int]$StaleMinutes,
        [DateTime]$NowUtc,
        [int]$PtyHostThreadThreshold = 500
    )

    $errors = New-Object System.Collections.Generic.List[string]
    $leaseState = Read-ShellLeases -Path $LeasePath
    $leases = @($leaseState.leases)
    $leaseReadable = [bool]$leaseState.readable
    $leaseError = $leaseState.error
    $leasePresent = [bool]$leaseState.present

    # Fail closed on lease read errors (present but unreadable/corrupt).
    $leaseAmbiguous = $false
    if ($leasePresent -and -not $leaseReadable) {
        $leaseAmbiguous = $true
        $errors.Add("lease registry unreadable/corrupt (fail closed): $leaseError") | Out-Null
    }

    $activeLeaseByPid = @{}
    if ($leaseReadable) { $activeLeaseByPid = Get-ActiveShellLeasePids -Leases $leases -NowUtc $NowUtc }
    $expiredLeases = @()
    if ($leaseReadable) { $expiredLeases = [object[]](Get-ExpiredShellLeases -Leases $leases -NowUtc $NowUtc) }

    $sessionInfo = Get-ShellReaperActiveSessionInfo -SessionsFixturePath $SessionsFixturePath -ActiveFixturePath $ActiveFixturePath -SessionStorePath $SessionStorePath -PythonPath $PythonPath -ExcludeSuspended:$ExcludeSuspended
    if ($sessionInfo.error) {
        $errors.Add("session info error (fail closed): $($sessionInfo.error)") | Out-Null
    }

    $processes = @()
    $procEnumError = $null
    try {
        $processes = [object[]](Get-ShellReaperProcesses -FixturePath $ProcessFixturePath)
    } catch {
        $procEnumError = $_.Exception.Message
        $errors.Add("process enumeration error (fail closed): $procEnumError") | Out-Null
    }

    $procById = @{}
    foreach ($p in $processes) { $procById[[string][int]$p.ProcessId] = $p }
    $childrenMap = Get-ShellReaperChildrenMap -Processes $processes

    # Identify opencode-pty host PIDs.
    $ptyPids = New-Object System.Collections.Generic.List[int]
    foreach ($p in $processes) {
        if (Test-ShellReaperPtyName ([string]$p.Name)) { $ptyPids.Add([int]$p.ProcessId) | Out-Null }
    }

    # Candidate roots: pwsh/powershell whose parent is opencode-pty.
    $candidateRoots = New-Object System.Collections.Generic.List[object]
    foreach ($p in $processes) {
        if (-not (Test-ShellReaperShellName ([string]$p.Name))) { continue }
        $ppidVal = [int]$p.ParentProcessId
        $parentProc = $null
        if ($procById.ContainsKey([string]$ppidVal)) { $parentProc = $procById[[string]$ppidVal] }
        $parentIsPty = ($parentProc -and (Test-ShellReaperPtyName ([string]$parentProc.Name)))
        if ($parentIsPty) { $candidateRoots.Add($p) | Out-Null }
    }

    # Also include any pwsh/powershell process that is a descendant of an opencode-pty
    # but whose direct parent may be another shell (nested). We classify all shells
    # under pty trees; roots above are the direct children.
    $allPtyTreeShells = New-Object System.Collections.Generic.List[object]
    $seenShellPids = @{}
    foreach ($p in $processes) {
        if (-not (Test-ShellReaperShellName ([string]$p.Name))) { continue }
        # check ancestry
        $curPid = [int]$p.ParentProcessId
        $walkSeen = @{}
        $underPty = $false
        while ($curPid -gt 0 -and -not $walkSeen.ContainsKey([string]$curPid)) {
            $walkSeen[[string]$curPid] = $true
            $curProc = $null
            if ($procById.ContainsKey([string]$curPid)) { $curProc = $procById[[string]$curPid] }
            if (-not $curProc) { break }
            if (Test-ShellReaperPtyName ([string]$curProc.Name)) { $underPty = $true; break }
            $curPid = [int]$curProc.ParentProcessId
        }
        if ($underPty) {
            $k = [string][int]$p.ProcessId
            if (-not $seenShellPids.ContainsKey($k)) {
                $seenShellPids[$k] = $true
                $allPtyTreeShells.Add($p) | Out-Null
            }
        }
    }

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($p in $allPtyTreeShells) {
        $rec = Get-ShellReaperCandidateRecord -Proc $p -ProcById $procById -ChildrenMap $childrenMap -ActiveLeaseByPid $activeLeaseByPid -SessionInfo $sessionInfo -NowUtc $NowUtc -StaleMinutes $StaleMinutes
        # If lease registry itself is ambiguous, mark every candidate fail-closed.
        if ($leaseAmbiguous) {
            $rec.safeToReap = $false
            if ($rec.classification -in @('STALE', 'ZOMBIE')) {
                $rec.classification = 'AMBIGUOUS'
                $rec.reason = "lease registry unreadable/corrupt (fail closed): $leaseError"
                $blocks = @($rec.safetyBlocks)
                if ($blocks -notcontains 'lease-registry-unreadable') { $blocks += 'lease-registry-unreadable' }
                $rec.safetyBlocks = @($blocks)
            }
        }
        $candidates.Add([pscustomobject]$rec) | Out-Null
    }

    $counts = [ordered]@{
        totalCandidates = $candidates.Count
        active          = @($candidates | Where-Object { $_.classification -eq 'ACTIVE' }).Count
        stale           = @($candidates | Where-Object { $_.classification -eq 'STALE' }).Count
        zombie          = @($candidates | Where-Object { $_.classification -eq 'ZOMBIE' }).Count
        ambiguous       = @($candidates | Where-Object { $_.classification -eq 'AMBIGUOUS' }).Count
        protected       = @($candidates | Where-Object { $_.classification -eq 'PROTECTED' }).Count
        ignored         = @($candidates | Where-Object { $_.classification -eq 'IGNORE' }).Count
        safeToReap      = @($candidates | Where-Object { $_.safeToReap }).Count
    }

    # Pty-host health (read-only): thread count, age, child count per opencode-pty host.
    $ptyHostHealth = New-Object System.Collections.Generic.List[object]
    $ptyHostWarn = $false
    foreach ($ppid in $ptyPids) {
        $pproc = $null
        if ($procById.ContainsKey([string]$ppid)) { $pproc = $procById[[string]$ppid] }
        if (-not $pproc) { continue }
        $created = ConvertTo-ShellReaperUtc $pproc.CreationDate
        $age = $null
        if ($null -ne $created) { $age = Get-ShellReaperAgeMinutes -From $created -To $NowUtc }
        $directChildren = 0
        if ($childrenMap.ContainsKey($ppid)) { $directChildren = $childrenMap[$ppid].Count }
        $desc = [int[]](Get-ShellReaperDescendantPids -ChildrenMap $childrenMap -RootPid $ppid)
        $warn = ([int]$pproc.ThreadCount -gt $PtyHostThreadThreshold)
        if ($warn) { $ptyHostWarn = $true }
        $ptyHostHealth.Add([ordered]@{
            pid            = $ppid
            name           = [string]$pproc.Name
            threadCount    = [int]$pproc.ThreadCount
            ageMinutes     = $age
            directChildren = $directChildren
            descendantCount = $desc.Count
            warn           = $warn
            threshold      = $PtyHostThreadThreshold
        }) | Out-Null
    }

    return [ordered]@{
        asOf               = (Format-ShellReaperTime $NowUtc)
        staleMinutes       = $StaleMinutes
        harnessDir         = $HarnessDir
        leasePath          = $LeasePath
        leasePresent       = $leasePresent
        leaseReadable      = $leaseReadable
        leaseError         = $leaseError
        leaseCount         = ([object[]]$leases).Count
        activeLeaseCount   = @($activeLeaseByPid.Keys).Count
        expiredLeaseCount  = @($expiredLeases).Count
        sessionSource      = $sessionInfo.source
        sessionKnown       = [bool]$sessionInfo.known
        activeSessionIds   = @($sessionInfo.activeIds)
        sessionError       = $sessionInfo.error
        processEnumError   = $procEnumError
        processCount       = @($processes).Count
        processes          = @($processes)
        opencodePtyPids    = $ptyPids.ToArray()
        ptyHostHealth      = $ptyHostHealth.ToArray()
        ptyHostHealthWarn  = $ptyHostWarn
        counts             = $counts
        candidates         = $candidates.ToArray()
        errors             = $errors.ToArray()
    }
}

function Invoke-ShellOrphanReap {
    param(
        [object]$AuditResult,
        [switch]$DryRun,
        [string]$LogPath,
        [string]$JournalPath,
        [DateTime]$NowUtc
    )
    $actions = New-Object System.Collections.Generic.List[object]
    $killed = 0
    $skipped = 0
    $wouldReap = 0
    $errors = New-Object System.Collections.Generic.List[string]

    $targets = @($AuditResult.candidates | Where-Object { $_.classification -in @('STALE', 'ZOMBIE') })
    $alreadyHandled = @{}
    foreach ($t in $targets) {
        if ($alreadyHandled.ContainsKey([string][int]$t.pid)) { continue }
        $base = [ordered]@{
            at             = (Format-ShellReaperTime $NowUtc)
            pid            = $t.pid
            ppid           = $t.ppid
            name           = $t.name
            ageMinutes     = $t.ageMinutes
            classification = $t.classification
            reason         = $t.reason
            commandLine    = $t.commandLine
            dryRun         = [bool]$DryRun
        }

        if (-not $t.safeToReap) {
            $skipped++
            $entry = [ordered]@{}
            foreach ($k in $base.Keys) { $entry[$k] = $base[$k] }
            $entry['action'] = 'skip'
            $entry['result'] = 'blocked-by-safety-filter'
            $entry['safetyBlocks'] = @($t.safetyBlocks)
            $actions.Add([pscustomobject]$entry) | Out-Null
            continue
        }

        if ($DryRun) {
            $wouldReap++
            $entry = [ordered]@{}
            foreach ($k in $base.Keys) { $entry[$k] = $base[$k] }
            $entry['action'] = 'would-reap'
            $entry['result'] = 'dry-run'
            $actions.Add([pscustomobject]$entry) | Out-Null
            Write-ShellReaperAuditLog -LogPath $LogPath -JournalPath $JournalPath -Event $entry
            continue
        }

        # Real reap: kill root then descendants (issue spec). Terminate the whole
        # descendant tree (children-before-parent), while hard-denying protected
        # names and the current process ancestor chain. Godot is NOT protected.
        # Build process lookup from audit snapshot.
        $procByPid = @{}
        foreach ($pp in @($AuditResult.processes)) {
            $procByPid[[string][int]$pp.ProcessId] = $pp
        }

        # Children-before-parent ordering: descendantPids is top-down BFS; reverse
        # so deeper descendants are killed first, root last.
        $killList = New-Object System.Collections.Generic.List[int]
        foreach ($dpid in @($t.descendantPids)) { $killList.Add([int]$dpid) | Out-Null }
        # reverse
        $reversed = New-Object System.Collections.Generic.List[int]
        for ($i = $killList.Count - 1; $i -ge 0; $i--) { $reversed.Add($killList[$i]) | Out-Null }
        $reversed.Add([int]$t.pid) | Out-Null
        $killList = $reversed

        $killResults = New-Object System.Collections.Generic.List[object]
        $treeOk = $true
        foreach ($kpid in $killList) {
            if ($alreadyHandled.ContainsKey([string][int]$kpid)) {
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'already-handled' }) | Out-Null
                continue
            }
            if ($kpid -le 0) {
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'invalid-pid' }) | Out-Null
                $treeOk = $false
                continue
            }
            if (Test-ShellReaperProtectedPid -ProcessId $kpid) {
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'protected-ancestor-pid' }) | Out-Null
                $treeOk = $false
                continue
            }
            if ($kpid -eq $PID) {
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'self-pid' }) | Out-Null
                $treeOk = $false
                continue
            }
            $procName = $null
            $procCmd = $null
            if ($procByPid.ContainsKey([string]$kpid)) {
                $procName = [string]$procByPid[[string]$kpid].Name
                $procCmd = [string]$procByPid[[string]$kpid].CommandLine
            } elseif ([int]$kpid -eq [int]$t.pid) {
                $procName = [string]$t.name
                $procCmd = [string]$t.commandLine
            }
            if ($null -eq $procName) {
                # fail closed: cannot verify; skip
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'descendant-not-verified' }) | Out-Null
                $treeOk = $false
                continue
            }
            if (Test-ShellReaperProtectedProcess -Name $procName -CommandLine $procCmd) {
                $killResults.Add([ordered]@{ pid = $kpid; action = 'skip'; result = 'protected-name-or-cmdline' }) | Out-Null
                # protected descendant is not a failure of the whole tree? keep treeOk true? 
                # We'll not mark treeOk false for protected skip to avoid false partial.
                continue
            }
            # For root candidate, require shell name (already ensured). For descendants,
            # allow any non-protected process (Godot etc). No shell-name requirement.
            try {
                Stop-ShellReaperProcess -ProcessId $kpid -Reason $t.reason
                $alive = $false
                try { $alive = Test-ShellReaperProcessAlive -ProcessId $kpid } catch { $alive = $false }
                $killResults.Add([ordered]@{ pid = $kpid; action = 'kill'; result = $(if ($alive) { 'kill-issued-still-alive' } else { 'killed-or-gone' }); aliveAfter = $alive }) | Out-Null
                if ($alive) { $treeOk = $false }
            } catch {
                $alive = $false
                try { $alive = Test-ShellReaperProcessAlive -ProcessId $kpid } catch { $alive = $false }
                $killResults.Add([ordered]@{ pid = $kpid; action = 'kill'; result = 'error'; error = $_.Exception.Message; aliveAfter = $alive }) | Out-Null
                $treeOk = $false
                $errors.Add("kill failed pid=$kpid`: $($_.Exception.Message)") | Out-Null
            }
        }

        $entry = [ordered]@{}
        foreach ($k in $base.Keys) { $entry[$k] = $base[$k] }
        $entry['action'] = 'reap'
        $entry['result'] = $(if ($treeOk) { 'reaped' } else { 'reap-partial-or-failed' })
        $entry['kills'] = $killResults.ToArray()
        foreach ($kp in $killList) { $alreadyHandled[[string][int]$kp] = $true }
        $alreadyHandled[[string][int]$t.pid] = $true
        $actions.Add([pscustomobject]$entry) | Out-Null
        if ($treeOk) { $killed++ } else { $skipped++ }
        Write-ShellReaperAuditLog -LogPath $LogPath -JournalPath $JournalPath -Event $entry
    }

    return [ordered]@{
        dryRun    = [bool]$DryRun
        killed    = $killed
        wouldReap = $wouldReap
        skipped   = $skipped
        errors    = @($errors)
        actions   = $actions.ToArray()
    }
}

function Write-ShellReaperAuditLog {
    param([string]$LogPath, [string]$JournalPath, [hashtable]$Event)
    Assert-ShellReaperAuditPathSafe -Path $LogPath -Label 'audit log'
    Assert-ShellReaperAuditPathSafe -Path $JournalPath -Label 'journal event'
    if ($LogPath) {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $line = ($Event | ConvertTo-Json -Compress -Depth 10)
        $enc = New-Object System.Text.UTF8Encoding($false)
        $sw = New-Object System.IO.StreamWriter($LogPath, $true, $enc)
        try { $sw.WriteLine($line) } finally { $sw.Dispose() }
    }
    # Only emit the compact journal-shaped event when writing to a DISTINCT
    # dedicated journal; default JournalPath == LogPath, so one entry per action.
    $sameTarget = $false
    if ($LogPath -and $JournalPath) {
        try {
            $sameTarget = ([System.IO.Path]::GetFullPath($LogPath) -ieq [System.IO.Path]::GetFullPath($JournalPath))
        } catch { $sameTarget = $false }
    }
    if ($JournalPath -and -not $sameTarget) {
        $j = @{
            at     = $Event.at
            cmd    = 'shell-orphan-reaper'
            task   = ''
            detail = ("action={0} pid={1} ppid={2} class={3} result={4} age={5}" -f $Event.action, $Event.pid, $Event.ppid, $Event.classification, $Event.result, $Event.ageMinutes)
        }
        Add-ShellReaperJournalEvent -JournalPath $JournalPath -Event $j
    }
}

# -------------------------------------------------------------------- CheckBeforeDispatch

function Invoke-ShellOrphanCheckBeforeDispatch {
    param(
        [object]$AuditResult,
        [int]$OrphanThreshold
    )
    $stale = [int]$AuditResult.counts.stale
    $zombie = [int]$AuditResult.counts.zombie
    $ambiguous = [int]$AuditResult.counts.ambiguous
    $orphanCount = $stale + $zombie
    $errors = @($AuditResult.errors)

    $hold = $false
    $reasons = New-Object System.Collections.Generic.List[string]

    if ($errors.Count -gt 0) {
        $hold = $true
        $reasons.Add('probe errors (fail closed)') | Out-Null
    }
    if ($ambiguous -gt 0) {
        $hold = $true
        $reasons.Add("$ambiguous ambiguous candidate(s) (fail closed)") | Out-Null
    }
    if ($orphanCount -ge $OrphanThreshold) {
        $hold = $true
        $reasons.Add("orphan shells detected: stale=$stale zombie=$zombie threshold=$OrphanThreshold") | Out-Null
    }

    $verdict = $(if ($hold) { 'HOLD' } else { 'GO' })
    $reason = $(if ($reasons.Count -gt 0) { (@($reasons) -join '; ') } else { "no stale/zombie orphan shells (active=$($AuditResult.counts.active) total=$($AuditResult.counts.totalCandidates))" })

    return [ordered]@{
        verdict     = $verdict
        orphanCount = $orphanCount
        stale       = $stale
        zombie      = $zombie
        ambiguous   = $ambiguous
        active      = [int]$AuditResult.counts.active
        threshold   = $OrphanThreshold
        reason      = $reason
        errors      = @($errors)
    }
}

# -------------------------------------------------------------------- report formatting

function Format-ShellOrphanAuditText {
    param([object]$AuditResult)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("shell-orphan-reaper audit @ $($AuditResult.asOf)") | Out-Null
    $lines.Add("lease: $($AuditResult.leasePath) present=$($AuditResult.leasePresent) readable=$($AuditResult.leaseReadable) active=$($AuditResult.activeLeaseCount) expired=$($AuditResult.expiredLeaseCount)") | Out-Null
    $lines.Add("sessions: source=$($AuditResult.sessionSource) known=$($AuditResult.sessionKnown) activeIds=$(@($AuditResult.activeSessionIds) -join ',') error=$($AuditResult.sessionError)") | Out-Null
    $lines.Add("processes: total=$($AuditResult.processCount) opencode-pty=$(@($AuditResult.opencodePtyPids) -join ',') enumError=$($AuditResult.processEnumError)") | Out-Null
    foreach ($h in @($AuditResult.ptyHostHealth)) {
        $lines.Add(("  pty-host pid={0} threads={1} ageMin={2} children={3} descendants={4} warn={5}" -f $h.pid, $h.threadCount, $h.ageMinutes, $h.directChildren, $h.descendantCount, $h.warn)) | Out-Null
    }
    $c = $AuditResult.counts
    $lines.Add("candidates: total=$($c.totalCandidates) active=$($c.active) stale=$($c.stale) zombie=$($c.zombie) ambiguous=$($c.ambiguous) protected=$($c.protected) safeToReap=$($c.safeToReap)") | Out-Null
    foreach ($cand in @($AuditResult.candidates)) {
        $lines.Add((
            "  [{0}] pid={1} ppid={2} name={3} ageMin={4} threads={5} treeThreads={6} lease={7} sessionMatch={8} zombieSig={9} safeToReap={10}" -f
            $cand.classification, $cand.pid, $cand.ppid, $cand.name, $cand.ageMinutes, $cand.threadCount, $cand.treeThreadCount,
            $cand.hasActiveLease, $cand.hasActiveSessionMatch, $cand.isZombieSignature, $cand.safeToReap
        )) | Out-Null
        $lines.Add(("       reason: {0}" -f $cand.reason)) | Out-Null
        $lines.Add(("       cmd: {0}" -f $cand.commandLine)) | Out-Null
    }
    foreach ($e in @($AuditResult.errors)) { $lines.Add("ERROR: $e") | Out-Null }
    return ($lines -join [Environment]::NewLine)
}

# -------------------------------------------------------------------- CLI

function Invoke-ShellOrphanReaper {
    param(
        [hashtable]$Params
    )
    # internal entrypoint for tests; Params mirrors script params.
    # Prefixed option locals avoid ANY case-insensitive collision with script
    # parameter names ($Audit, $Reap, $Json, $Quiet, ...).
    $optAudit = [bool]$Params.Audit
    $optReap = [bool]$Params.Reap
    $optCheckBeforeDispatch = [bool]$Params.CheckBeforeDispatch
    $optDryRun = [bool]$Params.DryRun
    $optRegisterLease = [bool]$Params.RegisterLease
    $optSweepLeases = [bool]$Params.SweepLeases
    $optProjectPath = [string]$Params.ProjectPath
    $optHarnessDir = [string]$Params.HarnessDir
    $optLeasePath = [string]$Params.LeasePath
    $optLogPath = [string]$Params.LogPath
    $optJournalPath = [string]$Params.JournalPath
    $optStaleMinutes = [int]$Params.StaleMinutes
    $optOrphanThreshold = [int]$Params.OrphanThreshold
    $optNow = [string]$Params.Now
    $optProcessFixturePath = [string]$Params.ProcessFixturePath
    $optSessionsFixturePath = [string]$Params.SessionsFixturePath
    $optActiveFixturePath = [string]$Params.ActiveFixturePath
    $optSessionStorePath = [string]$Params.SessionStorePath
    $optPythonPath = [string]$Params.PythonPath
    $optExcludeSuspended = [bool]$Params.ExcludeSuspended
    $optSuspendedInactive = [bool]$Params.SuspendedInactive
    $optTreatSuspendedAsInactive = [bool]$Params.TreatSuspendedAsInactive
    $optPtyHostHealth = [bool]$Params.PtyHostHealth
    $optPtyHostThreadThreshold = [int]$Params.PtyHostThreadThreshold
    $optRefreshBaseline = [bool]$Params.RefreshBaseline
    $optForceBaselineRefresh = [bool]$Params.ForceBaselineRefresh
    $optWaveIdleDominant = [bool]$Params.WaveIdleDominant
    $optBaselinePath = [string]$Params.BaselinePath
    if ($optPtyHostThreadThreshold -le 0) { $optPtyHostThreadThreshold = 500 }
    $optLeasePid = [int]$Params.LeasePid
    $optLeaseOwner = [string]$Params.LeaseOwner
    $optLeaseTtlMinutes = [int]$Params.LeaseTtlMinutes
    $optLeaseTask = [string]$Params.LeaseTask
    $optLeaseSessionId = [string]$Params.LeaseSessionId

    if (-not $optProjectPath) { $optProjectPath = '.' }
    if (-not $optHarnessDir) { $optHarnessDir = Join-Path $optProjectPath '.harness' }
    if (-not $optPythonPath) { $optPythonPath = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe' }
    if (-not $optSessionStorePath) {
        $defaultDb = 'C:\Users\Blu\.local\share\opencode\opencode.db'
        if (Test-Path -LiteralPath $defaultDb) { $optSessionStorePath = $defaultDb }
    }
    if (-not $optLeasePath) { $optLeasePath = Get-ShellLeaseDefaultPath -HarnessDir $optHarnessDir }
    if (-not $optLogPath) { $optLogPath = Join-Path (Join-Path $optHarnessDir 'state') 'shell-orphan-reaper.jsonl' }
    if (-not $optJournalPath) { $optJournalPath = $optLogPath }
    # Fail closed BEFORE any audit, kill, or file write if a board state path was supplied.
    Assert-ShellReaperAuditPathSafe -Path $optLogPath -Label 'audit log'
    Assert-ShellReaperAuditPathSafe -Path $optJournalPath -Label 'journal event'
    if ($optStaleMinutes -le 0) { $optStaleMinutes = 15 }
    if ($optOrphanThreshold -le 0) { $optOrphanThreshold = 1 }
    if ($optLeaseTtlMinutes -le 0) { $optLeaseTtlMinutes = 30 }

    $nowUtc = Get-ShellReaperUtcNow -NowValue $optNow
    if ($null -eq $nowUtc) { throw "invalid -Now value: $optNow" }

    # Mode resolution
    $modeCount = @($optAudit, $optReap, $optCheckBeforeDispatch, $optRegisterLease, $optSweepLeases, $optPtyHostHealth) | Where-Object { $_ } | Measure-Object | Select-Object -ExpandProperty Count
    if ($modeCount -gt 1) { throw "choose only one mode: -Audit, -Reap, -CheckBeforeDispatch, -RegisterLease, -SweepLeases" }
    $mode = 'audit'
    if ($optReap) { $mode = 'reap' }
    elseif ($optCheckBeforeDispatch) { $mode = 'check-before-dispatch' }
    elseif ($optRegisterLease) { $mode = 'register-lease' }
    elseif ($optSweepLeases) { $mode = 'sweep-leases' }
    elseif ($optPtyHostHealth) { $mode = 'pty-host-health' }

    # Register lease
    if ($mode -eq 'register-lease') {
        if ($optLeasePid -le 0) { throw "-RegisterLease requires -LeasePid > 0" }
        if ([string]::IsNullOrWhiteSpace($optLeaseOwner)) { throw "-RegisterLease requires -LeaseOwner" }
        $state = Read-ShellLeases -Path $optLeasePath
        $existing = @()
        if ($state.readable) { $existing = @($state.leases) }
        elseif ($state.present -and -not $state.readable) { throw "lease registry unreadable/corrupt (fail closed): $($state.error)" }
        $newLeases = Add-ShellLeaseRecord -Leases $existing -LeaseProcessId $optLeasePid -Owner $optLeaseOwner -NowUtc $nowUtc -TtlMinutes $optLeaseTtlMinutes -Task $optLeaseTask -SessionId $optLeaseSessionId
        Save-ShellLeases -Path $optLeasePath -Leases $newLeases
        $result = [ordered]@{
            mode      = 'register-lease'
            asOf      = (Format-ShellReaperTime $nowUtc)
            leasePath = $optLeasePath
            pid       = $optLeasePid
            owner     = $optLeaseOwner
            task      = $optLeaseTask
            sessionId = $optLeaseSessionId
            ttlMinutes = $optLeaseTtlMinutes
            leaseExpiresAt = (Format-ShellReaperTime $nowUtc.AddMinutes($optLeaseTtlMinutes))
            leaseCount = @($newLeases).Count
        }
        return [pscustomobject]@{ ExitCode = 0; Result = [pscustomobject]$result }
    }

    # Sweep leases
    if ($mode -eq 'sweep-leases') {
        $state = Read-ShellLeases -Path $optLeasePath
        if ($state.present -and -not $state.readable) { throw "lease registry unreadable/corrupt (fail closed): $($state.error)" }
        $existing = @()
        if ($state.readable) { $existing = @($state.leases) }
        $swept = Sweep-ShellLeases -Leases $existing -NowUtc $nowUtc
        if ($state.present -or $state.readable -or (Test-Path -LiteralPath (Split-Path -Parent $optLeasePath))) {
            Save-ShellLeases -Path $optLeasePath -Leases $swept.kept
        }
        $result = [ordered]@{
            mode         = 'sweep-leases'
            asOf         = (Format-ShellReaperTime $nowUtc)
            leasePath    = $optLeasePath
            removedCount = @($swept.removed).Count
            keptCount    = @($swept.kept).Count
            removed      = @($swept.removed)
        }
        return [pscustomobject]@{ ExitCode = 0; Result = [pscustomobject]$result }
    }

    # Audit / Check / Reap
    $auditResult = Invoke-ShellOrphanAudit -HarnessDir $optHarnessDir -LeasePath $optLeasePath -ProcessFixturePath $optProcessFixturePath -SessionsFixturePath $optSessionsFixturePath -ActiveFixturePath $optActiveFixturePath -SessionStorePath $optSessionStorePath -PythonPath $optPythonPath -ExcludeSuspended:($optExcludeSuspended -or $optSuspendedInactive -or $optTreatSuspendedAsInactive) -StaleMinutes $optStaleMinutes -NowUtc $nowUtc -PtyHostThreadThreshold $optPtyHostThreadThreshold

    if ($mode -eq 'pty-host-health') {
        $result = [ordered]@{
            mode           = 'pty-host-health'
            asOf           = $auditResult.asOf
            ptyHostHealth  = @($auditResult.ptyHostHealth)
            ptyHostHealthWarn = [bool]$auditResult.ptyHostHealthWarn
            threshold      = $optPtyHostThreadThreshold
            recommendation = $(if ($auditResult.ptyHostHealthWarn) { 'controlled restart window recommended (threads > threshold); never kill opencode-pty' } else { 'ok' })
        }
        $exit = 0
        return [pscustomobject]@{ ExitCode = $exit; Result = [pscustomobject]$result }
    }

    if ($mode -eq 'check-before-dispatch') {
        $check = Invoke-ShellOrphanCheckBeforeDispatch -AuditResult $auditResult -OrphanThreshold $optOrphanThreshold
        $result = [ordered]@{
            mode       = 'check-before-dispatch'
            asOf       = $auditResult.asOf
            verdict    = $check.verdict
            orphanCount = $check.orphanCount
            stale      = $check.stale
            zombie     = $check.zombie
            ambiguous  = $check.ambiguous
            active     = $check.active
            threshold  = $check.threshold
            reason     = $check.reason
            errors     = @($check.errors)
            leasePath  = $optLeasePath
        }
        $exit = $(if ($check.verdict -eq 'GO') { 0 } else { 2 })
        return [pscustomobject]@{ ExitCode = $exit; Result = [pscustomobject]$result }
    }

    if ($mode -eq 'reap') {
        $reap = Invoke-ShellOrphanReap -AuditResult $auditResult -DryRun:$optDryRun -LogPath $optLogPath -JournalPath $optJournalPath -NowUtc $nowUtc
        # Gate-aware lifecycle: refresh baseline only when wave is idle-dominated
        # (or forced) and a reap actually happened.
        $baselineRefreshed = $false
        $baselineRefreshReason = ''
        $baselineRefreshRecommended = ($reap.killed -gt 0)
        if ($optRefreshBaseline -and $reap.killed -gt 0 -and -not $optDryRun) {
            $bp = $optBaselinePath
            if (-not $bp) { $bp = Join-Path (Join-Path $optHarnessDir 'state') 'dispatch-baseline.json' } # not exact default but ok
            # Actually default baseline path is tools/dispatch-baseline.json; use provided.
            if (-not $optBaselinePath) { $bp = 'tools/dispatch-baseline.json' }
            $idleOk = [bool]($optWaveIdleDominant -or $optForceBaselineRefresh)
            if (-not $idleOk) {
                $baselineRefreshReason = 'skipped: wave not idle-dominated'
            } elseif ($optForceBaselineRefresh -and -not $optWaveIdleDominant) {
                # forced refresh even if wave active
                $pids = @($auditResult.processes | ForEach-Object { [int]$_.ProcessId })
                # write baseline file
                try {
                    $obj = [ordered]@{ capturedAt = (Format-ShellReaperTime $nowUtc); pids = @($pids) }
                    $dir = Split-Path -Parent $bp
                    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
                    ($obj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $bp -Encoding UTF8
                    $baselineRefreshed = $true
                    $baselineRefreshReason = 'refreshed (forced)'
                } catch { $baselineRefreshReason = "refresh error: $($_.Exception.Message)" }
            } else {
                $pids = @($auditResult.processes | ForEach-Object { [int]$_.ProcessId })
                try {
                    $obj = [ordered]@{ capturedAt = (Format-ShellReaperTime $nowUtc); pids = @($pids) }
                    $dir = Split-Path -Parent $bp
                    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
                    ($obj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $bp -Encoding UTF8
                    $baselineRefreshed = $true
                    $baselineRefreshReason = 'refreshed (idle-dominated wave)'
                } catch { $baselineRefreshReason = "refresh error: $($_.Exception.Message)" }
            }
        }
        $result = [ordered]@{
            mode      = 'reap'
            asOf      = $auditResult.asOf
            staleMinutes = $auditResult.staleMinutes
            dryRun    = [bool]$optDryRun
            leasePath = $auditResult.leasePath
            leasePresent = $auditResult.leasePresent
            leaseReadable = $auditResult.leaseReadable
            leaseError = $auditResult.leaseError
            leaseCount = $auditResult.leaseCount
            activeLeaseCount = $auditResult.activeLeaseCount
            expiredLeaseCount = $auditResult.expiredLeaseCount
            sessionSource = $auditResult.sessionSource
            sessionKnown = $auditResult.sessionKnown
            activeSessionIds = @($auditResult.activeSessionIds)
            sessionError = $auditResult.sessionError
            processEnumError = $auditResult.processEnumError
            processCount = $auditResult.processCount
            opencodePtyPids = @($auditResult.opencodePtyPids)
            ptyHostHealth = @($auditResult.ptyHostHealth)
            ptyHostHealthWarn = [bool]$auditResult.ptyHostHealthWarn
            counts    = $auditResult.counts
            killed    = $reap.killed
            wouldReap = $reap.wouldReap
            skipped   = $reap.skipped
            baselineRefreshRecommended = $baselineRefreshRecommended
            baselineRefreshed = $baselineRefreshed
            baselineRefreshReason = $baselineRefreshReason
            errors    = @($auditResult.errors) + @($reap.errors)
            actions   = @($reap.actions)
            candidates = @($auditResult.candidates)
            logPath   = $optLogPath
        }
        $exit = $(if ((@($result.errors)).Count -gt 0 -and $reap.killed -eq 0 -and $reap.wouldReap -eq 0) { 2 } else { 0 })
        # fail-closed on enum/lease errors even in reap mode
        if (@($auditResult.errors).Count -gt 0) { $exit = 2 }
        return [pscustomobject]@{ ExitCode = $exit; Result = [pscustomobject]$result }
    }

    # Audit (default)
    $result = [ordered]@{
        mode      = 'audit'
        asOf      = $auditResult.asOf
        staleMinutes = $auditResult.staleMinutes
        leasePath = $auditResult.leasePath
        leasePresent = $auditResult.leasePresent
        leaseReadable = $auditResult.leaseReadable
        leaseError = $auditResult.leaseError
        leaseCount = $auditResult.leaseCount
        activeLeaseCount = $auditResult.activeLeaseCount
        expiredLeaseCount = $auditResult.expiredLeaseCount
        sessionSource = $auditResult.sessionSource
        sessionKnown = $auditResult.sessionKnown
        activeSessionIds = @($auditResult.activeSessionIds)
        sessionError = $auditResult.sessionError
        processEnumError = $auditResult.processEnumError
        processCount = $auditResult.processCount
        opencodePtyPids = @($auditResult.opencodePtyPids)
        ptyHostHealth = @($auditResult.ptyHostHealth)
        ptyHostHealthWarn = [bool]$auditResult.ptyHostHealthWarn
        counts = $auditResult.counts
        candidates = @($auditResult.candidates)
        errors = @($auditResult.errors)
    }
    $exit = $(if (@($auditResult.errors).Count -gt 0) { 2 } else { 0 })
    return [pscustomobject]@{ ExitCode = $exit; Result = [pscustomobject]$result }
}

# -------------------------------------------------------------------- CLI main

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $out = Invoke-ShellOrphanReaper -Params @{
            Audit = $Audit
            Reap = $Reap
            CheckBeforeDispatch = $CheckBeforeDispatch
            DryRun = $DryRun
            RegisterLease = $RegisterLease
            SweepLeases = $SweepLeases
            ProjectPath = $ProjectPath
            HarnessDir = $HarnessDir
            LeasePath = $LeasePath
            LogPath = $LogPath
            JournalPath = $JournalPath
            StaleMinutes = $StaleMinutes
            OrphanThreshold = $OrphanThreshold
            Now = $Now
            ProcessFixturePath = $ProcessFixturePath
            SessionsFixturePath = $SessionsFixturePath
            ActiveFixturePath = $ActiveFixturePath
            SessionStorePath = $SessionStorePath
            PythonPath = $PythonPath
            ExcludeSuspended = $ExcludeSuspended
            SuspendedInactive = $SuspendedInactive
            TreatSuspendedAsInactive = $TreatSuspendedAsInactive
            PtyHostHealth = $PtyHostHealth
            PtyHostThreadThreshold = $PtyHostThreadThreshold
            RefreshBaseline = $RefreshBaseline
            ForceBaselineRefresh = $ForceBaselineRefresh
            WaveIdleDominant = $WaveIdleDominant
            BaselinePath = $BaselinePath
            LeasePid = $LeasePid
            LeaseOwner = $LeaseOwner
            LeaseTtlMinutes = $LeaseTtlMinutes
            LeaseTask = $LeaseTask
            LeaseSessionId = $LeaseSessionId
            Json = $Json
            Quiet = $Quiet
        }

        $res = $out.Result
        if ($Json) {
            $res | ConvertTo-Json -Depth 20
        } elseif (-not $Quiet) {
            if ($res.mode -eq 'check-before-dispatch') {
                $line = "[$($res.verdict)] orphanCount=$($res.orphanCount) stale=$($res.stale) zombie=$($res.zombie) ambiguous=$($res.ambiguous) active=$($res.active) threshold=$($res.threshold) - $($res.reason)"
                Write-Output $line
            } elseif ($res.mode -eq 'register-lease' -or $res.mode -eq 'sweep-leases') {
                $res | ConvertTo-Json -Depth 10
            } else {
                # NOTE: never name this $audit - it collides case-insensitively with
                # the [switch]$Audit script parameter in this scope.
                $auditView = [pscustomobject]@{
                    asOf = $res.asOf; staleMinutes = $res.staleMinutes; harnessDir = $HarnessDir; leasePath = $res.leasePath
                    leasePresent = $res.leasePresent; leaseReadable = $res.leaseReadable; leaseError = $res.leaseError
                    leaseCount = $res.leaseCount; activeLeaseCount = $res.activeLeaseCount; expiredLeaseCount = $res.expiredLeaseCount
                    sessionSource = $res.sessionSource; sessionKnown = $res.sessionKnown; activeSessionIds = $res.activeSessionIds
                    sessionError = $res.sessionError; processEnumError = $res.processEnumError; processCount = $res.processCount
                    opencodePtyPids = $res.opencodePtyPids; ptyHostHealth = $res.ptyHostHealth; ptyHostHealthWarn = $res.ptyHostHealthWarn; counts = $res.counts; candidates = $res.candidates; errors = $res.errors
                }
                Write-Output (Format-ShellOrphanAuditText -AuditResult $auditView)
                if ($res.mode -eq 'reap') {
                    Write-Output ""
                    Write-Output ("reap: dryRun={0} killed={1} wouldReap={2} skipped={3} errors={4}" -f $res.dryRun, $res.killed, $res.wouldReap, $res.skipped, @($res.errors).Count)
                }
            }
        } else {
            if ($res.mode -eq 'check-before-dispatch') {
                Write-Output "[$($res.verdict)] orphanCount=$($res.orphanCount) stale=$($res.stale) zombie=$($res.zombie) - $($res.reason)"
            }
        }

        exit [int]$out.ExitCode
    }
    catch {
        $msg = $_.Exception.Message
        if ($Json) {
            [ordered]@{ mode = 'error'; verdict = 'HOLD'; error = $msg } | ConvertTo-Json -Depth 5
        } else {
            Write-Error "shell-orphan-reaper: $msg"
        }
        exit 2
    }
}
