#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic audit / repoint helper for the live Model Schedule automations
    (T1098 / #1074).

.DESCRIPTION
    The live OpenCode Model Schedule automations used to execute the stale local
    main checkout copy of sync-factory-live.ps1 plus the factory-live runtime
    copy of set-time-routed-model.ps1. That drifted in two ways:
      * the local main checkout is stale relative to the origin-main mirror;
      * the deployed factory-live copy disagreed on the peak target.

    This tool is REPORT-ONLY (never edits config, never touches the automation
    DB, never starts/stops servers). It validates the canonical contract in
    config/model-schedule-automations.json:

      * canonical switcher = <originMainRoot>\tools\model-schedule\
        set-time-routed-model.ps1 (the origin-main mirror root shim forwarding
        to modules/factory-tools/tools/model-schedule/set-time-routed-model.ps1);
      * canonical command = pwsh -NoProfile -File "<shim>" -AgentIds '<ids>'
        -ScheduleOwnedOnly [-AtBoundary] [-Quiet];
      * canonical targets = -PeakModel / -OffPeakModel defaults of the repo
        switcher must equal the spec's peakModel / offPeakModel
        (owner-approved peak target 2026-12-31:
        vercel/deepseek/deepseek-v4.1-flash-1214);
      * status contract: boundary (atBoundary) crons may sit at 'paused' between
        quota windows - the quota-reset automation re-arms them - and the audit
        accepts that; the reconcile cron must be 'active' and any other status
        (e.g. 'done') is drift;
      * no active model-schedule automation may reference sync-factory-live.ps1,
        the factory-live runtime switcher or the stale local main checkout.

    Actions (mutually exclusive; default -CheckSpec):
      -CheckSpec          validate the spec + repo switcher defaults (exit 0/1)
      -Audit              validate an exported tools.automation.list inventory
                          against the spec (-InventoryPath required; exit 0/1)
      -PrintUpdatePayload read-only: emit the Code Mode tools.automation.update
                          snippet that repoints the three crons (or a JSON array
                          with -Json)
      -Help               print usage (exit 2)

    Exit codes: 0 = PASS, 1 = DRIFT/findings, 2 = usage/IO/parse error.

.PARAMETER Audit
    Audit the exported automation inventory at -InventoryPath.

.PARAMETER CheckSpec
    Validate config/model-schedule-automations.json against the repo switcher.

.PARAMETER PrintUpdatePayload
    Emit the Code Mode update snippet (no writes).

.PARAMETER InventoryPath
    JSON exported from tools.automation.list (object with .automations or a
    plain array). Required with -Audit.

.PARAMETER SpecPath
    Optional explicit spec path (default:
    <RepoRoot>\config\model-schedule-automations.json).

.PARAMETER RepoRoot
    Optional repo root override (default: resolved from this script's location).

.PARAMETER Json
    Emit machine-readable JSON only on stdout.
#>
[CmdletBinding()]
param(
    [switch]$Audit,
    [switch]$CheckSpec,
    [switch]$PrintUpdatePayload,
    [string]$InventoryPath = '',
    [string]$SpecPath = '',
    [string]$RepoRoot = '',
    [switch]$Json,
    [switch]$Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-Usage {
    [Console]::Error.WriteLine('Usage: model-schedule-automations.ps1 [-CheckSpec | -Audit -InventoryPath <json> | -PrintUpdatePayload] [-SpecPath <path>] [-RepoRoot <path>] [-Json]')
}

function Write-UsageError {
    param([string]$Message)
    [Console]::Error.WriteLine("[USAGE] model-schedule-automations: $Message")
    exit 2
}

function Get-Property {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Resolve-RepoRootPath {
    param([string]$Explicit)
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (-not (Test-Path -LiteralPath $Explicit -PathType Container)) {
            Write-UsageError "repo root not found: $Explicit"
        }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    $probe = $PSScriptRoot
    while (-not [string]::IsNullOrWhiteSpace($probe)) {
        if (Test-Path -LiteralPath (Join-Path $probe 'config\model-schedule-automations.json') -PathType Leaf) {
            return $probe
        }
        if (Test-Path -LiteralPath (Join-Path $probe 'orchestration') -PathType Container) {
            return $probe
        }
        $parent = Split-Path -Parent $probe
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $probe) { break }
        $probe = $parent
    }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
}

function Get-SwitcherDefaults {
    param([string]$Root)
    $candidates = @(
        (Join-Path $Root 'modules\factory-tools\tools\model-schedule\set-time-routed-model.ps1'),
        (Join-Path $Root 'tools\model-schedule\set-time-routed-model.ps1')
    )
    $switcherPath = ''
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { $switcherPath = $c; break }
    }
    if ([string]::IsNullOrWhiteSpace($switcherPath)) {
        Write-UsageError "repo switcher not found under $Root"
    }
    $text = [System.IO.File]::ReadAllText($switcherPath)
    $off = [regex]::Match($text, '\[\s*string\s*\]\s*\$OffPeakModel\s*=\s*''([^'']*)''')
    $peak = [regex]::Match($text, '\[\s*string\s*\]\s*\$PeakModel\s*=\s*''([^'']*)''')
    return [ordered]@{
        path      = $switcherPath
        offPeak   = $(if ($off.Success) { $off.Groups[1].Value } else { $null })
        peak      = $(if ($peak.Success) { $peak.Groups[1].Value } else { $null })
    }
}

function Get-CanonicalCommand {
    param($Spec, $Cron)
    $origin = [string](Get-Property $Spec 'originMainRoot')
    $rel = ([string](Get-Property $Spec 'switcherRelativePath')) -replace '/', '\'
    if ([string]::IsNullOrWhiteSpace($origin) -or [string]::IsNullOrWhiteSpace($rel)) {
        Write-UsageError 'spec is missing originMainRoot/switcherRelativePath; cannot build the canonical origin-main command'
    }
    # [IO.Path]::Combine, NOT Join-Path: originMainRoot is a machine-local absolute
    # path whose drive may not exist on the current host (e.g. a CI runner without
    # the F: mirror). The canonical command is a string contract for the live host;
    # never probe the filesystem here (Join-Path resolves drives and throws).
    $switcher = [System.IO.Path]::Combine($origin, $rel)
    $cmd = 'pwsh -NoProfile -File "' + $switcher + '" -AgentIds ''' + [string]$Spec.agentIds + ''' -ScheduleOwnedOnly'
    if ([bool]$Cron.atBoundary) { $cmd += ' -AtBoundary' }
    if ([bool]$Cron.quiet) { $cmd += ' -Quiet' }
    return $cmd
}

function Get-ForbiddenPatterns {
    return @(
        @{ code = 'stale-sync-factory-live'; rx = 'sync-factory-live\.ps1'; detail = 'references sync-factory-live.ps1' },
        @{ code = 'stale-factory-live'; rx = 'factory-live[\\/]tools[\\/]model-schedule'; detail = 'references the factory-live runtime switcher' },
        @{ code = 'stale-local-main'; rx = 'oc-factory-whip[\\/]tools[\\/]model-schedule'; detail = 'references the stale local main checkout' }
    )
}

function New-Finding {
    param([string]$Code, [string]$Id, [string]$Name, [string]$Detail)
    return [ordered]@{ code = $Code; id = $Id; name = $Name; detail = $Detail }
}

function Get-CommandFindings {
    param([string]$Command, [string]$Expected, $Spec, $Cron, [string]$Id, [string]$Name)
    $found = @()
    if ($Command -cne $Expected) {
        $found += (New-Finding -Code 'command-mismatch' -Id $Id -Name $Name -Detail 'command is not the canonical origin-main shim invocation')
    }
    foreach ($p in @(Get-ForbiddenPatterns)) {
        if ($Command -match $p.rx) {
            $found += (New-Finding -Code $p.code -Id $Id -Name $Name -Detail $p.detail)
        }
    }
    if ($Command -notmatch '(?i)(^|\s)-ScheduleOwnedOnly(\s|$)') {
        $found += (New-Finding -Code 'missing-schedule-owned-only' -Id $Id -Name $Name -Detail 'command does not pass -ScheduleOwnedOnly')
    }
    $agentMatch = [regex]::Match($Command, '-AgentIds\s+(?:''([^'']*)''|"([^"]*)")')
    $actualAgents = ''
    if ($agentMatch.Success) {
        $actualAgents = $(if ($agentMatch.Groups[1].Success -and $agentMatch.Groups[1].Value -ne '') { $agentMatch.Groups[1].Value } else { $agentMatch.Groups[2].Value })
    }
    if ($actualAgents -cne [string]$Spec.agentIds) {
        $found += (New-Finding -Code 'agents-mismatch' -Id $Id -Name $Name -Detail ("-AgentIds is '{0}', expected '{1}'" -f $actualAgents, [string]$Spec.agentIds))
    }
    $hasBoundary = [regex]::IsMatch($Command, '(?i)(^|\s)-AtBoundary(\s|$)')
    if ([bool]$Cron.atBoundary -and -not $hasBoundary) {
        $found += (New-Finding -Code 'missing-boundary-flag' -Id $Id -Name $Name -Detail 'boundary cron must pass -AtBoundary')
    }
    if (-not [bool]$Cron.atBoundary -and $hasBoundary) {
        $found += (New-Finding -Code 'unexpected-boundary-flag' -Id $Id -Name $Name -Detail 'reconcile cron must not pass -AtBoundary')
    }
    if ([bool]$Cron.quiet -and $Command -notmatch '(?i)(^|\s)-Quiet(\s|$)') {
        $found += (New-Finding -Code 'missing-quiet' -Id $Id -Name $Name -Detail 'command does not pass -Quiet')
    }
    return @($found)
}

function Get-SpecData {
    param([string]$Root, [string]$ExplicitSpecPath)
    $path = $ExplicitSpecPath
    if ([string]::IsNullOrWhiteSpace($path)) {
        $path = Join-Path $Root 'config\model-schedule-automations.json'
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Write-UsageError "spec not found: $path"
    }
    $raw = [System.IO.File]::ReadAllText($path)
    try { $obj = $raw | ConvertFrom-Json }
    catch { Write-UsageError "spec is not valid JSON ($path): $($_.Exception.Message)" }
    return [ordered]@{ path = (Resolve-Path -LiteralPath $path).Path; spec = $obj }
}

function Get-SpecValidationFindings {
    param($Spec, [string]$Root)
    $found = @()
    $specName = 'config/model-schedule-automations.json'
    if ($null -eq $Spec) {
        return @((New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'spec is empty'))
    }
    if ([int](Get-Property $Spec 'version') -ne 1) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'version must be 1')
    }
    $origin = [string](Get-Property $Spec 'originMainRoot')
    if ([string]::IsNullOrWhiteSpace($origin) -or -not [System.IO.Path]::IsPathRooted($origin)) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'originMainRoot must be an absolute path')
    }
    elseif ($origin -notmatch '(?i)origin-main') {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "originMainRoot must be the origin-main mirror (got '$origin')")
    }
    $rel = ([string](Get-Property $Spec 'switcherRelativePath')) -replace '/', '\'
    if ($rel -ne 'tools\model-schedule\set-time-routed-model.ps1') {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "switcherRelativePath must be the canonical root shim tools\model-schedule\set-time-routed-model.ps1 (got '$rel')")
    }
    $agentIds = [string](Get-Property $Spec 'agentIds')
    if ([string]::IsNullOrWhiteSpace($agentIds)) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'agentIds must not be empty')
    }
    $offPeak = [string](Get-Property $Spec 'offPeakModel')
    $peak = [string](Get-Property $Spec 'peakModel')
    if ([string]::IsNullOrWhiteSpace($offPeak) -or [string]::IsNullOrWhiteSpace($peak)) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'offPeakModel and peakModel are required')
    }
    elseif ($offPeak -ceq $peak) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'peakModel and offPeakModel must differ')
    }
    $crons = @(Get-Property $Spec 'crons')
    if ($crons.Count -eq 0) {
        $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'crons must not be empty')
    }
    $seen = @{}
    foreach ($c in $crons) {
        $id = [string](Get-Property $c 'id')
        $name = [string](Get-Property $c 'name')
        $cron = [string](Get-Property $c 'cron')
        if ($id -notmatch '^aut_') {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "cron id '$id' must match ^aut_")
        }
        if ($seen.ContainsKey($id)) {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "duplicate cron id '$id'")
        }
        $seen[$id] = $true
        if ([string]::IsNullOrWhiteSpace($name)) {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "cron '$id' has no name")
        }
        if ((@($cron -split '\s+')).Count -ne 5) {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail "cron '$id' expression must have 5 fields")
        }
        $cmd = Get-CanonicalCommand -Spec $Spec -Cron $c
        foreach ($f in @(Get-CommandFindings -Command $cmd -Expected $cmd -Spec $Spec -Cron $c -Id $id -Name $name)) {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail ("canonical command for {0}: {1}" -f $id, $f.detail))
        }
    }
    if ($offPeak -and $peak) {
        $defaults = Get-SwitcherDefaults -Root $Root
        if ([string]::IsNullOrEmpty($defaults.offPeak) -or [string]::IsNullOrEmpty($defaults.peak)) {
            $found += (New-Finding -Code 'spec-invalid' -Id 'spec' -Name $specName -Detail 'repo switcher is missing -OffPeakModel/-PeakModel defaults')
        }
        else {
            if ($defaults.offPeak -cne $offPeak) {
                $found += (New-Finding -Code 'peak-target-drift' -Id 'spec' -Name $specName -Detail ("spec offPeakModel '{0}' != repo switcher default '{1}'" -f $offPeak, $defaults.offPeak))
            }
            if ($defaults.peak -cne $peak) {
                $found += (New-Finding -Code 'peak-target-drift' -Id 'spec' -Name $specName -Detail ("spec peakModel '{0}' != repo switcher default '{1}'" -f $peak, $defaults.peak))
            }
        }
    }
    return @($found)
}

function Get-InventoryAutomations {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-UsageError "inventory not found: $Path"
    }
    $raw = [System.IO.File]::ReadAllText($Path)
    try { $obj = $raw | ConvertFrom-Json }
    catch { Write-UsageError "inventory is not valid JSON ($Path): $($_.Exception.Message)" }
    $automations = Get-Property $obj 'automations'
    if ($null -ne $automations) { return @($automations) }
    if ($obj -is [System.Array]) { return @($obj) }
    if ($null -ne $obj -and $null -ne (Get-Property $obj 'id')) { return @($obj) }
    Write-UsageError "inventory has no .automations array ($Path)"
}

function Get-AuditFindings {
    param($Spec, [string[]]$SpecFindings, [string]$InventoryPath)
    $findings = @()
    foreach ($sf in @($SpecFindings)) {
        $findings += (New-Finding -Code ('spec-' + [string]$sf.code) -Id ([string]$sf.id) -Name ([string]$sf.name) -Detail ([string]$sf.detail))
    }
    $automations = @(Get-InventoryAutomations -Path $InventoryPath)
    $specIds = @{}
    $crons = @(Get-Property $Spec 'crons')
    foreach ($c in $crons) {
        $expectedId = [string](Get-Property $c 'id')
        $expectedName = [string](Get-Property $c 'name')
        $expectedCron = [string](Get-Property $c 'cron')
        $specIds[$expectedId] = $true
        $expected = Get-CanonicalCommand -Spec $Spec -Cron $c

        $live = $null
        foreach ($a in $automations) {
            if ([string](Get-Property $a 'id') -ceq $expectedId) { $live = $a; break }
        }
        if ($null -eq $live) {
            foreach ($a in $automations) {
                if ([string](Get-Property $a 'name') -ceq $expectedName) { $live = $a; break }
            }
            if ($null -ne $live) {
                $findings += (New-Finding -Code 'id-mismatch' -Id $expectedId -Name $expectedName -Detail ("name matched live automation with id '{0}', expected '{1}'" -f [string](Get-Property $live 'id'), $expectedId))
            }
        }
        if ($null -eq $live) {
            $findings += (New-Finding -Code 'missing-automation' -Id $expectedId -Name $expectedName -Detail 'automation not found in inventory')
            continue
        }
        $liveId = [string](Get-Property $live 'id')
        $status = [string](Get-Property $live 'status')
        # Status contract (T1164/#1306): boundary crons are intentionally paused
        # between quota windows (the quota-reset automation re-arms them), so
        # 'paused' is an accepted steady state for atBoundary crons; the weekend
        # reconcile cron must be 'active'. Any other status (e.g. 'done') is drift.
        $okStatuses = @('active')
        if ([bool]$c.atBoundary) { $okStatuses += 'paused' }
        if ($okStatuses -cnotcontains $status) {
            $findings += (New-Finding -Code 'inactive' -Id $liveId -Name $expectedName -Detail ("status is '$status', expected one of: {0}" -f ($okStatuses -join ' or ')))
        }
        $trigger = Get-Property $live 'trigger'
        $triggerType = [string](Get-Property $trigger 'type')
        $triggerCron = [string](Get-Property $trigger 'cron')
        if ($triggerType -cne 'cron' -or $triggerCron -cne $expectedCron) {
            $findings += (New-Finding -Code 'trigger-mismatch' -Id $liveId -Name $expectedName -Detail ("trigger is type='{0}' cron='{1}', expected cron='{2}'" -f $triggerType, $triggerCron, $expectedCron))
        }
        $tz = [string](Get-Property $live 'tz')
        if ([string]::IsNullOrEmpty($tz)) { $tz = [string](Get-Property $trigger 'tz') }
        if ($tz -ine 'UTC') {
            $findings += (New-Finding -Code 'tz-mismatch' -Id $liveId -Name $expectedName -Detail "tz is '$tz', expected 'UTC'")
        }
        $action = Get-Property $live 'action'
        $actionType = [string](Get-Property $action 'type')
        if ($actionType -cne 'shell') {
            $findings += (New-Finding -Code 'action-type' -Id $liveId -Name $expectedName -Detail "action type is '$actionType', expected 'shell'")
            continue
        }
        $command = [string](Get-Property $action 'command')
        foreach ($f in @(Get-CommandFindings -Command $command -Expected $expected -Spec $Spec -Cron $c -Id $liveId -Name $expectedName)) {
            $findings += $f
        }
    }

    # Any other ACTIVE shell automation still referencing the model-schedule switcher
    # or the retired sync script is an unregistered/stale duplicate.
    foreach ($a in $automations) {
        $id = [string](Get-Property $a 'id')
        if ($specIds.ContainsKey($id)) { continue }
        if ([string](Get-Property $a 'status') -cne 'active') { continue }
        $action = Get-Property $a 'action'
        if ([string](Get-Property $action 'type') -cne 'shell') { continue }
        $command = [string](Get-Property $action 'command')
        if ($command -match 'set-time-routed-model\.ps1' -or $command -match 'sync-factory-live\.ps1') {
            $findings += (New-Finding -Code 'unexpected-model-schedule-automation' -Id $id -Name ([string](Get-Property $a 'name')) -Detail 'active automation not in the canonical spec references the model-schedule switcher')
        }
    }
    return @($findings)
}

function Get-JsonText {
    param($Object)
    return ($Object | ConvertTo-Json -Depth 10 -Compress)
}

# ------------------------------------------------------------------ actions

$actionCount = 0
if ($Audit) { $actionCount++ }
if ($CheckSpec) { $actionCount++ }
if ($PrintUpdatePayload) { $actionCount++ }
if ($Help) { Write-Usage; exit 2 }
if ($actionCount -gt 1) {
    Write-UsageError 'choose only one of -CheckSpec, -Audit, -PrintUpdatePayload'
}
if ($actionCount -eq 0) { $CheckSpec = $true }

$repo = Resolve-RepoRootPath -Explicit $RepoRoot
$specData = Get-SpecData -Root $repo -ExplicitSpecPath $SpecPath
$spec = $specData.spec

if ($CheckSpec) {
    $specFindings = @(Get-SpecValidationFindings -Spec $spec -Root $repo)
    $verdict = $(if ($specFindings.Count -eq 0) { 'PASS' } else { 'DRIFT' })
    $crons = @(Get-Property $spec 'crons')
    $commands = @()
    foreach ($c in $crons) { $commands += (Get-CanonicalCommand -Spec $spec -Cron $c) }
    $obj = [ordered]@{
        verdict     = $verdict
        specPath    = $specData.path
        peakModel   = [string](Get-Property $spec 'peakModel')
        offPeakModel = [string](Get-Property $spec 'offPeakModel')
        commands    = $commands
        findings    = @($specFindings)
    }
    if ($Json) {
        [Console]::Out.WriteLine((Get-JsonText $obj))
    }
    else {
        if ($verdict -eq 'PASS') {
            [Console]::Out.WriteLine(("PASS: model-schedule automation spec is valid ({0} crons, peak={1}, off-peak={2})" -f $crons.Count, $obj.peakModel, $obj.offPeakModel))
        }
        else {
            [Console]::Out.WriteLine(("DRIFT: model-schedule automation spec has {0} finding(s)" -f $specFindings.Count))
            foreach ($f in $specFindings) { [Console]::Out.WriteLine(("  [{0}] {1}: {2}" -f $f.code, $f.id, $f.detail)) }
        }
        [Console]::Out.WriteLine('SPEC_JSON=' + (Get-JsonText $obj))
    }
    exit $(if ($verdict -eq 'PASS') { 0 } else { 1 })
}

if ($PrintUpdatePayload) {
    $specFindings = @(Get-SpecValidationFindings -Spec $spec -Root $repo)
    if ($specFindings.Count -gt 0) {
        $errObj = [ordered]@{ verdict = 'DRIFT'; findings = @($specFindings) }
        if ($Json) { [Console]::Out.WriteLine((Get-JsonText $errObj)) }
        else {
            [Console]::Error.WriteLine(("DRIFT: refusing to emit payload from an invalid spec ({0} finding(s))" -f $specFindings.Count))
            foreach ($f in $specFindings) { [Console]::Error.WriteLine(("  [{0}] {1}: {2}" -f $f.code, $f.id, $f.detail)) }
        }
        exit 1
    }
    $updates = @()
    foreach ($c in @(Get-Property $spec 'crons')) {
        $updates += [ordered]@{
            id      = [string](Get-Property $c 'id')
            name    = [string](Get-Property $c 'name')
            trigger = [ordered]@{ type = 'cron'; cron = [string](Get-Property $c 'cron'); tz = 'UTC' }
            action  = [ordered]@{ type = 'shell'; command = (Get-CanonicalCommand -Spec $spec -Cron $c) }
        }
    }
    if ($Json) {
        [Console]::Out.WriteLine((ConvertTo-Json -InputObject @($updates) -Depth 10))
        exit 0
    }
    $updatesJson = ConvertTo-Json -InputObject @($updates) -Depth 10
    $js = @'
// T1098 (#1074): repoint model-schedule automations to the canonical origin-main shim.
// Generated read-only by tools/model-schedule-automations.ps1 -PrintUpdatePayload.
const updates = __UPDATES__;
const applied = [];
for (const u of updates) {
  const r = await tools.automation.update({ id: u.id, name: u.name, trigger: u.trigger, action: u.action });
  applied.push({ id: r.id, name: r.name, command: r.action && r.action.command });
}
return JSON.stringify(applied, null, 2);
'@
    [Console]::Out.WriteLine($js.Replace('__UPDATES__', $updatesJson))
    exit 0
}

# -Audit
if ([string]::IsNullOrWhiteSpace($InventoryPath)) {
    Write-UsageError '-Audit requires -InventoryPath <json exported from tools.automation.list>'
}
$specFindings = @(Get-SpecValidationFindings -Spec $spec -Root $repo)
$findings = @(Get-AuditFindings -Spec $spec -SpecFindings $specFindings -InventoryPath $InventoryPath)
$verdict = $(if ($findings.Count -eq 0) { 'PASS' } else { 'DRIFT' })
$obj = [ordered]@{
    verdict       = $verdict
    specPath      = $specData.path
    inventoryPath = (Resolve-Path -LiteralPath $InventoryPath).Path
    peakModel     = [string](Get-Property $spec 'peakModel')
    offPeakModel  = [string](Get-Property $spec 'offPeakModel')
    expectedCount = @(Get-Property $spec 'crons').Count
    findings      = @($findings)
}
if ($Json) {
    [Console]::Out.WriteLine((Get-JsonText $obj))
}
else {
    if ($verdict -eq 'PASS') {
        [Console]::Out.WriteLine(("PASS: all {0} canonical model-schedule automations conform (origin-main shim, peak={1}, off-peak={2})" -f $obj.expectedCount, $obj.peakModel, $obj.offPeakModel))
    }
    else {
        [Console]::Out.WriteLine(("DRIFT: {0} finding(s) against the canonical model-schedule automation spec" -f $findings.Count))
        foreach ($f in $findings) { [Console]::Out.WriteLine(("  [{0}] {1} ({2}): {3}" -f $f.code, $f.id, $f.name, $f.detail)) }
    }
    [Console]::Out.WriteLine('AUDIT_JSON=' + (Get-JsonText $obj))
}
exit $(if ($verdict -eq 'PASS') { 0 } else { 1 })
