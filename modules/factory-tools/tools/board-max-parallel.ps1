# board-max-parallel.ps1 - single source of truth for the agent concurrency cap (T1396 / #1408).
#
# ONE resolver for the board root and the board's `.harness/tasks.json` maxParallel.
# Precedence:
#   1. explicit -Project
#   2. explicit -OwnerStatePath
#   3. $env:HARNESS_OWNER_STATE_PATH
#   4. git common-dir anchor (main checkout of this script's repository)
#   5. script-path anchor (layout-aware repo root of this script)
#   6. $null -> documented fallback 20
#
# Cwd walk-up is deliberately absent: a parent directory's board must never leak
# into a nested board/tool invocation. Explicit -Project is authoritative (an
# invalid path falls back to 20, never through to another anchor).
# An existing board (tasks.json present) with a missing, garbled or non-positive
# maxParallel fails closed (throws); a missing board file falls back to 20.

function Get-BoardLeafName {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $trimmed = $Path.TrimEnd('\', '/')
    if ($trimmed -eq '') { return '' }
    return [System.IO.Path]::GetFileName($trimmed)
}

function ConvertTo-BoardFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    } catch {
        return $null
    }
}

function Resolve-BoardRootFromProject {
    param([string]$Path)
    $full = ConvertTo-BoardFullPath $Path
    if (-not $full) { return $null }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { return $null }
    if ((Get-BoardLeafName $full) -eq '.harness') { return (Split-Path -Parent $full) }
    return $full
}

function Resolve-BoardRootFromOwnerStatePath {
    param([string]$Path)
    $full = ConvertTo-BoardFullPath $Path
    if (-not $full) { return $null }
    $leaf = Get-BoardLeafName $full
    if ($leaf -eq '.harness') { return (Split-Path -Parent $full) }
    if ($leaf -ieq 'owner.json' -or $leaf -ieq 'tasks.json' -or $leaf.ToLowerInvariant().EndsWith('.json')) {
        $parent = Split-Path -Parent $full
        if (-not $parent) { return $null }
        if ((Get-BoardLeafName $parent) -eq '.harness') { return (Split-Path -Parent $parent) }
        return $parent
    }
    if (Test-Path -LiteralPath $full -PathType Container) { return $full }
    # Otherwise treat the path itself as the board root.
    return $full
}

function Get-BoardRootGitAnchor {
    try {
        $out = & git -C $PSScriptRoot rev-parse --git-common-dir 2>$null
        if ($LASTEXITCODE -ne 0 -or $null -eq $out) { return $null }
        $common = ([string]($out | Select-Object -First 1)).Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($common)) { return $null }
        if (-not [System.IO.Path]::IsPathRooted($common)) {
            $common = Join-Path $PSScriptRoot $common
        }
        $common = [System.IO.Path]::GetFullPath($common)
        $root = Split-Path -Parent $common
        if ($root -and (Test-Path -LiteralPath (Join-Path $root '.harness\tasks.json') -PathType Leaf)) {
            return $root
        }
    } catch {
        return $null
    }
    return $null
}

function Get-BoardRootScriptAnchor {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { return $null }
    $up1 = Split-Path -Parent $PSScriptRoot
    if (-not $up1) { return $null }
    $up2 = Split-Path -Parent $up1
    if ($up2) {
        if ((Get-BoardLeafName $up1) -eq 'factory-tools' -and (Get-BoardLeafName $up2) -eq 'modules') {
            $repoCand = Split-Path -Parent $up2
            if ($repoCand -and (Test-Path -LiteralPath (Join-Path $repoCand '.harness\tasks.json') -PathType Leaf)) {
                return $repoCand
            }
            return $null
        }
    }
    if (Test-Path -LiteralPath (Join-Path $up1 '.harness\tasks.json') -PathType Leaf) {
        return $up1
    }
    return $null
}

function Resolve-BoardRoot {
    [CmdletBinding()]
    param(
        [string]$Project = '',
        [string]$OwnerStatePath = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($Project)) {
        return (Resolve-BoardRootFromProject $Project)
    }
    if (-not [string]::IsNullOrWhiteSpace($OwnerStatePath)) {
        return (Resolve-BoardRootFromOwnerStatePath $OwnerStatePath)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:HARNESS_OWNER_STATE_PATH)) {
        return (Resolve-BoardRootFromOwnerStatePath $env:HARNESS_OWNER_STATE_PATH)
    }
    $gitAnchor = Get-BoardRootGitAnchor
    if ($gitAnchor) { return $gitAnchor }
    $scriptAnchor = Get-BoardRootScriptAnchor
    if ($scriptAnchor) { return $scriptAnchor }
    return $null
}

function Get-BoardMaxParallel {
    [CmdletBinding()]
    param(
        [string]$Project = '',
        [string]$OwnerStatePath = ''
    )
    $boardRoot = Resolve-BoardRoot -Project $Project -OwnerStatePath $OwnerStatePath
    if (-not $boardRoot) { return 20 }
    $boardFile = Join-Path $boardRoot '.harness\tasks.json'
    if (-not (Test-Path -LiteralPath $boardFile -PathType Leaf)) { return 20 }
    try {
        $raw = Get-Content -LiteralPath $boardFile -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'empty tasks.json' }
        $boardObj = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "board maxParallel invalid: $($_.Exception.Message)"
    }
    if ($null -eq $boardObj) { throw 'board maxParallel invalid: missing maxParallel' }
    if (-not ($boardObj.PSObject.Properties.Name -contains 'maxParallel')) {
        throw 'board maxParallel invalid: missing maxParallel'
    }
    $mp = $boardObj.maxParallel
    if ($null -eq $mp) { throw 'board maxParallel invalid: missing maxParallel' }
    if ($mp -is [bool]) { throw 'board maxParallel invalid: garbled maxParallel' }
    if ($mp -is [System.Collections.IEnumerable] -and -not ($mp -is [string])) {
        throw 'board maxParallel invalid: garbled maxParallel'
    }
    $mpText = ([string]$mp).Trim()
    $mpInt = 0
    if (-not [int]::TryParse($mpText, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$mpInt)) {
        throw "board maxParallel invalid: garbled maxParallel '$mpText'"
    }
    if ($mpInt -le 0) { throw "board maxParallel invalid: garbled maxParallel '$mpText'" }
    return $mpInt
}
