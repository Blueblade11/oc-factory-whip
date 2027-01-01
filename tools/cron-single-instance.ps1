#Requires -Version 5.1
<#
.SYNOPSIS
    Shared deterministic cron-safety guard for zero-token cron jobs (T1174).

.DESCRIPTION
    Small, dependency-free helper used by the zero-token `*/5` crons
    (merge-queue.ps1, swarm-idle-guard.ps1; docs/workflow/swarm-idle-drain.md).

    It enforces two invariants:
      1. Single instance - a cron never starts a second copy of itself while an
         earlier invocation is still running. The lock is a JSON metadata file
         published atomically (temp file + File.Move) under the lock directory;
         stale locks expire crash-safely (see below).
      2. CI-in-progress gate - Get-PrCiInProgress / Test-PrCiInProgress report
         whether any open PR CI check is still pending/queued/in-progress, so a
         base update is never performed while PR CI is running. The CLI -CiGate
         switch skips the whole run while CI is busy (fail-closed on unknown
         CI state).

    Lock files live in <LockDir>/<Name>.lock. Default LockDir:
    $env:OC_CRON_LOCK_DIR, else <repo>/.harness/cron-locks (repo = parent of
    this tool's directory).

    Lock metadata (JSON): name, pid, processStartUtc, host, startedAtUtc,
    token, script.

    Stale-lock expiry (crash-safe, deterministic):
      - unreadable/corrupt/empty metadata       -> stale-invalid-metadata
      - owner process gone (pid missing or the
        process start time differs: PID reuse)  -> stale-owner-dead
      - lock age > -StaleAfterSec               -> stale-expired (hung owner)
    A stale lock is removed only when the current file token still equals the
    token that was judged stale; release removes the lock only when the token
    still equals the caller's own token, so a stolen lock is never deleted.

    Dot-source to reuse the functions (dot-source before declaring your own
    script variables, or save values: the param block runs in caller scope):
        . ./tools/cron-single-instance.ps1
        $lock = Enter-CronSingleInstance -Name 'merge-queue' -StaleAfterSec 900
        if (-not $lock.Acquired) { exit 0 }   # earlier run still in progress
        try { ... } finally { Exit-CronSingleInstance -Lock $lock }

    CLI wrapper (exact cron command; see docs/workflow/swarm-idle-drain.md):
        pwsh -NoProfile -File tools/cron-single-instance.ps1 -Name merge-queue `
            -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip `
            -Script tools/merge-queue.ps1

    Exit codes (CLI):
      0  wrapped script succeeded, or the run was skipped (lock held, CI busy)
      N  wrapped script exit code when it ran and failed
      2  usage / IO error
      3  -Status: lock held by a live owner (free / stale = 0)

    Windows PowerShell 5.1 and PowerShell 7 compatible (no ternary, no ??,
    no -AsHashtable, no Join-Path -AdditionalChildPath).
#>
[CmdletBinding()]
param(
    [string]$Name = '',
    [int]$StaleAfterSec = 900,
    [string]$LockDir = '',
    [string]$Script = '',
    [string[]]$ScriptArgs = @(),
    [string]$Repo = '',
    [switch]$CiGate,
    [string]$RollupJson = '',
    [string]$RollupFile = '',
    [switch]$Status,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:CronLockHelperDir = $PSScriptRoot
$script:CronLockDefaultStaleAfterSec = 900
$script:CronLockNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
$script:CronLockPendingStatuses = @('IN_PROGRESS', 'QUEUED', 'PENDING', 'WAITING', 'REQUESTED', 'EXPECTED')

function Get-CronLockRoot {
    param([string]$LockDir = '')
    if (-not [string]::IsNullOrWhiteSpace($LockDir)) {
        return [System.IO.Path]::GetFullPath($LockDir)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:OC_CRON_LOCK_DIR)) {
        return [System.IO.Path]::GetFullPath($env:OC_CRON_LOCK_DIR)
    }
    $repoRoot = Split-Path -Parent $script:CronLockHelperDir
    return [System.IO.Path]::GetFullPath((Join-Path $repoRoot '.harness\cron-locks'))
}

function Assert-CronLockName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { throw 'cron lock name is required' }
    if ($Name -notmatch $script:CronLockNamePattern) {
        throw "invalid cron lock name '$Name' (allowed: letters, digits, '.', '_', '-')"
    }
}

