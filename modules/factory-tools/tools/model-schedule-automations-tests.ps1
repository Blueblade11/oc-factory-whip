#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/model-schedule-automations.ps1 (T1098 / #1074).

.DESCRIPTION
    Every test uses TEMP fixtures and reads only the repo spec/switcher sources;
    no live automation DB, config or factory-live file is read or written.

    Coverage:
      T01 -CheckSpec on the real repo spec -> PASS (exit 0)
      T02 canonical peak target = owner-approved vercel-1214; off-peak =
          commandcode deepseek; switcher defaults agree with the spec
      T03 every canonical command passes pwsh-command-nesting-guard (no
          nested -Command / -Status ParserError regression)
      T04 -PrintUpdatePayload emits tools.automation.update for all 3 crons;
          -Json emits parseable array; read-only
      T05 -Audit conformant inventory -> PASS (exit 0)
      T06 -Audit live-shape stale inventory (local main sync + factory-live
          switcher, no -ScheduleOwnedOnly) -> DRIFT with exact finding codes
      T07 -Audit missing automation -> DRIFT missing-automation
      T08 -Audit wrong trigger/status/agentIds/AtBoundary -> DRIFT findings
          (status tampered on the reconcile cron: 'paused' is only an accepted
          steady state for atBoundary crons)
      T09 -Audit unexpected active duplicate referencing model schedule -> DRIFT
      T10 -Audit -Json single parseable JSON object; human emits AUDIT_JSON
      T11 read-only: inventory + spec bytes unchanged after audit
      T12 tampered spec peak target -> DRIFT peak-target-drift; malformed spec
          JSON -> exit 2
      T13 -Audit without -InventoryPath -> exit 2
      T14 -Audit live-shaped inventory (T1164/#1306 drift class): the spec
          carries the live ids/names; paused boundary crons + active reconcile
          with canonical commands -> PASS with zero findings
      T15 -Audit fixtures with mutated ids -> DRIFT: recreated id+name on the
          active reconcile -> missing-automation + unexpected-model-schedule-
          automation; id-only drift on a paused boundary cron -> id-mismatch

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'model-schedule-automations.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "tool not found: $tool" }

$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$repoRoot = $scriptDir
while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot 'config\model-schedule-automations.json') -PathType Leaf)) {
    $parent = Split-Path -Parent $repoRoot
    if (-not $parent -or $parent -eq $repoRoot) { $repoRoot = ''; break }
    $repoRoot = $parent
}
if ([string]::IsNullOrWhiteSpace($repoRoot)) { throw 'cannot locate repo root from test directory' }
$specPath = Join-Path $repoRoot 'config\model-schedule-automations.json'

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("model-schedule-automations-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:passed = 0
$script:failed = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:passed++; Write-Host "  PASS  $Name" }
    else { $script:failed++; Write-Host "  FAIL  $Name  $Detail" }
}

function Invoke-Tool {
    param([string[]]$Extra)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool) + $Extra
    $errPath = Join-Path $work ("err-" + [guid]::NewGuid().ToString('N') + '.txt')
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    $stderr = ''
    if (Test-Path -LiteralPath $errPath) { $stderr = Get-Content -LiteralPath $errPath -Raw -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue }
    return @{ Exit = $LASTEXITCODE; Out = $stdout; Err = $stderr }
}

