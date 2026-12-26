#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic FIFO dispatch queue helper for tools/dispatch-gate.ps1 (T366 / #453).

.DESCRIPTION
    Machine-local, git-ignored queue of dispatch requests (tools/dispatch-queue.json)
    alongside dispatch-gate-state.json. Canonical LF + UTF-8-no-BOM JSON with
    stable sequence numbers. Sorted for listing by priority desc then enqueue
    sequence asc.

    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>

$script:DispatchQueueSchemaVersion = 1

function ConvertTo-DispatchCanonicalQueueTicket {
    param($Ticket)
    if ($null -eq $Ticket) { return $null }
    $id = [string]$Ticket.id
    $ticketVal = $Ticket.ticket
    if ($null -eq $ticketVal -or ([string]$ticketVal).Trim() -eq '') { $ticketVal = $id }
    $childKind = [string]$Ticket.childKind
    if (-not $childKind) { $childKind = 'standard' }
    $priority = 0
    try { $priority = [int]$Ticket.priority } catch { $priority = 0 }
    $seq = 0
    try { $seq = [int]$Ticket.seq } catch { $seq = 0 }
    $briefHash = $Ticket.briefHash
    return [ordered]@{
        seq       = $seq
        id        = $id
        ticket    = [string]$ticketVal
        childKind = $childKind
        priority  = $priority
        timestamp = (Format-DispatchTimestamp $Ticket.timestamp)
        briefHash = $briefHash
    }
}

function Read-DispatchQueue {
    param([string]$Path)
    $state = @{
        SchemaVersion = $script:DispatchQueueSchemaVersion
        Sequence      = 0
        Tickets       = @()
        Exists        = $false
        Corrupt       = $false
        Path          = $Path
    }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $state.Exists = $true
        try {
            $raw = Get-Content -LiteralPath $Path -Raw
            if ($raw -and $raw.Trim()) {
                $j = ConvertFrom-DispatchJsonFast -Raw $raw
                if ($null -ne $j.schemaVersion) { $state.SchemaVersion = [int]$j.schemaVersion }
                if ($null -ne $j.sequence) { $state.Sequence = [int]$j.sequence }
                $tickets = @()
                $rawTickets = @()
                if ($null -ne $j.tickets) { $rawTickets = @($j.tickets) }
                foreach ($t in $rawTickets) {
                    if (-not $t) { continue }
                    $tickets += (ConvertTo-DispatchCanonicalQueueTicket $t)
                }
                $state.Tickets = @($tickets)
            }
        }
        catch {
            $state.Corrupt = $true
            $state.Sequence = 0
            $state.Tickets = @()
        }
    }
    return [pscustomobject]$state
}

function Write-DispatchQueue {
    param([string]$Path, $State)
    if (-not $Path) { throw 'dispatch queue path is required' }
    $seq = 0
    try { $seq = [int]$State.Sequence } catch { $seq = 0 }
    $tickets = @()
    foreach ($t in @($State.Tickets)) { if ($t) { $tickets += (ConvertTo-DispatchCanonicalQueueTicket $t) } }
    $tickets = @($tickets | Sort-Object -Property seq)
    $out = [ordered]@{
        schemaVersion = $script:DispatchQueueSchemaVersion
        sequence      = $seq
        tickets       = @($tickets)
    }
    $json = ConvertTo-DispatchCanonicalJson -Object $out -Depth 8
    Write-DispatchCanonicalText -Path $Path -Text $json
}

function Get-DispatchQueueSortedTickets {
    param($Tickets)
    return @(@($Tickets) | Where-Object { $_ } | Sort-Object -Property @{ Expression = { -1 * [int]$_.priority } }, @{ Expression = { [int]$_.seq } })
}

function Add-DispatchQueueTicket {
    param(
        $State,
        [string]$Id,
        [string]$Ticket = '',
        [string]$ChildKind = 'standard',
        [int]$Priority = 0,
        $Now,
        [string]$BriefHash = $null
    )
    if (-not $Ticket) { $Ticket = $Id }
    foreach ($t in @($State.Tickets)) {
        if ([string]$t.id -eq $Id -or [string]$t.ticket -eq $Ticket) { return $null }
    }
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $newSeq = [int]$State.Sequence + 1
    $State.Sequence = $newSeq
    $newTicket = [ordered]@{
        seq       = $newSeq
        id        = $Id
        ticket    = $Ticket
        childKind = $ChildKind
        priority  = $Priority
        timestamp = (Format-DispatchTimestamp $nowT)
        briefHash = $BriefHash
    }
    $list = @($State.Tickets)
    $list += $newTicket
    $State.Tickets = @($list)
    return $newTicket
}

function Remove-DispatchQueueTicketById {
    param($State, [string]$Id)
    $removed = 0
    $kept = @()
    foreach ($t in @($State.Tickets)) {
        if ([string]$t.id -eq $Id -or [string]$t.ticket -eq $Id) { $removed++ }
        else { $kept += $t }
    }
    $State.Tickets = @($kept)
    return $removed
}

function Remove-DispatchQueueHead {
    param($State)
    $sorted = @(Get-DispatchQueueSortedTickets -Tickets $State.Tickets)
    if ($sorted.Count -eq 0) { return $null }
    $head = $sorted[0]
    $kept = @()
    foreach ($t in @($State.Tickets)) {
        if ([int]$t.seq -eq [int]$head.seq) { continue }
        $kept += $t
    }
    $State.Tickets = @($kept)
    return $head
}

function Get-DispatchQueuePosition {
    param($State, [string]$Id)
    $sorted = @(Get-DispatchQueueSortedTickets -Tickets $State.Tickets)
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        if ([string]$sorted[$i].id -eq $Id -or [string]$sorted[$i].ticket -eq $Id) { return ($i + 1) }
    }
    return 0
}

function Get-DispatchQueueOldestAgeSec {
    param($State, $Now)
    if (@($State.Tickets).Count -eq 0) { return $null }
    $minTs = $null
    foreach ($t in @($State.Tickets)) {
        $ts = ConvertTo-DispatchTime $t.timestamp
        if ($null -eq $ts) { continue }
        if ($null -eq $minTs -or $ts -lt $minTs) { $minTs = $ts }
    }
    if ($null -eq $minTs) { return $null }
    $nowT = ConvertTo-DispatchTime $Now
    if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }
    $age = [int][Math]::Floor(($nowT - $minTs).TotalSeconds)
    if ($age -lt 0) { $age = 0 }
    return $age
}

# Aliases
Set-Alias -Name Sort-DispatchQueue -Value Get-DispatchQueueSortedTickets -ErrorAction SilentlyContinue