function Get-CronLockPath {
    param([Parameter(Mandatory = $true)][string]$Name, [string]$LockDir = '')
    Assert-CronLockName -Name $Name
    return (Join-Path (Get-CronLockRoot -LockDir $LockDir) ($Name + '.lock'))
}

function Read-CronLockMetadata {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { return $null }
        if (-not (@($obj.PSObject.Properties.Name) -contains 'token')) { return $null }
        if ([string]::IsNullOrWhiteSpace([string]$obj.token)) { return $null }
        return $obj
    }
    catch { return $null }
}

function ConvertTo-CronUtcDateTime {
    # Accepts an ISO-8601 UTC string (PS5.1 ConvertFrom-Json) or an already
    # converted [datetime] (PS7 ConvertFrom-Json auto-converts ISO strings),
    # and always returns a UTC [datetime] (or $null).
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        $d = [datetime]$Value
        if ($d.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($d, [System.DateTimeKind]::Utc) }
        return $d.ToUniversalTime()
    }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try {
        $d = [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        if ($d.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($d, [System.DateTimeKind]::Utc) }
        return $d.ToUniversalTime()
    }
    catch { return $null }
}

function Get-CronLockStartedUtc {
    param($Metadata, [string]$LockPath = '')
    if ($null -ne $Metadata) {
        $names = @($Metadata.PSObject.Properties.Name)
        if ($names -contains 'startedAtUtc') {
            $d = ConvertTo-CronUtcDateTime -Value $Metadata.startedAtUtc
            if ($null -ne $d) { return $d }
        }
    }
    if ($LockPath -and (Test-Path -LiteralPath $LockPath -PathType Leaf)) {
        try { return (Get-Item -LiteralPath $LockPath).LastWriteTimeUtc } catch { }
    }
    return $null
}

function Test-CronLockOwnerAlive {
    param(
        [Parameter(Mandatory = $true)]$Metadata,
        [scriptblock]$ProcessProbe = $null
    )
    if ($ProcessProbe) { return [bool](& $ProcessProbe $Metadata) }
    $pidValue = 0
    try { $pidValue = [int]$Metadata.pid } catch { return $false }
    if ($pidValue -le 0) { return $false }
    $proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $false }
    $names = @($Metadata.PSObject.Properties.Name)
    if ($names -contains 'processStartUtc') {
        $recorded = ConvertTo-CronUtcDateTime -Value $Metadata.processStartUtc
        if ($null -ne $recorded) {
            try {
                $actual = $proc.StartTime.ToUniversalTime()
                if ([Math]::Abs(($actual - $recorded).TotalSeconds) -gt 5) { return $false }
            }
            catch { }
        }
    }
    return $true
}

function Get-CronLockStaleReason {
    # Returns '' when the lock is held by a live, unexpired owner; otherwise a
    # deterministic stale reason (stale-invalid-metadata | stale-owner-dead |
    # stale-expired). Read-only.
    param(
        $Metadata,
        [Parameter(Mandatory = $true)][string]$LockPath,
        [int]$StaleAfterSec = 900,
        [datetime]$Now = [datetime]::UtcNow,
        [scriptblock]$ProcessProbe = $null
    )
    if ($null -eq $Metadata) { return 'stale-invalid-metadata' }
    $started = Get-CronLockStartedUtc -Metadata $Metadata -LockPath $LockPath
    if ($null -eq $started) { return 'stale-invalid-metadata' }
    $ageSec = ($Now.ToUniversalTime() - $started).TotalSeconds
    if ($ageSec -gt $StaleAfterSec) { return 'stale-expired' }
    if ($ProcessProbe) {
        if (-not (Test-CronLockOwnerAlive -Metadata $Metadata -ProcessProbe $ProcessProbe)) { return 'stale-owner-dead' }
        return ''
    }
    $sameHost = $true
    $names = @($Metadata.PSObject.Properties.Name)
    if (($names -contains 'host') -and -not [string]::IsNullOrWhiteSpace([string]$Metadata.host) -and -not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) {
        $sameHost = ([string]$Metadata.host -ieq $env:COMPUTERNAME)
    }
    if ($sameHost) {
        if (-not (Test-CronLockOwnerAlive -Metadata $Metadata)) { return 'stale-owner-dead' }
    }
    return ''
}