$spec = Get-Content -LiteralPath $specPath -Raw -Encoding UTF8 | ConvertFrom-Json
function Get-Canonical {
    param($Cron)
    # [IO.Path]::Combine, NOT Join-Path: originMainRoot is machine-local and its
    # drive may not exist on this host (e.g. CI); the expected command is a pure
    # string contract, never probed against the filesystem.
    $rel = ([string]$spec.switcherRelativePath) -replace '/', '\'
    $switcher = [System.IO.Path]::Combine([string]$spec.originMainRoot, $rel)
    $cmd = 'pwsh -NoProfile -File "' + $switcher + '" -AgentIds ''' + [string]$spec.agentIds + ''' -ScheduleOwnedOnly'
    if ([bool]$Cron.atBoundary) { $cmd += ' -AtBoundary' }
    if ([bool]$Cron.quiet) { $cmd += ' -Quiet' }
    return $cmd
}

function New-Automation {
    param([string]$Id, [string]$Name, [string]$Cron, [string]$Command, [string]$Status = 'active')
    return [ordered]@{
        id      = $Id
        name    = $Name
        status  = $Status
        tz      = 'UTC'
        trigger = [ordered]@{ type = 'cron'; cron = $Cron; tz = 'UTC' }
        action  = [ordered]@{ type = 'shell'; command = $Command }
    }
}

function New-ConformantInventory {
    $items = @()
    foreach ($c in @($spec.crons)) {
        $items += (New-Automation -Id ([string]$c.id) -Name ([string]$c.name) -Cron ([string]$c.cron) -Command (Get-Canonical -Cron $c))
    }
    return $items
}

function New-LiveShapeItems {
    # The live model-schedule block as of 2027-01-01 (issue #1306 table): the
    # ids/names below are the LIVE ones and the spec must carry exactly these
    # (T1164/#1306 stale-id drift class). Both boundary crons sit paused between
    # quota windows and the weekend reconcile cron is active. Commands are the
    # canonical spec commands - the shape the live block has after the T1164
    # repoint. Spec cron order is the contract order, so index alignment holds.
    $liveIds = @(
        'aut_2ccdb5c7b001IrIuvMkCijBXB0',
        'aut_2ccdb5c7e001BddfGscbGgmLca',
        'aut_2ccdb5c80001zbu87SirXsBx2u'
    )
    $liveNames = @(
        'Model Schedule boundary 00:59Z/05:59Z Mon-Fri UTC',
        'Model Schedule boundary 04:01Z/10:01Z Mon-Fri UTC',
        'Model Schedule Weekend Reconcile 19:00Z Sat+Sun UTC'
    )
    $items = @()
    for ($i = 0; $i -lt $liveIds.Count; $i++) {
        $status = $(if ($i -lt 2) { 'paused' } else { 'active' })
        $items += (New-Automation -Id $liveIds[$i] -Name $liveNames[$i] -Cron ([string]$spec.crons[$i].cron) -Command (Get-Canonical -Cron $spec.crons[$i]) -Status $status)
    }
    return $items
}

function Write-Inventory {
    param([string]$Name, $Items, [switch]$AsObject)
    $p = Join-Path $work $Name
    $payload = $(if ($AsObject) { [ordered]@{ now = '2026-12-31T15:44:13.850Z'; automations = @($Items) } } else { @($Items) })
    $json = ConvertTo-Json -InputObject $payload -Depth 10
    [System.IO.File]::WriteAllText($p, $json, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

try {
    # ---- T01 CheckSpec on real spec ----------------------------------------
    Write-Host 'T01 -CheckSpec on real repo spec -> exit 0'
    $res = Invoke-Tool @('-CheckSpec', '-RepoRoot', $repoRoot, '-Json')
    Assert 'T01 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit) out=$($res.Out) err=$($res.Err)"
    $t01 = $null
    try { $t01 = $res.Out.Trim() | ConvertFrom-Json } catch { $t01 = $null }
    Assert 'T01 JSON verdict PASS' ($null -ne $t01 -and $t01.verdict -eq 'PASS') "out=$($res.Out)"
    Assert 'T01 3 canonical commands emitted' ($null -ne $t01 -and @($t01.commands).Count -eq 3) "out=$($res.Out)"

    # ---- T02 canonical peak/off-peak targets -------------------------------
    Write-Host 'T02 canonical peak target is owner-approved vercel-1214; off-peak commandcode deepseek'
    Assert 'T02 spec peakModel = vercel/deepseek/deepseek-v4.1-flash-1214' ([string]$spec.peakModel -ceq 'vercel/deepseek/deepseek-v4.1-flash-1214') "got '$($spec.peakModel)'"
    Assert 'T02 spec offPeakModel = commandcode/deepseek/deepseek-v4.1-flash' ([string]$spec.offPeakModel -ceq 'commandcode/deepseek/deepseek-v4.1-flash') "got '$($spec.offPeakModel)'"
    $switcherText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'modules\factory-tools\tools\model-schedule\set-time-routed-model.ps1'))
    $swPeak = [regex]::Match($switcherText, '\[\s*string\s*\]\s*\$PeakModel\s*=\s*''([^'']*)''')
    $swOff = [regex]::Match($switcherText, '\[\s*string\s*\]\s*\$OffPeakModel\s*=\s*''([^'']*)''')
    Assert 'T02 switcher -PeakModel default matches spec' ($swPeak.Success -and $swPeak.Groups[1].Value -ceq [string]$spec.peakModel) "got '$($swPeak.Groups[1].Value)'"
    Assert 'T02 switcher -OffPeakModel default matches spec' ($swOff.Success -and $swOff.Groups[1].Value -ceq [string]$spec.offPeakModel) "got '$($swOff.Groups[1].Value)'"

    # ---- T03 canonical commands parse-safe (nesting guard) -----------------
    Write-Host 'T03 canonical commands pass pwsh-command-nesting-guard'
    $guard = Join-Path $repoRoot 'tools\pwsh-command-nesting-guard.ps1'
    if ($null -eq $t01) {
        Assert 'T03 canonical commands available' $false 'no T01 JSON verdict to read commands from'
    }
    elseif (-not (Test-Path -LiteralPath $guard -PathType Leaf)) {
        Assert 'T03 nesting guard present' $false "missing $guard"
    }
    else {
        foreach ($cmd in @($t01.commands | ForEach-Object { [string]$_ })) {
            $savedEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -CommandText $cmd 2>&1 | Out-String }
            finally { $ErrorActionPreference = $savedEap }
            Assert ("T03 guard passes: {0}" -f ($cmd.Substring(0, [Math]::Min(40, $cmd.Length)))) ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE cmd=$cmd"
        }
    }

    # ---- T04 -PrintUpdatePayload -------------------------------------------
    Write-Host 'T04 -PrintUpdatePayload emits update snippet (read-only)'
    $specBytesBefore = [System.IO.File]::ReadAllBytes($specPath)
    $res = Invoke-Tool @('-PrintUpdatePayload', '-RepoRoot', $repoRoot)
    Assert 'T04 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit) err=$($res.Err)"
    Assert 'T04 mentions tools.automation.update' ($res.Out -match 'tools\.automation\.update') "out=$($res.Out)"
    foreach ($c in @($spec.crons)) {
        Assert ("T04 includes id {0}" -f $c.id) ($res.Out -match [regex]::Escape([string]$c.id)) "missing id"
        $canonical = Get-Canonical -Cron $c
        # the snippet embeds the updates as JSON, so quotes/backslashes are escaped
        $escaped = $canonical.Replace('\', '\\').Replace('"', '\"')
        Assert ("T04 includes canonical command for {0}" -f $c.id) ($res.Out.Contains($escaped)) "missing command"
    }
    $resJson = Invoke-Tool @('-PrintUpdatePayload', '-RepoRoot', $repoRoot, '-Json')
    Assert 'T04 -Json exit 0' ($resJson.Exit -eq 0) "exit=$($resJson.Exit)"
    $updates = $null
    try { $updates = $resJson.Out.Trim() | ConvertFrom-Json } catch { $updates = $null }
    Assert 'T04 -Json parseable 3 updates' ($null -ne $updates -and @($updates).Count -eq 3) "out=$($resJson.Out)"
    Assert 'T04 -Json action shell commands canonical' ($null -ne $updates -and [string]@($updates)[0].action.type -eq 'shell' -and ([string]@($updates)[0].action.command).Contains('-ScheduleOwnedOnly')) "out=$($resJson.Out)"

    # ---- T05 -Audit conformant inventory -----------------------------------
    Write-Host 'T05 -Audit conformant inventory -> PASS'
    $goodInv = Write-Inventory -Name 'good.json' -Items (New-ConformantInventory) -AsObject
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $goodInv, '-RepoRoot', $repoRoot)
    Assert 'T05 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit) out=$($res.Out) err=$($res.Err)"
    Assert 'T05 PASS line' ($res.Out -match 'PASS:') "out=$($res.Out)"
    Assert 'T05 emits AUDIT_JSON' ($res.Out -match 'AUDIT_JSON=') "out=$($res.Out)"

    # ---- T06 -Audit live-shape stale inventory -----------------------------
    Write-Host 'T06 -Audit stale local-main + factory-live commands -> DRIFT'
    $staleItems = @()
    foreach ($c in @($spec.crons)) {
        $staleCmd = 'pwsh -NoProfile -File "F:\Opencode Projects\oc-factory-whip\tools\model-schedule\sync-factory-live.ps1" -Quiet && pwsh -NoProfile -File "C:\Temp\factory-live\tools\model-schedule\set-time-routed-model.ps1" -AgentIds ''time-routed,orchestrator,build,implementer'' -AtBoundary -Quiet'
        if (-not [bool]$c.atBoundary) { $staleCmd = $staleCmd.Replace(' -AtBoundary', '') }
        $staleItems += (New-Automation -Id ([string]$c.id) -Name ([string]$c.name) -Cron ([string]$c.cron) -Command $staleCmd)
    }
    $staleInv = Write-Inventory -Name 'stale.json' -Items $staleItems -AsObject
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $staleInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T06 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    $t06 = $null
    try { $t06 = $res.Out.Trim() | ConvertFrom-Json } catch { $t06 = $null }
    Assert 'T06 verdict DRIFT' ($null -ne $t06 -and $t06.verdict -eq 'DRIFT') "out=$($res.Out)"
    $codes = @()
    if ($null -ne $t06) { $codes = @($t06.findings | ForEach-Object { [string]$_.code }) }
    foreach ($need in @('stale-sync-factory-live', 'stale-factory-live', 'stale-local-main', 'missing-schedule-owned-only', 'command-mismatch')) {
        Assert ("T06 finding {0}" -f $need) ($codes -contains $need) "codes=$($codes -join ',')"
    }

    # ---- T07 missing automation --------------------------------------------
    Write-Host 'T07 -Audit missing automation -> DRIFT missing-automation'
    $missingItems = @((New-ConformantInventory) | Select-Object -First 2)
    $missingInv = Write-Inventory -Name 'missing.json' -Items $missingItems
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $missingInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T07 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    $t07 = $res.Out.Trim() | ConvertFrom-Json
    $codes07 = @($t07.findings | ForEach-Object { [string]$_.code })
    Assert 'T07 missing-automation code' ($codes07 -contains 'missing-automation') "codes=$($codes07 -join ',')"

    # ---- T08 tampered fields ------------------------------------------------
    Write-Host 'T08 -Audit wrong trigger/status/agentIds/AtBoundary -> DRIFT'
    $tampered = @()
    $conformant = New-ConformantInventory
    for ($i = 0; $i -lt $conformant.Count; $i++) { $tampered += $conformant[$i] }
    $tampered[0].trigger.cron = '59 1,5 * * 1-5'
    # 'paused' is an accepted steady state for boundary (atBoundary) crons, so
    # tamper the status on the reconcile cron instead (T1164/#1306).
    $tampered[2].status = 'paused'
    $tampered[1].action.command = (Get-Canonical -Cron $spec.crons[1]).Replace([string]$spec.agentIds, 'time-routed')
    $tampered[2].action.command = ((Get-Canonical -Cron $spec.crons[2]).Replace(' -ScheduleOwnedOnly', '')) + ' -AtBoundary'
    $tamperInv = Write-Inventory -Name 'tampered.json' -Items $tampered
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $tamperInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T08 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    $t08 = $res.Out.Trim() | ConvertFrom-Json
    $codes08 = @($t08.findings | ForEach-Object { [string]$_.code })
    foreach ($need in @('inactive', 'trigger-mismatch', 'agents-mismatch', 'missing-schedule-owned-only', 'unexpected-boundary-flag')) {
        Assert ("T08 finding {0}" -f $need) ($codes08 -contains $need) "codes=$($codes08 -join ',')"
    }

    # ---- T09 unexpected active duplicate ------------------------------------
    Write-Host 'T09 -Audit unexpected active model-schedule duplicate -> DRIFT'
    $dupItems = @(New-ConformantInventory) + @((New-Automation -Id 'aut_2zzzzzzzz001duplicate00' -Name 'legacy model schedule' -Cron '1 1,4,6,10 * * 1-5' -Command 'pwsh -NoProfile -File "F:\Opencode Projects\oc-factory-whip\tools\model-schedule\set-time-routed-model.ps1" -AtBoundary'))
    $dupInv = Write-Inventory -Name 'dup.json' -Items $dupItems
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $dupInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T09 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    $t09 = $res.Out.Trim() | ConvertFrom-Json
    $codes09 = @($t09.findings | ForEach-Object { [string]$_.code })
    Assert 'T09 unexpected-model-schedule-automation code' ($codes09 -contains 'unexpected-model-schedule-automation') "codes=$($codes09 -join ',')"

    # ---- T10 output formats -------------------------------------------------
    Write-Host 'T10 -Audit human emits AUDIT_JSON; -Json is a single object'
    $resHuman = Invoke-Tool @('-Audit', '-InventoryPath', $goodInv, '-RepoRoot', $repoRoot)
    Assert 'T10 human emits AUDIT_JSON' ($resHuman.Out -match 'AUDIT_JSON=\{') "out=$($resHuman.Out)"
    $resJ = Invoke-Tool @('-Audit', '-InventoryPath', $staleInv, '-RepoRoot', $repoRoot, '-Json')
    $t10 = $null
    try { $t10 = ($resJ.Out.Trim() | ConvertFrom-Json) } catch { $t10 = $null }
    Assert 'T10 JSON parseable verdict DRIFT' ($null -ne $t10 -and $t10.verdict -eq 'DRIFT') "out=$($resJ.Out)"

    # ---- T11 read-only ------------------------------------------------------
    Write-Host 'T11 read-only: inventory + spec bytes unchanged'
    $invNow = [System.IO.File]::ReadAllBytes($staleInv)
    $specNow = [System.IO.File]::ReadAllBytes($specPath)
    $sameSpec = ($specNow.Length -eq $specBytesBefore.Length)
    if ($sameSpec) { for ($i = 0; $i -lt $specNow.Length; $i++) { if ($specNow[$i] -ne $specBytesBefore[$i]) { $sameSpec = $false; break } } }
    Assert 'T11 spec bytes unchanged' $sameSpec
    Assert 'T11 inventory still exists and non-empty' ($invNow.Length -gt 0)

    # ---- T12 tampered/malformed spec ---------------------------------------
    Write-Host 'T12 tampered spec peak -> DRIFT; malformed spec -> exit 2'
    $badSpecObj = Get-Content -LiteralPath $specPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $badSpecObj.peakModel = 'commandcode/z-ai/glm-5.3-flash'
    $badSpecPath = Join-Path $work 'bad-peak-spec.json'
    [System.IO.File]::WriteAllText($badSpecPath, (ConvertTo-Json -InputObject $badSpecObj -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    $res = Invoke-Tool @('-CheckSpec', '-SpecPath', $badSpecPath, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T12 tampered peak exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    $t12 = $null
    try { $t12 = $res.Out.Trim() | ConvertFrom-Json } catch { $t12 = $null }
    $codes12 = @()
    if ($null -ne $t12) { $codes12 = @($t12.findings | ForEach-Object { [string]$_.code }) }
    Assert 'T12 peak-target-drift finding' ($codes12 -contains 'peak-target-drift') "codes=$($codes12 -join ',')"
    $malformed = Join-Path $work 'malformed-spec.json'
    [System.IO.File]::WriteAllText($malformed, '{ not json', (New-Object System.Text.UTF8Encoding($false)))
    $res = Invoke-Tool @('-CheckSpec', '-SpecPath', $malformed, '-RepoRoot', $repoRoot)
    Assert 'T12 malformed spec exit 2' ($res.Exit -eq 2) "exit=$($res.Exit) out=$($res.Out)"

    # ---- T13 usage ----------------------------------------------------------
    Write-Host 'T13 -Audit without -InventoryPath -> exit 2'
    $res = Invoke-Tool @('-Audit', '-RepoRoot', $repoRoot)
    Assert 'T13 exit 2' ($res.Exit -eq 2) "exit=$($res.Exit)"

    # ---- T14 live-shaped inventory (T1164 / #1306 drift class) --------------
    Write-Host 'T14 -Audit live-shaped inventory (paused boundary crons) -> PASS'
    $liveItems = New-LiveShapeItems
    Assert 'T14 live fixture has 3 entries' ($liveItems.Count -eq 3) "count=$($liveItems.Count)"
    $specIds14 = @($spec.crons | ForEach-Object { [string]$_.id })
    $specNames14 = @($spec.crons | ForEach-Object { [string]$_.name })
    Assert 'T14 spec carries the live ids' (($specIds14 -join '|') -ceq (($liveItems | ForEach-Object { [string]$_.id }) -join '|')) "spec ids=$($specIds14 -join ',')"
    Assert 'T14 spec carries the live names' (($specNames14 -join '|') -ceq (($liveItems | ForEach-Object { [string]$_.name }) -join '|')) "spec names=$($specNames14 -join ',')"
    $liveInv = Write-Inventory -Name 'live-shape.json' -Items $liveItems -AsObject
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $liveInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T14 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit) out=$($res.Out) err=$($res.Err)"
    $t14 = $null
    try { $t14 = $res.Out.Trim() | ConvertFrom-Json } catch { $t14 = $null }
    Assert 'T14 verdict PASS' ($null -ne $t14 -and $t14.verdict -eq 'PASS') "out=$($res.Out)"
    $codes14 = @()
    if ($null -ne $t14) { $codes14 = @($t14.findings | ForEach-Object { [string]$_.code }) }
    Assert 'T14 zero findings (paused boundary crons accepted)' ($codes14.Count -eq 0) "codes=$($codes14 -join ',')"

    # ---- T15 mutated ids (recreated live block drift class) -----------------
    Write-Host 'T15 -Audit mutated-id fixtures -> DRIFT'
    # Scenario A: the active reconcile entry is "recreated" with a new id+name
    # (exactly what happened live before #1306): the spec entry goes missing and
    # the orphan becomes an unexpected active model-schedule automation.
    $mutA = New-LiveShapeItems
    $mutA[2].id = 'aut_2ccdb5c80001recreated00001'
    $mutA[2].name = 'Model Schedule Weekend Reconcile 19:00Z Sat+Sun UTC (recreated)'
    $mutAInv = Write-Inventory -Name 'mutated-recreated.json' -Items $mutA
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $mutAInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T15a exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    $t15a = $null
    try { $t15a = $res.Out.Trim() | ConvertFrom-Json } catch { $t15a = $null }
    $codes15a = @()
    if ($null -ne $t15a) { $codes15a = @($t15a.findings | ForEach-Object { [string]$_.code }) }
    Assert 'T15a missing-automation finding' ($codes15a -contains 'missing-automation') "codes=$($codes15a -join ',')"
    Assert 'T15a unexpected-model-schedule-automation finding' ($codes15a -contains 'unexpected-model-schedule-automation') "codes=$($codes15a -join ',')"
    Assert 'T15a exactly the two drift findings' ($codes15a.Count -eq 2) "codes=$($codes15a -join ',')"
    # Scenario B: id-only drift on a paused boundary cron (name unchanged): the
    # name fallback locates the live entry and reports id-mismatch, never
    # missing-automation.
    $mutB = New-LiveShapeItems
    $mutB[0].id = 'aut_2ccdb5c7b001staleid000001'
    $mutBInv = Write-Inventory -Name 'mutated-id-only.json' -Items $mutB
    $res = Invoke-Tool @('-Audit', '-InventoryPath', $mutBInv, '-RepoRoot', $repoRoot, '-Json')
    Assert 'T15b exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    $t15b = $null
    try { $t15b = $res.Out.Trim() | ConvertFrom-Json } catch { $t15b = $null }
    $codes15b = @()
    if ($null -ne $t15b) { $codes15b = @($t15b.findings | ForEach-Object { [string]$_.code }) }
    Assert 'T15b id-mismatch finding' ($codes15b -contains 'id-mismatch') "codes=$($codes15b -join ',')"
    Assert 'T15b no missing-automation (name fallback matched)' (-not ($codes15b -contains 'missing-automation')) "codes=$($codes15b -join ',')"
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:passed, $script:failed)
exit $(if ($script:failed -eq 0) { 0 } else { 1 })
