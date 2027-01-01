#Requires -Version 5.1
<#
.SYNOPSIS
    Shared paid-spend ledger helper (T1105/#1080; deduped in T1114/#1097).

.DESCRIPTION
    Single source of truth for the UTC-day paid spend ledger used by
    paid-routing-guard.ps1 and worker-model-select.ps1:
      - cross-process lock file ($Path.lock, FileShare.None) with a lock-wait
        loop that retries BOTH IOException and UnauthorizedAccessException
        until the timeout, then throws a deterministic timeout error,
      - tolerant read (retries short IO races with a writer's atomic replace),
      - atomic temp + Move-Item write,
      - last_drop record shape.

    Dot-source this file; it deliberately has NO param() block so it never
    clobbers the caller's parameters.

    Shape: { schema_version, currency, updated_at, days: { "YYYY-MM-DD": {
      date, events_total_usd, providers: { <provider>: usd }, events: [ ... ],
      measured: { at, source, cost_usd, providers, calls, paid_calls } | null,
      last_drop: { at, day, reason, on_exceed, dropped_models,
                   routed_to_free, routed_to_local, selected_model } | null,
      updated_at } } }
#>

function Get-PaidLedgerJsonProperty {
    # PS 5.1 / 7 safe property read on a PSCustomObject or dictionary (never throws).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Get-PaidLedgerDayKey {
    param([long]$Ms)
    return ([DateTimeOffset]::FromUnixTimeMilliseconds($Ms)).UtcDateTime.ToString('yyyy-MM-dd')
}

function Get-PaidLedgerDayStartMs {
    param([long]$Ms)
    $d = [DateTimeOffset]::FromUnixTimeMilliseconds($Ms).UtcDateTime.Date
    $midnightUtc = [DateTime]::SpecifyKind($d, [System.DateTimeKind]::Utc)
    return [long]([DateTimeOffset]$midnightUtc).ToUnixTimeMilliseconds()
}

function Get-PaidLedgerIsoFromMs {
    param([long]$Ms)
    return ([DateTimeOffset]::FromUnixTimeMilliseconds($Ms)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
}

function New-PaidLedgerDocument {
    return [ordered]@{
        schema_version = '1.0'
        currency = 'USD'
        updated_at = $null
        days = [ordered]@{}
    }
}

function New-PaidLedgerDay {
    param([string]$DayKey)
    return [ordered]@{
        date = $DayKey
        events_total_usd = 0.0
        providers = [ordered]@{}
        events = @()
        measured = $null
        last_drop = $null
        updated_at = $null
    }
}

function ConvertTo-PaidLedgerDocument {
    param($Obj)
    $ledger = New-PaidLedgerDocument
    $days = Get-PaidLedgerJsonProperty $Obj 'days'
    if ($null -ne $days) {
        foreach ($dp in $days.PSObject.Properties) {
            $d = $dp.Value
            $provs = [ordered]@{}
            $pp = Get-PaidLedgerJsonProperty $d 'providers'
            if ($null -ne $pp) { foreach ($x in $pp.PSObject.Properties) { $provs[[string]$x.Name] = [double]$x.Value } }
            $events = @()
            $ev = Get-PaidLedgerJsonProperty $d 'events'
            if ($null -ne $ev) { $events = @($ev) }
            $dateVal = Get-PaidLedgerJsonProperty $d 'date'
            if ($null -eq $dateVal -or [string]::IsNullOrEmpty([string]$dateVal)) { $dateVal = $dp.Name }
            $ledger.days[[string]$dp.Name] = [ordered]@{
                date = [string]$dateVal
                events_total_usd = [double](Get-PaidLedgerJsonProperty $d 'events_total_usd')
                providers = $provs
                events = $events
                measured = (Get-PaidLedgerJsonProperty $d 'measured')
                last_drop = (Get-PaidLedgerJsonProperty $d 'last_drop')
                updated_at = (Get-PaidLedgerJsonProperty $d 'updated_at')
            }
        }
    }
    return $ledger
}

function Read-PaidLedgerFile {
    # Retry short IO races with a writer's atomic replace (writers hold the lock).
    param([string]$Path)
    $raw = $null
    for ($attempt = 0; $attempt -lt 25; $attempt++) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return (New-PaidLedgerDocument) }
        try {
            $raw = [System.IO.File]::ReadAllText($Path)
            break
        } catch [System.IO.IOException] {
            Start-Sleep -Milliseconds 20
        } catch [System.UnauthorizedAccessException] {
            Start-Sleep -Milliseconds 20
        }
    }
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace($raw)) { return (New-PaidLedgerDocument) }
    try { return (ConvertTo-PaidLedgerDocument ($raw | ConvertFrom-Json)) }
    catch { return (New-PaidLedgerDocument) }
}