function Get-CronLockStatus {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$LockDir = '',
        [int]$StaleAfterSec = 900,
        [datetime]$Now = [datetime]::UtcNow,
        [scriptblock]$ProcessProbe = $null
    )
    Assert-CronLockName -Name $Name
    $root = Get-CronLockRoot -LockDir $LockDir
    $path = Join-Path $root ($Name + '.lock')
    $exists = Test-Path -LiteralPath $path -PathType Leaf
    $meta = $null
    $staleReason = ''
    if ($exists) {
        $meta = Read-CronLockMetadata -Path $path
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $exists = $false
            $meta = $null
        }
        else {
            $staleReason = Get-CronLockStaleReason -Metadata $meta -LockPath $path -StaleAfterSec $StaleAfterSec -Now $Now -ProcessProbe $ProcessProbe
        }
    }
    $held = $exists -and ([string]::IsNullOrEmpty($staleReason))
    $reason = 'free'
    if ($held) { $reason = 'held' }
    elseif ($exists) { $reason = $staleReason }
    $ageSec = 0.0
    if ($exists) {
        $started = Get-CronLockStartedUtc -Metadata $meta -LockPath $path
        if ($null -ne $started) { $ageSec = [Math]::Round(($Now.ToUniversalTime() - $started).TotalSeconds, 3) }
    }
    return [pscustomobject]@{
        Name       = $Name
        LockPath   = $path
        Exists     = [bool]$exists
        Held       = [bool]$held
        Reason     = $reason
        AgeSeconds = [double]$ageSec
        Holder     = $meta
    }
}

