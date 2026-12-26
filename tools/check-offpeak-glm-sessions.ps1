<#
.SYNOPSIS
    Off-peak glm-session check (T913/#831): find non-archived OpenCode sessions
    still pinned to commandcode/z-ai/glm-5.3-flash while the DeepSeek gate says
    OFF-PEAK (paid model should be commandcode/deepseek/deepseek-v4.1-flash).

.DESCRIPTION
    Read-only diagnostic. Sessions are one-shot pinned (opencode.db session_v2.model);
    dispatch-time selection (tools/worker-model-select.ps1) and the schedule pins
    (tools/model-schedule/set-time-routed-model.ps1) do not retro-fit existing
    sessions. Run this after a policy change or when a dispatcher is suspected of
    bypassing the selector; it lists offenders so they can be re-pinned or respawned.

    Phase detection reuses the schedule switcher's -Status output (single source of
    truth for OFF-PEAK/PEAK), so this script never re-implements the gate logic.

.PARAMETER DbPath
    OpenCode session database. Default %USERPROFILE%\.local\share\opencode\opencode.db.

.PARAMETER Grep
    Substring the stored model JSON must contain (default glm-5.3-flash).

.OUTPUTS
    Exit codes: 0 = clean (no offenders, or PEAK where glm is expected);
    2 = OFF-PEAK offenders found (listed); 1 = error (db/python unavailable).

.NOTES
    T913/#831 - dispatcher bypassed the selector; cheap off-peak glm check.
#>
[CmdletBinding()]
param(
    [string]$DbPath = (Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'),
    [string]$Grep = 'glm-5.3-flash'
)

if (-not (Test-Path $DbPath)) {
    Write-Error "[check-offpeak-glm] database not found: $DbPath"
    exit 1
}

$python = Get-Command python -ErrorAction SilentlyContinue
if (-not $python) {
    Write-Error '[check-offpeak-glm] python not on PATH (needed for sqlite3 read)'
    exit 1
}

# Phase via the schedule switcher (single source of truth for the gate).
$statusOut = & (Join-Path $PSScriptRoot 'model-schedule\set-time-routed-model.ps1') -Status -AgentIds 'time-routed' 2>&1 |
    Out-String
$offPeak = $statusOut -match 'OFF-PEAK'

if (-not $offPeak) {
    Write-Output "[check-offpeak-glm] PEAK phase: glm is the expected paid model; nothing to check."
    exit 0
}

$query = @"
import sqlite3, os, sys
c = sqlite3.connect(sys.argv[1])
rows = list(c.execute(
    "select id, model, agent from session_v2 "
    "where time_archived is null and model like ?",
    ('%' + sys.argv[2] + '%',)))
for r in rows:
    print('|'.join(str(x) for x in r))
print('COUNT', len(rows))
"@

$result = & python -c $query $DbPath $Grep 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "[check-offpeak-glm] sqlite query failed: $($result | Select-Object -Last 1)"
    exit 1
}

$countLine = $result | Where-Object { $_ -like 'COUNT *' } | Select-Object -Last 1
$count = if ($countLine) { [int]($countLine -split ' ')[1] } else { 0 }

if ($count -eq 0) {
    Write-Output "[check-offpeak-glm] OFF-PEAK clean: no non-archived sessions on $Grep."
    exit 0
}

Write-Output "[check-offpeak-glm] OFF-PEAK: $count non-archived session(s) still on $Grep (off-peak paid model is commandcode/deepseek/deepseek-v4.1-flash):"
$result | Where-Object { $_ -notlike 'COUNT *' } | ForEach-Object { Write-Output "  $_" }
Write-Output '[check-offpeak-glm] Action: re-pin via opencode.db swap or respawn the session on the off-peak paid model.'
exit 2
