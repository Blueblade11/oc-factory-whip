[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$auditScript = Join-Path $PSScriptRoot 'worker-model-audit.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
$work = Join-Path $env:TEMP ('wma-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# T1114 (#1097): every selector invocation below isolates the paid spend ledger
# to this temp file so a stale gitignored orchestration/state/paid-spend-ledger.json
# (T920 fails 370/4 otherwise) can never leak into the suite.
$paidLedger = Join-Path $work 'paid-spend-ledger.json'

# Hermetic paid-routing-guard state (T920/#837). The selector's guard defaults
# its budget DB to ~/.local/share/opencode/opencode.db; on a host whose trailing
# 24h paid spend already exceeds the daily budget, the guard blocks every paid
# candidate and this suite diverges from a fresh CI runner (which has no DB and
# only applies the committed restricted-route policy). Point USERPROFILE at a
# fresh temp home for the run so the guard's DB lookup finds nothing and the
# budget check stays dormant -- exact CI parity on any host. Restricted-route
# enforcement (docs/registries/worker-models/paid-routing-policy.json) still
# applies, so the T920 assertions below exercise it. Restored before the summary.
$origUserProfile = $env:USERPROFILE
$origHome = $HOME
$env:USERPROFILE = Join-Path $work 'fake-home'
Set-Variable -Name HOME -Value $env:USERPROFILE -Force
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null

# T1114 (#1097) regression: ledger-path isolation is enforced statically so a new
# selector invocation cannot silently fall back to the gitignored default ledger.
$allocText = [System.IO.File]::ReadAllText($PSCommandPath)
$missingLedger = @($allocText -split "\r?\n" | Where-Object { $_ -match '&\s+\$selectScript\s' -and $_ -notmatch 'PaidSpendLedgerPath' -and $_ -notmatch '&\s+\$selectScript\s+@' })
Assert 'T920/T1114 hermetic: every direct selector invocation isolates -PaidSpendLedgerPath' ($missingLedger.Count -eq 0) "missing=$($missingLedger.Count)"
$splatSelectors = @($allocText -split "\r?\n" | Where-Object { $_ -match '&\s+\$selectScript\s+@' })
$splatVars = @($splatSelectors | ForEach-Object { if ($_ -match '&\s+\$selectScript\s+@(\w+)') { $Matches[1] } })
# A splat var is isolated when it either clones the t1129 base (which sets
# PaidSpendLedgerPath = $t1129Ledger) or is an inline hashtable literal that
# assigns PaidSpendLedgerPath itself (e.g. the T1110 Invoke-T1110Selector helper
# on main). Anything else could silently fall back to the default ledger.
$splatMissing = @($splatVars | Where-Object {
    $sv = $_
    $fromBase = $allocText -match ('\$' + $sv + '\s*=\s*\$t1129BaseArgs\.Clone\(\)')
    $inline = $allocText -match ('\$' + $sv + '\s*=\s*@\{[^}]*PaidSpendLedgerPath\s*=')
    -not ($fromBase -or $inline)
})
Assert 'T920/T1114 hermetic: splat selector args derive from a base that isolates -PaidSpendLedgerPath' ($splatSelectors.Count -eq 0 -or ($splatMissing.Count -eq 0 -and $splatVars.Count -eq $splatSelectors.Count -and ($allocText -match 'PaidSpendLedgerPath\s*=\s*\$t1129Ledger'))) "splat=$($splatSelectors.Count) missing=$($splatMissing -join ',')"

# fixture models JSON
$modelsFixture = @'
{
  "object":"list",
  "data":[
    {"id":"free-a","name":"Free A","type":"chat","limit":{"context":1000000},"cost":{"text":{"input":{"price":0},"output":{"price":0}}},"capabilities":{"tools":{"supported":true},"reasoning":true,"structured_output":true},"go":{"monthly_usage":null,"training":true,"zdr":false,"limited_regions":null}},
    {"id":"free-b","name":"Free B","type":"chat","limit":{"context":262144},"cost":{"text":{"input":{"price":0},"output":{"price":0}}},"capabilities":{"tools":{"supported":true},"reasoning":false,"structured_output":false},"go":{"monthly_usage":null,"training":false,"zdr":true,"limited_regions":null},"status":"beta"},
    {"id":"paid-contradiction","name":"Paid Contradiction","type":"chat","limit":{"context":100000},"cost":{"text":{"input":{"price":0},"output":{"price":0}}},"capabilities":{"tools":{"supported":true},"reasoning":true,"structured_output":true},"go":{"monthly_usage":{"go":10},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"paid-cheap","name":"Paid Cheap","type":"chat","limit":{"context":1000000},"cost":{"text":{"input":{"price":0.1},"output":{"price":0.2}}},"capabilities":{"tools":{"supported":true},"reasoning":true,"structured_output":true},"go":{"monthly_usage":{"go":60},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"hy4-flash","name":"HY4 Flash","type":"chat","limit":{"context":500000},"cost":{"text":{"input":{"price":0.2},"output":{"price":0.4}}},"capabilities":{"tools":{"supported":true},"reasoning":true,"structured_output":false},"go":{"monthly_usage":{"go":20},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"paid-mid","name":"Paid Mid","type":"chat","limit":{"context":500000},"cost":{"text":{"input":{"price":0.5},"output":{"price":1.0}}},"capabilities":{"tools":{"supported":false},"reasoning":true,"structured_output":false},"go":{"monthly_usage":{"go":15},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"embed-x","name":"Embed X","type":"embedding","limit":{"context":8192},"cost":{"text":{"input":{"price":0.02},"output":{"price":0}}},"capabilities":{"tools":{"supported":false},"reasoning":false,"structured_output":false},"go":{"monthly_usage":{"go":10},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"decision-y","name":"Decision Y","type":"decision","limit":{"context":262144},"cost":{"text":{"input":{"price":0.1},"output":{"price":0}}},"capabilities":{"tools":{"supported":false},"reasoning":false,"structured_output":false},"go":{"monthly_usage":{"go":10},"training":false,"zdr":true,"limited_regions":null}},
    {"id":"missing-fields","name":"Missing","type":"chat","limit":{},"cost":{},"capabilities":{},"go":{}}
  ]
}
'@
$modelsPath = Join-Path $work 'models.json'
[System.IO.File]::WriteAllText($modelsPath, $modelsFixture)
$docsPath = Join-Path $work 'docs.html'
[System.IO.File]::WriteAllText($docsPath, '<html>Free A Free B</html>')

# T01 audit refresh
$regDir = Join-Path $work 'reg'
$now = '2026-12-17T12:00:00Z'
& $auditScript -RegistryDir $regDir -ModelsFixturePath $modelsPath -DocsFixturePath $docsPath -Now $now -MaxAgeDays 7 -ProviderId 'opencode-go' 2>&1 | Out-Null
Assert 'audit exits 0' ($LASTEXITCODE -eq 0)
$inf = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
$cheap = Get-Content (Join-Path $regDir 'cheaper-models-audit.json') | ConvertFrom-Json
Assert 'free-a eligible' (($inf.entries | Where-Object model_id -eq 'free-a').eligibility_status -eq 'eligible')
Assert 'free-b eligible' (($inf.entries | Where-Object model_id -eq 'free-b').eligibility_status -eq 'eligible')
Assert 'paid-contradiction ineligible' (($inf.entries | Where-Object model_id -eq 'paid-contradiction').eligibility_status -eq 'ineligible')
Assert 'missing-fields ineligible' (($inf.entries | Where-Object model_id -eq 'missing-fields').eligibility_status -eq 'ineligible')
Assert 'cheaper excludes free' (-not (@($cheap.top_three | ForEach-Object model_id) -contains 'free-a'))
Assert 'cheaper excludes embedding' (-not (@($cheap.top_three | ForEach-Object model_id) -contains 'embed-x'))
Assert 'cheaper excludes decision' (-not (@($cheap.top_three | ForEach-Object model_id) -contains 'decision-y'))
Assert 'cheaper top3 count 3 (fixture candidates)' (@($cheap.top_three).Count -eq 3)
Assert 'cheaper top1 paid-cheap' ($cheap.top_three[0].model_id -eq 'paid-cheap')
Assert 'cheaper top2 hy4-flash' ($cheap.top_three[1].model_id -eq 'hy4-flash')
$auditedAt = $cheap.top_three[0].audited_at
if ($auditedAt -is [datetime]) { $auditedAt = $auditedAt.ToString('yyyy-MM-ddTHH:mm:ssZ') }
Assert 'audited_at recorded' ($auditedAt -eq $now)

# snapshot created
$snaps = Get-ChildItem (Join-Path $regDir 'snapshots')
Assert 'snapshot files created' ($snaps.Count -ge 2)

# immutable: run again with new now, old snapshot remains
$now2 = '2026-12-17T13:00:00Z'
$snapCountBefore = (Get-ChildItem (Join-Path $regDir 'snapshots')).Count
& $auditScript -RegistryDir $regDir -ModelsFixturePath $modelsPath -DocsFixturePath $docsPath -Now $now2 -MaxAgeDays 7 -ProviderId 'opencode-go' 2>&1 | Out-Null
$snapCountAfter = (Get-ChildItem (Join-Path $regDir 'snapshots')).Count
Assert 'new snapshot added' ($snapCountAfter -gt $snapCountBefore)

# atomic valid json still
$inf2 = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
Assert 'registry valid after refresh' ($null -ne $inf2)

# Check mode
& $auditScript -RegistryDir $regDir -Now $now2 -Check 2>&1 | Out-Null
Assert 'check fresh exit 0' ($LASTEXITCODE -eq 0)

# stale check: use old Now
& $auditScript -RegistryDir $regDir -Now '2026-12-30T00:00:00Z' -Check 2>&1 | Out-Null
Assert 'check stale exit 2' ($LASTEXITCODE -eq 2)

# network failure fail closed: bad url + no fixture
$regDir2 = Join-Path $work 'reg2'
New-Item -ItemType Directory -Force -Path $regDir2 | Out-Null
Copy-Item (Join-Path $regDir 'infinite-quota-registry.json') (Join-Path $regDir2 'infinite-quota-registry.json')
try { & $auditScript -RegistryDir $regDir2 -ModelsFixturePath (Join-Path $work 'no-such-models.json') -Now $now 2>&1 | Out-Null } catch { }
Assert 'network failure non-zero' ($LASTEXITCODE -ne 0)
$infUnchanged = Get-Content (Join-Path $regDir2 'infinite-quota-registry.json') | ConvertFrom-Json
$unchangedAt = $infUnchanged.retrieved_at
if ($unchangedAt -is [datetime]) { $unchangedAt = $unchangedAt.ToString('yyyy-MM-ddTHH:mm:ssZ') }
Assert 'registry unchanged on failure' ($unchangedAt -eq '2026-12-17T13:00:00Z')

# Selector tests (owner 2026-12-18 depth-based chain + rotation + exclusions)
# The selector ships with NO host identity: this fixture host profile mirrors
# the historical local-host chain so the policy assertions below stay exact.
$hostProfile = Join-Path $work 'host-profile.json'
[System.IO.File]::WriteAllText($hostProfile, @'
{
  "schema_version": "1.0",
  "name": "test-host",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": {
    "depth1": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "depth2": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "escalation": ["opencode-go/deepseek-v4.1-flash", "opencode-go/hy4-flash", "basalt/qwen4-local"]
  },
  "tiers": {
    "basalt/qwen4-local": "qwen4-local",
    "opencode-go/hy4-flash": "hy4-flash",
    "opencode-go/deepseek-v4.1-flash": "deepseek-escalation"
  },
  "local": { "url": "http://127.0.0.1:8080", "providers": ["basalt", "llama-local"] },
  "provider_health": {
    "providers": { "local_llama": "llama-local", "opencode_go": "opencode-go" },
    "gate": { "local_llama": ["llama-local"] }
  }
}
'@)
# Basalt-Ada host profile fixture (T508/#659): declares qwen4-local as the
# BACKUP worker model behind llama-local/qwen3.5-4b on depth 1 and depth 2.
# Host identity lives in this fixture, never in the shipped tools.
$hostProfileBackup = Join-Path $work 'host-profile-basalt-backup.json'
[System.IO.File]::WriteAllText($hostProfileBackup, @'
{
  "schema_version": "1.0",
  "name": "basalt-ada-backup-fixture",
  "free_rotation": { "providers": ["opencode-go", "commandcode"] },
  "chains": {
    "depth1": ["llama-local/qwen3.5-4b", "basalt/qwen4-local"],
    "depth2": ["llama-local/qwen3.5-4b", "basalt/qwen4-local"],
    "escalation": ["opencode-go/deepseek-v4.1-flash", "basalt/qwen4-local"]
  },
  "tiers": {
    "llama-local/qwen3.5-4b": "local",
    "basalt/qwen4-local": "qwen4-local-backup",
    "opencode-go/deepseek-v4.1-flash": "deepseek-escalation"
  },
  "local": { "url": "http://127.0.0.1:8080", "providers": ["basalt", "llama-local"] },
  "provider_health": {
    "providers": { "local_llama": "llama-local", "opencode_go": "opencode-go" },
    "gate": { "local_llama": ["llama-local"] }
  }
}
'@)
$hostProfileLlama = Join-Path $work 'host-profile-llama.json'
[System.IO.File]::WriteAllText($hostProfileLlama, @'
{
  "schema_version": "1.0",
  "name": "test-host-llama",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": { "depth1": ["llama-local/qwen3.5-4b"], "depth2": ["llama-local/qwen3.5-4b"] },
  "local": { "providers": ["llama-local"] },
  "provider_health": {
    "providers": { "local_llama": "llama-local", "opencode_go": "opencode-go" },
    "gate": { "local_llama": ["llama-local"] }
  }
}
'@)
$localUnreach = Join-Path $work 'local_unreach.txt'
[System.IO.File]::WriteAllText($localUnreach, 'UNREACHABLE')
$localHealthy = Join-Path $work 'local_healthy.json'
[System.IO.File]::WriteAllText($localHealthy, '{"data":[]}')
$rotPath = Join-Path $work 'rotation-state.json'
$noCooldown = Join-Path $work 'cooldown-none.json'

# depth 1: free models in rotation, then hy4-flash, then local llama
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath 2>&1
Assert 'selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'depth defaults to 1' ($sel.depth -eq 1)
Assert 'depth1 tier free-rotation' ($sel.tier -eq 'free-rotation')
Assert 'depth1 first free in registry order' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'depth1 chain free-a,free-b,basalt,hy4' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,basalt/qwen4-local,opencode-go/hy4-flash')
Assert 'depth1 rotation_index 0' ($sel.rotation_index -eq 0)
Assert 'depth1 rotation_count 2' ($sel.rotation_count -eq 2)
Assert 'depth1 local probe reachable recorded' ($sel.local_availability.reachable -eq $true)

# second call rotates cursor to the next free model
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'rotation advances selected model to free-b' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'rotation advances rotation_index to 1' ($sel.rotation_index -eq 1)
Assert 'rotated chain wraps around' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-b,opencode-go/free-a,basalt/qwen4-local,opencode-go/hy4-flash')

# third call wraps back to free-a
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'rotation wraps back to free-a' ($sel.selected_model -eq 'opencode-go/free-a')

# exclude a rate-limited free model -> next free model selected, excluded model absent
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath -ExcludeModel 'opencode-go/free-a' 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'excluded model skipped (free-b first)' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'excluded model absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')

# depth 2: basalt/qwen4-local then hy4-flash, never free models
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath -Depth 2 2>&1
Assert 'depth2 exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 tier qwen4-local' ($sel.tier -eq 'qwen4-local')
Assert 'depth2 selected basalt/qwen4-local' ($sel.selected_model -eq 'basalt/qwen4-local')
Assert 'depth2 chain basalt then hy4 only' ((@($sel.fallback_chain) -join ',') -eq 'basalt/qwen4-local,opencode-go/hy4-flash')
Assert 'depth2 excludes free models' ((@($sel.fallback_chain) -join ',') -notmatch 'free-')
Assert 'depth2 rotation_index null' ($null -eq $sel.rotation_index)

# exclude basalt at depth 2 -> hy4-flash selected
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath -Depth 2 -ExcludeModel 'basalt/qwen4-local' 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 basalt excluded -> hy4 selected' ($sel.selected_model -eq 'opencode-go/hy4-flash' -and $sel.tier -eq 'hy4-flash')

# no eligible free entry (empty registry) -> basalt then hy4
$regNone = Join-Path $work 'regNone'
New-Item -ItemType Directory -Force -Path $regNone | Out-Null
'{ "schema_version":"1.0","max_age_days":7,"entries":[] }' | Set-Content (Join-Path $regNone 'infinite-quota-registry.json')
'{ "schema_version":"1.0","max_age_days":7,"audit_at":"2020-01-01T00:00:00Z","top_three":[] }' | Set-Content (Join-Path $regNone 'cheaper-models-audit.json')
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localUnreach -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'no free registry -> basalt selected' ($sel.selected_model -eq 'basalt/qwen4-local' -and $sel.tier -eq 'qwen4-local')
Assert 'no free registry -> chain basalt then hy4' ((@($sel.fallback_chain) -join ',') -eq 'basalt/qwen4-local,opencode-go/hy4-flash')
Assert 'unreachable local probe recorded' ($sel.local_availability.reachable -eq $false)

# stale tier1 entry is skipped (not in chain)
$regStale = Join-Path $work 'regStale'
New-Item -ItemType Directory -Force -Path $regStale | Out-Null
$infStale = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
foreach ($e in $infStale.entries) { if ($e.model_id -eq 'free-a') { $e.last_verified_at = '2020-01-01T00:00:00Z'; $e.eligibility_status='eligible' } else { $e.eligibility_status='ineligible' } }
$infStale | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $regStale 'infinite-quota-registry.json')
Copy-Item (Join-Path $regDir 'cheaper-models-audit.json') (Join-Path $regStale 'cheaper-models-audit.json')
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regStale -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'stale tier1 skipped -> basalt/qwen4-local' ($sel.tier -eq 'qwen4-local')
Assert 'stale free model absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')

# exclude every candidate -> tier none, non-zero, escalate message
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath -ExcludeModel 'opencode-go/hy4-flash','basalt/qwen4-local' 2>&1
Assert 'chain exhausted exits non-zero' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'tier none when chain exhausted' ($sel.tier -eq 'none' -and $null -eq $sel.selected_model)
Assert 'escalate message present' ((@($sel.reasons) -join ' ') -match 'escalate')

# corrupt rotation state resets to cursor 0 and still succeeds
$rotCorrupt = Join-Path $work 'rotation-corrupt.json'
[System.IO.File]::WriteAllText($rotCorrupt, 'not-json')
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotCorrupt 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'corrupt rotation state resets to first free model' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.rotation_index -eq 0)
Assert 'corrupt rotation state noted' ((@($sel.reasons) -join ' ') -match 'rotation state unreadable')

# record path appends JSON records
$recPath = Join-Path $work 'records\selection.jsonl'
$null = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotPath -RecordPath $recPath 2>&1
Assert 'record path written' ((Test-Path $recPath) -and ((Get-Content $recPath).Count -ge 1))

# --- cooldown-state tests (T097: rate-limit cool-off up to 1h) ---
$cdFuture = '2026-12-17T14:00:00Z'   # now2 is 13:00Z -> active
$cdPast = '2026-12-17T12:00:00Z'     # before now2 -> expired
$cdActive = Join-Path $work 'cooldown-active.json'
$cdActiveJson = '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/hy4-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdActive, $cdActiveJson)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-cd1.json') -CooldownStatePath $cdActive 2>&1
Assert 'cooldown selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'cooldown free-a skipped -> free-b selected' ($sel.selected_model -eq 'opencode-go/free-b' -and $sel.tier -eq 'free-rotation')
Assert 'cooldown cooled models absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a' -and (@($sel.fallback_chain) -join ',') -notmatch 'hy4-flash')
Assert 'cooldown basalt remains in chain after hy4 cooled' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-b,basalt/qwen4-local')
Assert 'cooldown active list recorded' ((@($sel.cooldown_state.active) -contains 'opencode-go/free-a') -and (@($sel.cooldown_state.active) -contains 'opencode-go/hy4-flash'))
Assert 'cooldown reasons mention cooling off' ((@($sel.reasons) -join ' ') -match 'cooling off')

# expired cooldown ignored
$cdExpired = Join-Path $work 'cooldown-expired.json'
$cdExpiredJson = '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"2026-12-17T11:00:00Z","cool_off_until":"' + $cdPast + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdExpired, $cdExpiredJson)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-cd-exp.json') -CooldownStatePath $cdExpired 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'expired cooldown ignored -> free-a selected' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'expired cooldown not in active list' (-not (@($sel.cooldown_state.active) -contains 'opencode-go/free-a'))

# hy4-flash cooled at depth 2 -> basalt/qwen4-local still selected (basalt is first at depth 2)
$cdHy4 = Join-Path $work 'cooldown-hy4.json'
$cdHy4Json = '{ "schema_version":"1.0","models": { "opencode-go/hy4-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdHy4, $cdHy4Json)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-cd-hy4.json') -CooldownStatePath $cdHy4 -Depth 2 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 cooled hy4 -> basalt selected' ($sel.selected_model -eq 'basalt/qwen4-local' -and $sel.tier -eq 'qwen4-local')
Assert 'depth2 cooled hy4 absent from chain' ((@($sel.fallback_chain) -join ',') -eq 'basalt/qwen4-local')
Assert 'depth2 cooling reason recorded' ((@($sel.reasons) -join ' ') -match 'hy4-flash cooling off')

# corrupt cooldown state ignored without blocking
$cdCorrupt = Join-Path $work 'cooldown-corrupt.json'
[System.IO.File]::WriteAllText($cdCorrupt, 'not-json')
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-cd-bad.json') -CooldownStatePath $cdCorrupt 2>&1
Assert 'corrupt cooldown selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'corrupt cooldown ignored -> free-a selected' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'corrupt cooldown noted in reasons' ((@($sel.reasons) -join ' ') -match 'cooldown state unreadable')

# -NoRotationAdvance leaves rotation state untouched
$rotNoAdv = Join-Path $work 'rot-noadvance.json'
Remove-Item -LiteralPath $rotNoAdv -ErrorAction SilentlyContinue
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath $rotNoAdv -NoRotationAdvance 2>&1
$sel1 = $selOut | ConvertFrom-Json
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath $rotNoAdv -NoRotationAdvance 2>&1
$sel2 = $selOut | ConvertFrom-Json
Assert 'NoRotationAdvance keeps same selected model twice' ($sel1.selected_model -eq 'opencode-go/free-a' -and $sel2.selected_model -eq 'opencode-go/free-a')
Assert 'NoRotationAdvance creates no rotation state file' (-not (Test-Path -LiteralPath $rotNoAdv))

# -SkipLocalProbe reports skipped probe
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-skip.json') -SkipLocalProbe 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'SkipLocalProbe recorded' ((@($sel.reasons) -join ' ') -match 'health probe skipped')
Assert 'SkipLocalProbe reachable null' ($null -eq $sel.local_availability.reachable)

# T1104 fail-open: a fully cooled chain never returns null while a resident
# local exists; fall back to the resident local with the reason recorded and
# keep cooldown_state visible (verifier minor fix preserved).
$cdAll = Join-Path $work 'cooldown-all.json'
$cdAllJson = '{ "schema_version":"1.0","models": { "opencode-go/hy4-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "basalt/qwen4-local": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdAll, $cdAllJson)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-cd-all.json') -CooldownStatePath $cdAll -Depth 2 2>&1
Assert 'T1104 all-cooled chain fails open exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'T1104 all-cooled fail-open selects resident local' ($sel.selected_model -eq 'basalt/qwen4-local' -and $sel.tier -eq 'qwen4-local' -and $sel.fail_open.used -eq $true -and $sel.fail_open.category -eq 'local') "got=$($sel.selected_model) tier=$($sel.tier) fail_open=$($sel.fail_open.used)"
Assert 'T1104 all-cooled fail-open reason recorded' (((@($sel.reasons) -join ' ') -match 'fail-open \(T1104\).*resident local basalt/qwen4-local') -and (@($sel.fallback_chain) -contains 'basalt/qwen4-local')) "reasons=$(@($sel.reasons) -join ' | ')"
Assert 'exhausted result still reports cooldown_state' ($null -ne $sel.cooldown_state -and (@($sel.cooldown_state.active) -contains 'opencode-go/hy4-flash') -and (@($sel.cooldown_state.active) -contains 'basalt/qwen4-local'))