function Save-PaidLedgerFile {
    param([string]$Path, $Ledger)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $Ledger['updated_at'] = [DateTimeOffset]::UtcNow.ToString('o')
    $tmp = "$Path.tmp-$PID-$([Guid]::NewGuid().ToString('n'))"
    [System.IO.File]::WriteAllText($tmp, ($Ledger | ConvertTo-Json -Depth 14), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Invoke-PaidLedgerLocked {
    # Acquire the cross-process lock file, run $Action, release. Lock-wait
    # retries both IO sharing violations (IOException) and ACL/directory
    # conflicts (UnauthorizedAccessException) until $TimeoutMs, then throws.
    param([string]$Path, [scriptblock]$Action, [int]$TimeoutMs = 20000)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $lockPath = "$Path.lock"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $fs = $null
    while ($null -eq $fs) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { throw "paid-spend ledger lock timeout after ${TimeoutMs}ms: $lockPath" }
            Start-Sleep -Milliseconds 15
        } catch [System.UnauthorizedAccessException] {
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { throw "paid-spend ledger lock timeout after ${TimeoutMs}ms: $lockPath" }
            Start-Sleep -Milliseconds 15
        }
    }
    try { return (& $Action) }
    finally { if ($fs) { $fs.Dispose() } }
}

function Update-PaidLedgerFile {
    # Atomic read-modify-write under the cross-process lock.
    param([string]$Path, [scriptblock]$Mutate, [int]$TimeoutMs = 20000)
    return Invoke-PaidLedgerLocked -Path $Path -TimeoutMs $TimeoutMs -Action {
        $ledger = Read-PaidLedgerFile -Path $Path
        $res = & $Mutate $ledger
        Save-PaidLedgerFile -Path $Path -Ledger $ledger
        return $res
    }
}

function New-PaidLedgerDropRecord {
    param(
        [long]$NowMsEpoch,
        [string]$Reason,
        [string[]]$DroppedModelList,
        [string[]]$RoutedFreeList,
        [string[]]$RoutedLocalList,
        [string]$SelectedModelValue
    )
    return [ordered]@{
        at = (Get-PaidLedgerIsoFromMs -Ms $NowMsEpoch)
        day = (Get-PaidLedgerDayKey -Ms $NowMsEpoch)
        reason = $Reason
        on_exceed = $true
        dropped_models = @($DroppedModelList)
        routed_to_free = @($RoutedFreeList)
        routed_to_local = @($RoutedLocalList)
        selected_model = $SelectedModelValue
    }
}

function Set-PaidLedgerDrop {
    # Record the routing drop decision (paid -> free/local) on the UTC-day ledger.
    param(
        [string]$Path,
        [long]$NowMsEpoch,
        [string]$Reason,
        [string[]]$Dropped,
        [string[]]$Free,
        [string[]]$Local,
        [string]$Selected
    )
    $day = Get-PaidLedgerDayKey -Ms $NowMsEpoch
    $drop = New-PaidLedgerDropRecord -NowMsEpoch $NowMsEpoch -Reason $Reason -DroppedModelList $Dropped -RoutedFreeList $Free -RoutedLocalList $Local -SelectedModelValue $Selected
    return (Update-PaidLedgerFile -Path $Path -Mutate {
        param($ledger)
        if (-not $ledger.days.Contains($day)) { $ledger.days[$day] = New-PaidLedgerDay -DayKey $day }
        $ledger.days[$day].last_drop = $drop
        $ledger.days[$day].updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        return $drop
    })
}
