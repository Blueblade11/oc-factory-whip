#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the high-privacy (D-247) + role-pool dispatch
    enforcement (T1108 / #1084).

.DESCRIPTION
    Runs on PowerShell 5.1 and PowerShell 7. Covers:
      A. tools/high-privacy-policy.ps1 + docs/registries/high-privacy-dispatch.json
         (project allowlist, local allowlist, obsolete qwen4-workers, verified-ZDR
         expiry pass/expired/missing-date, missing registry fail closed);
      B. selector enforcement (modules/factory-tools/tools/worker-model-select.ps1):
         -HighPrivacy, -Project auto-detect, non-ZDR / obsolete / expired-ZDR
         exclusion, missing-policy fail closed, -Role role-model-pool invocation
         and membership restriction, unknown-role fail closed;
      C. dispatch-gate enforcement (tools/dispatch-gate.ps1): hard BLOCK (exit 3)
         before the exempt short-circuit for non-ZDR / expired / obsolete /
         missing-model / missing-policy / non-member role models, GO for allowed
         ZDR or local role member, -Agent verifier|explorer role derivation,
         role-model-pool invoked + fail-closed on missing pool.
      D. T1236 (#1366) verifier-note regressions: D1 role dispatch without a
         model fails closed, D2 config-driven activation (DISPATCH_GATE_PROJECT
         env + cwd resolution, no per-call flags), D4 shift-left ZDR expiry
         advisory, D5 cooldown-aware role-pool admission (gate forwards
         -CooldownStatePath; membership on allowed_candidates).

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$policyScript = Join-Path $scriptDir 'high-privacy-policy.ps1'
$rolePoolScript = Join-Path $scriptDir 'role-model-pool.ps1'
$selectScript = Join-Path $repoRoot 'modules\factory-tools\tools\worker-model-select.ps1'
$gateScript = Join-Path $scriptDir 'dispatch-gate.ps1'
$shippedPolicy = Join-Path $repoRoot 'docs\registries\high-privacy-dispatch.json'

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Script {
    # In-process invocation: captures output + exit code without spawning.
    param([string]$Script, [hashtable]$Params = @{})
    $raw = & $Script @Params 2>&1 | Out-String
    $code = $LASTEXITCODE
    $obj = $null
    try { $obj = $raw | ConvertFrom-Json } catch { $obj = $null }
    return @{ Raw = $raw; Code = $code; Obj = $obj }
}

$work = Join-Path $env:TEMP ('hp-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

Write-Host ''
Write-Host 'A. high-privacy policy registry + evaluator'

# Shipped registry content assertions.
$shipped = Get-Content -LiteralPath $shippedPolicy -Raw | ConvertFrom-Json
Assert 'A1 shipped registry schema_version 1.0' ([string]$shipped.schema_version -eq '1.0')
$shippedProjects = @($shipped.high_privacy_projects | ForEach-Object { [string]$_.name })
Assert 'A2 shipped project allowlist includes canada-immigration' ($shippedProjects -contains 'canada-immigration') "got=$($shippedProjects -join ',')"
$shippedLocal = @($shipped.local_allowed_models | ForEach-Object { [string]$_.model })
Assert 'A3 shipped local allowlist is basalt/qwen4-local only' ($shippedLocal.Count -eq 1 -and $shippedLocal[0] -eq 'basalt/qwen4-local') "got=$($shippedLocal -join ',')"
$shippedObsolete = @($shipped.obsolete_models | ForEach-Object { [string]$_.model })
Assert 'A4 shipped obsolete list blocks basalt/qwen4-workers' ($shippedObsolete -contains 'basalt/qwen4-workers')
$shippedZdr = @($shipped.zdr_allowlist | ForEach-Object { [string]$_.model })
Assert 'A5 shipped ZDR allowlist is hy4-flash + deepseek-v4.1-flash' ((($shippedZdr | Sort-Object) -join ',') -eq 'opencode-go/deepseek-v4.1-flash,opencode-go/hy4-flash') "got=$($shippedZdr -join ',')"
$zdrDatesOk = $true
foreach ($z in @($shipped.zdr_allowlist)) {
    if (-not ([string]$z.expires_at)) { $zdrDatesOk = $false }
    if (-not ([string]$z.verified_at)) { $zdrDatesOk = $false }
}
Assert 'A6 every shipped ZDR allowlist entry carries verified_at + expires_at' $zdrDatesOk
$shippedNotZdr = @('opencode-go/iceman-contributor-free', 'opencode-go/beam-contributor', 'commandcode/recursive/flint-v1.1:free')
foreach ($badModel in $shippedNotZdr) {
    $r = Invoke-Script -Script $policyScript -Params @{ Model = $badModel; Now = '2026-12-31T02:00:00Z'; Json = $true }
    Assert "A7 shipped registry blocks non-ZDR $badModel (exit 3)" ($r.Code -eq 3 -and $null -ne $r.Obj -and -not [bool]$r.Obj.model_verdict.allowed -and ([string]$r.Obj.model_verdict.kind -in @('not_zdr', 'obsolete'))) "code=$($r.Code) kind=$($r.Obj.model_verdict.kind)"
}
$rAllow = Invoke-Script -Script $policyScript -Params @{ Model = 'opencode-go/hy4-flash'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A8 shipped registry allows hy4-flash before expiry' ($rAllow.Code -eq 0 -and $null -ne $rAllow.Obj -and [bool]$rAllow.Obj.model_verdict.allowed -and [string]$rAllow.Obj.model_verdict.kind -eq 'zdr') "code=$($rAllow.Code)"
$rExp = Invoke-Script -Script $policyScript -Params @{ Model = 'opencode-go/hy4-flash'; Now = '2027-01-30T00:00:00Z'; Json = $true }
Assert 'A9 shipped registry blocks hy4-flash after expiry (zdr_expired)' ($rExp.Code -eq 3 -and [string]$rExp.Obj.model_verdict.kind -eq 'zdr_expired') "kind=$($rExp.Obj.model_verdict.kind)"
$rLocal = Invoke-Script -Script $policyScript -Params @{ Model = 'basalt/qwen4-local#low'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A10 shipped registry allows local model (variant-aware)' ($rLocal.Code -eq 0 -and [bool]$rLocal.Obj.model_verdict.allowed -and [string]$rLocal.Obj.model_verdict.kind -eq 'local')
$rWorkers = Invoke-Script -Script $policyScript -Params @{ Model = 'basalt/qwen4-workers'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A11 shipped registry blocks obsolete basalt/qwen4-workers' ($rWorkers.Code -eq 3 -and [string]$rWorkers.Obj.model_verdict.kind -eq 'obsolete')
$rProj = Invoke-Script -Script $policyScript -Params @{ Project = 'F:\Opencode Projects\canada-immigration'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A12 shipped registry matches canada-immigration project path' ($rProj.Code -eq 0 -and [bool]$rProj.Obj.project_listed -and [bool]$rProj.Obj.high_privacy_active)
$rProjNo = Invoke-Script -Script $policyScript -Params @{ Project = 'F:\Opencode Projects\oc-factory-whip'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A13 shipped registry does not flag ordinary projects' ($rProjNo.Code -eq 0 -and -not [bool]$rProjNo.Obj.project_listed)
$rMissingPolicy = Invoke-Script -Script $policyScript -Params @{ PolicyPath = (Join-Path $work 'no-such-policy.json'); Model = 'basalt/qwen4-local'; Json = $true }
Assert 'A14 missing policy registries fail closed (exit 2)' ($rMissingPolicy.Code -eq 2)

# Fixture registry used by selector + gate tests.
$hpFixturePath = Join-Path $work 'hp-fixture.json'
[System.IO.File]::WriteAllText($hpFixturePath, @'
{
  "schema_version": "1.0",
  "policy": "hermetic T1108 fixture",
  "updated_at": "2026-12-31T00:00:00Z",
  "high_privacy_projects": [
    { "name": "fixture-privacy-proj", "paths": [ "F:\\fixture\\fixture-privacy-proj" ] }
  ],
  "local_allowed_models": [
    { "model": "basalt/qwen4-local", "provider": "basalt" }
  ],
  "obsolete_models": [
    { "model": "basalt/qwen4-workers", "reason": "obsolete fixture model" }
  ],
  "zdr_allowlist": [
    { "model": "opencode-go/zdr-one", "provider": "opencode-go", "retention_days": 0, "verified_at": "2026-12-01T00:00:00Z", "expires_at": "2027-06-01T00:00:00Z" },
    { "model": "opencode-go/zdr-expired", "provider": "opencode-go", "retention_days": 0, "verified_at": "2025-06-01T00:00:00Z", "expires_at": "2026-01-01T00:00:00Z" },
    { "model": "opencode-go/zdr-nodate", "provider": "opencode-go", "retention_days": 0, "verified_at": "2026-12-01T00:00:00Z" }
  ]
}
'@, $utf8NoBom)
$rFixtureNoDate = Invoke-Script -Script $policyScript -Params @{ PolicyPath = $hpFixturePath; Model = 'opencode-go/zdr-nodate'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A15 ZDR entry without expires_at fails closed (zdr_expiry_invalid)' ($rFixtureNoDate.Code -eq 3 -and [string]$rFixtureNoDate.Obj.model_verdict.kind -eq 'zdr_expiry_invalid') "kind=$($rFixtureNoDate.Obj.model_verdict.kind)"
$rFixtureExp = Invoke-Script -Script $policyScript -Params @{ PolicyPath = $hpFixturePath; Model = 'opencode-go/zdr-expired'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A16 expired ZDR fixture entry blocked (zdr_expired)' ($rFixtureExp.Code -eq 3 -and [string]$rFixtureExp.Obj.model_verdict.kind -eq 'zdr_expired')
$rFixtureOk = Invoke-Script -Script $policyScript -Params @{ PolicyPath = $hpFixturePath; Model = 'opencode-go/zdr-one#low'; Now = '2026-12-31T02:00:00Z'; Json = $true }
Assert 'A17 valid ZDR fixture entry allowed (variant-aware)' ($rFixtureOk.Code -eq 0 -and [bool]$rFixtureOk.Obj.model_verdict.allowed -and [string]$rFixtureOk.Obj.model_verdict.kind -eq 'zdr')

Write-Host ''
Write-Host 'B. selector high-privacy + role-pool enforcement'

$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), @'
{
  "schema_version": "1.0",
  "retrieved_at": "2026-12-30T00:00:00Z",
  "max_age_days": 36500,
  "entries": [
    { "model_id": "iceman-contributor-free", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T00:00:00Z", "retrieved_at": "2026-12-30T00:00:00Z" },
    { "model_id": "beam-contributor", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T00:00:00Z", "retrieved_at": "2026-12-30T00:00:00Z" },
    { "model_id": "zdr-one", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T00:00:00Z", "retrieved_at": "2026-12-30T00:00:00Z" }
  ]
}
'@, $utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), @'
{ "schema_version": "1.0", "max_age_days": 36500, "audit_at": "2026-12-30T00:00:00Z", "top_three": [] }
'@, $utf8NoBom)
$hostProfileSel = Join-Path $work 'host-profile-hp.json'
[System.IO.File]::WriteAllText($hostProfileSel, @'
{
  "schema_version": "1.0",
  "name": "t1108-fixture",
  "free_rotation": { "providers": [ "opencode-go" ] },
  "chains": {
    "depth1": [ "basalt/qwen4-local", "opencode-go/zdr-one", "opencode-go/iceman-contributor-free", "opencode-go/hy4-flash", "basalt/qwen4-workers" ],
    "depth2": [ "basalt/qwen4-local", "opencode-go/zdr-one", "basalt/qwen4-workers" ],
    "escalation": [ "opencode-go/zdr-one", "opencode-go/iceman-contributor-free", "basalt/qwen4-local" ]
  },
  "local": { "providers": [ "basalt" ] }
}
'@, $utf8NoBom)
$healthyFixture = Join-Path $work 'local-healthy.json'
[System.IO.File]::WriteAllText($healthyFixture, '{"data":[]}', $utf8NoBom)
$noCooldown = Join-Path $work 'cooldown-none.json'
[System.IO.File]::WriteAllText($noCooldown, '{"schema_version":"1.0","models":{}}', $utf8NoBom)
$selBase = @{
    NoCategoryBuckets = $true
    HostProfilePath = $hostProfileSel
    RegistryDir = $regDir
    CooldownStatePath = $noCooldown
    LocalModelsFixturePath = $healthyFixture
    PaidRoutingDbPath = (Join-Path $work 'no-paid-db.sqlite')
    PaidSpendLedgerPath = (Join-Path $work 'paid-ledger.json')
    NoRotationAdvance = $true
    SkipLocalProbe = $true
}

# Baseline: without high privacy / role the chain is unchanged.
$rBase = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; RotationStatePath = (Join-Path $work 'rot-base.json') })
$baseChain = @($rBase.Obj.fallback_chain)
Assert 'B1 baseline (no -HighPrivacy/-Project) exits 0 and is not high-privacy' ($rBase.Code -eq 0 -and $rBase.Obj.high_privacy.active -eq $false) "code=$($rBase.Code) active=$($rBase.Obj.high_privacy.active)"
Assert 'B2 baseline chain retains iceman-contributor-free (unchanged behavior)' ($baseChain -contains 'opencode-go/iceman-contributor-free') "chain=$($baseChain -join ',')"

# -HighPrivacy: non-ZDR, obsolete and unlisted models excluded; local + valid ZDR kept.
$rHp = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RotationStatePath = (Join-Path $work 'rot-hp.json') })
$hpChain = @($rHp.Obj.fallback_chain)
$hpReasons = @($rHp.Obj.reasons) -join "`n"
Assert 'B3 -HighPrivacy exits 0 with local + valid ZDR chain' ($rHp.Code -eq 0 -and ($hpChain -contains 'basalt/qwen4-local') -and ($hpChain -contains 'opencode-go/zdr-one')) "code=$($rHp.Code);chain=$($hpChain -join ',')"
Assert 'B4 -HighPrivacy excludes non-ZDR iceman-contributor-free' (-not ($hpChain -contains 'opencode-go/iceman-contributor-free')) "chain=$($hpChain -join ',')"
Assert 'B5 -HighPrivacy excludes obsolete basalt/qwen4-workers' (-not ($hpChain -contains 'basalt/qwen4-workers')) "chain=$($hpChain -join ',')"
Assert 'B6 -HighPrivacy excludes ZDR model missing from allowlist (hy4-flash not in fixture)' (-not ($hpChain -contains 'opencode-go/hy4-flash')) "chain=$($hpChain -join ',')"
Assert 'B7 -HighPrivacy output records policy active + loaded' ($rHp.Obj.high_privacy.active -eq $true -and $rHp.Obj.high_privacy.policy_loaded -eq $true -and $rHp.Obj.high_privacy.error -eq $null)
Assert 'B8 -HighPrivacy reasons cite high-privacy for blocked candidates' ($hpReasons -match 'high-privacy policy' -and $hpReasons -match 'not on the high-privacy local/ZDR allowlist') "reasons=$hpReasons"

# Expired ZDR at a later -Now is excluded.
$rExpSel = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2027-07-01T00:00:00Z'; HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RotationStatePath = (Join-Path $work 'rot-hp-exp.json') })
$expChain = @($rExpSel.Obj.fallback_chain)
$expReasons = @($rExpSel.Obj.reasons) -join "`n"
Assert 'B9 expired ZDR verification removed from chain (local remains)' ($rExpSel.Code -eq 0 -and ($expChain -contains 'basalt/qwen4-local') -and -not ($expChain -contains 'opencode-go/zdr-one')) "chain=$($expChain -join ',')"
Assert 'B10 expired ZDR reason recorded' ($expReasons -match 'expired') "reasons=$expReasons"

# -Project auto-activates from the registry project allowlist.
$rProjSel = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; Project = 'fixture-privacy-proj'; HighPrivacyPolicyPath = $hpFixturePath; RotationStatePath = (Join-Path $work 'rot-proj.json') })
Assert 'B11 -Project allowlist match auto-activates high-privacy' ($rProjSel.Obj.high_privacy.active -eq $true -and $rProjSel.Obj.high_privacy.project_listed -eq $true -and -not (@($rProjSel.Obj.fallback_chain) -contains 'opencode-go/iceman-contributor-free')) "active=$($rProjSel.Obj.high_privacy.active) chain=$((@($rProjSel.Obj.fallback_chain)) -join ',')"
$rProjOther = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; Project = 'some-ordinary-project'; HighPrivacyPolicyPath = $hpFixturePath; RotationStatePath = (Join-Path $work 'rot-proj2.json') })
Assert 'B12 unlisted -Project stays non-high-privacy' ($rProjOther.Obj.high_privacy.active -eq $false -and $rProjOther.Obj.high_privacy.project_listed -eq $false -and (@($rProjOther.Obj.fallback_chain) -contains 'opencode-go/iceman-contributor-free'))

# Missing policy fails closed (empty chain, no fail-open).
$rHpMissing = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; HighPrivacy = $true; HighPrivacyPolicyPath = (Join-Path $work 'missing-hp-policy.json'); RotationStatePath = (Join-Path $work 'rot-hp-missing.json') })
Assert 'B13 missing high-privacy policy fails closed (exit 1, empty chain)' ($rHpMissing.Code -eq 1 -and $null -eq $rHpMissing.Obj.selected_model -and @($rHpMissing.Obj.fallback_chain).Count -eq 0) "code=$($rHpMissing.Code) chain=$((@($rHpMissing.Obj.fallback_chain)) -join ',')"
Assert 'B14 missing policy error recorded + fail-open skipped' ($null -ne $rHpMissing.Obj.high_privacy.error -and $rHpMissing.Obj.fail_open.used -eq $false -and ((@($rHpMissing.Obj.reasons) -join "`n") -match 'high-privacy policy unavailable')) "reasons=$((@($rHpMissing.Obj.reasons)) -join ';')"

# Role pool invocation + restriction.
$rRole = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; Role = 'verifier'; RotationStatePath = (Join-Path $work 'rot-role.json') })
$roleChain = @($rRole.Obj.fallback_chain)
Assert 'B15 -Role verifier invokes role-model-pool' ($rRole.Code -eq 0 -and $rRole.Obj.role_pool.invoked -eq $true -and $rRole.Obj.role_pool.exit_code -eq 0 -and $rRole.Obj.role_pool.error -eq $null) "code=$($rRole.Code) invoked=$($rRole.Obj.role_pool.invoked) exit=$($rRole.Obj.role_pool.exit_code)"
Assert 'B16 -Role verifier restricts chain to verifier pool members' (($roleChain -contains 'opencode-go/iceman-contributor-free') -and ($roleChain -contains 'basalt/qwen4-local') -and -not ($roleChain -contains 'opencode-go/zdr-one') -and -not ($roleChain -contains 'basalt/qwen4-workers')) "chain=$($roleChain -join ',')"
$rRoleHp = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; Role = 'verifier'; HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RotationStatePath = (Join-Path $work 'rot-role-hp.json') })
$roleHpChain = @($rRoleHp.Obj.fallback_chain)
Assert 'B17 -Role verifier + -HighPrivacy intersection keeps only local (pool member + non-ZDR filtered)' ($roleHpChain.Count -eq 1 -and $roleHpChain[0] -eq 'basalt/qwen4-local') "chain=$($roleHpChain -join ',')"
$rRoleBad = Invoke-Script -Script $selectScript -Params ($selBase + @{ Now = '2026-12-31T02:00:00Z'; Role = 'bogus-role'; RotationStatePath = (Join-Path $work 'rot-role-bad.json') })
Assert 'B18 unknown -Role fails closed (exit 1, empty chain, error recorded)' ($rRoleBad.Code -eq 1 -and @($rRoleBad.Obj.fallback_chain).Count -eq 0 -and $null -ne $rRoleBad.Obj.role_pool.error) "code=$($rRoleBad.Code) chain=$((@($rRoleBad.Obj.fallback_chain)) -join ',')"

