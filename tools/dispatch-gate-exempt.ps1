#Requires -Version 5.1
<#
.SYNOPSIS
    One-command deterministic dispatch gate wrapper (D-238 / T394 / #486).

.DESCRIPTION
    Task-agnostic always-GO dispatch gate. Depends ONLY on -DispatchExempt or
    tools/dispatch-exempt.json {"dispatch_exempt": true}. Never inspects task ID,
    ticket, brief, priority, agent role, child kind, cost class, or file claims.
    Records no lease/state, kills no processes; the concurrency cap is the board
    maxParallel enforced by agent-budget.ps1.
    Forwards all arguments to tools/dispatch-gate.ps1 -DispatchExempt.
    T500 (#645): OWNER-CONFLICT is NEVER bypassed by exempt mode - dispatch-gate.ps1
    evaluates the owner lease before the exempt short-circuit (fail closed).
    T569 (#748): NO-OWNER (missing/stale lease) is likewise never bypassed - the
    gate HOLDs (exit 2) until the board owner lease is acquired/refreshed.
#>
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [object[]]$ForwardArgs
)
$ErrorActionPreference = 'Stop'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
$exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$argsAll = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$gate,'-DispatchExempt') + @($ForwardArgs | ForEach-Object { [string]$_ })
& $exe @argsAll
exit $LASTEXITCODE