function Enter-CronSingleInstance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [int]$StaleAfterSec = 900,
        [string]$LockDir = '',
        [datetime]$Now = [datetime]::UtcNow,
        [scriptblock]$ProcessProbe = $null,
        [int]$MaxAttempts = 5,
        [string]$OwnerScript = ''
    )
    Assert-CronLockName -Name $Name
    if ($StaleAfterSec -lt 1) { throw 'StaleAfterSec must be >= 1' }
    if ($MaxAttempts -lt 1) { throw 'MaxAttempts must be >= 1' }
    $root = Get-CronLockRoot -LockDir $LockDir
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        New-Item -ItemType Directory -Path $root -Force | Out-Null
    }
    $path = Join-Path $root ($Name + '.lock')
    $token = ([guid]::NewGuid()).ToString()
    $utcNow = $Now.ToUniversalTime()
    $procStart = ''
    try { $procStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o') } catch { $procStart = '' }
    $meta = [ordered]@{
        name            = $Name
        pid             = $PID
        processStartUtc = $procStart
        host            = $env:COMPUTERNAME
        startedAtUtc    = $utcNow.ToString('o')
        token           = $token
        script          = $OwnerScript
    }
    $json = $meta | ConvertTo-Json -Compress -Depth 4
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $attempt = 0
    $lastStale = ''
    while ($attempt -lt $MaxAttempts) {
        $attempt++
        $tmp = Join-Path $root ('.' + $Name + '.' + $token + '.tmp')
        try {
            [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
            $moved = $false
            try {
                [System.IO.File]::Move($tmp, $path)
                $moved = $true
            }
            catch [System.IO.IOException] {
                # destination already exists (or is being replaced) - inspect it
                $moved = $false
            }
            if ($moved) {
                return [pscustomobject]@{
                    Acquired = $true
                    Name     = $Name
                    LockPath = $path
                    LockDir  = $root
                    Token    = $token
                    Metadata = [pscustomobject]$meta
                    Holder   = $null
                    Reason   = 'acquired'
                }
            }
        }
        finally {
            if (Test-Path -LiteralPath $tmp) { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { } }
        }
        # Lock file exists: read its metadata and decide live vs stale.
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $metaBefore = Read-CronLockMetadata -Path $path
        if ($null -eq $metaBefore) {
            # Unreadable/corrupt/empty metadata is crash residue: confirm it is
            # still unreadable right before removing it (never remove a lock
            # that just became readable/valid).
            $again = Read-CronLockMetadata -Path $path
            if ($null -eq $again) {
                try { [System.IO.File]::Delete($path) } catch { }
                $lastStale = 'stale-invalid-metadata'
                continue
            }
            $metaBefore = $again
        }
        $reason = Get-CronLockStaleReason -Metadata $metaBefore -LockPath $path -StaleAfterSec $StaleAfterSec -Now $Now -ProcessProbe $ProcessProbe
        if ($reason -like 'stale-*') {
            $lastStale = $reason
            # Token re-check: only delete the lock we judged stale, never a
            # lock published by another contender in the meantime.
            $confirm = Read-CronLockMetadata -Path $path
            if ($null -ne $confirm -and ([string]$confirm.token -eq [string]$metaBefore.token)) {
                try { [System.IO.File]::Delete($path) } catch { }
            }
            continue
        }
        return [pscustomobject]@{
            Acquired = $false
            Name     = $Name
            LockPath = $path
            LockDir  = $root
            Token    = ''
            Metadata = $null
            Holder   = $metaBefore
            Reason   = 'held'
        }
    }
    return [pscustomobject]@{
        Acquired = $false
        Name     = $Name
        LockPath = $path
        LockDir  = $root
        Token    = ''
        Metadata = $null
        Holder   = (Read-CronLockMetadata -Path $path)
        Reason   = 'contended'
        StaleReason = $lastStale
    }
}

function Exit-CronSingleInstance {
    param([Parameter(Mandatory = $true)][AllowNull()]$Lock)
    if ($null -eq $Lock) { return $false }
    if (-not (@($Lock.PSObject.Properties.Name) -contains 'Acquired')) { return $false }
    if (-not $Lock.Acquired) { return $false }
    $path = [string]$Lock.LockPath
    $token = ([string]$Lock.Token)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $true }
    $current = Read-CronLockMetadata -Path $path
    if ($null -eq $current) { return $false }
    if ([string]$current.token -ne $token) { return $false }
    try { [System.IO.File]::Delete($path); return $true } catch { return $false }
}

function Get-PrCheckStateText {
    param($Check)
    if ($null -eq $Check) { return '' }
    $names = @($Check.PSObject.Properties.Name)
    foreach ($field in @('state', 'status', 'bucket', 'conclusion')) {
        if (($names -contains $field) -and -not [string]::IsNullOrWhiteSpace([string]$Check.$field)) {
            return ([string]$Check.$field)
        }
    }
    return ''
}

function Test-PrCheckPending {
    # True when a single check object (gh pr checks / gh pr list
    # statusCheckRollup entry) is still running or waiting to run.
    param($Check)
    if ($null -eq $Check) { return $false }
    $names = @($Check.PSObject.Properties.Name)
    if ($names -contains 'bucket') {
        if (([string]$Check.bucket).Trim().ToLowerInvariant() -eq 'pending') { return $true }
    }
    foreach ($field in @('status', 'state')) {
        if ($names -contains $field) {
            $v = ([string]$Check.$field).Trim().ToUpperInvariant()
            if ($script:CronLockPendingStatuses -contains $v) { return $true }
        }
    }
    return $false
}