Write-Host ''
Write-Host 'C. dispatch-gate high-privacy + role-pool admission'

# Hermetic owner lease + turbo-off + basalt fixtures (same patterns as dispatch-gate-tests).
$ownerNow = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerFixtureJson = [ordered]@{ sessionID = 'high-privacy-policy-tests'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, $utf8NoBom)
$origOwnerState = $env:HARNESS_OWNER_STATE_PATH
$origSessionId = $env:OPENCODE_SESSION_ID
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'high-privacy-policy-tests'
$turboOff = Join-Path $work 'turbo-off.json'
[System.IO.File]::WriteAllText($turboOff, @'
{
  "turbo_enabled": false,
  "reason": "hermetic gate test fixture",
  "set_at": null
}
'@, $utf8NoBom)
$noGuard = Join-Path $work 'no-such-guard.ps1'
$modelsLocalLoaded = Join-Path $work 'models-qwen4-local.json'
[System.IO.File]::WriteAllText($modelsLocalLoaded, '{"data":[{"id":"basalt/qwen4-local","status":{"value":"loaded"}}]}', $utf8NoBom)
$modelsWorkersLoaded = Join-Path $work 'models-qwen4-workers.json'
[System.IO.File]::WriteAllText($modelsWorkersLoaded, '{"data":[{"id":"basalt/qwen4-workers","status":{"value":"loaded"}}]}', $utf8NoBom)

$gateBase = @{
    ModelDriftGuardPath = $noGuard
    TurboPolicyPath = $turboOff
    Now = '2026-12-31T02:00:00Z'
    Json = $true
}
$gateSeq = 0
function New-GateState { $script:gateSeq++; return (Join-Path $work ("gate-state-{0}.json" -f $script:gateSeq)) }

# T1236 (#1366 D3): C2 claims the high-privacy BLOCK survives -DispatchExempt,
# so the invocation must actually pass the flag (it previously did not).
$g1 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/iceman-contributor-free'; DispatchExempt = $true; StatePath = (New-GateState) })
Assert 'C1 gate BLOCKs non-ZDR model under high-privacy (exit 3)' ($g1.Code -eq 3 -and $g1.Obj.verdict -eq 'BLOCK' -and ([string]$g1.Obj.reason) -match 'high-privacy policy blocked') "code=$($g1.Code) verdict=$($g1.Obj.verdict) reason=$($g1.Obj.reason)"
Assert 'C2 gate high-privacy BLOCK not bypassed by -DispatchExempt' (@($g1.Obj.high_privacy.verdicts)[0].kind -eq 'not_zdr' -and $g1.Obj.high_privacy.active -eq $true)

$g2 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Project = 'fixture-privacy-proj'; HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/iceman-contributor-free'; StatePath = (New-GateState) })
Assert 'C3 gate -Project allowlist match BLOCKs non-ZDR model (exit 3)' ($g2.Code -eq 3 -and $g2.Obj.verdict -eq 'BLOCK' -and $g2.Obj.high_privacy.project_listed -eq $true) "code=$($g2.Code) reason=$($g2.Obj.reason)"

$g3 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/zdr-one'; DispatchExempt = $true; StatePath = (New-GateState) })
Assert 'C4 gate allows verified-ZDR model under high-privacy (GO with exempt)' ($g3.Code -eq 0 -and $g3.Obj.verdict -eq 'GO') "code=$($g3.Code) verdict=$($g3.Obj.verdict) reason=$($g3.Obj.reason)"

$g4 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/zdr-expired'; StatePath = (New-GateState) })
Assert 'C5 gate BLOCKs expired ZDR model (zdr_expired)' ($g4.Code -eq 3 -and $g4.Obj.verdict -eq 'BLOCK' -and (@($g4.Obj.high_privacy.verdicts)[0].kind -eq 'zdr_expired')) "code=$($g4.Code) kind=$(@($g4.Obj.high_privacy.verdicts)[0].kind)"

$g5 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'basalt/qwen4-workers'; BasaltModelsFixturePath = $modelsWorkersLoaded; StatePath = (New-GateState) })
Assert 'C6 gate BLOCKs obsolete basalt/qwen4-workers (kind obsolete)' ($g5.Code -eq 3 -and $g5.Obj.verdict -eq 'BLOCK' -and ([string]$g5.Obj.reason) -match 'obsolete') "code=$($g5.Code) reason=$($g5.Obj.reason)"