# T1104 fail-open: when the resident local is unreachable and no verified-ZDR
# entry exists, nothing is routable -> null + exit 1.
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -LocalModelsFixturePath $localUnreach -RotationStatePath (Join-Path $work 'rot-cd-all-unreach.json') -CooldownStatePath $cdAll -Depth 2 2>&1
Assert 'T1104 nothing routable exits non-zero' ($LASTEXITCODE -ne 0)
$selU = $selOut | ConvertFrom-Json
Assert 'T1104 nothing routable tier none null model' ($selU.tier -eq 'none' -and $null -eq $selU.selected_model -and $selU.fail_open.used -eq $false -and @($selU.fallback_chain).Count -eq 0)

# T1104 fail-open: verified-ZDR registry entry selected when resident local is unavailable
$regZdr = Join-Path $work 'reg-zdr'
New-Item -ItemType Directory -Force -Path $regZdr | Out-Null
$zdrJson = '{ "schema_version":"1.0","retrieved_at":"2026-12-17T12:00:00Z","max_age_days":7,"entries":[{"model_id":"zdr-x","provider":"opencode-go","type":"chat","eligibility_status":"eligible","zdr":true,"retrieved_at":"2026-12-17T12:00:00Z","last_verified_at":"2026-12-17T12:00:00Z"}] }'
[System.IO.File]::WriteAllText((Join-Path $regZdr 'infinite-quota-registry.json'), $zdrJson)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regZdr -Now $now2 -LocalModelsFixturePath $localUnreach -RotationStatePath (Join-Path $work 'rot-zdr.json') -CooldownStatePath $cdAll -Depth 2 2>&1
Assert 'T1104 fail-open ZDR exits 0' ($LASTEXITCODE -eq 0)
$selZ = $selOut | ConvertFrom-Json
Assert 'T1104 fail-open selects verified-ZDR' ($selZ.selected_model -eq 'opencode-go/zdr-x' -and $selZ.tier -eq 'zdr' -and $selZ.fail_open.used -eq $true -and $selZ.fail_open.category -eq 'zdr') "got=$($selZ.selected_model) tier=$($selZ.tier)"
Assert 'T1104 fail-open ZDR reason recorded' (((@($selZ.reasons) -join ' ') -match 'fail-open \(T1104\).*verified-ZDR opencode-go/zdr-x') -and (@($selZ.fallback_chain) -contains 'opencode-go/zdr-x')) "reasons=$(@($selZ.reasons) -join ' | ')"

# --- escalation mode (T279: hard engineering only) ---
$rotEsc = Join-Path $work 'rot-esc.json'
Remove-Item -LiteralPath $rotEsc -ErrorAction SilentlyContinue
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath $rotEsc -Escalation 2>&1
Assert 'escalation exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'escalation selected deepseek' ($sel.selected_model -eq 'opencode-go/deepseek-v4.1-flash')
Assert 'escalation tier deepseek-escalation' ($sel.tier -eq 'deepseek-escalation')
Assert 'escalation chain deepseek,hy4,basalt' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/deepseek-v4.1-flash,opencode-go/hy4-flash,basalt/qwen4-local')
Assert 'escalation flag true' ($sel.escalation -eq $true)
Assert 'escalation does not advance rotation' (-not (Test-Path -LiteralPath $rotEsc))
Assert 'escalation rotation_count 0' ($sel.rotation_count -eq 0)

# escalation with deepseek cooled -> hy4 then basalt
$cdEsc = Join-Path $work 'cooldown-esc.json'
$cdEscJson = '{ "schema_version":"1.0","models": { "opencode-go/deepseek-v4.1-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdEsc, $cdEscJson)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $cdEsc -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-esc2.json') -Escalation 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'escalation deepseek cooled -> hy4 selected' ($sel.selected_model -eq 'opencode-go/hy4-flash')
Assert 'escalation deepseek cooled chain hy4,basalt' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/hy4-flash,basalt/qwen4-local')

# depth 1 no free registry selects basalt (local-in-place)
$selOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-nofree2.json') -Depth 1 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'depth1 no free -> basalt first (in-place local)' ($sel.selected_model -eq 'basalt/qwen4-local' -and $sel.tier -eq 'qwen4-local')

# --- #299 free-first rotation: rate limit / timeout -> next chain entry, never the same model ---
$checkScript = Join-Path $PSScriptRoot 'worker-rate-limit-check.ps1'
$rotRl = Join-Path $work 'rot-rl.json'
Remove-Item -LiteralPath $rotRl -ErrorAction SilentlyContinue
$selRl1 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath $rotRl -CooldownStatePath $cdActive | ConvertFrom-Json)
$selRl2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath $rotRl -CooldownStatePath $cdActive | ConvertFrom-Json)
Assert 'rate-limit rotation selects next free model' ($selRl1.selected_model -eq 'opencode-go/free-b') "got=$($selRl1.selected_model)"
Assert 'rate-limited model never retried (attempt 1)' (-not (@($selRl1.fallback_chain) -contains 'opencode-go/free-a'))
Assert 'rate-limited model never retried (attempt 2)' (-not (@($selRl2.fallback_chain) -contains 'opencode-go/free-a'))
Assert 'rotation never reselects the rate-limited model' ($selRl2.selected_model -ne 'opencode-go/free-a')

# timeout mark (written by the checker; no inference) follows the same rotation contract
$cdTimeout = Join-Path $work 'cooldown-timeout.json'
$null = & $checkScript -Now $now2 -CooldownStatePath $cdTimeout -MarkTimeout 'opencode-go/free-a' -SkipDetection -NoNextSelection 2>&1
$selT = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-timeout.json') -CooldownStatePath $cdTimeout | ConvertFrom-Json)
Assert 'timeout rotation selects next free model' ($selT.selected_model -eq 'opencode-go/free-b') "got=$($selT.selected_model)"
Assert 'timed-out model absent from chain' (-not (@($selT.fallback_chain) -contains 'opencode-go/free-a'))
Assert 'timeout recorded in cooldown state' (@($selT.cooldown_state.active) -contains 'opencode-go/free-a')

# all free models exhausted (+ local maintenance switch) -> hy4-flash, no local fallback
$cdFreeAll = Join-Path $work 'cooldown-free-all.json'
[System.IO.File]::WriteAllText($cdFreeAll, '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }')
$selAll = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-free-all.json') -CooldownStatePath $cdFreeAll -ExcludeLocalModels | ConvertFrom-Json)
Assert 'all free exhausted -> hy4-flash' ($selAll.selected_model -eq 'opencode-go/hy4-flash' -and $selAll.tier -eq 'hy4-flash') "got=$($selAll.selected_model)"
Assert 'all free exhausted chain has no local fallback' ((@($selAll.fallback_chain) -join ',') -eq 'opencode-go/hy4-flash')