function Get-PrCiInProgress {
    <#
    .SYNOPSIS
        Deterministic PR CI-in-progress probe for the base-update gate.
        Accepts gh JSON (gh pr list --json number,statusCheckRollup or
        gh pr checks --json), a file with that JSON, pre-parsed objects, or
        -Repo to run `gh pr list` itself. Fail-closed: unknown/unprobeable CI
        state reports InProgress = true with a non-empty ProbeError.
    #>
    [CmdletBinding()]
    param(
        [string]$RollupJson = '',
        [string]$RollupFile = '',
        [object[]]$Rollup = $null,
        [string]$Repo = '',
        [string]$GhExecutable = 'gh'
    )
    $items = @()
    $probeError = ''
    $source = ''
    if ($RollupJson -or $RollupFile -or ($null -ne $Rollup -and @($Rollup).Count -gt 0)) {
        $text = $RollupJson
        if ($RollupFile) {
            $source = 'file'
            try { $text = [System.IO.File]::ReadAllText($RollupFile) }
            catch { $probeError = "cannot read rollup file: $($_.Exception.Message)" }
        }
        else { $source = 'json' }
        if (-not $probeError) {
            if ($null -ne $Rollup -and @($Rollup).Count -gt 0) {
                $source = 'objects'
                $items = @($Rollup)
            }
            else {
                try {
                    $parsed = $text | ConvertFrom-Json
                    if ($null -eq $parsed) { $items = @() } else { $items = @($parsed) }
                }
                catch { $probeError = "invalid rollup JSON: $($_.Exception.Message)" }
            }
        }
    }
    elseif ($Repo) {
        $source = 'gh'
        $savedEap = $ErrorActionPreference
        $raw = $null
        $code = 1
        try {
            $ErrorActionPreference = 'Continue'
            $ghArgs = @('pr', 'list', '--state', 'open', '--limit', '100', '--json', 'number,statusCheckRollup', '--repo', $Repo)
            $raw = & $GhExecutable @ghArgs 2>$null
            $code = $LASTEXITCODE
        }
        catch { $probeError = "gh probe failed: $($_.Exception.Message)" }
        finally { $ErrorActionPreference = $savedEap }
        if (-not $probeError) {
            if ($code -ne 0) { $probeError = "gh pr list --repo $Repo exited $code" }
            else {
                $text = (@($raw) -join "`n")
                if ([string]::IsNullOrWhiteSpace($text)) { $items = @() }
                else {
                    try {
                        $parsed = $text | ConvertFrom-Json
                        if ($null -eq $parsed) { $items = @() } else { $items = @($parsed) }
                    }
                    catch { $probeError = "invalid gh JSON: $($_.Exception.Message)" }
                }
            }
        }
    }
    else {
        $probeError = 'no CI rollup source (pass -RollupJson, -RollupFile, -Rollup or -Repo)'
    }
    $pending = @()
    if (-not $probeError) {
        foreach ($item in $items) {
            if ($null -eq $item) { continue }
            $names = @($item.PSObject.Properties.Name)
            if ($names -contains 'statusCheckRollup') {
                $prNumber = $null
                if ($names -contains 'number') { $prNumber = $item.number }
                foreach ($c in @($item.statusCheckRollup)) {
                    if ($null -eq $c) { continue }
                    if (Test-PrCheckPending -Check $c) {
                        $pending += [pscustomobject]@{ Pr = $prNumber; Name = [string]$c.name; State = (Get-PrCheckStateText -Check $c) }
                    }
                }
            }
            elseif (Test-PrCheckPending -Check $item) {
                $pending += [pscustomobject]@{ Pr = $null; Name = [string]$item.name; State = (Get-PrCheckStateText -Check $item) }
            }
        }
    }
    $inProgress = ($pending.Count -gt 0) -or (-not [string]::IsNullOrEmpty($probeError))
    return [pscustomobject]@{
        InProgress   = [bool]$inProgress
        PendingCount = [int]$pending.Count
        Pending      = $pending
        ProbeError   = $probeError
        Source       = $source
    }
}

