<#
.SYNOPSIS
    Shared helpers for the orchestration state layer. Dot-source from other scripts.
.NOTES
    State layout (isolated per project under the shared global root):
      state/<project-id>/project.json        project registration
      state/<project-id>/ledger.jsonl        append-only audit log
      state/<project-id>/tasks/<task-id>/task.json     task state machine
      state/<project-id>/tasks/<task-id>/package.json  context package (orchestrator-written)
      state/<project-id>/tasks/<task-id>/result.json   specialist result (specialist-written)
      state/<project-id>/tasks/<task-id>/events.jsonl  append-only task events
      state/_global.lock                     single-holder GPU/delegation lock (file)
      state/_recovery.jsonl                  lock-recovery audit
#>

function Get-OrchRoot {
    return (Split-Path $PSScriptRoot -Parent)
}

function Get-Registry {
    $path = Join-Path (Get-OrchRoot) 'registry.json'
    if (-not (Test-Path $path)) { throw "registry.json not found at $path" }
    return (Get-Content $path -Raw | ConvertFrom-Json)
}

function Get-StateRoot {
    $reg = Get-Registry
    $root = $reg.policy.state_root
    if (-not (Test-Path $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    return $root
}

function Get-ProjectDir { param([Parameter(Mandatory)][string]$ProjectId)
    return (Join-Path (Get-StateRoot) $ProjectId)
}

function Get-TaskDir { param([Parameter(Mandatory)][string]$ProjectId, [Parameter(Mandatory)][string]$TaskId)
    return (Join-Path (Get-ProjectDir $ProjectId) (Join-Path 'tasks' $TaskId))
}

function Get-LockPath {
    $reg = Get-Registry
    return $reg.policy.lock.path
}

function Ensure-Dir { param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
}

function Get-UtcNow { return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }

function ConvertTo-UtcDateTime {
    # Normalize a timestamp read from persisted JSON to [DateTime] Kind=Utc.
    # PS 7's ConvertFrom-Json turns ISO-8601 'Z' strings into DateTime objects
    # (Kind=Utc, UTC wall clock); PS 5.1 returns plain strings. Feeding a DateTime
    # to [DateTime]::Parse coerces it through the culture ToString (dropping the
    # 'Z'), which re-parses as Kind=Unspecified and ToUniversalTime then shifts by
    # the local offset - observed as a -420 min lock age on a UTC-7 host, which
    # also made 'stale' unreachable and broke automatic orphan-lock recovery.
    param([Parameter(Mandatory)][object]$Value)
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().DateTime }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Utc) { return $Value }
        if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        # Unspecified: JSON 'Z' strings arrive as UTC wall clock (verified PS 7.6)
        return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
    }
    # String path (PS 5.1 / legacy records): DateTimeOffset.Parse honors 'Z' and
    # offsets; an offset-less string is taken as local, consistent with Get-UtcNow.
    return [DateTimeOffset]::Parse([string]$Value).UtcDateTime
}

function Read-JsonFile { param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try { return (Get-Content $Path -Raw | ConvertFrom-Json) }
    catch { throw "corrupted JSON at ${Path}: $($_.Exception.Message)" }
}

function Write-JsonAtomic { param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$Object,
        [int]$Depth = 20)
    Ensure-Dir (Split-Path $Path -Parent)
    $tmp = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    $json = $Object | ConvertTo-Json -Depth $Depth
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $Path -Force
}

function Add-JsonlEvent { param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$Event)
    Ensure-Dir (Split-Path $Path -Parent)
    $line = $Event | ConvertTo-Json -Depth 12 -Compress
    [System.IO.File]::AppendAllText($Path, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
}

function Acquire-GlobalLock { param(
        [Parameter(Mandatory)][string]$LockPath,
        [Parameter(Mandatory)][object]$Info)
    Ensure-Dir (Split-Path $LockPath -Parent)
    try {
        # CreateNew is atomic: fails if a lock already exists.
        $fs = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $json = $Info | ConvertTo-Json -Depth 10
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Close()
        return $true
    }
    catch [System.IO.IOException] { return $false }
}

function Release-GlobalLock { param([Parameter(Mandatory)][string]$LockPath)
    if (Test-Path $LockPath) { Remove-Item $LockPath -Force }
}

function Get-GlobalLock {
    $lockPath = Get-LockPath
    if (-not (Test-Path $lockPath)) { return $null }
    try { return (Get-Content $lockPath -Raw | ConvertFrom-Json) }
    catch { return @{ corrupted = $true; raw = (Get-Content $lockPath -Raw) } }
}

function Get-GpuUsedMib {
    try {
        $out = & nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return [int](($out | Select-Object -First 1).Trim()) }
    }
    catch { }
    return -1
}

function Wait-GpuRelease { param(
        [int]$ThresholdMib = 2048,
        [int]$TimeoutSec = 180,
        # Stabilization period: after the first sub-threshold reading, wait this
        # long for CUDA context teardown / other GPU apps to settle before
        # trusting the measurement (a successful unload API call does NOT mean
        # VRAM is already freed).
        [int]$StabilizeSec = 5,
        # Number of consecutive sub-threshold readings required after settling.
        [int]$ConfirmReadings = 2,
        [int]$PollIntervalSec = 3)
    # Returns @{ ok; gpu_used_mib; unverifiable }. Fails closed when the GPU
    # cannot be measured (nvidia-smi unavailable): unverifiable = $true.
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $confirmed = 0
    $last = -1
    $settled = $false
    $measureFailures = 0
    while ((Get-Date) -lt $deadline) {
        $last = Get-GpuUsedMib
        if ($last -lt 0) {
            $measureFailures++
            if ($measureFailures -ge 3) {
                return @{ ok = $false; gpu_used_mib = -1; unverifiable = $true }
            }
            Start-Sleep -Seconds $PollIntervalSec
            continue
        }
        $measureFailures = 0
        if ($last -lt $ThresholdMib) {
            if (-not $settled) {
                Start-Sleep -Seconds $StabilizeSec
                $settled = $true
                $last = Get-GpuUsedMib
                if ($last -lt 0) { continue }
            }
            $confirmed++
            if ($confirmed -ge $ConfirmReadings) {
                return @{ ok = $true; gpu_used_mib = $last; unverifiable = $false }
            }
        }
        else {
            $confirmed = 0
            $settled = $false
        }
        Start-Sleep -Seconds $PollIntervalSec
    }
    return @{ ok = $false; gpu_used_mib = $last; unverifiable = $false }
}