$g6 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; StatePath = (New-GateState) })
Assert 'C7 gate high-privacy without any model fails closed (exit 3)' ($g6.Code -eq 3 -and $g6.Obj.verdict -eq 'BLOCK' -and ([string]$g6.Obj.reason) -match 'requires -RequestedModel or -SelectedModel') "code=$($g6.Code) reason=$($g6.Obj.reason)"

$g7 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = (Join-Path $work 'missing-hp-policy.json'); RequestedModel = 'opencode-go/zdr-one'; StatePath = (New-GateState) })
Assert 'C8 gate missing policy fails closed (exit 3, policy unavailable)' ($g7.Code -eq 3 -and $g7.Obj.verdict -eq 'BLOCK' -and ([string]$g7.Obj.reason) -match 'high-privacy policy unavailable') "code=$($g7.Code) reason=$($g7.Obj.reason)"

$g8 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; SelectedModel = 'opencode-go/iceman-contributor-free'; StatePath = (New-GateState) })
Assert 'C9 gate validates -SelectedModel too (BLOCK non-ZDR)' ($g8.Code -eq 3 -and $g8.Obj.verdict -eq 'BLOCK' -and ([string]$g8.Obj.reason) -match 'high-privacy policy blocked') "code=$($g8.Code) reason=$($g8.Obj.reason)"

