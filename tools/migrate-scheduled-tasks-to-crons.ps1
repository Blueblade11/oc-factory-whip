#Requires -Version 5.1
<#
.SYNOPSIS
    Remediation migration: Windows Scheduled Tasks -> OpenCode crons.

.DESCRIPTION
    Deterministic, fail-closed migration for the OTHER machine (the one that
    originally registered the harness Windows Scheduled Tasks). Driven by
    config/cron-registry.json (authoritative cron specs).

    Phases:
      -Audit   : read-only inventory of matching Windows Scheduled Tasks and
                 replacement cron specs from the registry.
      -DryRun  : emits the exact Code Mode tools.automation.create payloads
                 for the operator to run in that machine's OpenCode session,
                 plus the planned Unregister-ScheduledTask commands. No writes.
                 Only portable shell entries are rendered (relative .ps1
                 launcher); absolute-path shells, prompt/no-shell crons and
                 non-.ps1 launchers (e.g. python ...) are excluded from the
                 snippet and printed as "# skipped: <name> - <reason>" lines
                 (T1162 / #1304).
      -Apply   : requires -CronInventory <path> (JSON exported from
                 tools.automation.list on that machine). Confirms every
                 replacement cron exists and is active BEFORE unregistering
                 the corresponding Windows Scheduled Task. Fail-closed: if any
                 cron is missing/inactive, no task is unregistered.

    Never calls Unregister-ScheduledTask unless -Apply AND the replacement
    cron is confirmed active.

.PARAMETER Registry
    Path to config/cron-registry.json (default: repo config/cron-registry.json).

.PARAMETER Root
    Factory repo root on the target machine (default: parent of tools/).
    Cron shell commands are rebased to this root.

.PARAMETER CronInventory
    JSON file exported from tools.automation.list on the target machine
    (array under .automations, or bare array). Required for -Apply.

.PARAMETER Audit
    Read-only inventory; default mode when no action switch is given.

.PARAMETER DryRun
    Emit planned Code Mode creation payloads and unregister commands; no writes.

.PARAMETER Apply
    Confirm crons present, then unregister legacy Windows Scheduled Tasks.

.EXIT CODES
    0 = success / clean
    1 = drift or blocked (missing cron inventory / inactive cron / not found)
    2 = usage or error
#>
[CmdletBinding()]
param(
    [string]$Registry,
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [string]$CronInventory,
    [switch]$Audit,
    [switch]$DryRun,
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'

if ($Apply -and $DryRun) { Write-Output 'ERROR: -Apply and -DryRun are mutually exclusive'; exit 2 }
if (-not $Registry) { $Registry = Join-Path $Root 'config/cron-registry.json' }
if (-not (Test-Path -LiteralPath $Registry -PathType Leaf)) {
    Write-Output "ERROR: registry not found: $Registry"
    exit 2
}
$reg = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json
if (-not $reg.crons) { Write-Output 'ERROR: registry has no crons array'; exit 2 }

# Build mapping legacyTaskName -> cron spec
$map = @{}
foreach ($c in $reg.crons) {
    if ($c.legacyTaskName) { $map[$c.legacyTaskName] = $c }
}

# Enumerate live Windows Scheduled Tasks (read-only)
$liveTasks = @{}
try {
    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
        $liveTasks[$t.TaskName] = $t
    }
} catch {
    Write-Output "ERROR: cannot enumerate Scheduled Tasks: $_"
    exit 2
}

$matched = @()
$missing = @()
foreach ($name in ($map.Keys | Sort-Object)) {
    if ($liveTasks.ContainsKey($name)) { $matched += $name } else { $missing += $name }
}

$result = [ordered]@{
    at = (Get-Date).toUniversalTime().ToString('o')
    root = $Root
    registry = $Registry
    mode = if ($Apply) { 'Apply' } elseif ($DryRun) { 'DryRun' } else { 'Audit' }
    totalScheduledTasks = $liveTasks.Count
    legacyTaskCount = $map.Count
    matchedLegacyTasks = @($matched)
    absentLegacyTasks = @($missing)
    plannedCronCreates = @()
    plannedUnregisters = @()
    unregistered = @()
    skipped = @()
    errors = @()
}

if ($Apply) {
    if (-not $CronInventory -or -not (Test-Path -LiteralPath $CronInventory -PathType Leaf)) {
        Write-Output 'ERROR: -Apply requires -CronInventory <path> (JSON from tools.automation.list)'
        exit 2
    }
    try {
        $inv = Get-Content -LiteralPath $CronInventory -Raw | ConvertFrom-Json
        $automations = if ($inv.automations) { @($inv.automations) } else { @($inv) }
    } catch {
        Write-Output "ERROR: invalid -CronInventory JSON: $_"
        exit 2
    }
    $activeByName = @{}
    foreach ($a in $automations) {
        if ($a.status -eq 'active') { $activeByName[$a.name] = $a }
    }
    # Preflight: confirm EVERY matched legacy task has an active replacement cron
    # matching name, ID, cron expression and shell action (fail-closed on drift).
    $blocked = @()
    foreach ($name in $matched) {
        $c = $map[$name]
        $a = $activeByName[$c.name]
        if (-not $a) { $blocked += "$($c.name) (missing or inactive)"; continue }
        if ($a.id -and $c.id -and $a.id -ne $c.id) { $blocked += "$($c.name) (id mismatch)"; continue }
        if ($a.trigger -and $a.trigger.cron -and $c.cron -and $a.trigger.cron -ne $c.cron) { $blocked += "$($c.name) (cron mismatch)"; continue }
        if ($a.action -and $a.action.type -ne 'shell') { $blocked += "$($c.name) (not a shell action)"; continue }
    }
    if ($blocked.Count -gt 0) {
        Write-Output "FAIL-CLOSED: replacement cron(s) missing/inactive/drifted: $($blocked -join ', '); no tasks unregistered"
        $result.errors += $blocked
        $result | ConvertTo-Json -Depth 6
        exit 1
    }
}

# Build Code Mode creation payloads for the registry crons (root-rebased).
# Only portable entries are rendered; everything else would produce a malformed
# payload (empty script / dangling args), so it is skipped with a named reason:
#   - prompt crons / entries without a shell command (action:prompt, shell:null)
#   - absolute-path shells (drive-letter / UNC / rooted): not portable across machines
#   - launchers that are not a relative .ps1 script (e.g. python ...): the snippet
#     renders every entry as `pwsh -NoProfile -File "$root\<script>"`
$codeLines = [System.Collections.Generic.List[string]]::new()
$codeLines.Add('const root = ' + ($Root | ConvertTo-Json -Compress) + ';')
$codeLines.Add('const specs = [')
$specEntries = [System.Collections.Generic.List[string]]::new()
$snippetSkipped = [System.Collections.Generic.List[string]]::new()
foreach ($c in $reg.crons) {
    $name = [string]$c.name
    $action = if ($c.PSObject.Properties['action']) { [string]$c.action } else { '' }
    $shell = [string]$c.shell
    if ([string]::IsNullOrWhiteSpace($shell) -or $action -eq 'prompt') {
        $snippetSkipped.Add("$name - prompt/no-shell cron (shell payload would be empty); create it manually as a prompt cron")
        continue
    }
    $parts = $shell -split '\s+', 2
    $launcher = $parts[0]
    if (($launcher -match '^[A-Za-z]:[\\/]') -or ($launcher -match '^[\\/]')) {
        $snippetSkipped.Add("$name - not portable (absolute shell path: $launcher)")
        continue
    }
    if ($launcher -notmatch '(?i)\.ps1$') {
        $snippetSkipped.Add("$name - not portable (shell launcher is not a relative .ps1 script: '$launcher')")
        continue
    }
    $relPath = ($launcher -replace '/', '\')
    $extraArgs = if ($parts.Count -gt 1) { ' ' + $parts[1].Trim() } else { '' }
    $code = "pwsh -NoProfile -File `"`$root\\$relPath`"$extraArgs"
    $specEntries.Add('  { name: ' + ($name | ConvertTo-Json -Compress) + ', cron: ' + ($c.cron | ConvertTo-Json -Compress) + ', command: ' + ($code.Replace('$root', '${root}') | ConvertTo-Json -Compress) + ' }')
}
$codeLines.Add(($specEntries -join ",`n"))
$codeLines.Add('];')
$codeLines.Add('for (const s of specs) { await tools.automation.create({ name: s.name, trigger: { type: "cron", cron: s.cron, tz: "UTC" }, action: { type: "shell", command: s.command }, timeout: "5 minutes" }); }')
$createSnippet = $codeLines -join "`n"
$result['snippetSkipped'] = @($snippetSkipped.ToArray())

foreach ($name in $matched) {
    $c = $map[$name]
    $result.plannedCronCreates += [ordered]@{ cronName = $c.name; cron = $c.cron; id = $c.id }
    $result.plannedUnregisters += "Unregister-ScheduledTask -TaskName '$name' -Confirm:`$false"
    if ($Apply) {
        try {
            Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
            $result.unregistered += $name
        } catch {
            $result.errors += "unregister failed for '$name': $_"
        }
    }
}
foreach ($name in $missing) { $result.skipped += "legacy task '$name' not registered on this machine" }

$result | ConvertTo-Json -Depth 8
if ($DryRun) {
    Write-Output "`n# Code Mode script to run in this machine's OpenCode session (creates/reconciles crons):"
    foreach ($s in @($snippetSkipped)) {
        Write-Output ("# skipped: {0}" -f $s)
    }
    Write-Output $createSnippet
}
if ($result.errors.Count -gt 0) { exit 1 }
exit 0