# --- #302 local-exclusion maintenance switch (default OFF = unchanged) ---
$selDef = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-local-def.json') -CooldownStatePath $noCooldown | ConvertFrom-Json)
Assert 'local exclusion default off (flag false)' ($selDef.exclude_local_models -eq $false)
Assert 'local exclusion off keeps local fallback' (@($selDef.fallback_chain) -contains 'basalt/qwen4-local')
$selOn = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-local-on.json') -CooldownStatePath $noCooldown -ExcludeLocalModels | ConvertFrom-Json)
$localOn = @($selOn.fallback_chain | Where-Object { $_ -like 'basalt/*' -or $_ -like 'llama-local/*' })
Assert 'local exclusion on: flag true' ($selOn.exclude_local_models -eq $true)
Assert 'local exclusion on: no local model in chain' ($localOn.Count -eq 0) "got=$($localOn -join ',')"
Assert 'local exclusion on: free rotation then hy4' ((@($selOn.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,opencode-go/hy4-flash')
Assert 'local exclusion on: probe skipped' ($null -eq $selOn.local_availability.reachable -and (@($selOn.reasons) -join ' ') -match 'local models excluded')
$selD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-local-d2.json') -CooldownStatePath $noCooldown -Depth 2 -ExcludeLocalModels | ConvertFrom-Json)
Assert 'local exclusion on depth2: hy4 only' ((@($selD2.fallback_chain) -join ',') -eq 'opencode-go/hy4-flash')
$selEsc = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-local-esc.json') -CooldownStatePath $noCooldown -Escalation -ExcludeLocalModels | ConvertFrom-Json)
Assert 'local exclusion on escalation: no local model' ((@($selEsc.fallback_chain) -join ',') -eq 'opencode-go/deepseek-v4.1-flash,opencode-go/hy4-flash')
$selNoneOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-local-none.json') -CooldownStatePath $cdActive -ExcludeLocalModels 2>&1
Assert 'local exclusion on with nothing remote left exits non-zero' ($LASTEXITCODE -ne 0)
$selNone = $selNoneOut | ConvertFrom-Json
Assert 'local exclusion on never falls back to local (tier none)' ($selNone.tier -eq 'none')

# --- T331 (#399): provider health probe + circuit breaker (fixture-based, no live network) ---
$probeScript = Join-Path $PSScriptRoot '..\..\..\tools\provider-health-probe.ps1'
$probeScript = [System.IO.Path]::GetFullPath($probeScript)
Assert 'provider-health-probe.ps1 exists' (Test-Path -LiteralPath $probeScript -PathType Leaf)

$fxBadLocal = Join-Path $work 'health-bad-local.json'
[System.IO.File]::WriteAllText($fxBadLocal, '{ "local_llama": { "healthy": false, "http_status": null, "reason": "connection_refused" }, "opencode_go": { "healthy": true, "http_status": 200, "reason": "ok" } }')
$fxGoodLocal = Join-Path $work 'health-good-local.json'
[System.IO.File]::WriteAllText($fxGoodLocal, '{ "local_llama": { "healthy": true, "http_status": 200, "reason": "ok" }, "opencode_go": { "healthy": true, "http_status": 200, "reason": "ok" } }')
$fxBadRemote = Join-Path $work 'health-bad-remote.json'
[System.IO.File]::WriteAllText($fxBadRemote, '{ "local_llama": { "healthy": true, "http_status": 200, "reason": "ok" }, "opencode_go": { "healthy": false, "http_status": 503, "reason": "http_503" } }')
$healthState = Join-Path $work 'state\worker-model-health.json'

# standalone probe: fixtures, TTLs, atomic state, circuit preservation, cache hit
$probeOut = (& $probeScript -HealthStatePath $healthState -HealthFixturePath $fxBadLocal -HealthNow $now2 | Out-String | ConvertFrom-Json)
Assert 'probe fixture local unhealthy' ($probeOut.providers.local_llama.healthy -eq $false -and $probeOut.providers.local_llama.reason -eq 'connection_refused')
Assert 'probe fixture remote healthy 200' ($probeOut.providers.opencode_go.healthy -eq $true -and $probeOut.providers.opencode_go.http_status -eq 200)
Assert 'probe negative TTL 60 / positive TTL 30' ($probeOut.providers.local_llama.ttl_sec -eq 60 -and $probeOut.providers.opencode_go.ttl_sec -eq 30)
Assert 'probe state written atomically (valid JSON)' ($null -ne (Get-Content -LiteralPath $healthState -Raw | ConvertFrom-Json))
$stateText = Get-Content -LiteralPath $healthState -Raw
Assert 'probe state contains no credentials' ($stateText -notmatch '(?i)bearer|api-key|authorization|sk-[a-z0-9]{10}')
$hStateObj = $stateText | ConvertFrom-Json
$hStateObj.circuits = [pscustomobject]@{ 'opencode-go' = [pscustomobject]@{ state = 'open'; consecutive_failures = 2; failures = @() } }
[System.IO.File]::WriteAllText($healthState, ($hStateObj | ConvertTo-Json -Depth 20))
$probeHit = (& $probeScript -HealthStatePath $healthState -HealthNow $now2 | Out-String | ConvertFrom-Json)
Assert 'probe cache hit skips network' ($probeHit.cache_hits.Count -eq 2 -and $probeHit.probed.Count -eq 0)
Assert 'probe preserves circuit state on cache write' ($probeHit -and ((Get-Content -LiteralPath $healthState -Raw | ConvertFrom-Json).circuits.'opencode-go'.state -eq 'open'))

# selector: provider_health + healthy_candidates present
$selHealth = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 'rot-t331-h.json') -CooldownStatePath $noCooldown | ConvertFrom-Json
Assert 'selector reports provider_health' ($null -ne $selHealth.provider_health -and $null -ne $selHealth.provider_health.local_llama -and $null -ne $selHealth.provider_health.opencode_go)
Assert 'selector reports healthy_candidates' ((@($selHealth.healthy_candidates) -join ',') -eq (@($selHealth.fallback_chain) -join ','))
Assert 'provider_health limited to host-profile providers' (@($selHealth.provider_health.PSObject.Properties).Count -eq 2 -and $null -eq $selHealth.provider_health.basalt)

# unreachable llama-local excluded from fallback_chain with explicit reason
$selLlamaUnreach = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileLlama -RegistryDir $regNone -Now $now2 -Depth 2 -ProviderHealthFixturePath $fxBadLocal -ProviderHealthStatePath (Join-Path $work 'state\llama-unreach.json') -RotationStatePath (Join-Path $work 'rot-t331-lu.json') -CooldownStatePath $noCooldown 2>&1
$llamaUnreach = $selLlamaUnreach | ConvertFrom-Json
Assert 'unreachable llama-local excluded from chain' (-not (@($llamaUnreach.fallback_chain) -contains 'llama-local/qwen3.5-4b'))
Assert 'unreachable llama-local excluded with reason' ((@($llamaUnreach.reasons) -join ' ') -match "llama-local/qwen3.5-4b excluded: health probe 'local_llama' unhealthy")
Assert 'unreachable llama-local absent from healthy_candidates' (-not (@($llamaUnreach.healthy_candidates) -contains 'llama-local/qwen3.5-4b'))
Assert 'provider_health reports local_llama unhealthy' ($llamaUnreach.provider_health.local_llama.healthy -eq $false -and $llamaUnreach.provider_health.local_llama.reason -eq 'connection_refused')

# healthy llama-local fixture -> candidate allowed
$selLlamaOk = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileLlama -RegistryDir $regNone -Now $now2 -Depth 2 -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath (Join-Path $work 'state\llama-ok.json') -RotationStatePath (Join-Path $work 'rot-t331-lo.json') -CooldownStatePath $noCooldown 2>&1
$llamaOk = $selLlamaOk | ConvertFrom-Json
Assert 'healthy llama-local included in chain' ($llamaOk.selected_model -eq 'llama-local/qwen3.5-4b' -and (@($llamaOk.fallback_chain) -contains 'llama-local/qwen3.5-4b'))
Assert 'healthy llama-local in healthy_candidates' (@($llamaOk.healthy_candidates) -contains 'llama-local/qwen3.5-4b')

# HTTP 429 never opens the provider circuit (model-level cooldown only)
$cbState429 = Join-Path $work 'state\cb-429.json'
$sel429 = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regDir -Now $now2 -Depth 2 -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbState429 -RecordTransportFailure 'opencode-go/hy4-flash' -TransportFailureReason 'rate_limit' -TransportFailureStatus 429 -RotationStatePath (Join-Path $work 'rot-t331-429.json') -CooldownStatePath $noCooldown 2>&1
$sel429Obj = $sel429 | ConvertFrom-Json
Assert 'HTTP 429 keeps circuit closed' ($sel429Obj.provider_health.opencode_go.circuit -eq 'closed' -and $sel429Obj.provider_health.opencode_go.consecutive_transport_failures -eq 0)
Assert 'HTTP 429 chain unchanged' (@($sel429Obj.fallback_chain) -contains 'opencode-go/hy4-flash')
Assert 'HTTP 429 reason states model-level' ((@($sel429Obj.reasons) -join ' ') -match 'provider circuit NOT opened')

# two transport failures within 5 min -> circuit open, candidates excluded, tier none when no healthy candidate remains
$cbStateOpen = Join-Path $work 'state\cb-open.json'
$selFail1 = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbStateOpen -RecordTransportFailure 'opencode-go/hy4-flash' -TransportFailureReason 'ECONNREFUSED' -RotationStatePath (Join-Path $work 'rot-t331-cb1.json') -CooldownStatePath $noCooldown 2>&1
$fail1 = $selFail1 | ConvertFrom-Json
Assert 'first transport failure keeps circuit closed' ($fail1.provider_health.opencode_go.circuit -eq 'closed' -and $fail1.selected_model -eq 'opencode-go/hy4-flash')
$selFail2 = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbStateOpen -RecordTransportFailure 'opencode-go/hy4-flash' -TransportFailureReason 'ENOTFOUND' -RotationStatePath (Join-Path $work 'rot-t331-cb2.json') -CooldownStatePath $noCooldown 2>&1
$fail2 = $selFail2 | ConvertFrom-Json
Assert 'second transport failure opens circuit' ($fail2.provider_health.opencode_go.circuit -eq 'open')
Assert 'circuit-open reason recorded' ((@($fail2.reasons) -join ' ') -match 'opencode-go circuit OPEN after 2 consecutive provider.transport failures')
Assert 'circuit-open excludes provider model from chain' (-not (@($fail2.fallback_chain) -contains 'opencode-go/hy4-flash'))
Assert 'no healthy candidate -> tier none and non-zero' ($fail2.tier -eq 'none' -and $null -eq $fail2.selected_model -and $LASTEXITCODE -ne 0)
Assert 'tier none result still reports provider_health/healthy_candidates' ($null -ne $fail2.provider_health -and @($fail2.healthy_candidates).Count -eq 0)

# half-open ONLY on successful probe; second healthy probe closes circuit
$selHalf = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbStateOpen -RotationStatePath (Join-Path $work 'rot-t331-ho.json') -CooldownStatePath $noCooldown 2>&1
$half = $selHalf | ConvertFrom-Json
Assert 'successful probe sets circuit half-open (not closed)' ($half.provider_health.opencode_go.circuit -eq 'half-open' -and $half.selected_model -eq 'opencode-go/hy4-flash')
$selClosed = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbStateOpen -RotationStatePath (Join-Path $work 'rot-t331-cl.json') -CooldownStatePath $noCooldown 2>&1
$closed = $selClosed | ConvertFrom-Json
Assert 'second successful probe closes circuit' ($closed.provider_health.opencode_go.circuit -eq 'closed' -and $closed.provider_health.opencode_go.consecutive_transport_failures -eq 0)

# 5xx transport failures also open the circuit; stale (>5 min) failures do not
$cbState5xx = Join-Path $work 'state\cb-5xx.json'
$null = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbState5xx -RecordTransportFailure 'opencode-go' -TransportFailureReason 'provider.transport' -TransportFailureStatus 503 -RotationStatePath (Join-Path $work 'rot-t331-5a.json') -CooldownStatePath $noCooldown 2>&1
$sel5xx2 = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbState5xx -RecordTransportFailure 'opencode-go' -TransportFailureReason 'provider.transport' -TransportFailureStatus 502 -RotationStatePath (Join-Path $work 'rot-t331-5b.json') -CooldownStatePath $noCooldown 2>&1
Assert 'two 5xx failures open circuit' (($sel5xx2 | ConvertFrom-Json).provider_health.opencode_go.circuit -eq 'open')
$cbStale = Join-Path $work 'state\cb-stale.json'
[System.IO.File]::WriteAllText($cbStale, '{ "schema_version":"1.0","updated_at":"2026-12-17T13:00:00Z","providers":{},"circuits": { "opencode-go": { "state":"closed","consecutive_failures":2,"failures":[{"at":"2026-12-17T11:00:00Z","reason":"ECONNREFUSED","status":0},{"at":"2026-12-17T11:01:00Z","reason":"ENOTFOUND","status":0}] } } }')
$selStale = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir $regNone -Now $now2 -Depth 2 -ExcludeLocalModels -ProviderHealthFixturePath $fxGoodLocal -ProviderHealthStatePath $cbStale -RotationStatePath (Join-Path $work 'rot-t331-st.json') -CooldownStatePath $noCooldown 2>&1
Assert 'stale (>5 min) transport failures do not open circuit' (($selStale | ConvertFrom-Json).provider_health.opencode_go.circuit -eq 'closed')

# circuit state file contains no credentials
$cbStateText = Get-Content -LiteralPath $cbStateOpen -Raw
Assert 'circuit state contains no credentials' ($cbStateText -notmatch '(?i)bearer|api-key|authorization|sk-[a-z0-9]{10}')

# no server-control code path: tools only read state/probe health
function Get-CodeLines { param([string]$Path) @(Get-Content -LiteralPath $Path | Where-Object { $_ -notmatch '^\s*#' }) }
$serverControl = '(/v1/(load|unload))|(Stop-Process)|(Start-Process)|(Stop-Service)|(Start-Service)|(Restart-Service)|(taskkill)'
$codeHits = @(@(Get-CodeLines $selectScript) + @(Get-CodeLines $checkScript) + @(Get-CodeLines $probeScript) | Select-String -Pattern $serverControl)
Assert 'no server-control code path in selector/checker/probe' ($codeHits.Count -eq 0) "hits=$($codeHits.Count)"

# --- T348 (#429): the shipped selector carries no host identity ---
# Host identity (provider/model/endpoint/port/key path/user path) may only come
# from a host profile, live user config or explicit parameters. The DeepSeek
# peak-price gate is a separate provider-specific policy (gate-config driven),
# not a host default, so it is not part of this literal scan.
$selectorText = [System.IO.File]::ReadAllText($selectScript)
foreach ($needle in @('basalt', 'opencode-go', 'qwen', 'hy4', 'C:\Users', '127.0.0.1', '8080', '8090', '10.0.0', 'api-key', 'llama-local')) {
    Assert "selector names no host identity '$needle'" (-not $selectorText.ToLowerInvariant().Contains($needle.ToLowerInvariant()))
}
# no host profile -> no host chain slots (never an implicit host default)
# T1127 (#1127): hermetic. USERPROFILE/HOME alone cannot hide a host profile
# installed at <repo>/orchestration/state/host-profile.json (gitignored live
# state on a real host), so these cases disable implicit discovery explicitly
# with -NoHostProfile. A decoy host profile in the isolated fake home proves
# the opt-out is real and the cases are not vacuous.
$decoyHomeProfile = Join-Path $env:USERPROFILE '.config\opencode\adapters\worker-model-host-profile.json'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $decoyHomeProfile) | Out-Null
Copy-Item -LiteralPath $hostProfile -Destination $decoyHomeProfile -Force
$selDecoyOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -SkipLocalProbe -RotationStatePath (Join-Path $work 'rot-decoy.json') -Depth 1 2>&1
$selDecoy = $selDecoyOut | ConvertFrom-Json
Assert 'T1127 hermetic host profile discovery is active without -NoHostProfile' ($selDecoy.host_profile.loaded -eq $true) "loaded=$($selDecoy.host_profile.loaded) path=$($selDecoy.host_profile.path)"
$selNoProfileOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -NoHostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -SkipLocalProbe -RotationStatePath (Join-Path $work 'rot-noprofile.json') -Depth 2 2>&1
Assert 'no host profile: depth2 exits non-zero (no host defaults)' ($LASTEXITCODE -ne 0)
$selNoProfile = $selNoProfileOut | ConvertFrom-Json
Assert 'no host profile: depth2 tier none' ($selNoProfile.tier -eq 'none' -and $null -eq $selNoProfile.selected_model)
Assert 'no host profile: host_profile.loaded false under discovery opt-out' ($selNoProfile.host_profile.loaded -eq $false -and $null -eq $selNoProfile.host_profile.path) "loaded=$($selNoProfile.host_profile.loaded) path=$($selNoProfile.host_profile.path)"
Assert 'no host profile: reason names the missing profile' ((@($selNoProfile.reasons) -join ' ') -match 'no host profile loaded')
$selNoProfile1Out = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -NoHostProfile -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -SkipLocalProbe -ProviderHealthStatePath (Join-Path $work 'state\no-profile-health.json') -RotationStatePath (Join-Path $work 'rot-noprofile1.json') -Depth 1 2>&1
$selNoProfile1 = $selNoProfile1Out | ConvertFrom-Json
Assert 'no host profile: depth1 is registry free models only' ((@($selNoProfile1.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b' -and $selNoProfile1.tier -eq 'free-rotation')
Assert 'no host profile: no local/provider-health probing' ($null -eq $selNoProfile1.local_availability.endpoint -and (($selNoProfile1.provider_health | ConvertTo-Json -Compress -Depth 5) -eq '{}'))

# no registry AND no profile -> fail closed with an explicit configuration reason
$noRegDir = Join-Path $work 'no-registry'
New-Item -ItemType Directory -Force -Path $noRegDir | Out-Null
$selNoRegOut = & $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -NoHostProfile -RegistryDir $noRegDir -Now $now2 -CooldownStatePath $noCooldown -SkipLocalProbe -RotationStatePath (Join-Path $work 'rot-noreg.json') -Depth 1 2>&1
Assert 'no registry + no profile: exits non-zero' ($LASTEXITCODE -ne 0)
$selNoReg = $selNoRegOut | ConvertFrom-Json
Assert 'no registry + no profile: tier none, empty chain' ($selNoReg.tier -eq 'none' -and $null -eq $selNoReg.selected_model -and @($selNoReg.fallback_chain).Count -eq 0)
Assert 'no registry + no profile: reason names no model registry configured' ((@($selNoReg.reasons) -join ' ') -match 'no model registry configured')

# grep assertion: shipped tools (shims + module sources) carry NO host identity
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$shippedTools = @(
    (Join-Path $repoRoot 'tools\worker-model-select.ps1'),
    (Join-Path $repoRoot 'tools\worker-model-audit.ps1'),
    (Join-Path $repoRoot 'tools\worker-rate-limit-check.ps1'),
    (Join-Path $repoRoot 'modules\factory-tools\tools\worker-model-select.ps1'),
    (Join-Path $repoRoot 'modules\factory-tools\tools\worker-model-audit.ps1'),
    (Join-Path $repoRoot 'modules\factory-tools\tools\worker-rate-limit-check.ps1')
)
$hostTokens = @('basalt', 'opencode-go', 'qwen', 'hy4', 'llama-local', 'C:\Users', '127.0.0.1', '10.0.0.', '8080', '8090', 'api-key.txt')
foreach ($shipped in $shippedTools) {
    Assert "shipped tool exists: $([System.IO.Path]::GetFileName($shipped))" (Test-Path -LiteralPath $shipped -PathType Leaf)
    $shippedText = [System.IO.File]::ReadAllText($shipped)
    foreach ($token in $hostTokens) {
        Assert "shipped tool $($shipped.Replace($repoRoot, '')) has no host token '$token'" (-not $shippedText.ToLowerInvariant().Contains($token.ToLowerInvariant()))
    }
}

# --- T508 (#659): qwen4-local BACKUP worker model in Basalt host profile -----
$fxBackupGood = Join-Path $work 'health-backup-good.json'
[System.IO.File]::WriteAllText($fxBackupGood, '{ "local_llama": { "healthy": true, "http_status": 200, "reason": "ok" }, "opencode_go": { "healthy": true, "http_status": 200, "reason": "ok" } }')
$selBackupD1 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -ProviderHealthFixturePath $fxBackupGood -ProviderHealthStatePath (Join-Path $work 'state\backup-d1.json') -RotationStatePath (Join-Path $work 'rot-backup-d1.json') -Depth 1 | ConvertFrom-Json)
Assert 'T508 depth1 chain order: free rotation -> llama -> qwen4-local backup (no opencode tail)' ((@($selBackupD1.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,llama-local/qwen3.5-4b,basalt/qwen4-local') "got=$((@($selBackupD1.fallback_chain) -join ','))"
Assert 'T508 depth1 backup never ahead of free rotation' ($selBackupD1.selected_model -eq 'opencode-go/free-a' -and $selBackupD1.tier -eq 'free-rotation')
$selBackupD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $regDir -Now $now2 -CooldownStatePath $noCooldown -ProviderHealthFixturePath $fxBackupGood -ProviderHealthStatePath (Join-Path $work 'state\backup-d2.json') -RotationStatePath (Join-Path $work 'rot-backup-d2.json') -Depth 2 | ConvertFrom-Json)
Assert 'T508 depth2 chain order: llama -> qwen4-local backup' ((@($selBackupD2.fallback_chain) -join ',') -eq 'llama-local/qwen3.5-4b,basalt/qwen4-local') "got=$((@($selBackupD2.fallback_chain) -join ','))"
Assert 'T508 depth2 selects llama first, backup sits behind it' ($selBackupD2.selected_model -eq 'llama-local/qwen3.5-4b')
# backup semantics: qwen4-local selected ONLY when free rotation + llama are cooling/unavailable
$cdBackup = Join-Path $work 'cooldown-backup.json'
[System.IO.File]::WriteAllText($cdBackup, ('{ "schema_version":"1.0","models": { "opencode-go/free-a": { "cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "cool_off_until":"' + $cdFuture + '","source":"test" }, "llama-local/qwen3.5-4b": { "cool_off_until":"' + $cdFuture + '","source":"test" } } }'))
$selBackupPicked = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $regDir -Now $now2 -CooldownStatePath $cdBackup -ProviderHealthFixturePath $fxBackupGood -ProviderHealthStatePath (Join-Path $work 'state\backup-picked.json') -RotationStatePath (Join-Path $work 'rot-backup-picked.json') -Depth 1 | ConvertFrom-Json)
Assert 'T508 backup selected only after rotation + llama cooling' ($selBackupPicked.selected_model -eq 'basalt/qwen4-local' -and $selBackupPicked.tier -eq 'qwen4-local-backup')
Assert 'T508 backup chain excludes cooled models' ((@($selBackupPicked.fallback_chain) -join ',') -eq 'basalt/qwen4-local') "got=$((@($selBackupPicked.fallback_chain) -join ','))"
$cdFreeOnly = Join-Path $work 'cooldown-free-only.json'
[System.IO.File]::WriteAllText($cdFreeOnly, ('{ "schema_version":"1.0","models": { "opencode-go/free-a": { "cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "cool_off_until":"' + $cdFuture + '","source":"test" } } }'))
$selBackupUnavail = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $regDir -Now $now2 -CooldownStatePath $cdFreeOnly -ProviderHealthFixturePath $fxBadLocal -ProviderHealthStatePath (Join-Path $work 'state\backup-unavail.json') -RotationStatePath (Join-Path $work 'rot-backup-unavail.json') -Depth 1 | ConvertFrom-Json)
Assert 'T508 depth1 llama unhealthy + free cooled -> qwen4-local backup selected' ($selBackupUnavail.selected_model -eq 'basalt/qwen4-local' -and $selBackupUnavail.tier -eq 'qwen4-local-backup')

# --- T510 (#669; T1117/N1100): shipped free-rotation registry content --------
# Shipped free-rotation registry content carries only eligible opencode-go and
# Command Code free models; the opencode umbrella provider is denied again per
# #756 (provider_policy.denied_providers=["opencode"]). T1106 (#1082) owner
# directive 2026-12-30: the paid opencode-go/hy4-flash stays worker-quarantined
# and ineligible, never dispatched.
$shippedRegDir = Join-Path $repoRoot 'docs\registries\worker-models'
$shippedInf = Get-Content -LiteralPath (Join-Path $shippedRegDir 'infinite-quota-registry.json') -Raw | ConvertFrom-Json
$shippedEligible = @($shippedInf.entries | Where-Object { $_.eligibility_status -eq 'eligible' } | ForEach-Object { "$($_.provider)/$($_.model_id)" })
$nowT510 = '2026-12-24T12:00:00Z'   # 2026-12-18 audited entries fresh; later timestamps count fresh
$selT510 = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $shippedRegDir -Now $nowT510 -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-t510.json') -SkipLocalProbe -NoRotationAdvance | ConvertFrom-Json)
Assert 'T1117/T510 shipped registry eligible pool has no opencode/* entry' (@($shippedEligible | Where-Object { $_ -like 'opencode/*' }).Count -eq 0 -and -not ($shippedEligible -contains 'opencode/hy4-flash-free')) "got=$($shippedEligible -join ',')"
Assert 'T1117 shipped registry eligible entries resolve under configured providers' (@($shippedInf.entries | Where-Object { $_.eligibility_status -eq 'eligible' -and @('basalt','llama-local','commandcode','opencode-go','vercel') -notcontains $_.provider }).Count -eq 0) "got=$((@($shippedInf.entries | Where-Object { $_.eligibility_status -eq 'eligible' } | ForEach-Object { $_.provider }) -join ','))"
Assert 'T510 shipped registry eligible pool has no opencode-go/hy4-flash' (-not ($shippedEligible -contains 'opencode-go/hy4-flash'))
Assert 'T510 shipped registry preserves iceman-contributor-free and beam-contributor' ($shippedEligible -contains 'opencode-go/iceman-contributor-free' -and $shippedEligible -contains 'opencode-go/beam-contributor')
Assert 'T510 rotation pool has 5 free models and no opencode/*' ($selT510.rotation_count -eq 5 -and @(@($selT510.fallback_chain) | Where-Object { $_ -match '^opencode/' }).Count -eq 0) "count=$($selT510.rotation_count)"
Assert 'T510 depth1 chain: free rotation -> llama -> qwen4-local backup' ((@($selT510.fallback_chain) -join ',') -eq 'opencode-go/iceman-contributor-free,opencode-go/beam-contributor,commandcode/recursive/flint-v1.1:free,commandcode/reflection/beam-contributor:free,commandcode/stealth/glyph-cluster:free,llama-local/qwen3.5-4b,basalt/qwen4-local') "got=$((@($selT510.fallback_chain) -join ','))"
$cdT510 = Join-Path $work 'cooldown-t510.json'
[System.IO.File]::WriteAllText($cdT510, '{ "schema_version":"1.0","models": { "opencode-go/iceman-contributor-free": { "cool_off_until":"2026-12-24T13:00:00Z","source":"test" }, "opencode-go/beam-contributor": { "cool_off_until":"2026-12-24T13:00:00Z","source":"test" } } }')
$selT510Cd = (& $selectScript -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfileBackup -RegistryDir $shippedRegDir -Now $nowT510 -CooldownStatePath $cdT510 -RotationStatePath (Join-Path $work 'rot-t510-cd.json') -SkipLocalProbe -NoRotationAdvance | ConvertFrom-Json)
Assert 'T510 cooldown fallback skips cooled opencode-go free entries' ($selT510Cd.selected_model -eq 'commandcode/recursive/flint-v1.1:free' -and $selT510Cd.tier -eq 'free-rotation') "got=$($selT510Cd.selected_model)"
Assert 'T510 cooled earlier rotation entries absent from chain' ((@($selT510Cd.fallback_chain) -join ',') -eq 'commandcode/recursive/flint-v1.1:free,commandcode/reflection/beam-contributor:free,commandcode/stealth/glyph-cluster:free,llama-local/qwen3.5-4b,basalt/qwen4-local') "got=$((@($selT510Cd.fallback_chain) -join ','))"

# --- T576 (#756): explicit FREE / CHEAP / LOCAL category buckets + thinking defaults ---
# Hermetic fixtures: copy the shipped bucket policy file into a temp registry dir
# with a registry that also contains an umbrella `opencode/*` entry (must be
# rejected by provider_policy.denied_providers) and the opencode-go free
# contributors.
# T1106 (#1082): the shipped bucket file worker-quarantines
# opencode-go/hy4-flash. The mechanics fixtures below use a pre-quarantine copy
# (hy4-flash entry stripped) so the free rotation / variant coercion mechanics
# stay covered; the shipped quarantine itself is asserted by the T1106 drift
# guard at the end of this suite.
function Copy-MechanicsBuckets {
    param([string]$Destination)
    $doc = Get-Content -LiteralPath (Join-Path $shippedRegDir 'model-category-buckets.json') -Raw | ConvertFrom-Json
    $doc.worker_quarantine.models = @($doc.worker_quarantine.models | Where-Object { $_.model -ne 'opencode-go/hy4-flash' })
    [System.IO.File]::WriteAllText($Destination, ($doc | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))
}
$regCat = Join-Path $work 'reg-cat'
New-Item -ItemType Directory -Force -Path $regCat | Out-Null
Copy-MechanicsBuckets -Destination (Join-Path $regCat 'model-category-buckets.json')
$catRegJson = @'
{
  "schema_version": "1.0",
  "retrieved_at": "2026-12-25T00:00:00Z",
  "max_age_days": 7,
  "entries": [
    { "model_id": "beam-contributor", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-25T00:00:00Z", "retrieved_at": "2026-12-25T00:00:00Z" },
    { "model_id": "iceman-contributor-free", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-25T00:00:00Z", "retrieved_at": "2026-12-25T00:00:00Z" },
    { "model_id": "deepseek-v4.1-flash", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-25T00:00:00Z", "retrieved_at": "2026-12-25T00:00:00Z" },
    { "model_id": "deepseek-flash", "provider": "deepseek", "eligibility_status": "eligible", "last_verified_at": "2026-12-25T00:00:00Z", "retrieved_at": "2026-12-25T00:00:00Z" }
  ]
}
'@
[System.IO.File]::WriteAllText((Join-Path $regCat 'infinite-quota-registry.json'), $catRegJson)
$nowCat = '2026-12-25T12:00:00Z'
$hostProfileBucket = Join-Path $work 'host-profile-buckets.json'
[System.IO.File]::WriteAllText($hostProfileBucket, @'
{
  "schema_version": "1.0",
  "name": "test-host-buckets",
  "free_rotation": { "providers": ["opencode-go", "commandcode"] },
  "chains": {
    "depth1": ["basalt/qwen4-local"],
    "depth2": ["basalt/qwen4-local"],
    "escalation": ["vercel/deepseek/deepseek-v4.1-flash#none"]
  },
  "local": { "url": "http://127.0.0.1:8080", "providers": ["basalt", "llama-local"] },
  "provider_health": {
    "providers": { "local_llama": "llama-local", "opencode_go": "opencode-go" },
    "gate": { "local_llama": ["llama-local"] }
  }
}
'@)
$fxGoodBoth = Join-Path $work 'health-good-both.json'
[System.IO.File]::WriteAllText($fxGoodBoth, '{ "local_llama": { "healthy": true, "http_status": 200, "reason": "ok" }, "opencode_go": { "healthy": true, "http_status": 200, "reason": "ok" } }')

# shipped bucket policy file shape
$bucketShipped = Get-Content -LiteralPath (Join-Path $shippedRegDir 'model-category-buckets.json') -Raw | ConvertFrom-Json
$bucketFileText = [System.IO.File]::ReadAllText((Join-Path $shippedRegDir 'model-category-buckets.json'))
$cheapShipped = @($bucketShipped.buckets.cheap.entries | ForEach-Object { $_.model })
$localShipped = @($bucketShipped.buckets.local.entries | ForEach-Object { $_.model })
$freeShipped = @($bucketShipped.buckets.free.entries | ForEach-Object { $_.model })
Assert 'T576 CHEAP bucket fallback_entries retains standalone deepseek/* as INACTIVE fallback metadata' (@($bucketShipped.buckets.cheap.fallback_entries).Count -ge 1 -and (@($bucketShipped.buckets.cheap.fallback_entries | Where-Object { $_.model -eq 'deepseek/deepseek-flash' -and $_.active -eq $false -and $_.role -eq 'fallback' -and $_.default_variant -eq 'none' }).Count -eq 1))
Assert 'T576 CHEAP active entries never include standalone deepseek/*' (@(@($cheapShipped) | Where-Object { $_ -match '^deepseek/' }).Count -eq 0)
Assert 'T576 shipped bucket file has free/cheap/local buckets' ($null -ne $bucketShipped.buckets.free -and $null -ne $bucketShipped.buckets.cheap -and $null -ne $bucketShipped.buckets.local)
Assert 'T576 CHEAP bucket contains vercel deepseek catalog entries (no hy4-flash)' ((@($cheapShipped | Where-Object { $_ -match 'hy4' }).Count -eq 0) -and ($cheapShipped -contains 'vercel/deepseek/deepseek-v4.1-flash') -and ($cheapShipped -contains 'vercel/deepseek/deepseek-v4.1-flash-1214') -and ($cheapShipped -contains 'vercel/deepseek/deepseek-v4-flash')) "got=$($cheapShipped -join ',')"
Assert 'T576 CHEAP bucket routes ALL deepseek through vercel only (no opencode-go/deepseek, no standalone deepseek/*)' (-not ($bucketFileText -match 'opencode-go/deepseek')) -and (@(@($cheapShipped) | Where-Object { $_ -match 'deepseek' -and $_ -notmatch '^vercel/deepseek/' }).Count -eq 0) "got=$($cheapShipped -join ',')"
Assert 'T576 CHEAP bucket primary deepseek is vercel/deepseek/deepseek-v4.1-flash#none' (@($bucketShipped.buckets.cheap.entries | Where-Object { $_.model -eq 'vercel/deepseek/deepseek-v4.1-flash' }).default_variant -eq 'none' -and @($bucketShipped.buckets.cheap.entries | Where-Object { $_.model -match 'deepseek' -and $_.provider -ne 'vercel' }).Count -eq 0)
Assert 'T576/T1110 LOCAL bucket contains basalt/qwen4-local + llama-local qwen3.5 models (obsolete qwen4-workers absent)' (($localShipped -contains 'basalt/qwen4-local') -and -not ($localShipped -contains 'basalt/qwen4-workers') -and ($localShipped -contains 'llama-local/qwen3.5-4b') -and ($localShipped -contains 'llama-local/qwen3.5-9b')) "got=$($localShipped -join ',')"
Assert 'T576 FREE bucket opencode-go entries unchanged' ((@($freeShipped | Where-Object { $_ -like 'opencode-go/*' }) -join ',') -eq 'opencode-go/beam-contributor,opencode-go/iceman-contributor-free') "got=$($freeShipped -join ',')"
Assert 'T576/T1117 FREE bucket carries no opencode/hy4-flash-free and no opencode/*' ((-not ($freeShipped -contains 'opencode/hy4-flash-free')) -and (@($freeShipped | Where-Object { $_ -like 'opencode/*' }).Count -eq 0)) "got=$($freeShipped -join ',')"
Assert 'T1117 shipped provider_policy denies umbrella opencode provider' ((@($bucketShipped.provider_policy.denied_providers) -contains 'opencode') -and (@($bucketShipped.provider_policy.denied_providers).Count -eq 1)) "got=$((@($bucketShipped.provider_policy.denied_providers) -join ','))"
Assert 'T1117 shipped FREE bucket entries reference no denied opencode provider' (@(@($bucketShipped.buckets.free.entries) | Where-Object { $_.provider -eq 'opencode' -or $_.model -like 'opencode/*' }).Count -eq 0)
Assert 'T584 FREE bucket includes the 4 commandcode free entries' ((@($freeShipped | Where-Object { $_ -like 'commandcode/*' } | Sort-Object) -join ',') -eq ((@('commandcode/recursive/flint-v1.1:free','commandcode/reflection/beam-contributor:free','commandcode/stealth/glyph-cluster:free','commandcode/stealth/crux-alpha:free') | Sort-Object) -join ',')) "got=$($freeShipped -join ',')"
$bucketsShippedText = (ConvertTo-Json -InputObject $bucketShipped.buckets -Depth 30)
Assert 'T576/T1117 shipped bucket entries list no opencode/* and no opencode-go/hy4-flash' (-not ($bucketsShippedText -match '"model"\s*:\s*"opencode/') -and -not ($bucketsShippedText -match '"model"\s*:\s*"opencode-go/hy4-flash"'))
Assert 'T584/T1117 shipped bucket free providers are opencode-go + commandcode' ((@($bucketShipped.buckets.free.providers) -join ',') -eq 'opencode-go,commandcode') "got=$((@($bucketShipped.buckets.free.providers) -join ','))"
$bucketShippedRaw = [System.IO.File]::ReadAllText((Join-Path $shippedRegDir 'model-category-buckets.json'))
Assert 'T953 shipped bucket has no lead key (removed; no first_pick)' ($null -eq $bucketShipped.lead -and $null -eq $bucketShipped.first_pick)
Assert 'T952 shipped bucket file carries no glm/z-ai reference' (-not ($bucketShippedRaw -match 'glm|z-ai'))
Assert 'T952 shipped CHEAP bucket has no commandcode/glm entry' (@($bucketShipped.buckets.cheap.entries | Where-Object { $_.provider -eq 'commandcode' -or $_.model -match 'glm' }).Count -eq 0)
Assert 'T952 shipped registry has no glm-5.3 entry' (@($shippedInf.entries | Where-Object { $_.model_id -match '^glm-5\.3' }).Count -eq 0)

# depth 1 with buckets: free rotation -> local -> cheap (no lead/first_pick override; owner directive 2027-01-02)
# T588 (#785): GPU-spawning local bucket entries are opt-in (-AllowLocalGpu);
# the localHealthy fixture reports no loaded resident, so the opt-in is allowed.
$selCat = (& $selectScript -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat1.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat1.json') -LocalModelsFixturePath $localHealthy -PaidRoutingDbPath (Join-Path $work 'no-paid-db.sqlite') -PaidSpendLedgerPath (Join-Path $work 'paid-ledger-t576.json') -AllowLocalGpu -NoRotationAdvance | ConvertFrom-Json)
Assert 'T576 depth1 bucket selector exits 0' ($LASTEXITCODE -eq 0)
Assert 'T953 depth1 selected free rotation first' ($selCat.selected_model -eq 'opencode-go/beam-contributor#low') "got=$($selCat.selected_model)"
Assert 'T953 depth1 selected_category is free' ($selCat.selected_category -eq 'free') "got=$($selCat.selected_category)"
Assert 'T953 depth1 tier reflects free rotation' ($selCat.tier -eq 'free-rotation') "got=$($selCat.tier)"
$catChain = @($selCat.fallback_chain) -join ','
Assert 'T952/T953 depth1 chain order free -> local -> cheap (no glm/CHEAP pin)' ($catChain -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$catChain"
Assert 'T953 depth1 no lead reason recorded' (-not ((@($selCat.reasons) -join ' ') -match 'lead/first_pick override')) "reasons=$(@($selCat.reasons) -join ' ')"
Assert 'T952 no glm/commandcode candidate in depth1 chain' (@($selCat.candidates | Where-Object { $_.model -match 'glm' }).Count -eq 0)
Assert 'T576/T1117 depth1 chain contains no denied opencode/* candidate' (-not ($catChain -match '(^|,)opencode/')) "got=$catChain"
Assert 'T576 depth1 chain has no opencode-go/hy4-flash' (-not ($catChain -match 'opencode-go/hy4-flash')) "got=$catChain"
Assert 'T576 depth1 chain routes deepseek through vercel only' (-not ($catChain -match 'opencode-go/deepseek')) -and (-not ($catChain -match '(^|,)deepseek/')) -and (@(@($selCat.fallback_chain) | Where-Object { $_ -match 'deepseek' -and $_ -notmatch '^vercel/deepseek/' }).Count -eq 0)
Assert 'T576/T1117 depth1 never emits denied opencode/* model' (@($selCat.fallback_chain | Where-Object { $_ -match '^opencode/' }).Count -eq 0 -and $selCat.selected_model -notmatch '^opencode/') "got=$catChain"
Assert 'T576 depth1 rejected opencode-go deepseek rotation entry (owner vercel rule)' ((@($selCat.reasons) -join ' ') -match 'opencode-go/deepseek-v4.1-flash omitted from rotation: active DeepSeek must route through provider vercel')
Assert 'T576 depth1 never emits standalone deepseek provider or opencode-go/deepseek candidates' (-not ($catChain -match 'opencode-go/deepseek') -and -not ($catChain -match '(^|,)deepseek/'))
Assert 'T576 default depth1 selected_model/fallback_chain exclude inactive standalone deepseek/*' (-not ((@($selCat.fallback_chain) -join ',') -match 'deepseek/deepseek-flash') -and $selCat.selected_model -notmatch '^deepseek/')
Assert 'T576 inactive fallback reported as metadata + reason' ((@($selCat.category_buckets.inactive_fallbacks) -contains 'deepseek/deepseek-flash#none') -and ((@($selCat.reasons) -join ' ') -match 'inactive fallback entry not emitted: deepseek/deepseek-flash#none'))
Assert 'T576 category_buckets.cheap excludes inactive standalone deepseek/* by default' (-not ((@($selCat.category_buckets.cheap) -join ',') -match '^deepseek/|,deepseek/'))
Assert 'T576 depth1 candidates carry category labels' ((@($selCat.candidates | Where-Object { -not $_.category }).Count -eq 0) -and @($selCat.candidates).Count -eq 8) "count=$(@($selCat.candidates).Count)"
$candByModel = @{}; foreach ($c in @($selCat.candidates)) { $candByModel[$c.model] = $c }
Assert 'T952 no glm/commandcode candidate in depth1 chain' (@($selCat.candidates | Where-Object { $_.model -match 'glm-5\.3' }).Count -eq 0)
Assert 'T576 local candidate labeled local' ($candByModel['basalt/qwen4-local#low'].category -eq 'local') "got=$($candByModel['basalt/qwen4-local#low'].category)"
Assert 'T576 cheap candidates labeled cheap' ($candByModel['vercel/deepseek/deepseek-v4.1-flash#none'].category -eq 'cheap' -and $candByModel['vercel/deepseek/deepseek-v4-flash#none'].category -eq 'cheap')
Assert 'T576/T1110 local candidates labeled local (obsolete qwen4-workers absent)' ($candByModel['llama-local/qwen3.5-4b#low'].category -eq 'local' -and $candByModel['llama-local/qwen3.5-9b#low'].category -eq 'local' -and -not $candByModel.ContainsKey('basalt/qwen4-workers#low'))
Assert 'T953 category_buckets.lead empty' ((@($selCat.category_buckets.lead).Count -eq 0)) "got=$((@($selCat.category_buckets.lead) -join ','))"
Assert 'T576 free candidates labeled free' ($candByModel['opencode-go/beam-contributor#low'].category -eq 'free' -and $candByModel['opencode-go/iceman-contributor-free'].category -eq 'free')
Assert 'T576 candidate_categories map populated' ($selCat.candidate_categories.'vercel/deepseek/deepseek-v4.1-flash' -eq 'cheap' -and $selCat.candidate_categories.'basalt/qwen4-local' -eq 'local' -and $selCat.candidate_categories.'llama-local/qwen3.5-4b' -eq 'local' -and -not ($selCat.candidate_categories.PSObject.Properties.Name -contains 'basalt/qwen4-workers'))
Assert 'T576 category_buckets output enabled + path + order' ($selCat.category_buckets.enabled -eq $true -and $selCat.category_buckets.path -eq (Join-Path $regCat 'model-category-buckets.json') -and ((@($selCat.category_buckets.order) -join ',') -eq 'free,local,cheap'))
Assert 'T576/T1117 category_buckets free list holds opencode-go free models only' (@($selCat.category_buckets.free | Where-Object { $_ -notmatch '^opencode-go/' }).Count -eq 0 -and @($selCat.category_buckets.free).Count -eq 2 -and (@($selCat.category_buckets.free) -contains 'opencode-go/beam-contributor#low')) "got=$((@($selCat.category_buckets.free) -join ','))"
Assert 'T576 category_buckets cheap list has approved entries (vercel deepseek only)' ((@($selCat.category_buckets.cheap) -notcontains 'opencode-go/hy4-flash#none') -and (@($selCat.category_buckets.cheap) -notcontains 'opencode/hy4-flash-free#none') -and (@($selCat.category_buckets.cheap) -contains 'vercel/deepseek/deepseek-v4.1-flash#none') -and (@($selCat.category_buckets.cheap) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214#none') -and (@($selCat.category_buckets.cheap) -contains 'vercel/deepseek/deepseek-v4-flash#none')) "got=$((@($selCat.category_buckets.cheap) -join ','))"
Assert 'T576 category_buckets cheap list never contains opencode-go/deepseek or standalone deepseek/*' (-not ((@($selCat.category_buckets.cheap) -join ',') -match 'opencode-go/deepseek') -and -not ((@($selCat.category_buckets.cheap) -join ',') -match '(^|,)deepseek/'))
Assert 'T576 category_buckets local list has approved local entries' ((@($selCat.category_buckets.local) -contains 'basalt/qwen4-local#low') -and (@($selCat.category_buckets.local) -notcontains 'basalt/qwen4-workers#low') -and (@($selCat.category_buckets.local) -contains 'llama-local/qwen3.5-4b#low') -and (@($selCat.category_buckets.local) -contains 'llama-local/qwen3.5-9b#low'))

# thinking-variant defaults
Assert 'T576 free beam-contributor carries #low' ((@($selCat.candidates).model) -contains 'opencode-go/beam-contributor#low')
Assert 'T576/T1117 free list has no denied opencode/hy4-flash-free' ((@($selCat.candidates).model) -notcontains 'opencode/hy4-flash-free#none')
Assert 'T576 iceman-contributor-free emitted as-is (no variants)' ((@($selCat.candidates).model) -contains 'opencode-go/iceman-contributor-free')
Assert 'T576 vertcel deepseek-v4.1-flash#none emitted and denied opencode/* absent' ((@($selCat.candidates).model) -contains 'vercel/deepseek/deepseek-v4.1-flash#none' -and @(@($selCat.candidates) | Where-Object { ([string]$_.model) -match '^opencode/' }).Count -eq 0)
# T1129 (#1132): vercel-1214 is lifted (owner directive 2026-12-31), so it is an
# emitted cheap candidate again; all deepseek candidates stay vercel/deepseek/*#none.
Assert 'T576 all deepseek candidates are vercel/deepseek/* with #none thinking default' (@(@($selCat.candidates) | Where-Object { $_.base_model -match '(^|/)deepseek' -and ($_.base_model -notmatch '^vercel/deepseek/' -or $_.variant -ne 'none') }).Count -eq 0 -and (@($selCat.candidates).model) -contains 'vercel/deepseek/deepseek-v4-flash#none' -and (@($selCat.candidates).model) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214#none')
# T1129 (#1132): vercel-1214 is lifted from restricted_paid_models (TEMPORARY,
# owner directive 2026-12-31). The guard must NOT block it (it stays a cheap
# candidate); commandcode-flash-fast remains the restricted route.
Assert 'T1129 guard does NOT block lifted vercel-1214 from depth1 candidates' ((@($selCat.paid_routing_guard.blocked_models) -notcontains 'vercel/deepseek/deepseek-v4.1-flash-1214#none') -and -not ((@($selCat.reasons) -join ' ') -match 'paid routing guard: excluded vercel/deepseek/deepseek-v4.1-flash-1214') -and (@($selCat.paid_routing_guard.restricted_models) -notcontains 'vercel/deepseek/deepseek-v4.1-flash-1214') -and (@($selCat.paid_routing_guard.restricted_models) -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast')) "blocked=$((@($selCat.paid_routing_guard.blocked_models)) -join ',');restricted=$((@($selCat.paid_routing_guard.restricted_models)) -join ',')"
Assert 'T920 guard hermetic on fresh state: enabled, budget check dormant, no budget block' ($selCat.paid_routing_guard.enabled -eq $true -and $selCat.paid_routing_guard.budget_blocked -eq $false -and $null -eq $selCat.paid_routing_guard.daily_usd)
Assert 'T915 local candidates default to #low thinking (T915/#832 owner directive)' (@(@($selCat.candidates) | Where-Object { $_.category -eq 'local' -and $_.model -notmatch '#low$' }).Count -eq 0)
Assert 'T915 local candidate variant field is low' ($candByModel['basalt/qwen4-local#low'].variant -eq 'low' -and $candByModel['llama-local/qwen3.5-4b#low'].variant -eq 'low')

# rotation cursor preserved with variant-suffixed free candidates (free rotation advances underneath)
$rotCat = Join-Path $work 'rot-cat-adv.json'
$catR1 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath $rotCat -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-r1.json') -LocalModelsFixturePath $localHealthy | ConvertFrom-Json)
$catR2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath $rotCat -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-r2.json') -LocalModelsFixturePath $localHealthy | ConvertFrom-Json)
Assert 'T576/T953 rotation step 1: free rotation at beam-contributor#low (cursor 0)' ($catR1.selected_model -eq 'opencode-go/beam-contributor#low' -and @($catR1.fallback_chain)[1] -eq 'opencode-go/iceman-contributor-free' -and $catR1.rotation_index -eq 0 -and $catR1.rotation_count -eq 2) "got=$($catR1.selected_model);first_free=$(@($catR1.fallback_chain)[1]);count=$($catR1.rotation_count)"
Assert 'T576/T953 rotation step 2: free rotation advances to iceman-contributor-free' ($catR2.selected_model -eq 'opencode-go/iceman-contributor-free' -and @($catR2.fallback_chain)[1] -eq 'opencode-go/beam-contributor#low' -and $catR2.rotation_index -eq 1) "got=$($catR2.selected_model);first_free=$(@($catR2.fallback_chain)[1])"
Assert 'T576 rotated chain wraps free candidates after rotation advance' ((@($catR2.fallback_chain) -join ',') -match '^opencode-go/iceman-contributor-free,opencode-go/beam-contributor#low,') "got=$((@($catR2.fallback_chain) -join ','))"

# excluded free base id skips its variant-suffixed candidate (free rotation leads)
$selCatEx = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath $rotCat -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-ex.json') -LocalModelsFixturePath $localHealthy -NoRotationAdvance -ExcludeModel 'opencode-go/beam-contributor' | ConvertFrom-Json)
Assert 'T576/T953 ExcludeModel on base id skips beam-contributor#low (free rotation first)' ($selCatEx.selected_model -eq 'opencode-go/iceman-contributor-free' -and -not ((@($selCatEx.fallback_chain) -join ',') -match 'beam-contributor')) "got=$($selCatEx.selected_model)"

# cooling keyed on base id skips the variant-suffixed candidate (free rotation leads)
$cdCat = Join-Path $work 'cooldown-cat.json'
[System.IO.File]::WriteAllText($cdCat, '{ "schema_version":"1.0","models": { "opencode-go/iceman-contributor-free": { "cool_off_until":"2026-12-25T13:00:00Z","source":"test" }, "opencode-go/beam-contributor": { "cool_off_until":"2026-12-25T13:00:00Z","source":"test" } } }')
$selCatCd = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $cdCat -RotationStatePath (Join-Path $work 'rot-cat-cd.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-cd.json') -LocalModelsFixturePath $localHealthy -NoRotationAdvance | ConvertFrom-Json)
Assert 'T576/T953 cooled free entries (base key) skipped, local backup selected' ($selCatCd.selected_model -eq 'basalt/qwen4-local#low' -and -not ((@($selCatCd.fallback_chain) -join ',') -match 'opencode/') -and -not ((@($selCatCd.fallback_chain) -join ',') -match 'beam-contributor') -and -not ((@($selCatCd.fallback_chain) -join ',') -match 'iceman-contributor-free')) "got=$($selCatCd.selected_model)"
Assert 'T576 cooled base entries absent from chain' (-not ((@($selCatCd.fallback_chain) -join ',') -match 'beam-contributor') -and -not ((@($selCatCd.fallback_chain) -join ',') -match 'iceman-contributor-free'))

# depth 2 with buckets: local -> cheap, free rotation excluded, every candidate categorized
$selCatD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-d2.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-d2.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -Depth 2 | ConvertFrom-Json)
Assert 'T576 depth2 selected basalt/qwen4-local#low (local first)' ($selCatD2.selected_model -eq 'basalt/qwen4-local#low' -and $selCatD2.selected_category -eq 'local') "got=$($selCatD2.selected_model)"
Assert 'T576 depth2 chain local -> cheap' ((@($selCatD2.fallback_chain) -join ',') -eq 'basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selCatD2.fallback_chain) -join ','))"
Assert 'T576 depth2 excludes free rotation' (@($selCatD2.candidates | Where-Object { $_.category -eq 'free' }).Count -eq 0)
Assert 'T576 depth2 candidates all carry category labels' (@($selCatD2.candidates | Where-Object { -not $_.category }).Count -eq 0 -and @($selCatD2.candidates).Count -eq 6) "count=$(@($selCatD2.candidates).Count)"
Assert 'T576 depth2 chain routes deepseek through vercel only' (-not ((@($selCatD2.fallback_chain) -join ',') -match 'opencode-go/deepseek') -and -not ((@($selCatD2.fallback_chain) -join ',') -match '(^|,)deepseek/'))
Assert 'T576 depth2 rotation_index null / rotation_count 0' ($null -eq $selCatD2.rotation_index -and $selCatD2.rotation_count -eq 0)

# local graceful degradation: llama-local health gate unhealthy -> llama skipped, basalt stays, chain continues
$selCatLlamaDown = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-lm.json') -ProviderHealthFixturePath $fxBadLocal -ProviderHealthStatePath (Join-Path $work 'state\cat-ldown.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -Depth 2 2>&1 | Out-String | ConvertFrom-Json)
Assert 'T576 llama down: selector still exits 0' ($LASTEXITCODE -eq 0)
Assert 'T576 llama down: llama-local candidates skipped with reason' (-not ((@($selCatLlamaDown.fallback_chain) -join ',') -match 'llama-local/') -and ((@($selCatLlamaDown.reasons) -join ' ') -match "llama-local/qwen3.5-4b#low excluded: health probe 'local_llama' unhealthy"))
Assert 'T576 llama down: basalt remains and vercel deepseek cheap stays fallback' ($selCatLlamaDown.selected_model -eq 'basalt/qwen4-local#low' -and (@($selCatLlamaDown.fallback_chain) -contains 'vercel/deepseek/deepseek-v4.1-flash#none'))

# local graceful degradation: all local unavailable (probe unreachable + llama gate unhealthy) -> cheap selected, exit 0
$selCatNoLocal = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-nl.json') -ProviderHealthFixturePath $fxBadLocal -ProviderHealthStatePath (Join-Path $work 'state\cat-nolocal.json') -LocalModelsFixturePath $localUnreach -Depth 2 2>&1 | Out-String | ConvertFrom-Json)
Assert 'T576 all local unavailable: exits 0 (no hard fail)' ($LASTEXITCODE -eq 0)
Assert 'T576 all local unavailable: degrades to cheap bucket' ($selCatNoLocal.selected_model -eq 'vercel/deepseek/deepseek-v4.1-flash#none' -and $selCatNoLocal.selected_category -eq 'cheap') "got=$($selCatNoLocal.selected_model)"
Assert 'T576 all local unavailable: basalt skipped with unreachable reason' ((@($selCatNoLocal.reasons) -join ' ') -match 'basalt/qwen4-local#low skipped: local endpoint unreachable per advisory probe')
Assert 'T576 all local unavailable: no local candidate left in chain' (-not ((@($selCatNoLocal.fallback_chain) -join ',') -match 'basalt/|llama-local/'))

# -ExcludeLocalModels drops every LOCAL bucket candidate in bucket mode
$selCatExLocal = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-xl.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-xl.json') -LocalModelsFixturePath $localHealthy -Depth 2 -ExcludeLocalModels | ConvertFrom-Json)
Assert 'T576 ExcludeLocalModels drops local bucket candidates' (-not ((@($selCatExLocal.fallback_chain) -join ',') -match 'basalt/|llama-local/') -and $selCatExLocal.selected_model -eq 'vercel/deepseek/deepseek-v4.1-flash#none') "got=$($selCatExLocal.selected_model)"

# legacy mode preserved: -NoCategoryBuckets emits host-profile chains with no variant rewrite
$selCatLegacy = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-legacy.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-legacy.json') -LocalModelsFixturePath $localHealthy -Depth 2 -NoCategoryBuckets | ConvertFrom-Json)
Assert 'T576 -NoCategoryBuckets keeps legacy depth2 chain' ((@($selCatLegacy.fallback_chain) -join ',') -eq 'basalt/qwen4-local') "got=$((@($selCatLegacy.fallback_chain) -join ','))"
Assert 'T576 -NoCategoryBuckets reports buckets disabled' ($selCatLegacy.category_buckets.enabled -eq $false)

# host profile opt-out: model_categories.enabled=false
$hostProfileNoCat = Join-Path $work 'host-profile-nocat.json'
$hpNoCatObj = Get-Content -LiteralPath $hostProfileBucket -Raw | ConvertFrom-Json
$hpNoCatObj | Add-Member -NotePropertyName 'model_categories' -NotePropertyValue ([pscustomobject]@{ enabled = $false }) -Force
[System.IO.File]::WriteAllText($hostProfileNoCat, ($hpNoCatObj | ConvertTo-Json -Depth 10))
$selCatOptOut = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileNoCat -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-optout.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-optout.json') -LocalModelsFixturePath $localHealthy -Depth 2 | ConvertFrom-Json)
Assert 'T576 host profile can opt out of buckets' ((@($selCatOptOut.fallback_chain) -join ',') -eq 'basalt/qwen4-local' -and ((@($selCatOptOut.reasons) -join ' ') -match 'disabled by host profile')) "got=$((@($selCatOptOut.fallback_chain) -join ','))"

# data-driven dynamic population: custom bucket file order + host profile bucket entries
$customBuckets = Join-Path $work 'custom-buckets.json'
[System.IO.File]::WriteAllText($customBuckets, @'
{
  "schema_version": "1.0",
  "order": ["free", "cheap", "local"],
  "buckets": {
    "free": { "providers": ["opencode-go"], "entries": [ { "model": "opencode-go/beam-contributor", "default_variant": "low" }, { "model": "opencode-go/iceman-contributor-free", "default_variant": null } ] },
    "cheap": { "entries": [ { "model": "vercel/deepseek/deepseek-v4.1-flash#max" }, { "model": "opencode-go/deepseek-v4.1-flash", "default_variant": "low" } ] },
    "local": { "entries": [ { "model": "basalt/qwen4-local" } ] }
  }
}
'@)
$selCatCustom = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -CategoryBucketsPath $customBuckets -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-custom.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-custom.json') -LocalModelsFixturePath $localHealthy -Depth 2 | ConvertFrom-Json)
Assert 'T576 custom bucket file order cheap -> local is honoured' ((@($selCatCustom.fallback_chain) -join ',') -eq 'vercel/deepseek/deepseek-v4.1-flash#max,basalt/qwen4-local') "got=$((@($selCatCustom.fallback_chain) -join ','))"
Assert 'T576 custom bucket opencode-go/deepseek entry dropped by owner vercel rule' ((@($selCatCustom.reasons) -join ' ') -match 'opencode-go/deepseek-v4.1-flash#low excluded: active DeepSeek must route through provider vercel')
Assert 'T576 category_buckets reports custom order' ((@($selCatCustom.category_buckets.order) -join ',') -eq 'free,cheap,local')
# explicit inline variant in bucket data is carried through
Assert 'T576 bucket entry explicit #variant preserved' ($selCatCustom.selected_model -eq 'vercel/deepseek/deepseek-v4.1-flash#max' -and (@($selCatCustom.fallback_chain) -contains 'vercel/deepseek/deepseek-v4.1-flash#max')) "got=$($selCatCustom.selected_model)"

# inactive standalone deepseek/* fallback activates ONLY with explicit -AllowStandaloneDeepseek opt-in
$selCatOptIn = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-optin.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-optin.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -NoRotationAdvance -AllowStandaloneDeepseek | ConvertFrom-Json)
$optInChain = @($selCatOptIn.fallback_chain) -join ','
Assert 'T952/T953 opt-in keeps free->local->cheap, and appends standalone deepseek under vercel path (no glm)' ($optInChain -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none,deepseek/deepseek-flash#none') "got=$optInChain"
Assert 'T576 opt-in never lets standalone deepseek lead selection' ($selCatOptIn.selected_model -ne 'deepseek/deepseek-flash#none' -and $selCatOptIn.selected_category -ne 'deepseek')
Assert 'T576 opt-in never emits opencode-go/deepseek' (-not ($optInChain -match 'opencode-go/deepseek'))
Assert 'T576 opt-in cheap bucket metadata includes standalone fallback' (@($selCatOptIn.category_buckets.cheap) -contains 'deepseek/deepseek-flash#none' -and @($selCatOptIn.category_buckets.inactive_fallbacks) -contains 'deepseek/deepseek-flash#none')
$selCatOptInD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-optin-d2.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-optin-d2.json') -LocalModelsFixturePath $localHealthy -Depth 2 -AllowStandaloneDeepseek | ConvertFrom-Json)
Assert 'T576 opt-in depth2 tail is standalone deepseek fallback, local still selected' ($selCatOptInD2.selected_model -eq 'basalt/qwen4-local#low' -and (@($selCatOptInD2.fallback_chain)[-1] -eq 'deepseek/deepseek-flash#none') -and (@($selCatOptInD2.fallback_chain) -contains 'vercel/deepseek/deepseek-v4.1-flash#none')) "got=$((@($selCatOptInD2.fallback_chain) -join ','))"

# corrupt bucket file degrades to legacy host chains (never hard-fails dispatch on bucket data)
$badBuckets = Join-Path $work 'bad-buckets.json'
[System.IO.File]::WriteAllText($badBuckets, '{ not-json')
$selCatBad = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -CategoryBucketsPath $badBuckets -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cat-bad.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cat-bad.json') -LocalModelsFixturePath $localHealthy -Depth 2 2>&1 | Out-String | ConvertFrom-Json)
Assert 'T576 corrupt bucket file degrades to legacy chain' ((@($selCatBad.fallback_chain) -join ',') -eq 'basalt/qwen4-local') "got=$((@($selCatBad.fallback_chain) -join ','))"
Assert 'T576 corrupt bucket file noted in reasons' ((@($selCatBad.reasons) -join ' ') -match 'category buckets unreadable')

# --- T590 (#786) / T952 (#888) / T953 (#890): lead was basalt/qwen4-local, no CHEAP pin; reversible, data-driven (lead key removed 2027-01-02) ---
# Uses shipped bucket file (no lead key, no glm entry) in regCat.
# A) The shipped file already has no lead key; free-first selection (no code change).
$regNoLead = Join-Path $work 'reg-no-lead'
New-Item -ItemType Directory -Force -Path $regNoLead | Out-Null
Copy-Item -LiteralPath (Join-Path $regCat 'infinite-quota-registry.json') -Destination (Join-Path $regNoLead 'infinite-quota-registry.json')
$bucketNoLead = Get-Content -LiteralPath (Join-Path $shippedRegDir 'model-category-buckets.json') -Raw | ConvertFrom-Json
$bucketNoLead.PSObject.Properties.Remove('lead')
# T1106 (#1082): mechanics fixture keeps the pre-quarantine 3-entry free rotation.
$bucketNoLead.worker_quarantine.models = @($bucketNoLead.worker_quarantine.models | Where-Object { $_.model -ne 'opencode-go/hy4-flash' })
[System.IO.File]::WriteAllText((Join-Path $regNoLead 'model-category-buckets.json'), ($bucketNoLead | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))
$selNoLead = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regNoLead -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-nolead.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\nolead.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -NoRotationAdvance | ConvertFrom-Json)
Assert 'T952 no-lead free-first selected_model' ($selNoLead.selected_model -eq 'opencode-go/beam-contributor#low') "got=$($selNoLead.selected_model)"
Assert 'T952 no-lead selected_category is free' ($selNoLead.selected_category -eq 'free') "got=$($selNoLead.selected_category)"
Assert 'T952 no-lead chain is free->local->cheap without glm tail' ((@($selNoLead.fallback_chain) -join ',') -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selNoLead.fallback_chain) -join ','))"
Assert 'T952 no-lead has no lead/first_pick override reason' (-not ((@($selNoLead.reasons) -join ' ') -match 'lead/first_pick override'))
Assert 'T952 no-lead category_buckets.lead empty' ((@($selNoLead.category_buckets.lead).Count -eq 0)) "got=$((@($selNoLead.category_buckets.lead) -join ','))"

# B) basalt/qwen4-local excluded by -ExcludeModel falls back to free rotation (no lead in chain head).
$selLeadExcluded = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-lead-excl.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\lead-excl.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -NoRotationAdvance -ExcludeModel 'basalt/qwen4-local' | ConvertFrom-Json)
Assert 'T953 basalt/qwen4-local excluded falls back to free rotation first' ($selLeadExcluded.selected_model -eq 'opencode-go/beam-contributor#low') "got=$($selLeadExcluded.selected_model)"
Assert 'T953 basalt/qwen4-local excluded selected_category is free' ($selLeadExcluded.selected_category -eq 'free') "got=$($selLeadExcluded.selected_category)"
Assert 'T953 basalt/qwen4-local excluded reason recorded' ((@($selLeadExcluded.reasons) -join ' ') -match 'basalt/qwen4-local#low excluded by -ExcludeModel')
Assert 'T953 basalt/qwen4-local excluded chain still contains free rotation then locals then vercel cheap (no basalt/qwen4-local#low in chain head, no glm)' ((@($selLeadExcluded.fallback_chain) -join ',') -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selLeadExcluded.fallback_chain) -join ','))"

# C) basalt/qwen4-local cooling off falls back to free rotation.
$cdLead = Join-Path $work 'cooldown-lead.json'
$cdLeadJson = '{ "schema_version":"1.0","models": { "basalt/qwen4-local": { "rate_limited_at":"2026-12-25T11:50:00Z","cool_off_until":"2026-12-25T13:00:00Z","source":"test" } } }'
[System.IO.File]::WriteAllText($cdLead, $cdLeadJson)
$selLeadCooling = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $cdLead -RotationStatePath (Join-Path $work 'rot-lead-cool.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\lead-cool.json') -LocalModelsFixturePath $localHealthy -NoRotationAdvance | ConvertFrom-Json)
Assert 'T953 basalt/qwen4-local cooling falls back to free rotation first' ($selLeadCooling.selected_model -eq 'opencode-go/beam-contributor#low') "got=$($selLeadCooling.selected_model)"
Assert 'T953 basalt/qwen4-local cooling reason recorded' ((@($selLeadCooling.reasons) -join ' ') -match 'basalt/qwen4-local#low cooling off until')

# D) basalt/qwen4-local does not affect depth 2 (depth 2 unchanged).
$selLeadD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-lead-d2.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\lead-d2.json') -LocalModelsFixturePath $localHealthy -AllowLocalGpu -Depth 2 | ConvertFrom-Json)
Assert 'T953 basalt/qwen4-local does not affect depth 2 selected' ($selLeadD2.selected_model -eq 'basalt/qwen4-local#low' -and $selLeadD2.selected_category -eq 'local') "got=$($selLeadD2.selected_model)/$($selLeadD2.selected_category)"
Assert 'T953 no lead-category candidate in depth 2 chain' (@($selLeadD2.candidates | Where-Object { $_.category -eq 'lead' }).Count -eq 0)
Assert 'T952/T953 depth 2 chain unchanged (no glm)' ((@($selLeadD2.fallback_chain) -join ',') -eq 'basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selLeadD2.fallback_chain) -join ','))"

# --- T584 (#775) / T952 (#888): Command Code free rotation; GLM CHEAP pin removed ---
$regCC = Join-Path $work 'reg-commandcode'
New-Item -ItemType Directory -Force -Path $regCC | Out-Null
Copy-MechanicsBuckets -Destination (Join-Path $regCC 'model-category-buckets.json')
# Hermetic temp copy: refresh opencode-go eligible timestamps so both providers are fresh at $nowCC
$ccInf = Get-Content -LiteralPath (Join-Path $shippedRegDir 'infinite-quota-registry.json') -Raw | ConvertFrom-Json
$nowCC = '2026-12-26T03:00:00Z'
foreach ($e in @($ccInf.entries)) {
    if ($e.provider -eq 'opencode-go' -and $e.eligibility_status -eq 'eligible') {
        $e.last_verified_at = $nowCC
        $e.retrieved_at = $nowCC
    }
}
[System.IO.File]::WriteAllText((Join-Path $regCC 'infinite-quota-registry.json'), ($ccInf | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
$ccFreeIds = @('commandcode/recursive/flint-v1.1:free','commandcode/reflection/beam-contributor:free','commandcode/stealth/glyph-cluster:free','commandcode/stealth/crux-alpha:free')
$ccCheap = @($bucketShipped.buckets.cheap.entries | Where-Object { $_.provider -eq 'commandcode' })
$ccFreeBucket = @($bucketShipped.buckets.free.entries | Where-Object { $_.provider -eq 'commandcode' })
Assert 'T584 hard_environment_facts includes Command Code free models' ((@($bucketShipped.hard_environment_facts) -join ' ') -match 'FREE = opencode-go free models AND Command Code free models')
Assert 'T584 bucket free commandcode entries count 4, $0 cost, no thinking variants' ($ccFreeBucket.Count -eq 4 -and @($ccFreeBucket | Where-Object { $_.cost_input_per_1m -ne 0 -or $_.cost_output_per_1m -ne 0 -or @($_.variants).Count -ne 0 -or $null -ne $_.default_variant -or $_.source_url -ne 'https://api.commandcode.ai/provider/v1/models' }).Count -eq 0)
Assert 'T584 crux-alpha free entry notes 2026-01-05 expiry' (@($ccFreeBucket | Where-Object { $_.model -eq 'commandcode/stealth/crux-alpha:free' -and $_.note -match '2026-01-05' }).Count -eq 1)
Assert 'T584 registry has 4 eligible+fresh commandcode free entries' (@($ccInf.entries | Where-Object { $_.provider -eq 'commandcode' -and $_.eligibility_status -eq 'eligible' -and $_.cost_input_per_1m -eq 0 -and $_.cost_output_per_1m -eq 0 -and $_.evidence -eq 'free tier (:free id) - $0 per request' -and $_.source_urls[0] -eq 'https://api.commandcode.ai/provider/v1/models' }).Count -eq 4)
Assert 'T584 crux-alpha registry caveat records expiry date' (@($ccInf.entries | Where-Object { $_.model_id -eq 'stealth/crux-alpha:free' -and $_.provider -eq 'commandcode' -and (@($_.caveats) -join ' ') -match '2026-01-05' }).Count -eq 1)
Assert 'T952 CHEAP has zero commandcode entries (pin removed)' ($ccCheap.Count -eq 0 -and -not ($bucketFileText -match 'glm') -and @($cheapShipped | Where-Object { $_ -match 'glm' }).Count -eq 0) "got=$($cheapShipped -join ',')"

$rotCC = Join-Path $work 'rot-commandcode.json'
$selCC = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCC -Now $nowCC -CooldownStatePath $noCooldown -RotationStatePath $rotCC -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cc1.json') -LocalModelsFixturePath $localHealthy | ConvertFrom-Json)
$ccFreeOut = @($selCC.category_buckets.free)
Assert 'T584/T968/T1117 rotation pool has 5 free models (2 opencode-go + 3 commandcode usable; crux-alpha worker-quarantined; opencode umbrella denied)' ($selCC.rotation_count -eq 5 -and $ccFreeOut.Count -eq 5) "count=$($selCC.rotation_count)"
$ccFreeBases = @($ccFreeOut | ForEach-Object { $_ -replace '#.*$' })
$ccFreeIdsUsable = @('commandcode/recursive/flint-v1.1:free','commandcode/reflection/beam-contributor:free','commandcode/stealth/glyph-cluster:free')
Assert 'T584/T968 the 3 non-quarantined commandcode free models appear in FREE rotation' (@($ccFreeBases | Where-Object { $ccFreeIdsUsable -contains $_ }).Count -eq 3) "got=$($ccFreeOut -join ',')"
Assert 'T968 crux-alpha:free is absent from worker-role rotation/fallback chain (#927)' (@($ccFreeBases | Where-Object { $_ -eq 'commandcode/stealth/crux-alpha:free' }).Count -eq 0 -and @($selCC.fallback_chain | Where-Object { $_ -match 'crux-alpha' }).Count -eq 0 -and @($selCC.candidates | Where-Object { $_.base_model -match 'crux-alpha' -or $_.model -match 'crux-alpha' }).Count -eq 0) "got=$($ccFreeOut -join ',');chain=$(@($selCC.fallback_chain) -join ',')"
Assert 'T968 crux-alpha quarantine reason recorded' ((@($selCC.reasons) -join "`n") -match 'commandcode/stealth/crux-alpha:free omitted from rotation: worker-quarantined') "reasons=$((@($selCC.reasons) | Where-Object { $_ -match 'crux' }) -join ' | ')"
Assert 'T584 opencode-go free rotation order unchanged at head' ((@($ccFreeBases | Where-Object { $_ -like 'opencode-go/*' }) -join ',') -eq 'opencode-go/iceman-contributor-free,opencode-go/beam-contributor') "got=$($ccFreeOut -join ',')"
Assert 'T584/T953 first selected model is free rotation first (iceman at cursor 0)' ($selCC.selected_model -eq 'opencode-go/iceman-contributor-free' -and @($selCC.fallback_chain)[1] -eq 'opencode-go/beam-contributor#low' -and $selCC.rotation_index -eq 0) "got=$($selCC.selected_model);rot=$($selCC.rotation_index);first_free=$(@($selCC.fallback_chain)[1])"
Assert 'T584 commandcode free models emitted as-is (no #variant suffix)' (@($selCC.fallback_chain | Where-Object { $_ -like 'commandcode/*:free*' -and $_ -match '#' }).Count -eq 0)
Assert 'T584/T968 non-quarantined commandcode free models not dropped by pin validation or health gating' (@($selCC.reasons | Where-Object { $_ -match 'commandcode/.*(omitted|excluded|validation)' -and $_ -notmatch 'worker-quarantined' }).Count -eq 0)
Assert 'T584/T968 commandcode free candidates labeled free (3 usable; crux quarantined)' (@($selCC.candidates | Where-Object { $_.base_model -like 'commandcode/*:free' -and $_.category -eq 'free' }).Count -eq 3)
Assert 'T952 no glm model in depth1 chain, candidates or CHEAP summary' (-not ((@($selCC.fallback_chain) -join ',') -match 'glm') -and -not ((@($selCC.category_buckets.cheap) -join ',') -match 'glm|commandcode/') -and @($selCC.candidates | Where-Object { $_.model -match 'glm' }).Count -eq 0)
Assert 'T952 no commandcode paid model in CHEAP chain' (@(@($selCC.fallback_chain) | Where-Object { $_ -like 'commandcode/*' -and $_ -notlike 'commandcode/*:free' }).Count -eq 0)
$selCC2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCC -Now $nowCC -CooldownStatePath $noCooldown -RotationStatePath $rotCC -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cc2.json') -LocalModelsFixturePath $localHealthy | ConvertFrom-Json)
Assert 'T584/T953 rotation advances (free rotation moves to beam; next free is commandcode)' ($selCC2.selected_model -eq 'opencode-go/beam-contributor#low' -and @($selCC2.fallback_chain)[1] -eq 'commandcode/recursive/flint-v1.1:free' -and $selCC2.rotation_index -eq 1) "got=$($selCC2.selected_model);rot=$($selCC2.rotation_index);first_free=$(@($selCC2.fallback_chain)[1])"
$rotCC3 = Join-Path $work 'rot-commandcode-3.json'
[System.IO.File]::WriteAllText($rotCC3, '{"cursor":2}')
$selCC3 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCC -Now $nowCC -CooldownStatePath $noCooldown -RotationStatePath $rotCC3 -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cc3.json') -LocalModelsFixturePath $localHealthy | ConvertFrom-Json)
Assert 'T584/T953 rotation cursor reaches commandcode free model (free slot is commandcode)' ($selCC3.selected_model -eq 'commandcode/recursive/flint-v1.1:free' -and @($selCC3.fallback_chain)[1] -eq 'commandcode/reflection/beam-contributor:free' -and $selCC3.rotation_index -eq 2 -and $selCC3.tier -eq 'free-rotation') "got=$($selCC3.selected_model);first_free=$(@($selCC3.fallback_chain)[1]);tier=$($selCC3.tier)"
$selCCD2 = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCC -Now $nowCC -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-cc-d2.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\cc-d2.json') -LocalModelsFixturePath $localHealthy -Depth 2 | ConvertFrom-Json)
Assert 'T952 depth2 excludes commandcode entirely (free rotation excluded, no pin)' (@(@($selCCD2.fallback_chain) | Where-Object { $_ -like 'commandcode/*' }).Count -eq 0 -and @(@($selCCD2.fallback_chain) | Where-Object { $_ -match 'glm' }).Count -eq 0)

# --- T915 (#832): reasoning-effort policy - low/none defaults for all models ---
# Owner directive 2026-12-26: all models should be low or none reasoning where
# possible; high/xhigh only when the owner explicitly directs. Covers registry
# defaults (paid/cheap/free/local), selector coercion of stale high defaults,
# bucket-mode escalation suffixing, and the local basalt effort-variant snippet.
Assert 'T915 thinking_policy records owner directive 2026-12-26 low/none default' (($bucketShipped.thinking_policy.owner_directive -match '2026-12-26') -and ($bucketShipped.thinking_policy.owner_directive -match 'low or none') -and ($bucketShipped.thinking_policy.local -match 'LOW or NONE'))
Assert 'T915 policy text records all model classes low/none default' ($bucketShipped.policy -match 'T915') -and ($bucketShipped.policy -match 'ALL model classes') -and ($bucketShipped.policy -match 'owner explicitly directs')
$allBucketEntries = @($bucketShipped.buckets.free.entries) + @($bucketShipped.buckets.cheap.entries) + @($bucketShipped.buckets.cheap.fallback_entries) + @($bucketShipped.buckets.local.entries)
Assert 'T915 no shipped bucket entry defaults to high/xhigh/max/medium' (@($allBucketEntries | Where-Object { $_.default_variant -and (@('high', 'xhigh', 'max', 'medium') -contains ([string]$_.default_variant).ToLowerInvariant()) }).Count -eq 0)
Assert 'T915 every shipped entry with none/low variants defaults to low or none' (@($allBucketEntries | Where-Object {
    $names = @(@($_.variants) | ForEach-Object { ([string]$_).ToLowerInvariant() })
    ($names -contains 'none' -or $names -contains 'low') -and (@('none', 'low') -notcontains ([string]$_.default_variant).ToLowerInvariant())
}).Count -eq 0)
$localBucketEntries = @($bucketShipped.buckets.local.entries)
Assert 'T915 all LOCAL bucket entries default to low' ($localBucketEntries.Count -ge 3 -and @($localBucketEntries | Where-Object { $_.default_variant -ne 'low' }).Count -eq 0)
$effortSnipPath = Join-Path $repoRoot 'config\local\basalt-effort-variants.json'
$effortSnip = Get-Content -LiteralPath $effortSnipPath -Raw | ConvertFrom-Json
$effortVariants = @($effortSnip.provider.basalt.models.'qwen4-local'.variants.PSObject.Properties.Name)
Assert 'T915 basalt effort variants expose none/low (no high default)' ((@('none', 'low') | Where-Object { $effortVariants -notcontains $_ }).Count -eq 0)
Assert 'T915 basalt effort snippet defaults orchestrator to low variant' ($effortSnip.agents.orchestrator.variant -eq 'low')

# selector coercion: stale high/xhigh/medium bucket defaults are rewritten to
# none/low where exposed, dropped when no none/low variant exists; explicit
# inline '#variant' overrides are preserved (existing #max case covers that).
$staleBuckets = Join-Path $work 'stale-high-buckets.json'
[System.IO.File]::WriteAllText($staleBuckets, @'
{
  "schema_version": "1.0",
  "order": ["cheap", "local"],
  "buckets": {
    "free": { "providers": ["opencode-go"], "entries": [] },
    "cheap": { "entries": [
      { "model": "vercel/deepseek/deepseek-v4.1-flash", "variants": ["low", "medium", "high"], "default_variant": "high" },
      { "model": "vercel/deepseek/deepseek-v4-flash", "variants": ["none", "high"], "default_variant": "xhigh" },
      { "model": "vercel/qwen3.8-max", "variants": ["high"], "default_variant": "high" },
      { "model": "vercel/deepseek/medium-coerce", "variants": ["none", "high"], "default_variant": "medium" }
    ] },
    "local": { "entries": [ { "model": "basalt/qwen4-local", "variants": ["low", "medium", "high"], "default_variant": "high" } ] }
  }
}
'@)
$selT915Coerce = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBucket -RegistryDir $regCat -CategoryBucketsPath $staleBuckets -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-t915-coerce.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\t915-coerce.json') -LocalModelsFixturePath $localHealthy -Depth 2 2>&1 | Out-String | ConvertFrom-Json)
Assert 'T915 stale high bucket default coerced to #low' ($selT915Coerce.selected_model -eq 'vercel/deepseek/deepseek-v4.1-flash#low') "got=$($selT915Coerce.selected_model)"
$t915Chain = @($selT915Coerce.fallback_chain) -join ','
Assert 'T915 selector chain has only low/none or variant-less defaults' ($t915Chain -eq 'vercel/deepseek/deepseek-v4.1-flash#low,vercel/deepseek/deepseek-v4-flash#none,vercel/qwen3.8-max,vercel/deepseek/medium-coerce#none,basalt/qwen4-local#low') "got=$t915Chain"
$t915Reasons = @($selT915Coerce.reasons) -join ' '
Assert 'T915 high default coerced to low with reason' ($t915Reasons -match "thinking default coerced: vercel/deepseek/deepseek-v4.1-flash 'high' -> '#low'")
Assert 'T915 xhigh default coerced to none with reason' ($t915Reasons -match "thinking default coerced: vercel/deepseek/deepseek-v4-flash 'xhigh' -> '#none'")
Assert 'T915 medium default coerced to none with reason' ($t915Reasons -match "thinking default coerced: vercel/deepseek/medium-coerce 'medium' -> '#none'")
Assert 'T915 high-only default dropped with reason' ($t915Reasons -match "thinking default dropped: vercel/qwen3.8-max 'high'")
Assert 'T915 local high default coerced to low with reason' ($t915Reasons -match "thinking default coerced: basalt/qwen4-local 'high' -> '#low'")
Assert 'T915 no coerced candidate variant is high/xhigh/medium/max' (@(@($selT915Coerce.candidates) | Where-Object { $_.variant -and (@('high', 'xhigh', 'medium', 'max') -contains ([string]$_.variant).ToLowerInvariant()) }).Count -eq 0)

# bucket-mode escalation: bare host-profile escalation slots pick up the
# low/none defaults from bucket data (legacy -NoCategoryBuckets unchanged).
$escBareProfile = Join-Path $work 'host-profile-buckets-esc-bare.json'
$escBareObj = Get-Content -LiteralPath $hostProfileBucket -Raw | ConvertFrom-Json
$escBareObj.chains.escalation = @('basalt/qwen4-local', 'opencode-go/beam-contributor')
[System.IO.File]::WriteAllText($escBareProfile, ($escBareObj | ConvertTo-Json -Depth 12))
$selT915Esc = (& $selectScript -PaidSpendLedgerPath $paidLedger -Escalation -HostProfilePath $escBareProfile -RegistryDir $regCat -Now $nowCat -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-t915-esc.json') -ProviderHealthFixturePath $fxGoodBoth -ProviderHealthStatePath (Join-Path $work 'state\t915-esc.json') -LocalModelsFixturePath $localHealthy 2>&1 | Out-String | ConvertFrom-Json)
Assert 'T915 bucket-mode escalation bare slots get #low defaults' ((@($selT915Esc.fallback_chain) -join ',') -eq 'basalt/qwen4-local#low,opencode-go/beam-contributor#low') "got=$((@($selT915Esc.fallback_chain) -join ','))"
Assert 'T915 bucket-mode escalation selected model carries #low' ($selT915Esc.selected_model -eq 'basalt/qwen4-local#low') "got=$($selT915Esc.selected_model)"

# --- T1106 (#1082): hy4-flash dispatch-rotation drift guard -------------------
# Owner directive 2026-12-30 removed opencode-go/hy4-flash from subagent
# dispatch rotation (repeated 429s, D-252). This guard fails if hy4-flash
# reappears in any rotation/fallback path: quarantine entry removed, shipped
# selector candidates/chain/rotation, or verifier/explorer role pools.
Write-Host ''
Write-Host 'T1106 (#1082): hy4-flash dispatch-rotation drift guard'
$qModels = @($bucketShipped.worker_quarantine.models)
$hy4Q = @($qModels | Where-Object { $_.model -eq 'opencode-go/hy4-flash' }) | Select-Object -First 1
Assert 'T1106 worker_quarantine contains opencode-go/hy4-flash' ($null -ne $hy4Q) "quarantine=$((@($qModels | ForEach-Object { $_.model })) -join ',')"
Assert 'T1106 hy4-flash quarantine reason cites owner directive 2026-12-30 + 429 rate limits' ($null -ne $hy4Q -and ([string]$hy4Q.reason -match '2026-12-30') -and ([string]$hy4Q.reason -match '429') -and ([string]$hy4Q.reason -match 'T1084'))
# T1117/#1100 drift-guard alignment: the free opencode/hy4-flash-free entry
# and emptied deny list from T1087 were reverted, while the paid
# opencode-go/hy4-flash stays quarantined and is never re-admitted to rotation.
Assert 'T1106/T1117 shipped FREE bucket carries no opencode/* and never opencode-go/hy4-flash' ((-not ($freeShipped -contains 'opencode/hy4-flash-free')) -and (@($freeShipped | Where-Object { $_ -like 'opencode/*' }).Count -eq 0) -and -not ($freeShipped -contains 'opencode-go/hy4-flash')) "free=$($freeShipped -join ',')"
Assert 'T1106/T1113 opencode-go/hy4-flash is absent from FREE and CHEAP shipped buckets' (-not ($freeShipped -contains 'opencode-go/hy4-flash') -and -not ($cheapShipped -contains 'opencode-go/hy4-flash')) "free=$($freeShipped -join ',');cheap=$($cheapShipped -join ',')"
Assert 'T1117 shipped registry keeps no opencode/hy4-flash-free and opencode-go/hy4-flash not eligible' ((-not ($shippedEligible -contains 'opencode/hy4-flash-free')) -and -not ($shippedEligible -contains 'opencode-go/hy4-flash')) "got=$($shippedEligible -join ',')"
Assert 'T1106 selector candidates/chain exclude opencode-go/hy4-flash in shipped rotation' (-not ((@($selT510.fallback_chain) -join ',') -match 'opencode-go/hy4-flash') -and @($selT510.candidates | Where-Object { ([string]$_.model) -eq 'opencode-go/hy4-flash' -or ([string]$_.base_model) -eq 'opencode-go/hy4-flash' -or ([string]$_.model) -like 'opencode-go/hy4-flash#*' -or ([string]$_.base_model) -like 'opencode-go/hy4-flash#*' }).Count -eq 0 -and $selT510.rotation_count -eq 5) "chain=$((@($selT510.fallback_chain) -join ','));count=$($selT510.rotation_count)"
# T1106/T1117 mutation guard: feed eligible opencode-go/hy4-flash AND
# opencode/hy4-flash-free entries into a temp registry next to the shipped
# bucket file. Quarantine must strip opencode-go/hy4-flash and the denied
# umbrellla opencode provider must strip opencode/hy4-flash-free from
# rotation/candidates/chain with recorded reasons, even if a caller passes a
# fresh eligibility entry.
$regQ = Join-Path $work 'reg-t1106-q'
New-Item -ItemType Directory -Force -Path $regQ | Out-Null
Copy-Item -LiteralPath (Join-Path $shippedRegDir 'model-category-buckets.json') -Destination (Join-Path $regQ 'model-category-buckets.json')
$qRegJson = @'
{
  "schema_version": "1.0",
  "retrieved_at": "2026-12-30T06:00:00Z",
  "max_age_days": 7,
  "entries": [
    { "model_id": "beam-contributor", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T06:00:00Z", "retrieved_at": "2026-12-30T06:00:00Z" },
    { "model_id": "iceman-contributor-free", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T06:00:00Z", "retrieved_at": "2026-12-30T06:00:00Z" },
    { "model_id": "hy4-flash", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T06:00:00Z", "retrieved_at": "2026-12-30T06:00:00Z" },
    { "model_id": "hy4-flash-free", "provider": "opencode", "eligibility_status": "eligible", "last_verified_at": "2026-12-30T06:00:00Z", "retrieved_at": "2026-12-30T06:00:00Z" }
  ]
}
'@
[System.IO.File]::WriteAllText((Join-Path $regQ 'infinite-quota-registry.json'), $qRegJson)
$nowT1106 = '2026-12-30T12:00:00Z'
# Bucket mode so provider_policy.denied_providers is loaded (shipped buckets copy).
$selT1106Q = (& $selectScript -PaidSpendLedgerPath $paidLedger -HostProfilePath $hostProfileBackup -RegistryDir $regQ -Now $nowT1106 -CooldownStatePath $noCooldown -RotationStatePath (Join-Path $work 'rot-t1106-q.json') -SkipLocalProbe -LocalModelsFixturePath $localHealthy -NoRotationAdvance | ConvertFrom-Json)
Assert 'T1106/T1117 quarantine + denied provider strip opencode-go/hy4-flash and opencode/hy4-flash-free from candidates/chain/rotation' (-not ((@($selT1106Q.fallback_chain) -join ',') -match 'opencode-go/hy4-flash|opencode/hy4-flash-free') -and @($selT1106Q.candidates | Where-Object { ([string]$_.model) -match '^(opencode-go/hy4-flash|opencode/hy4-flash-free)' -or ([string]$_.base_model) -match '^(opencode-go/hy4-flash|opencode/hy4-flash-free)' }).Count -eq 0 -and $selT1106Q.rotation_count -eq 2 -and @($selT1106Q.category_buckets.free | Where-Object { $_ -match '^opencode/' }).Count -eq 0) "chain=$((@($selT1106Q.fallback_chain) -join ','));count=$($selT1106Q.rotation_count);free=$((@($selT1106Q.category_buckets.free)) -join ',')"
Assert 'T1106 selector quarantine reason recorded for opencode-go/hy4-flash' ((@($selT1106Q.reasons) -join "`n") -match 'opencode-go/hy4-flash omitted from rotation: worker-quarantined') "reasons=$((@($selT1106Q.reasons) -join ' | '))"
Assert 'T1117 selector denied-provider reason recorded for opencode/hy4-flash-free' ((@($selT1106Q.reasons) -join "`n") -match "opencode/hy4-flash-free omitted from rotation: provider 'opencode' is denied by provider_policy\.denied_providers") "reasons=$((@($selT1106Q.reasons) -join ' | '))"
Assert 'T1106/T1117 free opencode/hy4-flash-free absent from rotation and candidates' (-not ((@($selT1106Q.fallback_chain) -join ',') -match 'opencode/hy4-flash-free') -and @($selT1106Q.candidates | Where-Object { ([string]$_.model) -match '^opencode/' -or ([string]$_.base_model) -match '^opencode/' }).Count -eq 0) "chain=$((@($selT1106Q.fallback_chain) -join ','))"
$rolePoolDoc = Get-Content -LiteralPath (Join-Path $repoRoot 'docs\registries\role-model-pool.json') -Raw | ConvertFrom-Json
foreach ($role in @('verifier', 'explorer')) {
    $roleLists = @($rolePoolDoc.roles.$role.free_rotation) + @($rolePoolDoc.roles.$role.local_fallback) + @($rolePoolDoc.roles.$role.forbidden)
    Assert "T1106 role pool $role has no hy4-flash in any rotation/fallback/forbidden list" (@($roleLists | Where-Object { ([string]$_) -match 'hy4-flash' }).Count -eq 0) "got=$($roleLists -join ',')"
}

# --- T1110 (#1086): policy/config drift guard (D-233/D-234/D-237/D-242/D-247) ---
# Shares the T1106 mechanism: shipped-tree assertions plus hermetic mutation
# fixtures in temp registries proving each regression class is caught. The
# T1106 block above owns hy4-flash quarantine/deprecation assertions; this
# block never duplicates them.
Write-Host ''
Write-Host 'T1110 (#1086): policy/config drift guard (D-233/D-234/D-237/D-242/D-247)'

function Get-ModelLimitPolicyViolations {
    # D-233 (basalt qwen4 15:1 input:output on 262144 context) and D-237 (no
    # explicit context caps on cloud remote models). Returns violation strings.
    param($ProfileDoc)
    $violations = @()
    if ($null -eq $ProfileDoc -or -not $ProfileDoc.PSObject.Properties['providers']) { return @($violations) }
    $localProviders = @('basalt', 'llama-local')
    foreach ($provProp in @($ProfileDoc.providers.PSObject.Properties)) {
        $provName = $provProp.Name
        $prov = $provProp.Value
        if ($null -eq $prov -or -not $prov.PSObject.Properties['models']) { continue }
        foreach ($modelProp in @($prov.models.PSObject.Properties)) {
            $modelName = $modelProp.Name
            $model = $modelProp.Value
            $hasLimit = ($null -ne $model) -and $model.PSObject.Properties['limit'] -and ($null -ne $model.limit)
            if ($localProviders -notcontains $provName) {
                if ($hasLimit) { $violations += "D-237 cloud provider '$provName' model '$modelName' declares explicit limit" }
                continue
            }
            if ($provName -eq 'basalt' -and $modelName -like 'qwen4-*') {
                if (-not $hasLimit) { $violations += "D-233 basalt/$modelName limit block missing"; continue }
                $ctx = [int]$model.limit.context; $inp = [int]$model.limit.input; $out = [int]$model.limit.output
                if (($ctx -ne 262144) -or ($inp -ne 245760) -or ($out -ne 16384)) {
                    $violations += "D-233 basalt/$modelName limit must be context=262144 input=245760 output=16384 (15:1), got context=$ctx input=$inp output=$out"
                }
                if (($inp + $out) -ne $ctx) { $violations += "D-233 basalt/$modelName input+output ($($inp + $out)) must equal context ($ctx)" }
            }
        }
    }
    return @($violations)
}

$legacyProfilePath = Join-Path $repoRoot 'config\profiles\legacy-basalt.json'
$legacyProfileDoc = Get-Content -LiteralPath $legacyProfilePath -Raw | ConvertFrom-Json
$legacyLimitViolations = @(Get-ModelLimitPolicyViolations -ProfileDoc $legacyProfileDoc)
Assert 'T1110 D-233/D-237 shipped legacy-basalt profile satisfies model limit policy' ($legacyLimitViolations.Count -eq 0) "violations=$($legacyLimitViolations -join ' | ')"
$q4Limit = $legacyProfileDoc.providers.basalt.models.'qwen4-local'.limit
Assert 'T1110 D-233 basalt/qwen4-local limit is 262144/245760/16384 (15:1 input:output)' (($null -ne $q4Limit) -and (@([int]$q4Limit.context, [int]$q4Limit.input, [int]$q4Limit.output) -join '/') -eq '262144/245760/16384' -and ([int]$q4Limit.input) -eq ([int]$q4Limit.output * 15)) "got=$($q4Limit.context)/$($q4Limit.input)/$($q4Limit.output)"
$cloudCappedModels = @()
foreach ($provProp in @($legacyProfileDoc.providers.PSObject.Properties)) {
    if (@('basalt', 'llama-local') -contains $provProp.Name) { continue }
    $prov = $provProp.Value
    if ($null -eq $prov -or -not $prov.PSObject.Properties['models']) { continue }
    foreach ($modelProp in @($prov.models.PSObject.Properties)) {
        $m = $modelProp.Value
        if ($null -ne $m -and $m.PSObject.Properties['limit'] -and ($null -ne $m.limit)) { $cloudCappedModels += "$($provProp.Name)/$($modelProp.Name)" }
    }
}
Assert 'T1110 D-237 shipped legacy-basalt profile declares no cloud-provider context caps' ($cloudCappedModels.Count -eq 0) "capped=$($cloudCappedModels -join ',')"
foreach ($tplPath in @((Join-Path $repoRoot 'config\opencode.json.template'), (Join-Path $repoRoot 'modules\factory-config\template\opencode.json.template'))) {
    $tplLabel = $tplPath.Substring($repoRoot.Length + 1)
    $tplViolations = @()
    $tplExists = Test-Path -LiteralPath $tplPath -PathType Leaf
    if ($tplExists) {
        $tplText = [System.IO.File]::ReadAllText($tplPath)
        $tplViolations += @(Get-ModelLimitPolicyViolations -ProfileDoc ($tplText | ConvertFrom-Json))
        if ($tplText -match '(?m)"limit"\s*:\s*\{[^}]*"context"\s*:\s*(524288|491520|32768)\b') { $tplViolations += "D-237 shipped template contains a cloud context cap literal" }
    }
    Assert "T1110 D-237 shipped template $tplLabel declares no cloud model context caps" ($tplExists -and $tplViolations.Count -eq 0) "violations=$($tplViolations -join ' | ')"
}
# Mutation fixtures: the D-233/D-237 detector must fail on each regression class.
$mutOldInput = Get-Content -LiteralPath $legacyProfilePath -Raw | ConvertFrom-Json
$mutOldInput.providers.basalt.models.'qwen4-local'.limit.input = 262144
$mutOldInputViolations = @(Get-ModelLimitPolicyViolations -ProfileDoc $mutOldInput)
Assert 'T1110 D-233 mutation: old 262144 input cap is detected' (@($mutOldInputViolations | Where-Object { $_ -match 'D-233' -and $_ -match 'input=262144' }).Count -ge 1) "violations=$($mutOldInputViolations -join ' | ')"
$mutOldOutput = Get-Content -LiteralPath $legacyProfilePath -Raw | ConvertFrom-Json
$mutOldOutput.providers.basalt.models.'qwen4-local'.limit.output = 65536
$mutOldOutputViolations = @(Get-ModelLimitPolicyViolations -ProfileDoc $mutOldOutput)
Assert 'T1110 D-233 mutation: old 65536 output cap is detected' (@($mutOldOutputViolations | Where-Object { $_ -match 'D-233' -and $_ -match 'output=65536' }).Count -ge 1) "violations=$($mutOldOutputViolations -join ' | ')"
$mutCloudCap = Get-Content -LiteralPath $legacyProfilePath -Raw | ConvertFrom-Json
$mutCloudCap.providers.deepseek | Add-Member -NotePropertyName models -NotePropertyValue ([pscustomobject]@{ 'deepseek-v4.1-flash' = [pscustomobject]@{ limit = [pscustomobject]@{ context = 524288; input = 491520; output = 32768 } } }) -Force
$mutCloudViolations = @(Get-ModelLimitPolicyViolations -ProfileDoc $mutCloudCap)
Assert 'T1110 D-237 mutation: cloud provider explicit context cap is detected' (@($mutCloudViolations | Where-Object { $_ -match 'D-237' -and $_ -match "cloud provider 'deepseek' model 'deepseek-v4\.1-flash'" }).Count -ge 1) "violations=$($mutCloudViolations -join ' | ')"

# D-247: obsolete basalt/qwen4-workers is quarantined and never dispatchable.
$q4wQuarantine = @($bucketShipped.worker_quarantine.models | Where-Object { $_.model -eq 'basalt/qwen4-workers' }) | Select-Object -First 1
Assert 'T1110 D-247 worker_quarantine lists obsolete basalt/qwen4-workers' ($null -ne $q4wQuarantine) "quarantine=$((@($bucketShipped.worker_quarantine.models | ForEach-Object { $_.model })) -join ',')"
Assert 'T1110 D-247 qwen4-workers quarantine reason cites D-247 + OBSOLETE + owner 2026-12-30' (($null -ne $q4wQuarantine) -and ([string]$q4wQuarantine.reason -match 'D-247') -and ([string]$q4wQuarantine.reason -match 'OBSOLETE') -and ([string]$q4wQuarantine.reason -match '2026-12-30'))
$allShippedBucketModels = @(@($bucketShipped.buckets.free.entries) + @($bucketShipped.buckets.cheap.entries) + @($bucketShipped.buckets.cheap.fallback_entries) + @($bucketShipped.buckets.local.entries) | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.model } })
Assert 'T1110 D-247 obsolete basalt/qwen4-workers absent from every shipped bucket' (@($allShippedBucketModels | Where-Object { $_ -eq 'basalt/qwen4-workers' }).Count -eq 0) "buckets=$($allShippedBucketModels -join ',')"
foreach ($role in @('verifier', 'explorer')) {
    $roleLists2 = @($rolePoolDoc.roles.$role.free_rotation) + @($rolePoolDoc.roles.$role.local_fallback) + @($rolePoolDoc.roles.$role.forbidden)
    Assert "T1110 D-247 role pool $role never lists obsolete basalt/qwen4-workers" (@($roleLists2 | Where-Object { ([string]$_) -match 'qwen4-workers' }).Count -eq 0) "got=$($roleLists2 -join ',')"
}
Assert 'T1110 D-247 verifier/explorer local_fallback targets resident basalt/qwen4-local#low' ((@($rolePoolDoc.roles.verifier.local_fallback) -contains 'basalt/qwen4-local#low') -and (@($rolePoolDoc.roles.explorer.local_fallback) -contains 'basalt/qwen4-local#low'))
$nonZdrFlagged = @($shippedInf.entries | Where-Object { $_.PSObject.Properties['zdr'] -and ($_.zdr -eq $true) -and (([string]$_.provider -eq 'commandcode') -or (@('opencode-go/iceman-contributor-free', 'opencode-go/beam-contributor') -contains "$($_.provider)/$($_.model_id)")) })
Assert 'T1110 D-247 amendment: non-ZDR providers (iceman/beam/commandcode :free) are never flagged zdr in shipped eligibility registry' ($nonZdrFlagged.Count -eq 0) "flagged=$((@($nonZdrFlagged | ForEach-Object { "$($_.provider)/$($_.model_id)" })) -join ',')"

# D-234: llama-local GPU-spawning entries are opt-in only and stay out of the
# default chain; no auto-start watchdog/scheduled task is shipped.
$llamaBucketEntries = @($bucketShipped.buckets.local.entries | Where-Object { [string]$_.model -like 'llama-local/*' })
Assert 'T1110 D-234 shipped LOCAL llama-local entries are gpu_local opt-in' ($llamaBucketEntries.Count -ge 2 -and @($llamaBucketEntries | Where-Object { $_.gpu_local -ne $true }).Count -eq 0) "entries=$((@($llamaBucketEntries | ForEach-Object { "$($_.model):gpu_local=$($_.gpu_local)" })) -join ',')"
Assert 'T1110 D-234 shipped FREE/CHEAP buckets carry no llama-local' (@((@($freeShipped) + @($cheapShipped)) | Where-Object { $_ -like 'llama-local/*' }).Count -eq 0)
$llamaSwapScripts = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'config\local\llama-swap') -File -Filter *.ps1 -ErrorAction SilentlyContinue)
$llamaAutoStartHits = @()
if ($llamaSwapScripts.Count -gt 0) { $llamaAutoStartHits = @(Select-String -Path @($llamaSwapScripts | ForEach-Object { $_.FullName }) -Pattern 'Register-ScheduledTask|New-ScheduledTask|schtasks' -ErrorAction SilentlyContinue) }
Assert 'T1110 D-234 no llama-swap auto-start watchdog/scheduled task shipped in config/local/llama-swap' ($llamaSwapScripts.Count -ge 1 -and $llamaAutoStartHits.Count -eq 0) "scripts=$($llamaSwapScripts.Count);hits=$($llamaAutoStartHits.Count)"

# Registry/doc agreement: shipped docs describe the shipped registry content.
$bucketReadmeText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'docs\registries\worker-models\README.md'))
Assert 'T1110 registry/doc agreement: worker-models README reflects shipped buckets (no stale lead claim)' ((-not $bucketReadmeText.Contains('temporary depth-1 lead `basalt/qwen4-local#low`')) -and $bucketReadmeText.Contains('no lead override'))
Assert 'T1110 registry/doc agreement: worker-models README never lists obsolete qwen4-workers' (-not $bucketReadmeText.Contains('qwen4-workers'))
$allocDocText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'docs\workflow\worker-model-allocation.md'))
Assert 'T1110 registry/doc agreement: allocation doc role pool omits removed hy4-flash rotation entry' (-not $allocDocText.Contains('opencode-go/hy4-flash#none'))
Assert 'T1110 registry/doc agreement: allocation doc describes qwen4-local LOCAL backup + llama-local GPU opt-in' (($allocDocText -match 'LOCAL backup') -and ($allocDocText -match '-AllowLocalGpu'))

# Hermetic selector runs against the SHIPPED registry copies + mutation fixtures.
function New-ShippedRegistryCopy {
    param([string]$Dir)
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    Copy-Item -LiteralPath (Join-Path $shippedRegDir 'model-category-buckets.json') -Destination (Join-Path $Dir 'model-category-buckets.json')
    [System.IO.File]::WriteAllText((Join-Path $Dir 'infinite-quota-registry.json'), $catRegJson)
}
function Invoke-T1110Selector {
    param([string]$RegistryDir, [string]$Tag, [hashtable]$Overrides = @{})
    $argsT = @{
        HostProfilePath = $hostProfileBucket
        RegistryDir = $RegistryDir
        Now = $nowCat
        CooldownStatePath = $noCooldown
        ProviderHealthFixturePath = $fxGoodBoth
        ProviderHealthStatePath = (Join-Path $work "state\t1110-$Tag.json")
        LocalModelsFixturePath = $localHealthy
        PaidRoutingDbPath = (Join-Path $work 'no-paid-db.sqlite')
        PaidSpendLedgerPath = (Join-Path $work "ledger-t1110-$Tag.json")
        RotationStatePath = (Join-Path $work "rot-t1110-$Tag.json")
        NoRotationAdvance = $true
    }
    foreach ($k in @($Overrides.Keys)) { $argsT[$k] = $Overrides[$k] }
    return (& $selectScript @argsT | ConvertFrom-Json)
}
$regT1110 = Join-Path $work 'reg-t1110-clean'
New-ShippedRegistryCopy -Dir $regT1110
$selT1110D1 = Invoke-T1110Selector -RegistryDir $regT1110 -Tag 'd1'
Assert 'T1110 shipped registry depth1 selects free rotation first (no lead)' ($selT1110D1.selected_model -eq 'opencode-go/beam-contributor#low' -and (@($selT1110D1.category_buckets.lead).Count -eq 0)) "got=$($selT1110D1.selected_model)"
Assert 'T1110 shipped registry depth1 chain: free -> local -> cheap (no lead, no llama without opt-in)' ((@($selT1110D1.fallback_chain) -join ',') -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,basalt/qwen4-local#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selT1110D1.fallback_chain) -join ','))"
Assert 'T1110 D-247 obsolete basalt/qwen4-workers absent from shipped selector chain/candidates/buckets' (-not ((@($selT1110D1.fallback_chain) -join ',') -match 'qwen4-workers') -and @($selT1110D1.candidates | Where-Object { ([string]$_.model) -match 'qwen4-workers' -or ([string]$_.base_model) -match 'qwen4-workers' }).Count -eq 0 -and -not ((@($selT1110D1.category_buckets.local) -join ',') -match 'qwen4-workers')) "chain=$((@($selT1110D1.fallback_chain) -join ','))"
$selT1110D2 = Invoke-T1110Selector -RegistryDir $regT1110 -Tag 'd2' -Overrides @{ Depth = 2 }
Assert 'T1110 D-242 shipped registry depth2 chain starts with qwen4-local backup (no qwen4-workers/llama without opt-in)' ((@($selT1110D2.fallback_chain) -join ',') -eq 'basalt/qwen4-local#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selT1110D2.fallback_chain) -join ','))"
$selT1110OptIn = Invoke-T1110Selector -RegistryDir $regT1110 -Tag 'optin' -Overrides @{ AllowLocalGpu = $true }
Assert 'T1110 D-234 llama-local GPU-local entries appear only under explicit -AllowLocalGpu opt-in' ((@($selT1110OptIn.fallback_chain) -join ',') -eq 'opencode-go/beam-contributor#low,opencode-go/iceman-contributor-free,basalt/qwen4-local#low,llama-local/qwen3.5-4b#low,llama-local/qwen3.5-9b#low,vercel/deepseek/deepseek-v4.1-flash#none,vercel/deepseek/deepseek-v4.1-flash-1214#none,vercel/deepseek/deepseek-v4-flash#none') "got=$((@($selT1110OptIn.fallback_chain) -join ','))"

# Mutation fixtures: each regression class must be caught.
$regT1110MutQ = Join-Path $work 'reg-t1110-mut-q4w'
New-ShippedRegistryCopy -Dir $regT1110MutQ
$mutQDoc = Get-Content -LiteralPath (Join-Path $regT1110MutQ 'model-category-buckets.json') -Raw | ConvertFrom-Json
$mutQDoc.buckets.local.entries = @($mutQDoc.buckets.local.entries) + @([pscustomobject]@{ model = 'basalt/qwen4-workers'; provider = 'basalt'; variants = @('low', 'medium', 'high'); default_variant = 'low'; source_url = 'local basalt catalog'; note = 'mutation fixture: regression re-adds obsolete model' })
[System.IO.File]::WriteAllText((Join-Path $regT1110MutQ 'model-category-buckets.json'), ($mutQDoc | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))
$selT1110MutQ = Invoke-T1110Selector -RegistryDir $regT1110MutQ -Tag 'mut-q4w'
Assert 'T1110 D-247 mutation: re-added qwen4-workers local entry is quarantined out of chain/candidates with reason' ((-not ((@($selT1110MutQ.fallback_chain) -join ',') -match 'qwen4-workers')) -and @($selT1110MutQ.candidates | Where-Object { ([string]$_.model) -match 'qwen4-workers' -or ([string]$_.base_model) -match 'qwen4-workers' }).Count -eq 0 -and ((@($selT1110MutQ.reasons) -join "`n") -match 'basalt/qwen4-workers#low excluded: worker-quarantined')) "chain=$((@($selT1110MutQ.fallback_chain) -join ','));reasons=$((@($selT1110MutQ.reasons) -join ' | '))"
$regT1110MutG = Join-Path $work 'reg-t1110-mut-gpu'
New-ShippedRegistryCopy -Dir $regT1110MutG
$mutGDoc = Get-Content -LiteralPath (Join-Path $regT1110MutG 'model-category-buckets.json') -Raw | ConvertFrom-Json
foreach ($e in @($mutGDoc.buckets.local.entries)) { if ([string]$e.model -like 'llama-local/*') { $e.gpu_local = $false } }
[System.IO.File]::WriteAllText((Join-Path $regT1110MutG 'model-category-buckets.json'), ($mutGDoc | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))
$selT1110MutG = Invoke-T1110Selector -RegistryDir $regT1110MutG -Tag 'mut-gpu'
Assert 'T1110 D-234 mutation: removing gpu_local flags lets llama-local into the default chain (opt-in guard loses its data flag)' ((@($selT1110MutG.fallback_chain) -join ',') -match 'llama-local/qwen3\.5-4b#low') "chain=$((@($selT1110MutG.fallback_chain) -join ','))"
$regT1110MutL = Join-Path $work 'reg-t1110-mut-nolead'
New-ShippedRegistryCopy -Dir $regT1110MutL
$mutLDoc = Get-Content -LiteralPath (Join-Path $regT1110MutL 'model-category-buckets.json') -Raw | ConvertFrom-Json
$mutLDoc.PSObject.Properties.Remove('lead')
[System.IO.File]::WriteAllText((Join-Path $regT1110MutL 'model-category-buckets.json'), ($mutLDoc | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding($false)))
$selT1110MutL = Invoke-T1110Selector -RegistryDir $regT1110MutL -Tag 'mut-lead'
Assert 'T1110 D-242 mutation: removing bucket lead key switches selection to FREE rotation (registry-driven, not hardcoded)' ($selT1110MutL.selected_model -eq 'opencode-go/beam-contributor#low' -and @($selT1110MutL.category_buckets.lead).Count -eq 0) "got=$($selT1110MutL.selected_model)"

# --- T1129 (#1132) drift guard: vercel paid-guard lift (owner directive 2026-12-31) ---
Write-Host 'T1129 (#1132): vercel paid-guard lift (temporary, owner directive 2026-12-31)'
$paidPolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json'
$paidPolicyDoc = Get-Content -LiteralPath $paidPolicyPath -Raw | ConvertFrom-Json
$policyRestricted = @($paidPolicyDoc.restricted_paid_models)
$policyExempt = @($paidPolicyDoc.budget_exempt_models)
Assert 'T1129 policy: vercel-1214 lifted from restricted_paid_models' (-not ($policyRestricted -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "restricted=$($policyRestricted -join ',')"
Assert 'T1129 policy: commandcode-flash-fast stays restricted' ($policyRestricted -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast') "restricted=$($policyRestricted -join ',')"
Assert 'T1129 policy: budget_exempt_models lists vercel-1214 only' (@($policyExempt).Count -eq 1 -and ($policyExempt -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "exempt=$($policyExempt -join ',')"
Assert 'T1129 policy: notes mark the lift TEMPORARY (owner 2026-12-31) with daily_usd < daily_paid_budget_usd restore rule' ([string]$paidPolicyDoc.notes -match 'TEMPORARY \(owner directive 2026-12-31' -and [string]$paidPolicyDoc.notes -match 'daily_usd' -and [string]$paidPolicyDoc.notes -match 'daily_paid_budget_usd')
# Hermetic peak window (Mon 2026-12-28 02:00 UTC, CN holiday calendar empty so no
# holiday exemption) + over-budget paid-spend ledger (UTC day spent above daily cap).
$t1129PeakNow = '2026-12-28T02:00:00Z'
$t1129PeakMs = [long]([DateTimeOffset]::Parse($t1129PeakNow).ToUnixTimeMilliseconds())
$t1129OffNow = '2026-12-28T00:30:00Z'
$t1129OffMs = [long]([DateTimeOffset]::Parse($t1129OffNow).ToUnixTimeMilliseconds())
$t1129Gate = Join-Path $work 't1129-gate-config.json'
[System.IO.File]::WriteAllText($t1129Gate, @'
{
  "enabled": true,
  "holidayExempt": true,
  "exemptProviders": ["vercel"],
  "peakWindowsUtc": [ { "days": ["Mon","Tue","Wed","Thu","Fri"], "startUtc": "01:00", "endUtc": "04:00" } ],
  "holidaysPath": "t1129-holidays.json"
}
'@)
[System.IO.File]::WriteAllText((Join-Path $work 't1129-holidays.json'), '{ "coverage": { "2026": [] }, "sources": { "2026": "hermetic test fixture (no CN holiday on 2026-12-28)" } }')
$t1129Ledger = Join-Path $work 't1129-paid-ledger.json'
[System.IO.File]::WriteAllText($t1129Ledger, '{ "schema_version":"1.0","currency":"USD","days": { "2026-12-28": { "events_total_usd": 9.50, "measured": { "cost_usd": 9.50 } } } }')
$t1129Reg = Join-Path $work 'reg-t1129'
New-Item -ItemType Directory -Force -Path $t1129Reg | Out-Null
[System.IO.File]::WriteAllText((Join-Path $t1129Reg 'model-category-buckets.json'), @'
{
  "schema_version": "1.0",
  "order": ["cheap"],
  "buckets": {
    "cheap": { "entries": [
      { "model": "vercel/deepseek/deepseek-v4.1-flash-1214" },
      { "model": "opencode-go/deepseek-v4.1-flash" },
      { "model": "commandcode/recursive/flint-v1.1:free" }
    ] }
  }
}
'@)
[System.IO.File]::WriteAllText((Join-Path $t1129Reg 'infinite-quota-registry.json'), '{ "schema_version":"1.0","retrieved_at":"2026-12-27T00:00:00Z","max_age_days":7,"entries":[] }')
$t1129BaseArgs = @{
    HostProfilePath = $hostProfileBucket; RegistryDir = $t1129Reg; GateConfigPath = $t1129Gate
    PaidRoutingPolicyPath = $paidPolicyPath; PaidRoutingDbPath = (Join-Path $work 'no-paid-db.sqlite')
    PaidSpendLedgerPath = $t1129Ledger; CooldownStatePath = $noCooldown
    ProviderHealthFixturePath = $fxGoodBoth; LocalModelsFixturePath = $localHealthy
    ExcludeLocalModels = $true; NoRotationAdvance = $true
}
$t1129PeakArgs = $t1129BaseArgs.Clone(); $t1129PeakArgs['Now'] = $t1129PeakNow; $t1129PeakArgs['PaidRoutingNowMs'] = $t1129PeakMs; $t1129PeakArgs['RotationStatePath'] = (Join-Path $work 'rot-t1129-peak.json')
$selT1129Peak = (& $selectScript @t1129PeakArgs 2>&1 | Out-String | ConvertFrom-Json)
$t1129PeakChain = @($selT1129Peak.fallback_chain) -join ','
$t1129PeakReasons = @($selT1129Peak.reasons) -join "`n"
Assert 'T1129 peak gate evaluated as blocked for the peak window' ($selT1129Peak.deepseek_gate.allowed -eq $false) "allowed=$($selT1129Peak.deepseek_gate.allowed)"
Assert 'T1129 peak: vercel-1214 stays an unblocked candidate (vercel bypasses the peak gate)' ($t1129PeakChain -match 'vercel/deepseek/deepseek-v4\.1-flash-1214' -and $t1129PeakReasons -notmatch 'vercel/deepseek/deepseek-v4\.1-flash-1214.*peak-price gate') "chain=$t1129PeakChain"
Assert 'T1129 peak: non-vercel deepseek stays blocked (never emitted)' (-not ($t1129PeakChain -match 'opencode-go/deepseek') -and -not (@($selT1129Peak.candidates).model -match 'opencode-go/deepseek')) "chain=$t1129PeakChain"
Assert 'T1129 peak: non-vercel deepseek blocked by gate/owner rule, not exempt' ($t1129PeakReasons -match 'opencode-go/deepseek-v4\.1-flash.*DeepSeek' -and $t1129PeakReasons -notmatch 'budget_exempt_route:opencode-go/deepseek') "reasons=$t1129PeakReasons"
Assert 'T1129 peak+budget: vercel-1214 bypasses paid_budget_exceeded (budget_exempt_route reason)' ($t1129PeakReasons -match 'kept vercel/deepseek/deepseek-v4\.1-flash-1214 \(budget_exempt_route:vercel/deepseek/deepseek-v4\.1-flash-1214') "reasons=$t1129PeakReasons"
Assert 'T1129 peak+budget: budget block still reported for other paid routes' ($selT1129Peak.paid_routing_guard.budget_blocked -eq $true -and $t1129PeakReasons -match 'daily paid budget exceeded') "blocked=$($selT1129Peak.paid_routing_guard.budget_blocked)"
Assert 'T1129 peak+budget: vercel-1214 absent from blocked_models' (-not (@($selT1129Peak.paid_routing_guard.blocked_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214#none')) "blocked=$((@($selT1129Peak.paid_routing_guard.blocked_models)) -join ',')"
# restricted commandcode-flash-fast still blocked even under the lifted policy
$t1129RestrArgs = $t1129BaseArgs.Clone(); $t1129RestrArgs['Now'] = $t1129PeakNow; $t1129RestrArgs['PaidRoutingNowMs'] = $t1129PeakMs; $t1129RestrArgs['RotationStatePath'] = (Join-Path $work 'rot-t1129-restr.json')
$selT1129Restr = (& $selectScript @t1129RestrArgs 2>&1 | Out-String | ConvertFrom-Json)
$t1129RestrChain = @($selT1129Restr.fallback_chain) -join ','
Assert 'T1129 commandcode-flash-fast stays restricted (guard blocks the restricted route)' (($selT1129Restr.paid_routing_guard.restricted_models -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast') -and -not ($t1129RestrChain -match 'commandcode/deepseek/deepseek-v4\.1-flash-fast')) "restricted=$((@($selT1129Restr.paid_routing_guard.restricted_models)) -join ',');chain=$t1129RestrChain"
# off-peak unchanged: deepseek gate allows -> vercel-1214 stays an unblocked candidate
$t1129OffArgs = $t1129BaseArgs.Clone(); $t1129OffArgs['Now'] = $t1129OffNow; $t1129OffArgs['PaidRoutingNowMs'] = $t1129OffMs; $t1129OffArgs['RotationStatePath'] = (Join-Path $work 'rot-t1129-off.json')
$selT1129Off = (& $selectScript @t1129OffArgs 2>&1 | Out-String | ConvertFrom-Json)
$t1129OffChain = @($selT1129Off.fallback_chain) -join ','
Assert 'T1129 off-peak: gate allows deepseek and vercel-1214 remains an unblocked candidate' ($selT1129Off.deepseek_gate.allowed -eq $true -and $t1129OffChain -match 'vercel/deepseek/deepseek-v4\.1-flash-1214') "allowed=$($selT1129Off.deepseek_gate.allowed);chain=$t1129OffChain"

# restore the host profile location before reporting (hermetic block above)
$env:USERPROFILE = $origUserProfile
Set-Variable -Name HOME -Value $origHome -Force

# T1194 (#1351): default relative -RegistryDir must resolve from the script's
# repo root, NOT from cwd. A stale checkout cwd containing docs/registries/worker-models
# must not shadow the authoritative (fresh) registry at the script's own repo root.
# Explicitly passing -RegistryDir (relative) must still honour cwd-first resolution.
Write-Host 'T1194 (#1351): RegistryDir default resolves from repo root (stale cwd must not win)'
$t1194Root = Join-Path $work 't1194-repo'
$t1194ToolDir = Join-Path $t1194Root 'modules\factory-tools\tools'
$t1194Orch = Join-Path $t1194Root 'orchestration\state'
$t1194RegFresh = Join-Path $t1194Root 'docs\registries\worker-models'
New-Item -ItemType Directory -Force -Path $t1194ToolDir, $t1194Orch, $t1194RegFresh | Out-Null
# copy the selector under test into the fake repo layout
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'worker-model-select.ps1') -Destination (Join-Path $t1194ToolDir 'worker-model-select.ps1') -Force
# copy helper deps the selector imports by relative path
foreach ($dep in @('paid-spend-ledger-lib.ps1','model-pin-cooldown.ps1','high-privacy-policy.ps1')) {
    $src = Join-Path $PSScriptRoot $dep
    if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $t1194ToolDir $dep) -Force }
}
# fresh registry at repo root (retrieved recently relative to -Now)
[System.IO.File]::WriteAllText((Join-Path $t1194RegFresh 'infinite-quota-registry.json'), (@{
    schema_version = '1.0'; retrieved_at = '2026-12-27T00:00:00Z'; max_age_days = 7
    entries = @(@{
        provider='opencode-go'; model_id='fresh-free'; display_name='Fresh Free'; type='chat'
        context_tokens=1000000; tools_supported=$true; reasoning_supported=$true; structured_output_supported=$true
        input_cost_per_million=0; output_cost_per_million=0; free_tier=$true; monthly_go_quota_included='unlimited'
        eligibility_status='eligible'; eligibility_reason='fixture fresh'; evidence_tier='registry'
        audited_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; training='no'; zdr='yes'; limited_time_free=$false
    })
} | ConvertTo-Json -Depth 8))
[System.IO.File]::WriteAllText((Join-Path $t1194RegFresh 'cheaper-models-audit.json'), '{ "schema_version":"1.0","retrieved_at":"2026-12-27T00:00:00Z","top_three":[] }')
# stale cwd with its own (stale) registry that would yield no eligible models
$t1194Cwd = Join-Path $work 't1194-stale-cwd'
$t1194CwdReg = Join-Path $t1194Cwd 'docs\registries\worker-models'
New-Item -ItemType Directory -Force -Path $t1194CwdReg | Out-Null
[System.IO.File]::WriteAllText((Join-Path $t1194CwdReg 'infinite-quota-registry.json'), (@{
    schema_version = '1.0'; retrieved_at = '2026-11-01T00:00:00Z'; max_age_days = 7
    entries = @(@{
        provider='opencode-go'; model_id='stale-free'; display_name='Stale Free'; type='chat'
        context_tokens=1000000; tools_supported=$true; reasoning_supported=$true; structured_output_supported=$true
        input_cost_per_million=0; output_cost_per_million=0; free_tier=$true; monthly_go_quota_included='unlimited'
        eligibility_status='eligible'; eligibility_reason='fixture stale'; evidence_tier='registry'
        audited_at='2026-11-01T00:00:00Z'; last_verified_at='2026-11-01T00:00:00Z'; retrieved_at='2026-11-01T00:00:00Z'; training='no'; zdr='yes'; limited_time_free=$false
    })
} | ConvertTo-Json -Depth 8))
[System.IO.File]::WriteAllText((Join-Path $t1194CwdReg 'cheaper-models-audit.json'), '{ "schema_version":"1.0","retrieved_at":"2026-11-01T00:00:00Z","top_three":[] }')
$t1194Selector = Join-Path $t1194ToolDir 'worker-model-select.ps1'
$t1194Now = '2026-12-28T00:00:00Z'
Push-Location $t1194Cwd
try {
    # default (no -RegistryDir): must use repo-root fresh registry, NOT stale cwd
    $t1194Out = & $t1194Selector -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -Now $t1194Now -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 't1194-rot-default.json') -ExcludeLocalModels -NoRotationAdvance 2>&1
    $t1194Sel = ($t1194Out | Out-String | ConvertFrom-Json)
    Assert 'T1194 default: stale cwd does not shadow repo-root registry (selected not null)' ($null -ne $t1194Sel.selected_model) "selected=$($t1194Sel.selected_model) reason=$((@($t1194Sel.reasons)) -join ';')"
    Assert 'T1194 default: picks fresh model from repo root' ($t1194Sel.selected_model -eq 'opencode-go/fresh-free') "selected=$($t1194Sel.selected_model)"
    $t1194Chain = @($t1194Sel.fallback_chain) -join ','
    Assert 'T1194 default: stale-cwd model absent from chain' ($t1194Chain -notmatch 'stale-free') "chain=$t1194Chain"
    Assert 'T1194 default: reason does not claim registry empty/stale-all' ((@($t1194Sel.reasons) -join "
") -notmatch 'no eligible\+fresh') "reasons=$((@($t1194Sel.reasons)) -join '|')"

    # explicit relative -RegistryDir: caller asked for it, so cwd-first resolution is honoured
    $t1194OutExplicit = & $t1194Selector -PaidSpendLedgerPath $paidLedger -NoCategoryBuckets -HostProfilePath $hostProfile -RegistryDir 'docs/registries/worker-models' -Now $t1194Now -CooldownStatePath $noCooldown -LocalModelsFixturePath $localHealthy -RotationStatePath (Join-Path $work 't1194-rot-explicit.json') -ExcludeLocalModels -NoRotationAdvance 2>&1
    $t1194SelExplicit = ($t1194OutExplicit | Out-String | ConvertFrom-Json)
    $t1194ExplicitChain = @($t1194SelExplicit.fallback_chain) -join ','
    # the stale cwd registry is the one the caller named; it is stale so free pool will be empty -> no fresh-free
    Assert 'T1194 explicit relative: honours cwd (uses stale cwd registry, not repo root fresh)' ($t1194ExplicitChain -notmatch 'fresh-free') "chain=$t1194ExplicitChain selected=$($t1194SelExplicit.selected_model)"
    Assert 'T1194 explicit relative: stale cwd registry was actually consulted (stale reason present)' ((@($t1194SelExplicit.reasons) -join "
") -match 'no eligible\+fresh|stale') "reasons=$((@($t1194SelExplicit.reasons)) -join '|') chain=$t1194ExplicitChain"
} finally {
    Pop-Location
}

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