$g9 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RequestedModel = 'opencode-go/zdr-one'; StatePath = (New-GateState) })
Assert 'C10 gate -Role verifier invokes role-model-pool and BLOCKs non-member model' ($g9.Code -eq 3 -and $g9.Obj.verdict -eq 'BLOCK' -and $g9.Obj.role_pool.invoked -eq $true -and $g9.Obj.role_pool.exit_code -eq 0 -and ([string]$g9.Obj.reason) -match 'not an allowed candidate') "code=$($g9.Code) invoked=$($g9.Obj.role_pool.invoked) reason=$($g9.Obj.reason)"

$g10 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RequestedModel = 'basalt/qwen4-local'; BasaltModelsFixturePath = $modelsLocalLoaded; DispatchExempt = $true; StatePath = (New-GateState) })
Assert 'C11 gate allows role-pool member local model (GO with exempt)' ($g10.Code -eq 0 -and $g10.Obj.verdict -eq 'GO') "code=$($g10.Code) verdict=$($g10.Obj.verdict) reason=$($g10.Obj.reason)"

$g11 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Agent = 'verifier'; RequestedModel = 'opencode-go/zdr-one'; StatePath = (New-GateState) })
Assert 'C12 gate derives role from -Agent verifier and BLOCKs non-member' ($g11.Code -eq 3 -and $g11.Obj.verdict -eq 'BLOCK' -and $g11.Obj.role_pool.role -eq 'verifier' -and $g11.Obj.role_pool.invoked -eq $true) "code=$($g11.Code) role=$($g11.Obj.role_pool.role) reason=$($g11.Obj.reason)"

