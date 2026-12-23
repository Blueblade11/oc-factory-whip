<#
.SYNOPSIS
  Idle-work scheduler helper (T061 / issue #126).
  Read-only: computes eligible idle-work candidates from a harness board and a
  resource verdict. Never mutates tasks.json or live state.
.PARAMETER Project
  Project root containing .harness/tasks.json (or path to tasks.json).
.PARAMETER MaxParallel
  Max concurrent tasks (default: board's maxParallel or 3).
.PARAMETER StatusUrl
  Optional status/models URL to probe (generic; any OpenAI-compatible endpoint).
.PARAMETER HealthUrl
  Optional health URL probe.
.PARAMETER ResourceOverride
  One of: ok | constrained | unprobeable, or a JSON object with gpuUtil/vramUsed/vramTotal.
.PARAMETER Json
  Emit JSON only.
#>
param(
    [Parameter(Mandatory=$true)] [string]$Project,
    [int]$MaxParallel = 0,
    [double]$PrimaryWaitSec = 0,
    [double]$MinIdleWaitSec = 2,
    [string]$StatusUrl = '',
    [string]$HealthUrl = '',
    [string]$ResourceOverride = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# Resolve tasks.json
$tasksPath = $Project
if (Test-Path $Project -PathType Container) { $tasksPath = Join-Path $Project '.harness\tasks.json' }
if (-not (Test-Path $tasksPath)) { Write-Host "ERROR: tasks.json not found: $tasksPath"; exit 2 }

try { $board = Get-Content $tasksPath -Raw | ConvertFrom-Json } catch { Write-Host "ERROR: invalid tasks.json: $_"; exit 2 }
$tasks = @($board.tasks)
if ($MaxParallel -le 0) { if ($board.maxParallel) { $MaxParallel = [int]$board.maxParallel } else { $MaxParallel = 20 } }

# in-flight
$inFlight = @($tasks | Where-Object { $_.status -in @('Assigned','InProgress') -and -not $_.paused })
$inFlightCount = $inFlight.Count
$slots = $MaxParallel - $inFlightCount
if ($slots -lt 0) { $slots = 0 }

function FilesConflict($a, $b) {
    foreach ($f1 in @($a)) {
        foreach ($f2 in @($b)) {
            if (-not $f1 -or -not $f2) { continue }
            $x = $f1.Trim().Replace('\','/').ToLowerInvariant()
            $y = $f2.Trim().Replace('\','/').ToLowerInvariant()
            if ($x -eq $y) { return $true }
            if ($x.StartsWith($y + '/') -or $y.StartsWith($x + '/')) { return $true }
        }
    }
    return $false
}

$inFlightFiles = @()
foreach ($t in $inFlight) { $inFlightFiles += @($t.files) }

# dependency completion map
$completedIds = @($tasks | Where-Object { $_.status -eq 'Completed' } | ForEach-Object { $_.id })

function DepsMet($t) {
    foreach ($d in @($t.deps)) {
        if ($completedIds -notcontains $d) { return $false }
    }
    return $true
}

# candidate collection (all dependency/file/paused eligible before idle/resource gates)
$allCandidates = @()
foreach ($t in $tasks) {
    if ($t.paused) { continue }
    $eligibleStatus = $false
    if ($t.status -eq 'Ready') { $eligibleStatus = $true }
    elseif ($t.status -eq 'Pending' -and (DepsMet $t)) { $eligibleStatus = $true }
    if (-not $eligibleStatus) { continue }
    if (-not (DepsMet $t)) { continue }
    # file-claim conflict vs in-flight
    $conflict = $false
    foreach ($f in @($t.files)) {
        if (FilesConflict @($f) $inFlightFiles) { $conflict = $true; break }
    }
    if ($conflict) { continue }
    # model-load exclusion: skip tasks declaring requiresModel when constrained (handled in verdict, but flag)
    $requiresModel = $false
    if ($t.PSObject.Properties.Name -contains 'requiresModel') { $requiresModel = [bool]$t.requiresModel }
    $inferenceBacked = $false
    if ($t.PSObject.Properties.Name -contains 'inferenceBacked') { $inferenceBacked = [bool]$t.inferenceBacked }
    $allCandidates += [pscustomobject]@{
        id = $t.id
        priority = if ($t.priority) { [int]$t.priority } else { 99 }
        agent = $t.agent
        files = @($t.files)
        requiresModel = $requiresModel
        inferenceBacked = $inferenceBacked
        status = $t.status
    }
}


# resource verdict
$resourceState = 'unprobeable'
$inferencePermitted = $false
$probeDetail = ''
if ($ResourceOverride) {
    $ro = $ResourceOverride.Trim().ToLowerInvariant()
    if ($ro -in @('ok','constrained','unprobeable')) {
        $resourceState = $ro
    } else {
        try {
            $obj = $ResourceOverride | ConvertFrom-Json
            $gpuUtil = $null; $vramRatio = $null
            if ($obj.PSObject.Properties.Name -contains 'gpuUtil') { $gpuUtil = [double]$obj.gpuUtil }
            if ($obj.PSObject.Properties.Name -contains 'vramUsed' -and $obj.PSObject.Properties.Name -contains 'vramTotal') {
                if ([double]$obj.vramTotal -gt 0) { $vramRatio = [double]$obj.vramUsed / [double]$obj.vramTotal }
            }
            $constrained = $false
            if ($gpuUtil -ne $null -and $gpuUtil -gt 80) { $constrained = $true }
            if ($vramRatio -ne $null -and $vramRatio -gt 0.85) { $constrained = $true }
            if ($constrained) { $resourceState = 'constrained' } else { $resourceState = 'ok' }
        } catch {
            $resourceState = 'unprobeable'
            $probeDetail = "override parse error: $_"
        }
    }
} else {
    # probe status/health URLs
    $probed = $false
    foreach ($url in @($StatusUrl, $HealthUrl)) {
        if (-not $url) { continue }
        try {
            $resp = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 5
            $probed = $true
            # try to extract metrics if present
            $gpuUtil = $null; $vramRatio = $null
            if ($resp -and $resp.PSObject) {
                if ($resp.PSObject.Properties.Name -contains 'gpuUtil') { $gpuUtil = [double]$resp.gpuUtil }
                if ($resp.PSObject.Properties.Name -contains 'vramUsed' -and $resp.PSObject.Properties.Name -contains 'vramTotal') {
                    if ([double]$resp.vramTotal -gt 0) { $vramRatio = [double]$resp.vramUsed / [double]$resp.vramTotal }
                }
            }
            $constrained = $false
            if ($gpuUtil -ne $null -and $gpuUtil -gt 80) { $constrained = $true }
            if ($vramRatio -ne $null -and $vramRatio -gt 0.85) { $constrained = $true }
            if ($constrained) { $resourceState = 'constrained' } else { $resourceState = 'ok' }
            break
        } catch {
            $probeDetail = $_.Exception.Message
            $resourceState = 'unprobeable'
        }
    }
    if (-not $probed -and -not $StatusUrl -and -not $HealthUrl) {
        $resourceState = 'unprobeable'
        $probeDetail = 'no probe url provided'
    }
}

if ($resourceState -eq 'ok') { $inferencePermitted = $true }
else { $inferencePermitted = $false }

# nvidia-smi best-effort (does not change verdict unless no other probe)
$gpuProbe = 'not-run'
try {
    $smi = & nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null
    if ($LASTEXITCODE -eq 0 -and $smi) { $gpuProbe = ($smi | Select-Object -First 1).ToString().Trim() }
    else { $gpuProbe = 'unavailable' }
} catch { $gpuProbe = 'unavailable' }

# idle detection
$idleDetected = ($PrimaryWaitSec -ge $MinIdleWaitSec)
if ($PrimaryWaitSec -le 0) { $idleReason = 'no_wait_reported' }
elseif ($idleDetected) { $idleReason = 'genuine_wait' }
else { $idleReason = 'short_pause' }

$excluded = @()

# if not idle, exclude all candidates as short_pause
if (-not $idleDetected) {
    foreach ($c in $allCandidates) {
        $excluded += [pscustomobject]@{ id=$c.id; reason='short_pause' }
    }
    $allCandidates = @()
}

# resource exclusion: when constrained/unprobeable, exclude inference-backed candidates
if ($idleDetected -and $resourceState -ne 'ok') {
    $kept = @()
    foreach ($c in $allCandidates) {
        if ($c.requiresModel -or $c.inferenceBacked) {
            $excluded += [pscustomobject]@{ id=$c.id; reason='resource_constrained' }
        } else {
            $kept += $c
        }
    }
    $allCandidates = $kept
}

# sort by priority asc then id
$candidates = @($allCandidates | Sort-Object @{Expression='priority'}, @{Expression='id'})

# apply maxParallel budget
if ($slots -lt $candidates.Count) {
    $candidates = @($candidates | Select-Object -First $slots)
}
$result = [pscustomobject]@{
    project = $Project
    maxParallel = $MaxParallel
    inFlight = $inFlightCount
    slots = $slots
    idleDetected = $idleDetected
    idleReason = $idleReason
    candidateCount = $candidates.Count
    candidates = $candidates
    excluded = $excluded
    resource = [pscustomobject]@{
        state = $resourceState
        inferencePermitted = $inferencePermitted
        gpuProbe = $gpuProbe
        detail = $probeDetail
    }
    priorityOrder = @($candidates | ForEach-Object { $_.id })
}

if ($Json) {
    $result | ConvertTo-Json -Depth 6
} else {
    Write-Host "Idle-work scheduler (read-only)"
    Write-Host "Project: $Project"
    Write-Host "Idle: $idleDetected ($idleReason)"
    Write-Host "In-flight: $inFlightCount / $MaxParallel (slots: $slots)"
    Write-Host "Candidates: $($candidates.Count)"
    foreach ($c in $candidates) { Write-Host "  - $($c.id) (prio $($c.priority), agent $($c.agent), requiresModel=$($c.requiresModel))" }
    Write-Host "Resource: $resourceState (inferencePermitted=$inferencePermitted, gpuProbe=$gpuProbe)"
}

if ($candidates.Count -eq 0) { exit 1 }
exit 0