function Test-PrCiInProgress {
    param(
        [string]$RollupJson = '',
        [string]$RollupFile = '',
        [object[]]$Rollup = $null,
        [string]$Repo = '',
        [string]$GhExecutable = 'gh'
    )
    $result = Get-PrCiInProgress @PSBoundParameters
    return [bool]$result.InProgress
}

function Resolve-CronScriptPath {
    param([Parameter(Mandatory = $true)][string]$ScriptPath)
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) { throw 'script path is required' }
    if ([System.IO.Path]::IsPathRooted($ScriptPath)) {
        if (Test-Path -LiteralPath $ScriptPath -PathType Leaf) { return [System.IO.Path]::GetFullPath($ScriptPath) }
        return ''
    }
    $repoRoot = Split-Path -Parent $script:CronLockHelperDir
    $candidate = Join-Path $repoRoot $ScriptPath
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return [System.IO.Path]::GetFullPath($candidate) }
    $cwdCandidate = Join-Path (Get-Location).Path $ScriptPath
    if (Test-Path -LiteralPath $cwdCandidate -PathType Leaf) { return [System.IO.Path]::GetFullPath($cwdCandidate) }
    return ''
}

function Split-CronArgumentString {
    # Splits one -ScriptArgs element into argv tokens (whitespace separated,
    # single/double quotes preserve spaces). Deterministic, no shell involved.
    param([string]$Text)
    $tokens = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return $tokens }
    $current = ''
    $quote = ''
    $started = $false
    $i = 0
    while ($i -lt $Text.Length) {
        $ch = $Text[$i]
        if ($quote) {
            if ($ch -eq $quote) { $quote = '' } else { $current += $ch }
            $i++
            continue
        }
        if ($ch -eq '"' -or $ch -eq "'") { $quote = [string]$ch; $started = $true; $i++; continue }
        if ([char]::IsWhiteSpace($ch)) {
            if ($started -or $current.Length -gt 0) { $tokens += $current; $current = ''; $started = $false }
            $i++
            continue
        }
        $current += $ch
        $i++
    }
    if ($started -or $current.Length -gt 0) { $tokens += $current }
    return $tokens
}