$g12 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'bogus'; RequestedModel = 'opencode-go/zdr-one'; StatePath = (New-GateState) })
Assert 'C13 gate unknown -Role fails closed (exit 3)' ($g12.Code -eq 3 -and $g12.Obj.verdict -eq 'BLOCK' -and ([string]$g12.Obj.reason) -match 'unknown role') "code=$($g12.Code) reason=$($g12.Obj.reason)"

$g13 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RolePoolPath = (Join-Path $work 'missing-role-pool.json'); RequestedModel = 'basalt/qwen4-local'; BasaltModelsFixturePath = $modelsLocalLoaded; StatePath = (New-GateState) })
Assert 'C14 gate missing role pool fails closed (exit 3)' ($g13.Code -eq 3 -and $g13.Obj.verdict -eq 'BLOCK' -and ([string]$g13.Obj.reason) -match 'role-pool admission failed closed') "code=$($g13.Code) reason=$($g13.Obj.reason)"

$g14 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacy = $true; HighPrivacyPolicyPath = $hpFixturePath; Role = 'verifier'; RequestedModel = 'opencode-go/zdr-one'; DispatchExempt = $true; StatePath = (New-GateState) })
Assert 'C15 gate high-privacy + role: ZDR model outside role pool still BLOCKed' ($g14.Code -eq 3 -and $g14.Obj.verdict -eq 'BLOCK' -and ([string]$g14.Obj.reason) -match 'not an allowed candidate') "code=$($g14.Code) reason=$($g14.Obj.reason)"