function Test-InferenceServerAlive { param([string]$BaseUrl, [int]$TimeoutSec = 10)
    try {
        Invoke-RestMethod -Uri "$BaseUrl/health" -TimeoutSec $TimeoutSec -ErrorAction Stop | Out-Null
        return $true
    }
    catch {
        # Basalt /health answers without auth; if even that fails the server is down
        try {
            Invoke-RestMethod -Uri $BaseUrl -TimeoutSec $TimeoutSec -ErrorAction Stop | Out-Null
            return $true
        }
        catch { return $false }
    }
}

function Get-GpuProcesses {
    # NOTE: on WDDM Windows drivers per-process memory often reports [N/A];
    # used_mib is then -1. Engine processes are highlighted by name match.
    $procs = @()
    try {
        $out = & nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) {
            foreach ($line in $out) {
                $parts = $line -split ','
                if ($parts.Count -ge 3) {
                    $usedRaw = $parts[2].Trim()
                    $used = -1
                    $parsed = 0
                    if ([int]::TryParse($usedRaw, [ref]$parsed)) { $used = $parsed }
                    $procs += [ordered]@{
                        pid      = $parts[0].Trim()
                        name     = $parts[1].Trim()
                        used_mib = $used
                        engine   = [bool]($parts[1] -match 'basalt|ollama|llama|runner|cuda')
                    }
                }
            }
        }
    }
    catch { }
    return $procs
}

function Test-PathUnderAny { param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$AllowedPaths,
        [Parameter(Mandatory)][string]$ProjectRoot)
    # Returns $true if FilePath lies under (or equals) any allowed path.
    # Allowed entries may be absolute or relative to the project root; '*' allows the whole project root.
    foreach ($a in $AllowedPaths) {
        if ([string]::IsNullOrWhiteSpace($a)) { continue }
        if ($a -eq '*') { return $true }
        $allowed = $a
        if (-not [System.IO.Path]::IsPathRooted($allowed)) {
            $allowed = Join-Path $ProjectRoot $allowed
        }
        $fullAllowed = [System.IO.Path]::GetFullPath($allowed).TrimEnd('\', '/')
        $fullFile = [System.IO.Path]::GetFullPath($FilePath).TrimEnd('\', '/')
        if ($fullFile.Equals($fullAllowed, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($fullFile.StartsWith($fullAllowed + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($fullFile.StartsWith($fullAllowed + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Validate-ContextPackage { param(
        [Parameter(Mandatory)][object]$Package,
        [object]$Registry)
    $errors = @()
    $required = $Registry.policy.context_package_required_fields
    foreach ($field in $required) {
        $value = $Package.PSObject.Properties[$field]
        if ($null -eq $value -or $null -eq $value.Value) {
            $errors += "missing required field: $field"
            continue
        }
        $v = $value.Value
        $isEmpty = $false
        if ($v -is [string]) { $isEmpty = [string]::IsNullOrWhiteSpace($v) }
        elseif ($v -is [System.Array] -or $v -is [System.Collections.IEnumerable]) {
            $isEmpty = -not @($v).Count
            # arrays may legitimately be empty for previous_decisions/risks/dependencies
            if (@('previous_decisions', 'risks', 'dependencies', 'relevant_files') -contains $field) { $isEmpty = $false }
        }
        if ($isEmpty) { $errors += "empty required field: $field" }
    }
    # relevant_files entries must name a path
    foreach ($f in @($Package.relevant_files)) {
        if ($f -is [string]) {
            if ([string]::IsNullOrWhiteSpace($f)) { $errors += 'relevant_files contains an empty entry' }
        }
        elseif ($f.PSObject.Properties['path']) {
            if ([string]::IsNullOrWhiteSpace($f.path)) { $errors += 'relevant_files entry has empty path' }
        }
        else { $errors += "relevant_files entry is not a string or {path} object: $f" }
    }
    foreach ($a in @($Package.allowed_paths)) {
        if ([string]::IsNullOrWhiteSpace([string]$a)) { $errors += 'allowed_paths contains an empty entry' }
    }
    if (@($Package.allowed_paths).Count -eq 0) { $errors += 'allowed_paths must not be empty (scope enforcement)' }
    return $errors
}

function Validate-ResultFile { param(
        [Parameter(Mandatory)][object]$Result,
        [object]$Registry)
    $errors = @()
    foreach ($field in $Registry.policy.result_required_fields) {
        $prop = $Result.PSObject.Properties[$field]
        if ($null -eq $prop -or $null -eq $prop.Value) { $errors += "missing required result field: $field"; continue }
        $v = $prop.Value
        if ($v -is [string] -and [string]::IsNullOrWhiteSpace($v)) { $errors += "empty required result field: $field" }
    }
    if ($Result.PSObject.Properties['status']) {
        $allowed = @('completed', 'failed', 'partial')
        if ($allowed -notcontains $Result.status) { $errors += "result status must be one of: $($allowed -join ', ') (got '$($Result.status)')" }
    }
    return $errors
}
