#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic release of duplicate-dispatch guard in-flight entries and
    agent-budget slots on real production task completion/failure/abort
    (T579 / #513).

.DESCRIPTION
    Invoked by harness.ps1 completion/failure/block/reap paths (where
    Release-AgentBudgetSlot is called today) and by dispatch-retry terminal
    exhaustion. Resolves the SAME guard state path and budget state path used
    by the acquire path in tools/worker-dispatch-retry.ps1: guard state is the
    in-flight registry (default <repo>/orchestration/state/dispatch-inflight.json
    or <HarnessDir>/dispatch-inflight.json), budget state is recorded on the
    in-flight entry (falling back to the sibling agent-budget.json).
    Never kills processes; -DryRun reports without mutating.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TaskId,
    [string]$HarnessDir = $null,
    [string]$StatePath = $null,
    [string]$BudgetStatePath = $null,
    [string]$GateVerdictFixture = $null,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$guardScript = Join-Path $PSScriptRoot 'duplicate-dispatch-guard.ps1'
if (-not (Test-Path -LiteralPath $guardScript)) { Write-Error "guard script not found: $guardScript"; exit 2 }

# Mirror the acquire path's default: guard state is the sibling of the retry
# queue (for -HarnessDir: <HarnessDir>/dispatch-retry-queue.json; otherwise
# <repo>/orchestration/state/worker-dispatch-retry.json).
$retryState = if ($HarnessDir) { Join-Path $HarnessDir 'dispatch-retry-queue.json' } else { Join-Path $repoRoot 'orchestration\state\worker-dispatch-retry.json' }
$guardState = if ($StatePath) { $StatePath }
elseif ($env:AGENT_BUDGET_STATE_PATH) { Join-Path (Split-Path -Parent $env:AGENT_BUDGET_STATE_PATH) 'dispatch-inflight.json' }
else { Join-Path (Split-Path -Parent $retryState) 'dispatch-inflight.json' }

$budgetState = if ($BudgetStatePath) { $BudgetStatePath }
elseif ($HarnessDir) { Join-Path $HarnessDir 'agent-budget.json' }
elseif ($env:AGENT_BUDGET_STATE_PATH) { $env:AGENT_BUDGET_STATE_PATH }
else { Join-Path $repoRoot 'orchestration\state\agent-budget.json' }

# Read the recorded budgetStatePath from the in-flight entry so -Release always
# targets the exact state file the -Acquire used (T579 budget consistency).
if (-not $BudgetStatePath -and (Test-Path -LiteralPath $guardState)) {
    try {
        $reg = Get-Content -LiteralPath $guardState -Raw | ConvertFrom-Json
        $hit = @($reg.inFlight | Where-Object { $_.taskId -eq $TaskId }) | Select-Object -First 1
        if ($hit -and $hit.budgetStatePath) { $budgetState = [string]$hit.budgetStatePath }
    } catch {}
}

if ($DryRun) {
    Write-Output ([pscustomobject]@{ task_id=$TaskId; guard_state=$guardState; budget_state=$budgetState; dry_run=$true } | ConvertTo-Json -Compress)
    exit 0
}

if (-not (Test-Path -LiteralPath $guardState)) { Write-Output "no-inflight:$TaskId"; exit 0 }

$psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
$gArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$guardScript,'-TaskId',$TaskId,'-Owner','worker-dispatch-retry','-StatePath',$guardState,'-Release')
if ($GateVerdictFixture) { $gArgs += @('-GateVerdictFixture',$GateVerdictFixture) }
# #1279/#1256: Start-Process joins -ArgumentList tokens WITHOUT quoting, so
# space-bearing tokens (e.g. paths under "...\Opencode Projects\...") split the
# child's -File/-StatePath args and the guard never starts. Quote them.
$gArgs = @($gArgs | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
try {
    $p = Start-Process -FilePath $psExe -ArgumentList $gArgs -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
    $out = (Get-Content -LiteralPath $o -Raw -ErrorAction SilentlyContinue)
} finally { Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue }
if ($p.ExitCode -ne 0) { Write-Error "guard release failed for $TaskId (exit $($p.ExitCode))"; exit $p.ExitCode }
if ($out) { Write-Output ([string]$out).Trim() }
exit 0