Write-Host ''
Write-Host 'D. T1236 (#1366) verifier-note regression checks (D1-D5)'

# D1: role-pool admission with no requested model fails closed (was a vacuous GO).
$g15 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; StatePath = (New-GateState) })
Assert 'C16 gate -Role verifier with no model fails closed (D1, exit 3)' ($g15.Code -eq 3 -and $g15.Obj.verdict -eq 'BLOCK' -and $g15.Obj.role_pool.role -eq 'verifier' -and ([string]$g15.Obj.reason) -match 'no -RequestedModel/-SelectedModel') "code=$($g15.Code) reason=$($g15.Obj.reason)"

$g16 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Agent = 'explorer'; StatePath = (New-GateState) })
Assert 'C17 gate -Agent explorer with no model fails closed (D1, exit 3)' ($g16.Code -eq 3 -and $g16.Obj.verdict -eq 'BLOCK' -and $g16.Obj.role_pool.role -eq 'explorer' -and ([string]$g16.Obj.reason) -match 'no -RequestedModel/-SelectedModel') "code=$($g16.Code) reason=$($g16.Obj.reason)"

# D2: enforcement is config-driven - env wiring activates without per-call flags.
$origGateProjectEnv = $env:DISPATCH_GATE_PROJECT
$env:DISPATCH_GATE_PROJECT = 'fixture-privacy-proj'
try {
    $g17 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/iceman-contributor-free'; DispatchExempt = $true; StatePath = (New-GateState) })
    Assert 'C18 gate activates via DISPATCH_GATE_PROJECT env, no -HighPrivacy/-Project flags (D2)' ($g17.Code -eq 3 -and $g17.Obj.verdict -eq 'BLOCK' -and $g17.Obj.high_privacy.project_source -eq 'env' -and $g17.Obj.high_privacy.project_listed -eq $true -and $g17.Obj.high_privacy.active -eq $true) "code=$($g17.Code) source=$($g17.Obj.high_privacy.project_source) reason=$($g17.Obj.reason)"
} finally {
    if ($null -eq $origGateProjectEnv) { Remove-Item -Path Env:\DISPATCH_GATE_PROJECT -ErrorAction SilentlyContinue } else { $env:DISPATCH_GATE_PROJECT = $origGateProjectEnv }
}

