#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the verifier / explorer role model pool (T532 / #683, T539).

.DESCRIPTION
    Runs on PowerShell 5.1 and PowerShell 7. Verifies:
      A. verifier + explorer pool membership (free rotation + local fallback only,
         no deprecated provider-reported-free mistaken pin; T1106/#1082 removed
         the provider-reported free model from both role free rotations);
      B. zero deprecated pin strings in the active config/rules/tools set and no
         forbidden provider-reported-free entry for either role in the active profile;
      C. cooldown / exclusion fallback picks a free-rotation or local-fallback
         entry for both roles, and fails closed on pool/config violations.

    Host identity comes from tests/fixtures/host-adapter.json (T360 / #441), which
    mirrors the opt-in host profile and docs/registries/role-model-pool.json.

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$tool = Join-Path $scriptDir 'role-model-pool.ps1'
$registry = Join-Path (Join-Path $repoRoot 'docs\registries') 'role-model-pool.json'
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$exe = (Get-Process -Id $PID).Path

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-PoolTool {
    param([string[]]$Arguments)
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool) + $Arguments
    $out = & $exe @all 2>&1 | Out-String
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

function Write-JsonFixture {
    param([string]$Path, [string]$Json)
    [System.IO.File]::WriteAllText($Path, $Json, (New-Object System.Text.UTF8Encoding($false)))
}

$work = Join-Path $env:TEMP ('role-pool-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# T915 (#832) owner directive 2026-12-26: role dispatch chains carry '#low' or
# '#none' thinking defaults where the provider exposes the variant.
# T1106 (#1082) owner directive 2026-12-30: the provider-reported free model
# (and its #none variant) is removed from both verifier/explorer free rotations.
# Host identity is loaded from the host adapter fixture (T360 / #441).
$freeExpected = @($hostAdapter.rolePool.freeRotation)
$localExpected = @($hostAdapter.rolePool.localFallback)
$providerReportedFree = [string]$hostAdapter.models.remoteFree
$providerReportedFreeShort = ($providerReportedFree -split '/')[-1]
# T539: provider-reported free model id (D-247). The mistaken model-string
# string must not appear in active sources. Forbidden-mechanism tests use a
# synthetic sentinel so the mechanism stays covered.
$deprecatedPin = ([string]$hostAdapter.providers.remote) + '/hy4' + '.1-flash'
$profileRel = [string]$hostAdapter.profile

try {
    # ------------------------------------------------------------------ A ---
    Write-Host 'A. verifier / explorer pool membership'
    Assert 'A1 registry content file exists' (Test-Path -LiteralPath $registry -PathType Leaf) $registry
    $doc = [System.IO.File]::ReadAllText($registry).TrimStart([char]0xFEFF) | ConvertFrom-Json
    Assert 'A2 registry schema_version is 1.0' ([string]$doc.schema_version -eq '1.0')
    Assert 'A3 registry defines both roles' ($null -ne $doc.roles.PSObject.Properties['verifier'] -and $null -ne $doc.roles.PSObject.Properties['explorer'])

    foreach ($role in @('verifier', 'explorer')) {
        $r = $doc.roles.$role
        Assert "A4 $role free_rotation exact" ((@($r.free_rotation) -join ',') -eq ($freeExpected -join ',')) (@($r.free_rotation) -join ',')
        Assert "A5 $role local_fallback exact" ((@($r.local_fallback) -join ',') -eq ($localExpected -join ',')) (@($r.local_fallback) -join ',')
        Assert "A6 $role forbidden list does not block provider-reported free model" (-not (@($r.forbidden) -contains $providerReportedFree))
        Assert "A7 $role chain has no deprecated mistaken pin" ((@($r.free_rotation) + @($r.local_fallback) + @($r.forbidden)) -notcontains $deprecatedPin)
        Assert "A7b $role T1106 drift guard: no provider-reported free model in any rotation/fallback/forbidden list" (@((@($r.free_rotation) + @($r.local_fallback) + @($r.forbidden)) | Where-Object { ([string]$_) -match [regex]::Escape($providerReportedFreeShort) }).Count -eq 0) (@($r.free_rotation) + @($r.local_fallback) + @($r.forbidden) -join ',')
        $res = Invoke-PoolTool @('-Role', $role, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "A8 $role resolver exits 0" ($res.Code -eq 0) $res.Out
        Assert "A9 $role resolver chain exact" ($null -ne $j -and (@($j.fallback_chain) -join ',') -eq (($freeExpected + $localExpected) -join ',')) "$res.Out"
        Assert "A10 $role resolver selects first free entry" ($null -ne $j -and $j.selected_model -eq $freeExpected[0])
        $chainText = (@($r.free_rotation) + @($r.local_fallback)) -join ','
        Assert "A11 $role chain defaults to low/none variants (T915/#832)" ($chainText -match [regex]::Escape($freeExpected[1]) -and $chainText -notmatch [regex]::Escape($providerReportedFreeShort) -and $chainText -match [regex]::Escape($localExpected[0]) -and $chainText -notmatch '#(high|xhigh|max|medium)(,|$)')
    }
    Assert 'A12 registry documents T915 thinking policy (low/none default, owner-directed raise)' (([string]$doc.thinking_policy) -match 'T915' -and ([string]$doc.thinking_policy) -match 'LOW or NONE' -and ([string]$doc.thinking_policy) -match 'owner explicitly directs')

    # ------------------------------------------------------------------ B ---
    Write-Host 'B. active config/rules/tools set has zero deprecated mistaken pins'
    $activeFiles = @(
        $profileRel,
        'docs/workflow/worker-model-allocation.md',
        'docs/workflow/agent-orchestration-policy.md',
        'docs/model-time-routing.md',
        'docs/workflow/decision-model-gating.md',
        'docs/workflow/free-model-availability-probe.md',
        'skills/harness-rules/SKILL.md',
        'tools/orchestrator-escalate.ps1',
        'tools/agent-fallback-swap.ps1',
        'tools/role-model-pool.ps1',
        'modules/factory-tools/tools/model-schedule/set-time-routed-model.ps1',
        'README.md',
        'OSCAR_STATUS.md'
    )
    $totalHits = 0
    foreach ($rel in $activeFiles) {
        $full = Join-Path $repoRoot $rel
        Assert "B1 active file exists: $rel" (Test-Path -LiteralPath $full -PathType Leaf)
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $text = [System.IO.File]::ReadAllText($full)
            $hits = ([regex]::Matches($text, [regex]::Escape($deprecatedPin))).Count
            $totalHits += $hits
            Assert "B2 no deprecated mistaken pin in $rel" ($hits -eq 0) "hits=$hits"
        }
    }
    Assert 'B3 active set total deprecated mistaken pin count is 0' ($totalHits -eq 0) "hits=$totalHits"

    $profilePath = Join-Path $repoRoot ($profileRel -replace '/', '\')
    $profile = [System.IO.File]::ReadAllText($profilePath) | ConvertFrom-Json
    $allowedChain = @($freeExpected) + @($localExpected)
    $verifierConfigured = [string]$profile.agents.verifier.model
    Assert 'B4 verifier profile model is in role pool' ($allowedChain -contains $verifierConfigured) $verifierConfigured
    Assert 'B5 verifier profile model is not the deprecated mistaken pin' ($verifierConfigured -ne $deprecatedPin) $verifierConfigured
    $res = Invoke-PoolTool @('-Role', 'verifier', '-ConfigPath', $profilePath, '-Json')
    $j = $null
    try { $j = $res.Out | ConvertFrom-Json } catch { }
    Assert 'B6 verifier profile validated by resolver' ($res.Code -eq 0 -and $null -ne $j -and $j.configured_allowed -eq $true) $res.Out

    # Explorer is dispatched with a model explicitly (live config pin / selector);
    # validate both role pins against an hermetic config fixture.
    $goodConfig = Join-Path $work 'good-config.json'
    Write-JsonFixture $goodConfig ('{ "agents": { "verifier": { "model": "' + $freeExpected[0] + '" }, "explorer": { "model": "' + $localExpected[0] + '" } } }')
    foreach ($role in @('verifier', 'explorer')) {
        $res = Invoke-PoolTool @('-Role', $role, '-ConfigPath', $goodConfig, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "B7 $role config pin validated by resolver" ($res.Code -eq 0 -and $null -ne $j -and $j.configured_allowed -eq $true) $res.Out
    }

    # ------------------------------------------------------------------ C ---
    Write-Host 'C. cooldown / exclusion fallback for both roles'
    $now = '2026-12-25T12:00:00Z'
    $future = '2026-12-25T13:00:00Z'

    # Cooldown state is keyed on the BASE provider/model id (no '#variant').
    $freeBase = @($freeExpected | ForEach-Object { $_ -replace '#.*$' })
    $localBase = @($localExpected | ForEach-Object { $_ -replace '#.*$' })
    $cdPartial = Join-Path $work 'cooldown-partial.json'
    Write-JsonFixture $cdPartial ('{ "schema_version":"1.0", "models": { "' + $freeBase[0] + '": { "cool_off_until":"' + $future + '", "source":"test" } } }')
    $cdFreeAll = Join-Path $work 'cooldown-free-all.json'
    Write-JsonFixture $cdFreeAll ('{ "schema_version":"1.0", "models": { "' + ($freeBase -join '": { "cool_off_until":"' + $future + '", "source":"test" }, "') + '": { "cool_off_until":"' + $future + '", "source":"test" } } }')
    $cdAll = Join-Path $work 'cooldown-all.json'
    Write-JsonFixture $cdAll ('{ "schema_version":"1.0", "models": { "' + (($freeBase + $localBase) -join '": { "cool_off_until":"' + $future + '", "source":"test" }, "') + '": { "cool_off_until":"' + $future + '", "source":"test" } } }')
    $cdExpired = Join-Path $work 'cooldown-expired.json'
    Write-JsonFixture $cdExpired ('{ "schema_version":"1.0", "models": { "' + $freeBase[0] + '": { "cool_off_until":"2026-12-25T11:00:00Z", "source":"test" } } }')

    foreach ($role in @('verifier', 'explorer')) {
        $res = Invoke-PoolTool @('-Role', $role, '-CooldownStatePath', $cdPartial, '-Now', $now, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "C1 $role partial cooldown falls to remaining free entry" ($res.Code -eq 0 -and $null -ne $j -and $j.selected_model -eq $freeExpected[1]) $res.Out
        Assert "C2 $role cooling entries excluded from allowed" ($null -ne $j -and (@($j.allowed_candidates) -notcontains $freeExpected[0]) -and (@($j.allowed_candidates) -contains $freeExpected[1]))

        $res = Invoke-PoolTool @('-Role', $role, '-CooldownStatePath', $cdFreeAll, '-Now', $now, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "C3 $role all free cooling falls to local fallback" ($res.Code -eq 0 -and $null -ne $j -and $j.selected_model -eq $localExpected[0]) $res.Out
        Assert "C4 $role local fallback selection is in pool" ($null -ne $j -and (@($j.free_rotation) + @($j.local_fallback)) -contains $j.selected_model)

        $res = Invoke-PoolTool @('-Role', $role, '-CooldownStatePath', $cdAll, '-Now', $now, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "C5 $role exhausted pool escalates (no forbidden fallback)" ($res.Code -eq 3 -and $null -ne $j -and $null -eq $j.selected_model -and $j.escalate -eq $true) $res.Out

        $res = Invoke-PoolTool @('-Role', $role, '-CooldownStatePath', $cdExpired, '-ExcludeModel', $freeBase[0], '-Now', $now, '-Json')
        $j = $null
        try { $j = $res.Out | ConvertFrom-Json } catch { }
        Assert "C6 $role exclusion + expired cooldown picks remaining free rotation entry" ($res.Code -eq 0 -and $null -ne $j -and $j.selected_model -eq $freeExpected[1]) $res.Out
    }

    # Fail-closed negative cases (hermetic fixtures only).
    # C7: an out-of-pool config pin (the old mistaken ID) is refused.
    $badConfig = Join-Path $work 'bad-config.json'
    Write-JsonFixture $badConfig ('{ "agents": { "verifier": { "model": "' + $deprecatedPin + '" }, "explorer": { "model": "' + $deprecatedPin + '" } } }')
    $res = Invoke-PoolTool @('-Role', 'verifier', '-ConfigPath', $badConfig, '-Json')
    $j = $null
    try { $j = $res.Out | ConvertFrom-Json } catch { }
    Assert 'C7 out-of-pool role config pin refused (exit 5)' ($res.Code -eq 5 -and $null -ne $j -and $j.configured_allowed -eq $false) $res.Out

    # C8: forbidden-in-chain hygiene violation fails closed (synthetic sentinel).
    $sentinel = ([string]$hostAdapter.providers.remote) + '/forbidden-sentinel-model'
    $badPool = Join-Path $work 'bad-pool.json'
    Write-JsonFixture $badPool ('{ "schema_version":"1.0", "roles": { "verifier": { "free_rotation": ["' + $sentinel + '"], "local_fallback": ["' + $localExpected[0] + '"], "forbidden": ["' + $sentinel + '"] } } }')
    $res = Invoke-PoolTool @('-Role', 'verifier', '-PoolPath', $badPool, '-Json')
    Assert 'C8 forbidden model in pool content fails closed (exit 2)' ($res.Code -eq 2 -and $res.Out -match 'pool hygiene violation') $res.Out
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