function Invoke-CronSingleInstanceCli {
    param(
        [string]$Name = '',
        [int]$StaleAfterSec = 900,
        [string]$LockDir = '',
        [string]$Script = '',
        [string[]]$ScriptArgs = @(),
        [string]$Repo = '',
        [bool]$CiGate = $false,
        [string]$RollupJson = '',
        [string]$RollupFile = '',
        [bool]$Status = $false,
        [bool]$Json = $false
    )
    $script:CronCliExitCode = 0
    if ([string]::IsNullOrWhiteSpace($Name)) {
        Write-Host 'cron-single-instance: ERROR - -Name is required'
        $script:CronCliExitCode = 2; return
    }
    try { Assert-CronLockName -Name $Name }
    catch { Write-Host ("cron-single-instance: ERROR - " + $_.Exception.Message); $script:CronCliExitCode = 2; return }
    if ($StaleAfterSec -lt 1) { Write-Host 'cron-single-instance: ERROR - -StaleAfterSec must be >= 1'; $script:CronCliExitCode = 2; return }

    if ($Status) {
        $st = Get-CronLockStatus -Name $Name -LockDir $LockDir -StaleAfterSec $StaleAfterSec
        if ($Json) { Write-Host ($st | ConvertTo-Json -Depth 6) }
        elseif ($st.Held) {
            $hp = ''
            if ($null -ne $st.Holder) { $hp = [string]$st.Holder.pid }
            Write-Host ("cron-single-instance: {0} held by pid {1} ({2:N1}s)" -f $st.Name, $hp, $st.AgeSeconds)
        }
        else { Write-Host ("cron-single-instance: {0} {1}" -f $st.Name, $st.Reason) }
        if ($st.Held) { $script:CronCliExitCode = 3 }
        return
    }

    if ([string]::IsNullOrWhiteSpace($Script)) {
        Write-Host 'cron-single-instance: ERROR - -Script <path> is required (or use -Status)'
        $script:CronCliExitCode = 2; return
    }
    $scriptFull = Resolve-CronScriptPath -ScriptPath $Script
    if ([string]::IsNullOrWhiteSpace($scriptFull)) {
        Write-Host ("cron-single-instance: ERROR - script not found: $Script")
        $script:CronCliExitCode = 2; return
    }

    if ($CiGate) {
        $ci = Get-PrCiInProgress -RollupJson $RollupJson -RollupFile $RollupFile -Repo $Repo
        if ($ci.InProgress) {
            if (-not [string]::IsNullOrEmpty($ci.ProbeError)) {
                $detail = 'ci-state-unknown (' + $ci.ProbeError + ')'
            }
            else {
                $detail = ('ci-in-progress (' + $ci.PendingCount + ' pending check(s))')
            }
            if ($Json) {
                Write-Host ([pscustomobject]@{ Action = 'skip'; Reason = 'ci-gate'; Name = $Name; Detail = $detail; Ci = $ci } | ConvertTo-Json -Depth 6)
            }
            else { Write-Host ("cron-single-instance: {0} skip - {1}" -f $Name, $detail) }
            return
        }
    }

    $lock = Enter-CronSingleInstance -Name $Name -StaleAfterSec $StaleAfterSec -LockDir $LockDir -OwnerScript $scriptFull
    if (-not $lock.Acquired) {
        $holderPid = ''
        if ($null -ne $lock.Holder) { $holderPid = [string]$lock.Holder.pid }
        if ($Json) {
            Write-Host ([pscustomobject]@{
                Action = 'skip'; Reason = 'lock-held'; Name = $Name; LockPath = $lock.LockPath
                HolderPid = $holderPid; StaleReason = [string]$lock.StaleReason; Detail = [string]$lock.Reason
            } | ConvertTo-Json -Depth 5)
        }
        else {
            Write-Host ("cron-single-instance: {0} skip - earlier run still in progress (pid {1}, lock {2})" -f $Name, $holderPid, $lock.LockPath)
        }
        return
    }

    $exitCode = 0
    $savedEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $hostExe = (Get-Process -Id $PID).Path
        $forward = @()
        foreach ($a in @($ScriptArgs)) {
            if ($null -eq $a) { continue }
            foreach ($tok in @(Split-CronArgumentString -Text ([string]$a))) { $forward += [string]$tok }
        }
        if ($scriptFull.ToLowerInvariant().EndsWith('.ps1')) {
            $childArgs = @('-NoProfile', '-File', $scriptFull) + $forward
            & $hostExe @childArgs
        }
        else {
            & $scriptFull @forward
        }
        $exitCode = $LASTEXITCODE
        if ($null -eq $exitCode) { $exitCode = 0 }
    }
    finally {
        $ErrorActionPreference = $savedEap
        [void](Exit-CronSingleInstance -Lock $lock)
    }
    $script:CronCliExitCode = [int]$exitCode
}

if ($MyInvocation.InvocationName -ne '.') {
    $code = 0
    try {
        $script:CronCliExitCode = 0
        Invoke-CronSingleInstanceCli -Name $Name -StaleAfterSec $StaleAfterSec -LockDir $LockDir `
            -Script $Script -ScriptArgs $ScriptArgs -Repo $Repo -CiGate ([bool]$CiGate) `
            -RollupJson $RollupJson -RollupFile $RollupFile -Status ([bool]$Status) -Json ([bool]$Json)
        $code = [int]$script:CronCliExitCode
    }
    catch {
        Write-Host ("cron-single-instance: ERROR - " + $_.Exception.Message)
        $code = 2
    }
    exit ([int]$code)
}