# D2: cwd wiring activates enforcement for a listed project directory.
$cwdProjDir = Join-Path $work 'fixture-privacy-proj'
New-Item -ItemType Directory -Force -Path $cwdProjDir | Out-Null
$prevLocation = Get-Location
try {
    Set-Location -LiteralPath $cwdProjDir
    $g18 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/iceman-contributor-free'; DispatchExempt = $true; StatePath = (New-GateState) })
    Assert 'C19 gate activates from cwd project match, no flags (D2)' ($g18.Code -eq 3 -and $g18.Obj.verdict -eq 'BLOCK' -and $g18.Obj.high_privacy.project_source -eq 'cwd' -and $g18.Obj.high_privacy.project_listed -eq $true -and $g18.Obj.high_privacy.active -eq $true) "code=$($g18.Code) source=$($g18.Obj.high_privacy.project_source) reason=$($g18.Obj.reason)"
} finally {
    Set-Location -LiteralPath $prevLocation
}

# D2 negative control: an unlisted cwd stays inactive (enforcement not forced on everything).
Set-Location -LiteralPath $work
try {
    $g19 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'opencode-go/iceman-contributor-free'; DispatchExempt = $true; StatePath = (New-GateState) })
    Assert 'C20 gate stays inactive for unlisted cwd (D2 negative control)' ($g19.Code -eq 0 -and $g19.Obj.verdict -eq 'GO' -and $g19.Obj.high_privacy.active -eq $false -and $g19.Obj.high_privacy.project_listed -eq $false -and $g19.Obj.high_privacy.project_source -eq 'cwd') "code=$($g19.Code) active=$($g19.Obj.high_privacy.active)"
} finally {
    Set-Location -LiteralPath $prevLocation
}

# D4: shift-left ZDR expiry advisory surfaces stale registry entries (non-blocking).
$g20 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ HighPrivacyPolicyPath = $hpFixturePath; RequestedModel = 'basalt/qwen4-local'; BasaltModelsFixturePath = $modelsLocalLoaded; DispatchExempt = $true; StatePath = (New-GateState) })
$g20Stale = @($g20.Obj.high_privacy.zdr_stale)
$g20States = @($g20Stale | ForEach-Object { [string]$_.state })
Assert 'C21 gate flags stale ZDR entries shift-left (D4: expired + no-expiry fixture entries)' ($g20.Code -eq 0 -and $g20Stale.Count -eq 2 -and ($g20States -contains 'expired') -and ($g20States -contains 'expiry-missing-or-unparseable')) "code=$($g20.Code) stale=$($g20Stale.Count) states=$($g20States -join ',')"

