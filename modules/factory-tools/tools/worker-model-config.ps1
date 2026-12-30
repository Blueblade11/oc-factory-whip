<#
.SYNOPSIS
    Human-facing config CLI for worker model routing (T962 / #914).

.DESCRIPTION
    Verbs:
      show
      free list
      free add <provider/model>
      free remove <provider/model>
      lead set <provider/model>
      lead clear
      provider allow <provider>
      provider deny <provider>
      pin set <agent> <model>
      pin clear <agent>
      doctor

    Every mutating verb: backup -> surgical JSON patch (temp) -> selector preview
    (-NoRotationAdvance) -> worker-model-allocation-tests.ps1 -> print diff ->
    confirm required unless -Yes. No partial writes on failure.

    Hermetic use: override paths (-RegistryPath, -BucketsPath, -OpencodeConfigPath,
    -SelectorScript, -AllocationTestsScript, -CooldownStatePath, -RotationStatePath,
    -HostProfilePath, -Now). No live state writes when pointed at fixtures.
#>
[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Verb = '',
    [Parameter(Position=1)][string]$Action = '',
    [Parameter(Position=2)][string]$Arg1 = '',
    [Parameter(Position=3)][string]$Arg2 = '',
    [string]$RegistryPath = '',
    [string]$BucketsPath = '',
    [string]$OpencodeConfigPath = '',
    [string]$SelectorScript = '',
    [string]$AllocationTestsScript = '',
    [string]$HostProfilePath = '',
    [string]$CooldownStatePath = '',
    [string]$RotationStatePath = '',
    [string]$Now = '',
    [switch]$Yes,
    [switch]$NoAllocationTests,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

function Get-RepoRoot {
    $here = $PSScriptRoot
    return (Resolve-Path -LiteralPath (Join-Path $here '..\..\..') -ErrorAction Stop).Path
}
function Resolve-Default([string]$Value, [string]$Default) { if ([string]::IsNullOrWhiteSpace($Value)) { return $Default } return $Value }

$repoRoot = Get-RepoRoot
$RegistryPath = Resolve-Default $RegistryPath (Join-Path $repoRoot 'docs\registries\worker-models\infinite-quota-registry.json')
$BucketsPath = Resolve-Default $BucketsPath (Join-Path $repoRoot 'docs\registries\worker-models\model-category-buckets.json')
$SelectorScript = Resolve-Default $SelectorScript (Join-Path $repoRoot 'modules\factory-tools\tools\worker-model-select.ps1')
$AllocationTestsScript = Resolve-Default $AllocationTestsScript (Join-Path $repoRoot 'modules\factory-tools\tools\worker-model-allocation-tests.ps1')
$CooldownStatePath = Resolve-Default $CooldownStatePath (Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json')
$RotationStatePath = Resolve-Default $RotationStatePath (Join-Path $repoRoot 'orchestration\state\worker-model-rotation.json')
if ([string]::IsNullOrWhiteSpace($OpencodeConfigPath)) { $OpencodeConfigPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json' }

function Fail([string]$Message) { throw "worker-model-config: $Message" }

function Read-JsonFile([string]$Path, [string]$Label) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Fail "$Label not found: $Path" }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { Fail "$Label is empty: $Path" }
    try { return $raw | ConvertFrom-Json } catch { Fail "$Label is invalid JSON: $Path ($($_.Exception.Message))" }
}
function Read-JsonFileOrNull([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try { return $raw | ConvertFrom-Json } catch { return $null }
}
function Write-JsonAtomic([string]$Path, [object]$Obj) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = $Obj | ConvertTo-Json -Depth 100
    $tmp = "$Path.tmp.$([guid]::NewGuid().ToString('N'))"
    [System.IO.File]::WriteAllText($tmp, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Backup-File([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $bak = "$Path.bak.$stamp.$([guid]::NewGuid().ToString('N').Substring(0,6))"
    Copy-Item -LiteralPath $Path -Destination $bak -Force
    return $bak
}
function Get-BaseModelId([string]$ModelId) {
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return '' }
    if ($ModelId -match '^(.*)#[^#]+$') { return $Matches[1] }
    return $ModelId
}
function Normalize-Model([string]$ModelId) {
    $m = (Get-BaseModelId $ModelId).Trim()
    if (-not $m) { Fail 'model is required' }
    if ($m -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._:/-]+$') { Fail "model must be provider/model form: $m" }
    return $m
}
function Get-JsonProp($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}
function Set-JsonProp($Obj, [string]$Name, $Value) {
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force } else { $p.Value = $Value }
}
function Remove-JsonProp($Obj, [string]$Name) {
    if ($null -eq $Obj) { return }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { $Obj.PSObject.Properties.Remove($Name) | Out-Null }
}
function Get-UtcNowIso() {
    if ($Now) { return ([DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}function Get-RegistryModelId([string]$FullModel) {
    $base = Normalize-Model $FullModel
    $parts = $base.Split('/',2)
    return [ordered]@{ provider = $parts[0]; model_id = $parts[1]; full = $base }
}
function Ensure-BucketShape($Buckets) {
    $b = Get-JsonProp $Buckets 'buckets'
    if ($null -eq $b) { Fail 'buckets.json missing "buckets" object' }
    foreach ($cat in @('free','cheap','local')) {
        $c = Get-JsonProp $b $cat
        if ($null -eq $c) { Fail "buckets.json missing buckets.$cat" }
        if ($null -eq (Get-JsonProp $c 'entries')) { Set-JsonProp $c 'entries' @() }
    }
    $free = Get-JsonProp $b 'free'
    if ($null -eq (Get-JsonProp $free 'providers')) { Set-JsonProp $free 'providers' @() }
    return $Buckets
}
function Get-BucketEntries($Buckets, [string]$Category) {
    $b = Get-JsonProp $Buckets 'buckets'; $c = Get-JsonProp $b $Category
    $entries = Get-JsonProp $c 'entries'; if ($null -eq $entries) { return @() }; return @($entries)
}
function Set-BucketEntries($Buckets, [string]$Category, [object[]]$Entries) {
    $b = Get-JsonProp $Buckets 'buckets'; $c = Get-JsonProp $b $Category; Set-JsonProp $c 'entries' @($Entries)
}
function Get-FreeProviders($Buckets) {
    $b = Get-JsonProp $Buckets 'buckets'; $free = Get-JsonProp $b 'free'
    return @((Get-JsonProp $free 'providers') | ForEach-Object { [string]$_ } | Where-Object { $_ })
}
function Set-FreeProviders($Buckets, [string[]]$Providers) {
    $b = Get-JsonProp $Buckets 'buckets'; $free = Get-JsonProp $b 'free'
    $uniq = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Providers) { $pp = ([string]$p).Trim(); if ($pp -and -not $uniq.Contains($pp)) { $uniq.Add($pp) } }
    Set-JsonProp $free 'providers' @($uniq.ToArray())
}
function Find-RegistryEntry($Registry, [string]$Provider, [string]$ModelId) {
    foreach ($e in @((Get-JsonProp $Registry 'entries'))) { if ($null -eq $e) { continue }; if (([string](Get-JsonProp $e 'provider')) -eq $Provider -and ([string](Get-JsonProp $e 'model_id')) -eq $ModelId) { return $e } }
    return $null
}
function Ensure-RegistryEntryEligible($Registry, [string]$Provider, [string]$ModelId) {
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($e in @((Get-JsonProp $Registry 'entries'))) { if ($null -ne $e) { $entries.Add($e) } }
    $existing = Find-RegistryEntry $Registry $Provider $ModelId
    $nowIso = Get-UtcNowIso
    if ($null -ne $existing) {
        Set-JsonProp $existing 'eligibility_status' 'eligible'
        Set-JsonProp $existing 'last_verified_at' $nowIso
        $note = [string](Get-JsonProp $existing 'evidence')
        if (-not $note) { Set-JsonProp $existing 'evidence' 'manual config add via worker-model-config.ps1' }
        Set-JsonProp $Registry 'entries' @($entries.ToArray())
        return $Registry
    }
    $new = [pscustomobject]@{
        model_id = $ModelId; provider = $Provider; type = 'chat'; eligibility_status = 'eligible'
        cost_input_per_1m = 0; cost_output_per_1m = 0; monthly_usage = $null; source_urls = @()
        evidence = 'manual config add via worker-model-config.ps1 (verify with worker-model-audit.ps1)'
        retrieved_at = $nowIso; last_verified_at = $nowIso
        caveats = @('manually added; run worker-model-audit.ps1 to corroborate'); docs_corroboration = $null
    }
    $entries.Add($new) | Out-Null
    Set-JsonProp $Registry 'entries' @($entries.ToArray())
    return $Registry
}
function Mark-RegistryEntryIneligible($Registry, [string]$Provider, [string]$ModelId) {
    $existing = Find-RegistryEntry $Registry $Provider $ModelId
    if ($null -ne $existing) {
        Set-JsonProp $existing 'eligibility_status' 'ineligible'
        Set-JsonProp $existing 'evidence' 'removed from free rotation via worker-model-config.ps1'
        Set-JsonProp $existing 'last_verified_at' (Get-UtcNowIso)
    }
    return $Registry
}

function Show-Diff([string]$Label, [string]$Before, [string]$After) {
    Write-Host "--- diff: $Label ---"
    if ($Before -eq $After) { Write-Host '(no changes)'; return }
    $b = $Before -split "`r?`n"; $a = $After -split "`r?`n"
    $max = [Math]::Max($b.Count, $a.Count); $shown = 0
    for ($i = 0; $i -lt $max; $i++) {
        $bl = if ($i -lt $b.Count) { $b[$i] } else { '' }
        $al = if ($i -lt $a.Count) { $a[$i] } else { '' }
        if ($bl -ne $al) {
            if ($bl -ne '') { Write-Host "- $bl" }
            if ($al -ne '') { Write-Host "+ $al" }
            $shown++; if ($shown -ge 120) { Write-Host '... (diff truncated)'; break }
        }
    }
}
function Confirm-OrAbort([string]$Summary, [switch]$YesFlag) {
    if ($YesFlag) { Write-Host "CONFIRM: auto-approved (-Yes): $Summary"; return $true }
    $ans = Read-Host "Apply change? $Summary [y/N]"
    if ($ans -notmatch '^(?i:y|yes)$') { Fail "aborted by user (no changes applied): $Summary" }
    return $true
}
function Invoke-SelectorPreview([string]$BucketsTmp, [string]$RegistryTmp) {
    if (-not (Test-Path -LiteralPath $SelectorScript -PathType Leaf)) { Fail "selector script not found: $SelectorScript" }
    # Registry is loaded by fixed filename 'infinite-quota-registry.json' from -RegistryDir.
    # The staged registry MUST be placed under that exact name in its staging dir.
    $registryDir = Split-Path -Parent $RegistryTmp
    $registryName = Split-Path -Leaf $RegistryTmp
    if ($registryName -ne 'infinite-quota-registry.json') {
        Fail "staged registry must be named infinite-quota-registry.json for selector preview (got '$registryName')"
    }
    $args = @('-NoLogo','-NoProfile','-File', $SelectorScript, '-RegistryDir', $registryDir, '-CategoryBucketsPath', $BucketsTmp, '-NoRotationAdvance', '-Depth', '1')
    if ($HostProfilePath) { $args += @('-HostProfilePath', $HostProfilePath) }
    if ($CooldownStatePath -and (Test-Path -LiteralPath $CooldownStatePath)) { $args += @('-CooldownStatePath', $CooldownStatePath) }
    if ($RotationStatePath -and (Test-Path -LiteralPath $RotationStatePath)) { $args += @('-RotationStatePath', $RotationStatePath) }
    if ($Now) { $args += @('-Now', $Now) }
    $out = & pwsh @args 2>&1
    $exit = $LASTEXITCODE
    $txt = ($out | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    return [ordered]@{ exit_code = $exit; output = $txt }
}
function Invoke-AllocationTests() {
    if ($NoAllocationTests) { return [ordered]@{ skipped = $true; exit_code = 0; summary = 'skipped (-NoAllocationTests)'; output = '' } }
    if (-not (Test-Path -LiteralPath $AllocationTestsScript -PathType Leaf)) { Fail "allocation tests script not found: $AllocationTestsScript" }
    $out = & pwsh -NoLogo -NoProfile -File $AllocationTestsScript 2>&1
    $exit = $LASTEXITCODE
    $txt = ($out | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    $summaryLines = @($out | ForEach-Object { [string]$_ } | Where-Object { $_ -match 'PASS|FAIL|Summary|ALL TESTS|Error' } | Select-Object -Last 12)
    return [ordered]@{ skipped = $false; exit_code = $exit; summary = ($summaryLines -join [Environment]::NewLine); output = $txt }
}

function Get-CooldownSummary() {
    $state = Read-JsonFileOrNull $CooldownStatePath
    $out = @()
    if ($null -eq $state) { return $out }
    $models = Get-JsonProp $state 'models'
    if ($null -eq $models) { return $out }
    foreach ($p in $models.PSObject.Properties) { $v = $p.Value; $out += [ordered]@{ model = $p.Name; active_until = [string](Get-JsonProp $v 'active_until'); last_reason = [string](Get-JsonProp $v 'last_reason') } }
    return $out
}
function Get-SelectorPreviewObj([int]$Depth) {
    if (-not (Test-Path -LiteralPath $SelectorScript -PathType Leaf)) { return $null }
    $args = @('-NoLogo','-NoProfile','-File', $SelectorScript, '-RegistryDir', (Split-Path -Parent $RegistryPath), '-CategoryBucketsPath', $BucketsPath, '-NoRotationAdvance', '-Depth', "$Depth")
    if ($HostProfilePath) { $args += @('-HostProfilePath', $HostProfilePath) }
    if ($CooldownStatePath -and (Test-Path -LiteralPath $CooldownStatePath)) { $args += @('-CooldownStatePath', $CooldownStatePath) }
    if ($RotationStatePath -and (Test-Path -LiteralPath $RotationStatePath)) { $args += @('-RotationStatePath', $RotationStatePath) }
    if ($Now) { $args += @('-Now', $Now) }
    $out = & pwsh @args 2>&1
    $txt = ($out | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    $obj = $null; try { $obj = $txt | ConvertFrom-Json } catch { $obj = $null }
    return [ordered]@{ exit_code = $LASTEXITCODE; obj = $obj; text = $txt }
}
function Get-StaleWarnings($Registry) {
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Registry) { return @() }
    $maxAge = Get-JsonProp $Registry 'max_age_days'; if (-not $maxAge) { $maxAge = 7 }
    $nowDt = if ($Now) { [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } else { [DateTime]::UtcNow }
    foreach ($e in @((Get-JsonProp $Registry 'entries'))) {
        if ($null -eq $e) { continue }
        if (([string](Get-JsonProp $e 'eligibility_status')) -ne 'eligible') { continue }
        $lv = Get-JsonProp $e 'last_verified_at'; $fresh = $false
        if ($lv) { try { $dt = [DateTime]::Parse([string]$lv, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal); $fresh = (($nowDt - $dt).TotalDays -le [int]$maxAge) } catch { $fresh = $false } }
        if (-not $fresh) { $warnings.Add("stale/unverified free entry: $([string](Get-JsonProp $e 'provider'))/$([string](Get-JsonProp $e 'model_id')) (last_verified_at=$lv)") | Out-Null }
    }
    $retrieved = Get-JsonProp $Registry 'retrieved_at'
    if ($retrieved) { try { $dt = [DateTime]::Parse([string]$retrieved, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal); if (($nowDt - $dt).TotalDays -gt [int]$maxAge) { $warnings.Add("registry retrieved_at is stale: $retrieved") | Out-Null } } catch { $warnings.Add("registry retrieved_at invalid: $retrieved") | Out-Null } }
    return @($warnings.ToArray())
}

function Get-Pins($Config) {
    $pins = @(); if ($null -eq $Config) { return $pins }
    $agents = Get-JsonProp $Config 'agent'; if (-not $agents) { $agents = Get-JsonProp $Config 'agents' }
    if ($agents) { foreach ($p in $agents.PSObject.Properties) { $pins += [ordered]@{ agent = $p.Name; model = [string](Get-JsonProp $p.Value 'model'); variant = [string](Get-JsonProp $p.Value 'variant') } } }
    return $pins
}

function Invoke-Show() {
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $registry = Read-JsonFile $RegistryPath 'registry'
    $freeEntries = Get-BucketEntries $buckets 'free'
    $lead = Get-JsonProp $buckets 'lead'
    $leadModel = if ($lead) { [string](Get-JsonProp $lead 'model') } else { '' }
    $leadNote = if ($lead) { [string](Get-JsonProp $lead 'note') } else { '' }
    $freeProviders = Get-FreeProviders $buckets
    $d1 = Get-SelectorPreviewObj -Depth 1
    $d2 = Get-SelectorPreviewObj -Depth 2
    $cooldowns = @(Get-CooldownSummary)
    $warnings = @(Get-StaleWarnings $registry)
    $ocfg = Read-JsonFileOrNull $OpencodeConfigPath
    $pins = @(Get-Pins $ocfg)

    Write-Host '=== Worker Model Config (show) ==='
    Write-Host "Buckets:   $BucketsPath"
    Write-Host "Registry:  $RegistryPath"
    Write-Host "Opencode:  $OpencodeConfigPath"
    Write-Host ''
    Write-Host '-- Free rotation (bucket entries) --'
    Write-Host ('{0,-45} {1,-14} {2}' -f 'MODEL', 'PROVIDER', 'DEFAULT_VARIANT')
    foreach ($e in $freeEntries) { Write-Host ('{0,-45} {1,-14} {2}' -f [string](Get-JsonProp $e 'model'), [string](Get-JsonProp $e 'provider'), [string](Get-JsonProp $e 'default_variant')) }
    Write-Host "free providers: $($freeProviders -join ', ')"
    Write-Host ''
    Write-Host '-- Lead (depth-1 first_pick) --'
    if ($leadModel) { Write-Host "lead: $leadModel"; if ($leadNote) { Write-Host "note: $leadNote" } } else { Write-Host 'lead: (none)' }
    Write-Host ''
    Write-Host '-- Depth 1 chain (selector preview) --'
    if ($d1 -and $d1.obj) { Write-Host "selected: $([string](Get-JsonProp $d1.obj 'selected_model'))"; Write-Host "chain:    $((@((Get-JsonProp $d1.obj 'fallback_chain')) -join ' -> '))" } else { Write-Host '(selector preview unavailable)' }
    Write-Host ''
    Write-Host '-- Depth 2 chain (selector preview) --'
    if ($d2 -and $d2.obj) { Write-Host "selected: $([string](Get-JsonProp $d2.obj 'selected_model'))"; Write-Host "chain:    $((@((Get-JsonProp $d2.obj 'fallback_chain')) -join ' -> '))" } else { Write-Host '(selector preview unavailable)' }
    Write-Host ''
    Write-Host '-- Agent pins (opencode.json) --'
    if ($pins.Count -eq 0) { Write-Host '(none found / config not readable)' } else { foreach ($p in $pins) { Write-Host ("{0,-16} model={1} variant={2}" -f $p.agent, $p.model, $p.variant) } }
    Write-Host ''
    Write-Host '-- Cooldowns (active state file) --'
    if ($cooldowns.Count -eq 0) { Write-Host '(none)' } else { foreach ($c in $cooldowns) { Write-Host ("{0} until={1} reason={2}" -f $c.model, $c.active_until, $c.last_reason) } }
    Write-Host ''
    Write-Host '-- Stale registry warnings --'
    if ($warnings.Count -eq 0) { Write-Host '(none)' } else { foreach ($w in $warnings) { Write-Host "WARN: $w" } }

    $result = [ordered]@{
        free_entries = @($freeEntries | ForEach-Object { [ordered]@{ model=[string](Get-JsonProp $_ 'model'); provider=[string](Get-JsonProp $_ 'provider'); default_variant=[string](Get-JsonProp $_ 'default_variant') } })
        free_providers = @($freeProviders)
        lead = $leadModel
        depth1 = if ($d1 -and $d1.obj) { @((Get-JsonProp $d1.obj 'fallback_chain')) } else { @() }
        depth2 = if ($d2 -and $d2.obj) { @((Get-JsonProp $d2.obj 'fallback_chain')) } else { @() }
        pins = $pins
        cooldowns = $cooldowns
        stale_warnings = @($warnings)
    }
    if ($PassThru) { return [pscustomobject]$result }
}

function Invoke-MutatingApply {
    param(
        [string]$Summary,
        [hashtable]$FileChanges  # path -> @{ beforeText=string; afterText=string; label=string }
    )

    # 1) write staged temp files in a temp staging dir, preserving each file's basename.
    #    This is required for the registry: worker-model-select reads fixed filename
    #    'infinite-quota-registry.json' from -RegistryDir, so the staged registry must
    #    be presented under that exact name (D1).
    $stageDir = Join-Path ([System.IO.Path]::GetTempPath()) ('wmc-stage-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
    $staged = @{}
    foreach ($k in $FileChanges.Keys) {
        $e = $FileChanges[$k]
        $leaf = Split-Path -Leaf $k
        $targetDir = Join-Path $stageDir ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
        $tmp = Join-Path $targetDir $leaf
        [System.IO.File]::WriteAllText($tmp, $e.afterText, [System.Text.UTF8Encoding]::new($false))
        $staged[$k] = $tmp
    }

    try {
        # 2) selector preview against staged registry/buckets (if those files are being changed)
        $previewBuckets = $BucketsPath
        $previewRegistry = $RegistryPath
        if ($staged.ContainsKey($BucketsPath)) { $previewBuckets = $staged[$BucketsPath] }
        if ($staged.ContainsKey($RegistryPath)) { $previewRegistry = $staged[$RegistryPath] }
        Write-Host '--- selector preview (-NoRotationAdvance, depth 1) ---'
        $preview = Invoke-SelectorPreview -BucketsTmp $previewBuckets -RegistryTmp $previewRegistry
        Write-Host $preview.output
        if ($preview.exit_code -ne 0) { Fail "selector preview failed (exit $($preview.exit_code)); no files written" }

        # 3) allocation tests
        Write-Host '--- worker-model-allocation-tests.ps1 ---'
        $tests = Invoke-AllocationTests
        if ($tests.summary) { Write-Host $tests.summary }
        if (-not $tests.skipped -and $tests.exit_code -ne 0) { Fail "allocation tests failed (exit $($tests.exit_code)); no files written" }

        # 4) diff
        foreach ($k in $FileChanges.Keys) {
            $e = $FileChanges[$k]
            Show-Diff -Label $e.label -Before $e.beforeText -After $e.afterText
        }

        # 5) confirm
        Confirm-OrAbort -Summary $Summary -YesFlag:$Yes | Out-Null

        # 6) backup then commit atomically-with-rollback (D2).
        #    Backup every target first; only then move staged files into place.
        #    If any move fails, restore all previously committed targets from backups.
        $backups = @{}
        $orderedKeys = @($FileChanges.Keys)
        foreach ($k in $orderedKeys) {
            $bak = Backup-File $k
            if ($bak) { $backups[$k] = $bak }
        }
        $committed = New-Object System.Collections.Generic.List[string]
        try {
            foreach ($k in $orderedKeys) {
                $tmp = $staged[$k]
                Move-Item -LiteralPath $tmp -Destination $k -Force
                $committed.Add($k) | Out-Null
                $staged.Remove($k)
            }
        } catch {
            $rollbackErrors = New-Object System.Collections.Generic.List[string]
            # Restore committed files in reverse order.
            for ($ri = $committed.Count - 1; $ri -ge 0; $ri--) {
                $ck = $committed[$ri]
                try {
                    if ($backups.ContainsKey($ck) -and (Test-Path -LiteralPath $backups[$ck])) {
                        Copy-Item -LiteralPath $backups[$ck] -Destination $ck -Force
                    } elseif ($FileChanges.ContainsKey($ck)) {
                        # No prior file existed; restore original "absent" state best-effort by writing beforeText.
                        [System.IO.File]::WriteAllText($ck, $FileChanges[$ck].beforeText, [System.Text.UTF8Encoding]::new($false))
                    }
                } catch {
                    $rollbackErrors.Add("${ck}: $($_.Exception.Message)") | Out-Null
                }
            }
            if ($rollbackErrors.Count -gt 0) {
                Fail "commit failed and rollback had errors (manual recovery needed): $($_.Exception.Message); rollback errors: $($rollbackErrors -join '; ')"
            }
            Fail "commit failed; rolled back all changes (no partial state): $($_.Exception.Message)"
        }
        Write-Host 'APPLIED.'
        foreach ($k in $backups.Keys) { Write-Host "backup: $k -> $($backups[$k])" }
        return $backups
    } finally {
        foreach ($k in @($staged.Keys)) {
            if (Test-Path -LiteralPath $staged[$k]) { Remove-Item -LiteralPath $staged[$k] -Force -ErrorAction SilentlyContinue }
        }
        if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-FreeList() {
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $registry = Read-JsonFile $RegistryPath 'registry'
    $freeEntries = Get-BucketEntries $buckets 'free'
    Write-Host '=== free list ==='
    Write-Host ('{0,-45} {1,-14} {2,-8} {3}' -f 'MODEL', 'PROVIDER', 'DEFAULT', 'REGISTRY_STATUS')
    foreach ($e in $freeEntries) {
        $m = [string](Get-JsonProp $e 'model')
        $p = [string](Get-JsonProp $e 'provider')
        $dv = [string](Get-JsonProp $e 'default_variant')
        $mid = $m
        if ($m -match '^[^/]+/(.+)$') { $mid = $Matches[1] }
        $reg = Find-RegistryEntry $registry $p $mid
        $status = if ($reg) { [string](Get-JsonProp $reg 'eligibility_status') } else { '(missing)' }
        Write-Host ('{0,-45} {1,-14} {2,-8} {3}' -f $m, $p, $dv, $status)
    }
}

function Invoke-FreeAdd([string]$Model) {
    $mi = Get-RegistryModelId $Model
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $registry = Read-JsonFile $RegistryPath 'registry'
    Ensure-BucketShape $buckets | Out-Null
    # validate not denied provider
    $pp = Get-JsonProp $buckets 'provider_policy'
    if ($pp) {
        $denied = @((Get-JsonProp $pp 'denied_providers') | ForEach-Object { [string]$_ })
        if ($denied -contains $mi.provider) { Fail "provider '$($mi.provider)' is denied by provider_policy; run 'provider allow $($mi.provider)' first" }
    }
    # (T987/T1087 owner directive 2026-12-30) umbrella provider models are no
    # longer hard-rejected here: provider_policy.denied_providers is the single
    # data-driven deny source (opencode was emptied to allow free opencode/hy4-flash-free).

    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($e in (Get-BucketEntries $buckets 'free')) { $entries.Add($e) }
    $exists = $false
    foreach ($e in $entries) { if (([string](Get-JsonProp $e 'model')) -eq $mi.full) { $exists = $true; break } }
    if (-not $exists) {
        $entries.Add([pscustomobject]@{
            model = $mi.full; provider = $mi.provider; variants = @(); default_variant = $null
            cost_input_per_1m = 0; cost_output_per_1m = 0
            source_url = 'manual-config (verify with worker-model-audit.ps1)'
            note = 'added via worker-model-config.ps1'
        }) | Out-Null
    }
    Set-BucketEntries $buckets 'free' $entries.ToArray()
    $providers = New-Object System.Collections.Generic.List[string]
    foreach ($p in (Get-FreeProviders $buckets)) { $providers.Add($p) }
    if (-not $providers.Contains($mi.provider)) { $providers.Add($mi.provider) }
    Set-FreeProviders $buckets $providers.ToArray()
    Ensure-RegistryEntryEligible $registry $mi.provider $mi.model_id | Out-Null

    $beforeBuckets = [System.IO.File]::ReadAllText($BucketsPath)
    $beforeRegistry = [System.IO.File]::ReadAllText($RegistryPath)
    $afterBuckets = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $afterRegistry = ($registry | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}
    $changes[$BucketsPath] = @{ beforeText = $beforeBuckets; afterText = $afterBuckets; label = 'model-category-buckets.json' }
    $changes[$RegistryPath] = @{ beforeText = $beforeRegistry; afterText = $afterRegistry; label = 'infinite-quota-registry.json' }
    Invoke-MutatingApply -Summary "free add $($mi.full)" -FileChanges $changes | Out-Null
}

function Invoke-FreeRemove([string]$Model) {
    $mi = Get-RegistryModelId $Model
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $registry = Read-JsonFile $RegistryPath 'registry'
    Ensure-BucketShape $buckets | Out-Null
    $entries = @((Get-BucketEntries $buckets 'free') | Where-Object { ([string](Get-JsonProp $_ 'model')) -ne $mi.full })
    Set-BucketEntries $buckets 'free' $entries
    # remove provider from providers list only if no remaining entry uses it
    $remainingProviders = @($entries | ForEach-Object { [string](Get-JsonProp $_ 'provider') } | Where-Object { $_ } | Select-Object -Unique)
    $newProviders = @((Get-FreeProviders $buckets) | Where-Object { $remainingProviders -contains $_ })
    Set-FreeProviders $buckets $newProviders
    Mark-RegistryEntryIneligible $registry $mi.provider $mi.model_id | Out-Null

    $beforeBuckets = [System.IO.File]::ReadAllText($BucketsPath)
    $beforeRegistry = [System.IO.File]::ReadAllText($RegistryPath)
    $afterBuckets = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $afterRegistry = ($registry | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}
    $changes[$BucketsPath] = @{ beforeText = $beforeBuckets; afterText = $afterBuckets; label = 'model-category-buckets.json' }
    $changes[$RegistryPath] = @{ beforeText = $beforeRegistry; afterText = $afterRegistry; label = 'infinite-quota-registry.json' }
    Invoke-MutatingApply -Summary "free remove $($mi.full)" -FileChanges $changes | Out-Null
}function Invoke-LeadSet([string]$Model) {
    $mi = Get-RegistryModelId $Model
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    # validate model exists in some bucket entry
    $found = $false
    foreach ($cat in @('free','cheap','local')) {
        foreach ($e in (Get-BucketEntries $buckets $cat)) { if (([string](Get-JsonProp $e 'model')) -eq $mi.full) { $found = $true; break } }
        if ($found) { break }
    }
    if (-not $found) { Fail "lead model '$($mi.full)' is not an existing bucket entry; add it to a bucket first" }
    $existing = Get-JsonProp $buckets 'lead'
    $note = if ($existing) { [string](Get-JsonProp $existing 'note') } else { "set via worker-model-config.ps1 $(Get-UtcNowIso)" }
    Set-JsonProp $buckets 'lead' ([pscustomobject]@{ model = $mi.full; note = $note })
    $before = [System.IO.File]::ReadAllText($BucketsPath)
    $after = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$BucketsPath] = @{ beforeText = $before; afterText = $after; label = 'model-category-buckets.json' }
    Invoke-MutatingApply -Summary "lead set $($mi.full)" -FileChanges $changes | Out-Null
}

function Invoke-LeadClear() {
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $existing = Get-JsonProp $buckets 'lead'
    if ($null -eq $existing) { Write-Host 'lead already clear (no change)'; return }
    Remove-JsonProp $buckets 'lead'
    $before = [System.IO.File]::ReadAllText($BucketsPath)
    $after = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$BucketsPath] = @{ beforeText = $before; afterText = $after; label = 'model-category-buckets.json' }
    Invoke-MutatingApply -Summary 'lead clear' -FileChanges $changes | Out-Null
}

function Get-ProviderPolicy($Buckets) {
    $pp = Get-JsonProp $Buckets 'provider_policy'
    if ($null -eq $pp) {
        $pp = [pscustomobject]@{ denied_providers = @() }
        Set-JsonProp $Buckets 'provider_policy' $pp
    }
    if ($null -eq (Get-JsonProp $pp 'denied_providers')) { Set-JsonProp $pp 'denied_providers' @() }
    return $pp
}

function Invoke-ProviderAllow([string]$Provider) {
    $p = $Provider.Trim(); if (-not $p) { Fail 'provider name is required' }
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $pp = Get-ProviderPolicy $buckets
    $denied = New-Object System.Collections.Generic.List[string]
    foreach ($d in @((Get-JsonProp $pp 'denied_providers'))) { $dd = [string]$d; if ($dd -and $dd -ne $p) { $denied.Add($dd) } }
    Set-JsonProp $pp 'denied_providers' @($denied.ToArray())
    $before = [System.IO.File]::ReadAllText($BucketsPath)
    $after = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$BucketsPath] = @{ beforeText = $before; afterText = $after; label = 'model-category-buckets.json' }
    Invoke-MutatingApply -Summary "provider allow $p" -FileChanges $changes | Out-Null
}

function Invoke-ProviderDeny([string]$Provider) {
    $p = $Provider.Trim(); if (-not $p) { Fail 'provider name is required' }
    $buckets = Read-JsonFile $BucketsPath 'buckets'
    $pp = Get-ProviderPolicy $buckets
    $denied = New-Object System.Collections.Generic.List[string]
    foreach ($d in @((Get-JsonProp $pp 'denied_providers'))) { $dd = [string]$d; if ($dd) { $denied.Add($dd) } }
    if (-not $denied.Contains($p)) { $denied.Add($p) }
    Set-JsonProp $pp 'denied_providers' @($denied.ToArray())
    $before = [System.IO.File]::ReadAllText($BucketsPath)
    $after = ($buckets | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$BucketsPath] = @{ beforeText = $before; afterText = $after; label = 'model-category-buckets.json' }
    Invoke-MutatingApply -Summary "provider deny $p" -FileChanges $changes | Out-Null
}

function Get-AgentTable($Config) {
    $agents = Get-JsonProp $Config 'agent'
    if ($agents) { return @{ prop = 'agent'; obj = $agents } }
    $agents = Get-JsonProp $Config 'agents'
    if ($agents) { return @{ prop = 'agents'; obj = $agents } }
    # default to 'agent' key
    $new = [pscustomobject]@{}
    Set-JsonProp $Config 'agent' $new
    return @{ prop = 'agent'; obj = $new }
}

function Invoke-PinSet([string]$Agent, [string]$Model) {
    $a = $Agent.Trim(); if (-not $a) { Fail 'agent name is required' }
    $m = $Model.Trim(); if (-not $m) { Fail 'model is required' }
    # basic model shape validation (allow provider/model or provider/model#variant)
    if ($m -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._:/-]+(#[A-Za-z0-9._-]+)?$') { Fail "model must be provider/model form: $m" }
    $cfg = Read-JsonFile $OpencodeConfigPath 'opencode.json'
    $t = Get-AgentTable $cfg
    $agents = $t.obj
    $agentObj = Get-JsonProp $agents $a
    if ($null -eq $agentObj) { $agentObj = [pscustomobject]@{}; Set-JsonProp $agents $a $agentObj }
    Set-JsonProp $agentObj 'model' $m
    $before = [System.IO.File]::ReadAllText($OpencodeConfigPath)
    $after = ($cfg | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$OpencodeConfigPath] = @{ beforeText = $before; afterText = $after; label = 'opencode.json' }
    Invoke-MutatingApply -Summary "pin set $a $m" -FileChanges $changes | Out-Null
}

function Invoke-PinClear([string]$Agent) {
    $a = $Agent.Trim(); if (-not $a) { Fail 'agent name is required' }
    $cfg = Read-JsonFile $OpencodeConfigPath 'opencode.json'
    $t = Get-AgentTable $cfg
    $agents = $t.obj
    $agentObj = Get-JsonProp $agents $a
    if ($null -eq $agentObj) { Write-Host "pin already clear for agent '$a' (no change)"; return }
    Remove-JsonProp $agentObj 'model'
    $before = [System.IO.File]::ReadAllText($OpencodeConfigPath)
    $after = ($cfg | ConvertTo-Json -Depth 100) + [Environment]::NewLine
    $changes = @{}; $changes[$OpencodeConfigPath] = @{ beforeText = $before; afterText = $after; label = 'opencode.json' }
    Invoke-MutatingApply -Summary "pin clear $a" -FileChanges $changes | Out-Null
}function Invoke-Doctor() {
    $issues = New-Object System.Collections.Generic.List[string]
    $ok = New-Object System.Collections.Generic.List[string]

    $buckets = $null; $registry = $null; $ocfg = $null
    try { $buckets = Read-JsonFile $BucketsPath 'buckets'; $ok.Add('buckets.json: valid JSON') | Out-Null } catch { $issues.Add("buckets.json: $($_.Exception.Message)") | Out-Null }
    try { $registry = Read-JsonFile $RegistryPath 'registry'; $ok.Add('registry.json: valid JSON') | Out-Null } catch { $issues.Add("registry.json: $($_.Exception.Message)") | Out-Null }
    try { $ocfg = Read-JsonFile $OpencodeConfigPath 'opencode.json'; $ok.Add('opencode.json: valid JSON') | Out-Null } catch { $issues.Add("opencode.json: $($_.Exception.Message)") | Out-Null }

    if ($buckets) {
        try { Ensure-BucketShape $buckets | Out-Null; $ok.Add('buckets shape: ok') | Out-Null } catch { $issues.Add("buckets shape: $($_.Exception.Message)") | Out-Null }
    }

    # stale registry warnings
    if ($registry) {
        $warnings = @(Get-StaleWarnings $registry)
        if ($warnings.Count -eq 0) { $ok.Add('registry freshness: ok') | Out-Null }
        else { foreach ($w in $warnings) { $issues.Add($w) | Out-Null } }
    }

    # drift: free bucket entries vs registry
    if ($buckets -and $registry) {
        foreach ($e in (Get-BucketEntries $buckets 'free')) {
            $m = [string](Get-JsonProp $e 'model')
            $p = [string](Get-JsonProp $e 'provider')
            $mid = if ($m -match '^[^/]+/(.+)$') { $Matches[1] } else { $m }
            $reg = Find-RegistryEntry $registry $p $mid
            if ($null -eq $reg) { $issues.Add("drift: free bucket model $m missing from registry") | Out-Null }
            else {
                $status = [string](Get-JsonProp $reg 'eligibility_status')
                if ($status -ne 'eligible') { $issues.Add("drift: free bucket model $m registry status is '$status' (expected eligible)") | Out-Null }
            }
        }
        # registry infinite-quota entries not in free bucket (informational drift)
        $bucketSet = @{}
        foreach ($e in (Get-BucketEntries $buckets 'free')) { $bucketSet[[string](Get-JsonProp $e 'model')] = $true }
        foreach ($e in @((Get-JsonProp $registry 'entries'))) {
            if ($null -eq $e) { continue }
            if (([string](Get-JsonProp $e 'eligibility_status')) -ne 'eligible') { continue }
            $full = "$([string](Get-JsonProp $e 'provider'))/$([string](Get-JsonProp $e 'model_id'))"
            if (-not $bucketSet.ContainsKey($full)) { $issues.Add("drift: registry infinite-quota entry $full not present in free bucket") | Out-Null }
        }
        # provider list drift
        $declared = @(Get-FreeProviders $buckets)
        $actualProviders = @((Get-BucketEntries $buckets 'free') | ForEach-Object { [string](Get-JsonProp $_ 'provider') } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($ap in $actualProviders) { if (-not ($declared -contains $ap)) { $issues.Add("drift: provider '$ap' used by free entries but missing from buckets.free.providers") | Out-Null } }
        foreach ($dp in $declared) { if (-not ($actualProviders -contains $dp)) { $issues.Add("drift: buckets.free.providers contains '$dp' but no free entry uses it") | Out-Null } }
        $ok.Add('registry<->buckets cross-check: completed') | Out-Null
    }

    # lead drift
    if ($buckets) {
        $lead = Get-JsonProp $buckets 'lead'
        if ($lead) {
            $lm = [string](Get-JsonProp $lead 'model')
            $found = $false
            foreach ($cat in @('free','cheap','local')) { foreach ($e in (Get-BucketEntries $buckets $cat)) { if (([string](Get-JsonProp $e 'model')) -eq $lm) { $found = $true } } }
            if (-not $found) { $issues.Add("drift: lead model '$lm' is not an existing bucket entry") | Out-Null } else { $ok.Add('lead: ok') | Out-Null }
        } else { $ok.Add('lead: (none)') | Out-Null }
    }

    # opencode pins vs buckets/registry (best-effort)
    if ($ocfg -and $buckets) {
        $known = @{}
        foreach ($cat in @('free','cheap','local')) { foreach ($e in (Get-BucketEntries $buckets $cat)) { $known[[string](Get-JsonProp $e 'model')] = $true } }
        $pins = @(Get-Pins $ocfg)
        foreach ($pin in $pins) {
            $m = [string]$pin.model
            if (-not $m) { continue }
            $base = Get-BaseModelId $m
            if (-not $known.ContainsKey($base)) { $issues.Add("drift: opencode pin agent=$($pin.agent) model=$m not found in buckets (may be intentional)") | Out-Null }
        }
        $ok.Add('opencode pins cross-check: completed') | Out-Null
    }

    # selector preview
    $d1 = Get-SelectorPreviewObj -Depth 1
    if ($d1 -and $d1.exit_code -eq 0) { $ok.Add('selector preview (depth 1): ok') | Out-Null } else { $issues.Add("selector preview (depth 1) failed: $($d1.text)") | Out-Null }

    # allocation tests
    $tests = Invoke-AllocationTests
    if ($tests.skipped) { $ok.Add('allocation tests: skipped') | Out-Null }
    elseif ($tests.exit_code -eq 0) { $ok.Add('allocation tests: PASS') | Out-Null }
    else { $issues.Add("allocation tests: FAIL`n$($tests.summary)") | Out-Null }

    Write-Host '=== worker-model-config doctor ==='
    foreach ($x in $ok) { Write-Host "OK:   $x" }
    foreach ($x in $issues) { Write-Host "FAIL: $x" }
    $result = [ordered]@{ ok = @($ok.ToArray()); issues = @($issues.ToArray()); healthy = ($issues.Count -eq 0) }
    if ($PassThru) { return [pscustomobject]$result }
    if ($issues.Count -gt 0) { exit 1 }
}

# ---- dispatch ----
# normalize: allow "config show" style
if ($Verb -eq 'config') { $Verb = $Action; $Action = $Arg1; $Arg1 = $Arg2; $Arg2 = '' }

switch ($Verb.ToLowerInvariant()) {
    'show' { Invoke-Show; break }
    'free' {
        switch ($Action.ToLowerInvariant()) {
            'list' { Invoke-FreeList; break }
            'add' { if (-not $Arg1) { Fail 'free add requires <provider/model>' }; Invoke-FreeAdd $Arg1; break }
            'remove' { if (-not $Arg1) { Fail 'free remove requires <provider/model>' }; Invoke-FreeRemove $Arg1; break }
            default { Fail "unknown free action '$Action' (expected list|add|remove)" }
        }
        break
    }
    'lead' {
        switch ($Action.ToLowerInvariant()) {
            'set' { if (-not $Arg1) { Fail 'lead set requires <provider/model>' }; Invoke-LeadSet $Arg1; break }
            'clear' { Invoke-LeadClear; break }
            default { Fail "unknown lead action '$Action' (expected set|clear)" }
        }
        break
    }
    'provider' {
        switch ($Action.ToLowerInvariant()) {
            'allow' { if (-not $Arg1) { Fail 'provider allow requires <provider>' }; Invoke-ProviderAllow $Arg1; break }
            'deny' { if (-not $Arg1) { Fail 'provider deny requires <provider>' }; Invoke-ProviderDeny $Arg1; break }
            default { Fail "unknown provider action '$Action' (expected allow|deny)" }
        }
        break
    }
    'pin' {
        switch ($Action.ToLowerInvariant()) {
            'set' { if (-not $Arg1 -or -not $Arg2) { Fail 'pin set requires <agent> <model>' }; Invoke-PinSet $Arg1 $Arg2; break }
            'clear' { if (-not $Arg1) { Fail 'pin clear requires <agent>' }; Invoke-PinClear $Arg1; break }
            default { Fail "unknown pin action '$Action' (expected set|clear)" }
        }
        break
    }
    'doctor' { Invoke-Doctor; break }
    default {
        Write-Host 'Usage: worker-model-config.ps1 <show|free|lead|provider|pin|doctor> ...'
        Write-Host '  show'
        Write-Host '  free list|add <provider/model>|remove <provider/model>'
        Write-Host '  lead set <provider/model>|clear'
        Write-Host '  provider allow <provider>|deny <provider>'
        Write-Host '  pin set <agent> <model>|clear <agent>'
        Write-Host '  doctor'
        if (-not $Verb) { exit 2 }
        Fail "unknown verb '$Verb'"
    }
}