# D4 shift-left against the SHIPPED registry: every entry whose expiry has
# passed at -Now must surface in the advisory (stale deepseek-v4.1-flash at #1366;
# expectation derived from the registry so a renewal never falsifies this test).
$g21Now = '2027-01-02T00:00:00Z'
$g21Params = $gateBase + @{ RequestedModel = 'basalt/qwen4-local'; BasaltModelsFixturePath = $modelsLocalLoaded; DispatchExempt = $true; StatePath = (New-GateState) }
$g21Params['Now'] = $g21Now   # override the suite clock (hashtable + rejects duplicate keys)
$g21 = Invoke-Script -Script $gateScript -Params $g21Params
$g21Stale = @($g21.Obj.high_privacy.zdr_stale)
$staleExpected = @($shipped.zdr_allowlist | Where-Object { $_.PSObject.Properties['expires_at'] -and $_.expires_at -and ([DateTimeOffset]::Parse([string]$_.expires_at, [System.Globalization.CultureInfo]::InvariantCulture) -lt [DateTimeOffset]::Parse($g21Now, [System.Globalization.CultureInfo]::InvariantCulture)) } | ForEach-Object { [string]$_.model })
$g21StaleModels = @($g21Stale | ForEach-Object { [string]$_.model })
$g21Ok = ($g21Stale.Count -eq $staleExpected.Count)
foreach ($m in $staleExpected) { if ($g21StaleModels -notcontains $m) { $g21Ok = $false } }
Assert 'C22 gate shift-left advisory flags every stale shipped ZDR entry (D4)' ($g21.Code -eq 0 -and $g21Ok) "code=$($g21.Code) stale=$($g21StaleModels -join ',') expected=$($staleExpected -join ',')"

# D5: role-pool admission consults the cooldown state (gate forwards it).
$cdActivePath = Join-Path $work 'role-cooldown-active.json'
[System.IO.File]::WriteAllText($cdActivePath, @'
{
  "schema_version": "1.0",
  "models": {
    "opencode-go/iceman-contributor-free": { "cool_off_until": "2027-06-01T00:00:00Z" }
  }
}
'@, $utf8NoBom)
$g22 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RequestedModel = 'opencode-go/iceman-contributor-free'; RolePoolCooldownStatePath = $cdActivePath; StatePath = (New-GateState) })
Assert 'C23 gate BLOCKs cooled pool member (D5: allowed_candidates consulted)' ($g22.Code -eq 3 -and $g22.Obj.verdict -eq 'BLOCK' -and $g22.Obj.role_pool.cooldown_state_path -eq $cdActivePath -and -not (@($g22.Obj.role_pool.allowed_candidates) -contains 'opencode-go/iceman-contributor-free') -and ([string]$g22.Obj.reason) -match 'not an allowed candidate') "code=$($g22.Code) reason=$($g22.Obj.reason)"

$cdEmptyPath = Join-Path $work 'role-cooldown-empty.json'
[System.IO.File]::WriteAllText($cdEmptyPath, '{"schema_version":"1.0","models":{}}', $utf8NoBom)
$g23 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RequestedModel = 'opencode-go/iceman-contributor-free'; RolePoolCooldownStatePath = $cdEmptyPath; DispatchExempt = $true; StatePath = (New-GateState) })
Assert 'C24 gate GOs un-cooled pool member and records cooldown state path (D5)' ($g23.Code -eq 0 -and $g23.Obj.verdict -eq 'GO' -and $g23.Obj.role_pool.cooldown_state_path -eq $cdEmptyPath -and (@($g23.Obj.role_pool.allowed_candidates) -contains 'opencode-go/iceman-contributor-free')) "code=$($g23.Code) reason=$($g23.Obj.reason)"

$g24 = Invoke-Script -Script $gateScript -Params ($gateBase + @{ Role = 'verifier'; RequestedModel = 'opencode-go/iceman-contributor-free'; DispatchExempt = $true; StatePath = (New-GateState) })
$cdDefaultTail = [System.IO.Path]::GetFileName([string]$g24.Obj.role_pool.cooldown_state_path)
Assert 'C25 gate defaults role-pool cooldown to worker-model-cooldown.json (D5)' ($g24.Code -eq 0 -and $cdDefaultTail -eq 'worker-model-cooldown.json') "path=$($g24.Obj.role_pool.cooldown_state_path)"

if ($null -eq $origOwnerState) { Remove-Item -Path Env:\HARNESS_OWNER_STATE_PATH -ErrorAction SilentlyContinue }
else { $env:HARNESS_OWNER_STATE_PATH = $origOwnerState }
if ($null -eq $origSessionId) { Remove-Item -Path Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue }
else { $env:OPENCODE_SESSION_ID = $origSessionId }

Write-Host ''
Write-Host "PASS=$($script:pass) FAIL=$($script:fail)"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
