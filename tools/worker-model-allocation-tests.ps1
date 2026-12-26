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
& $auditScript -RegistryDir $regDir -ModelsFixturePath $modelsPath -DocsFixturePath $docsPath -Now $now -MaxAgeDays 7 2>&1 | Out-Null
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
& $auditScript -RegistryDir $regDir -ModelsFixturePath $modelsPath -DocsFixturePath $docsPath -Now $now2 -MaxAgeDays 7 2>&1 | Out-Null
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
$basaltFixture = Join-Path $work 'basalt.json'   # deprecated param; Basalt is not in the current chain
[System.IO.File]::WriteAllText($basaltFixture, '{"data":[{"id":"qwen4-local","status":"loaded"}]}')
$workerUnreach = Join-Path $work 'worker_unreach.txt'
[System.IO.File]::WriteAllText($workerUnreach, 'UNREACHABLE')
$workerHealthy = Join-Path $work 'worker_healthy.txt'
[System.IO.File]::WriteAllText($workerHealthy, 'ok')
$rotPath = Join-Path $work 'rotation-state.json'
$noCooldown = Join-Path $work 'cooldown-none.json'

# depth 1: free models in rotation, then glm-5.3-flash (local llama removed by owner directive 2026-12-20)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath 2>&1
Assert 'selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'depth defaults to 1' ($sel.depth -eq 1)
Assert 'depth1 tier free-rotation' ($sel.tier -eq 'free-rotation')
Assert 'depth1 first free in registry order' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'depth1 chain free-a,free-b,hy4' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,commandcode/z-ai/glm-5.3-flash')
Assert 'depth1 rotation_index 0' ($sel.rotation_index -eq 0)
Assert 'depth1 rotation_count 2' ($sel.rotation_count -eq 2)
Assert 'depth1 local probe reachable recorded' ($sel.local_availability.llama.reachable -eq $true)

# second call rotates cursor to the next free model
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'rotation advances selected model to free-b' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'rotation advances rotation_index to 1' ($sel.rotation_index -eq 1)
Assert 'rotated chain wraps around' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-b,opencode-go/free-a,commandcode/z-ai/glm-5.3-flash')

# third call wraps back to free-a
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'rotation wraps back to free-a' ($sel.selected_model -eq 'opencode-go/free-a')

# exclude a rate-limited free model -> next free model selected, excluded model absent
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath -ExcludeModel 'opencode-go/free-a' 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'excluded model skipped (free-b leads)' ($sel.selected_model -eq 'opencode-go/free-b')
Assert 'excluded model absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')

# depth 2: free-model rotation, then glm-5.3-flash (owner directive 2026-12-20)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath -Depth 2 2>&1
Assert 'depth2 exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 tier free-rotation' ($sel.tier -eq 'free-rotation')
Assert 'depth2 selected first free model' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'depth2 chain free-a,free-b,hy4' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,commandcode/z-ai/glm-5.3-flash')
Assert 'depth2 has no local llama' ((@($sel.fallback_chain) -join ',') -notmatch 'llama-local')
Assert 'depth2 rotation_index 0' ($sel.rotation_index -eq 0)

# exclude a free model at depth 2 -> next free model selected
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath -Depth 2 -ExcludeModel 'opencode-go/free-a' 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 free-a excluded -> free-b selected' ($sel.selected_model -eq 'opencode-go/free-b' -and $sel.tier -eq 'free-rotation')

# no eligible free entry (empty registry) -> glm-5.3-flash fallback only
$regNone = Join-Path $work 'regNone'
New-Item -ItemType Directory -Force -Path $regNone | Out-Null
'{ "schema_version":"1.0","max_age_days":7,"entries":[] }' | Set-Content (Join-Path $regNone 'infinite-quota-registry.json')
'{ "schema_version":"1.0","max_age_days":7,"audit_at":"2020-01-01T00:00:00Z","top_three":[] }' | Set-Content (Join-Path $regNone 'cheaper-models-audit.json')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerUnreach -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'no free registry -> glm-5.3-flash selected' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
Assert 'no free registry -> chain hy4 only' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'unreachable local probe recorded' ($sel.local_availability.llama.reachable -eq $false)

# stale tier1 entry is skipped (not in chain)
$regStale = Join-Path $work 'regStale'
New-Item -ItemType Directory -Force -Path $regStale | Out-Null
$infStale = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
foreach ($e in $infStale.entries) { if ($e.model_id -eq 'free-a') { $e.last_verified_at = '2020-01-01T00:00:00Z'; $e.eligibility_status='eligible' } else { $e.eligibility_status='ineligible' } }
$infStale | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $regStale 'infinite-quota-registry.json')
Copy-Item (Join-Path $regDir 'cheaper-models-audit.json') (Join-Path $regStale 'cheaper-models-audit.json')
$selOut = & $selectScript -RegistryDir $regStale -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'stale tier1 skipped -> glm-5.3-flash fallback' ($sel.tier -eq 'glm-5.3-flash' -and $sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'stale free model absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a')

# exclude every candidate -> tier none, non-zero, escalate message
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath -ExcludeModel 'commandcode/z-ai/glm-5.3-flash','llama-local/qwen3.5-4b' 2>&1
Assert 'chain exhausted exits non-zero' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'tier none when chain exhausted' ($sel.tier -eq 'none' -and $null -eq $sel.selected_model)
Assert 'escalate message present' ((@($sel.reasons) -join ' ') -match 'escalate')

# corrupt rotation state resets to cursor 0 and still succeeds
$rotCorrupt = Join-Path $work 'rotation-corrupt.json'
[System.IO.File]::WriteAllText($rotCorrupt, 'not-json')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotCorrupt 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'corrupt rotation state resets to first free model' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.rotation_index -eq 0)
Assert 'corrupt rotation state noted' ((@($sel.reasons) -join ' ') -match 'rotation state unreadable')

# record path appends JSON records
$recPath = Join-Path $work 'records\selection.jsonl'
$null = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotPath -RecordPath $recPath 2>&1
Assert 'record path written' ((Test-Path $recPath) -and ((Get-Content $recPath).Count -ge 1))

# --- cooldown-state tests (T097: rate-limit cool-off up to 1h) ---
$cdFuture = '2026-12-17T14:00:00Z'   # now2 is 13:00Z -> active
$cdPast = '2026-12-17T12:00:00Z'     # before now2 -> expired
$cdActive = Join-Path $work 'cooldown-active.json'
$cdActiveJson = '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "commandcode/z-ai/glm-5.3-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdActive, $cdActiveJson)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cd1.json') -CooldownStatePath $cdActive 2>&1
Assert 'cooldown selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'cooldown free-a skipped -> free-b selected' ($sel.selected_model -eq 'opencode-go/free-b' -and $sel.tier -eq 'free-rotation')
Assert 'cooldown cooled models absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'free-a' -and (@($sel.fallback_chain) -join ',') -notmatch 'glm-5.3-flash')
Assert 'cooldown chain is free-b only (hy4 cooled)' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-b')
Assert 'cooldown active list recorded' ((@($sel.cooldown_state.active) -contains 'opencode-go/free-a') -and (@($sel.cooldown_state.active) -contains 'commandcode/z-ai/glm-5.3-flash'))
Assert 'cooldown reasons mention cooling off' ((@($sel.reasons) -join ' ') -match 'cooling off')

# expired cooldown ignored
$cdExpired = Join-Path $work 'cooldown-expired.json'
$cdExpiredJson = '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"2026-12-17T11:00:00Z","cool_off_until":"' + $cdPast + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdExpired, $cdExpiredJson)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cd-exp.json') -CooldownStatePath $cdExpired 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'expired cooldown ignored -> free-a selected' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'expired cooldown not in active list' (-not (@($sel.cooldown_state.active) -contains 'opencode-go/free-a'))

# glm-5.3-flash cooled at depth 2 -> free rotation leads, hy4 absent
$cdHy4 = Join-Path $work 'cooldown-hy4.json'
$cdHy4Json = '{ "schema_version":"1.0","models": { "commandcode/z-ai/glm-5.3-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdHy4, $cdHy4Json)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cd-hy4.json') -CooldownStatePath $cdHy4 -Depth 2 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'depth2 cooled hy4 -> free model leads' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.tier -eq 'free-rotation')
Assert 'depth2 cooled hy4 absent from chain' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b')
Assert 'depth2 cooling reason recorded' ((@($sel.reasons) -join ' ') -match 'commandcode/z-ai/glm-5.3-flash cooling off')

# corrupt cooldown state ignored without blocking
$cdCorrupt = Join-Path $work 'cooldown-corrupt.json'
[System.IO.File]::WriteAllText($cdCorrupt, 'not-json')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cd-bad.json') -CooldownStatePath $cdCorrupt 2>&1
Assert 'corrupt cooldown selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'corrupt cooldown ignored -> free-a selected' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'corrupt cooldown noted in reasons' ((@($sel.reasons) -join ' ') -match 'cooldown state unreadable')

# -NoRotationAdvance leaves rotation state untouched
$rotNoAdv = Join-Path $work 'rot-noadvance.json'
Remove-Item -LiteralPath $rotNoAdv -ErrorAction SilentlyContinue
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotNoAdv -NoRotationAdvance 2>&1
$sel1 = $selOut | ConvertFrom-Json
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath $rotNoAdv -NoRotationAdvance 2>&1
$sel2 = $selOut | ConvertFrom-Json
Assert 'NoRotationAdvance keeps same selected model twice' ($sel1.selected_model -eq 'opencode-go/free-a' -and $sel2.selected_model -eq 'opencode-go/free-a')
Assert 'NoRotationAdvance creates no rotation state file' (-not (Test-Path -LiteralPath $rotNoAdv))

# -SkipLocalProbe reports skipped probe
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-skip.json') -SkipLocalProbe 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'SkipLocalProbe recorded' ((@($sel.reasons) -join ' ') -match 'health probe skipped')
Assert 'SkipLocalProbe reachable null' ($null -eq $sel.local_availability.llama.reachable)

# exhausted chain still reports cooldown_state (verifier minor fix)
$cdAll = Join-Path $work 'cooldown-all.json'
$cdAllJson = '{ "schema_version":"1.0","models": { "commandcode/z-ai/glm-5.3-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "llama-local/qwen3.5-4b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }'
[System.IO.File]::WriteAllText($cdAll, $cdAllJson)
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cd-all.json') -CooldownStatePath $cdAll -Depth 2 2>&1
Assert 'all-cooled chain exhausted exits non-zero' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'all-cooled tier none' ($sel.tier -eq 'none' -and $null -eq $sel.selected_model)
Assert 'exhausted result still reports cooldown_state' ($null -ne $sel.cooldown_state -and (@($sel.cooldown_state.active) -contains 'commandcode/z-ai/glm-5.3-flash') -and (@($sel.cooldown_state.active) -contains 'llama-local/qwen3.5-4b'))

# --- owner routing policy 2026-12-19 (T140/#261): local default worker, hy4 fallback, explicit escalation ---
# default probe URL is the live llama-swap endpoint
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-url.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'default WorkerUrl is local llama-swap 127.0.0.1:8090' ($sel.local_availability.llama.url -eq 'http://127.0.0.1:8090')

# glm-5.3-flash leads the fallback chain when free models are absent
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-local.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'glm-5.3-flash leads when no free model' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
Assert 'hy4 only chain at depth 1' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/z-ai/glm-5.3-flash')

# local cooling -> glm-5.3-flash fallback selected (depth 1 and depth 2)
$cdLocal = Join-Path $work 'cooldown-local.json'
[System.IO.File]::WriteAllText($cdLocal, '{ "schema_version":"1.0","models": { "llama-local/qwen3.5-4b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-local-cd.json') -CooldownStatePath $cdLocal 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'local cooling -> glm-5.3-flash fallback (depth 1)' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-local-cd2.json') -CooldownStatePath $cdLocal -Depth 2 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'local cooling -> glm-5.3-flash fallback (depth 2)' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')

# -Escalation: explicit hard-engineering escalation chain (never automatic)
$escalRot = Join-Path $work 'rot-escalation.json'
Remove-Item -LiteralPath $escalRot -ErrorAction SilentlyContinue
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $escalRot -Escalation 2>&1
Assert 'escalation exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'escalation selects glm-5.3-flash' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'escalation tier' ($sel.tier -eq 'glm-5.3-flash')
Assert 'escalation chain glm only' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'escalation chain excludes free rotation' ((@($sel.fallback_chain) -join ',') -notmatch 'free-')
Assert 'escalation does not advance rotation cursor' (-not (Test-Path -LiteralPath $escalRot))
Assert 'escalation reason recorded' ((@($sel.reasons) -join ' ') -match 'hard-engineering escalation')
# escalation fallback: exclude glm-5.3-flash -> empty chain, non-zero exhausted
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $escalRot -Escalation -ExcludeModel 'commandcode/z-ai/glm-5.3-flash' 2>&1
Assert 'escalation excluded glm-5.3-flash -> non-zero exhausted' ($LASTEXITCODE -ne 0)
# normal depth-1 sweep still starts with free rotation after escalation calls
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $escalRot 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'normal chain still starts with free rotation after escalation calls' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.tier -eq 'free-rotation')

# --- T843 (#941): in-flight lease prevents duplicate free-model handout ---
$leasePath = Join-Path $work 'lease-t843.json'
$leaseRot = Join-Path $work 'rot-t843-lease.json'
Remove-Item -LiteralPath $leasePath,$leaseRot -ErrorAction SilentlyContinue
$leaseBase = @{ RegistryDir = $regDir; Now = $now2; CooldownStatePath = $noCooldown; WorkerHealthFixturePath = $workerHealthy; RotationStatePath = $leaseRot; LeaseStatePath = $leasePath; LeaseTtlMinutes = 10; PaidModel = 'commandcode/z-ai/glm-5.3-flash' }
$selOut = & $selectScript @leaseBase 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'lease: first concurrent dispatch gets free-a' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.tier -eq 'free-rotation')
Assert 'lease: free-a recorded in lease state' ($sel.lease_state.acquired -eq 'opencode-go/free-a' -and (@($sel.lease_state.active) -contains 'opencode-go/free-a'))
Assert 'lease: first call fallback chain free-a,free-b,hy4' ((@($sel.fallback_chain) -join ',') -eq 'opencode-go/free-a,opencode-go/free-b,commandcode/z-ai/glm-5.3-flash')
$selOut = & $selectScript @leaseBase 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'lease: second concurrent dispatch never receives leased free-a (gets free-b)' ($sel.selected_model -eq 'opencode-go/free-b' -and $sel.selected_model -ne 'opencode-go/free-a')
Assert 'lease: leased free-a omitted with reason' ((@($sel.reasons) -join ' ') -match 'opencode-go/free-a leased until' -and (@($sel.reasons) -join ' ') -match 'omitted from rotation')
Assert 'lease: lease state holds both in-flight models' ((@($sel.lease_state.active) -contains 'opencode-go/free-a') -and (@($sel.lease_state.active) -contains 'opencode-go/free-b'))
$selOut = & $selectScript @leaseBase 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'lease: third dispatch with free pool all leased gets glm-5.3-flash' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
Assert 'lease: chain is glm-5.3-flash when free pool leased' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'lease: paid fallback not leased' ($null -eq $sel.lease_state.acquired)
Assert 'lease: lease state file written' (Test-Path -LiteralPath $leasePath)
# lease expiry: after TTL (13:10Z) the model is selectable again
$selOut = & $selectScript -RegistryDir $regDir -Now '2026-12-17T13:11:00Z' -LeaseTtlMinutes 10 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -LeaseStatePath $leasePath -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath $leaseRot 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'lease: expired lease allows free-a again' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'lease: expired entries replaced, only new lease active' (@($sel.lease_state.active).Count -eq 1 -and (@($sel.lease_state.active) -contains 'opencode-go/free-a'))
# LeaseTtlMinutes 0 disables lease read/write
$noLeasePath = Join-Path $work 'lease-disabled-t843.json'
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -LeaseStatePath $noLeasePath -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-t843-nolease.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'lease: LeaseTtlMinutes 0 disables leasing' ($sel.selected_model -eq 'opencode-go/free-a' -and $sel.lease_state.enabled -eq $false -and $null -eq $sel.lease_state.acquired)
Assert 'lease: disabled lease writes no state file' (-not (Test-Path -LiteralPath $noLeasePath))
# corrupt lease state ignored without blocking
$badLease = Join-Path $work 'lease-corrupt-t843.json'
[System.IO.File]::WriteAllText($badLease, 'not-json')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 10 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -LeaseStatePath $badLease -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-t843-badlease.json') 2>&1
Assert 'lease: corrupt lease selector exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'lease: corrupt lease ignored -> free-a selected' ($sel.selected_model -eq 'opencode-go/free-a')
Assert 'lease: corrupt lease noted in reasons' ((@($sel.reasons) -join ' ') -match 'lease state unreadable')

# --- free pool unavailable -> chain stays glm-5.3-flash only (deepseek removed 2026-12-26) ---
$cdCoolFree = Join-Path $work 'cooldown-cool-free.json'
[System.IO.File]::WriteAllText($cdCoolFree, '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $cdCoolFree -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cool-free.json') 2>&1
Assert 'free pool cooling exits 0' ($LASTEXITCODE -eq 0)
$sel = $selOut | ConvertFrom-Json
Assert 'free pool cooling -> glm-5.3-flash leads' ($sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
Assert 'free pool cooling -> chain is glm only' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'no deepseek escalation candidate anywhere in chain' ((@($sel.fallback_chain) -join ',') -notmatch 'deepseek')
$cdCoolAllThree = Join-Path $work 'cooldown-cool-allthree.json'
[System.IO.File]::WriteAllText($cdCoolAllThree, '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "commandcode/z-ai/glm-5.3-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $cdCoolAllThree -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cool-allthree.json') 2>&1
Assert 'free+hy4 cooling exits non-zero (explicit exhausted signal)' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'free+hy4 cooling -> tier none' ($sel.tier -eq 'none' -and $null -eq $sel.selected_model)
# all unavailable -> explicit exhausted signal tier none
$cdCoolAllFour = Join-Path $work 'cooldown-cool-allfour.json'
[System.IO.File]::WriteAllText($cdCoolAllFour, '{ "schema_version":"1.0","models": { "opencode-go/free-a": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/free-b": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "commandcode/z-ai/glm-5.3-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" }, "opencode-go/deepseek-v4.1-flash": { "rate_limited_at":"' + $cdPast + '","cool_off_until":"' + $cdFuture + '","source":"test" } } }')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -PaidModel 'commandcode/z-ai/glm-5.3-flash' -CooldownStatePath $cdCoolAllFour -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-cool-allfour.json') 2>&1
Assert 'free+hy4+deepseek cooling exits non-zero (explicit exhausted signal)' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'all cooling -> tier none' ($sel.tier -eq 'none' -and $null -eq $sel.selected_model)

# --- owner directive 2026-12-26 (T903/#812): off-peak DeepSeek takeover of the paid fallback/escalation role ---
# $now2 (2026-12-17T13:00:00Z, Wednesday) is OUTSIDE both DeepSeek peak windows -> off-peak.
# Auto mode must resolve the deepseek paid model for both depths and escalation.
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-off.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'gate off-peak: paid model is deepseek' ($sel.paid_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $sel.selected_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $sel.tier -eq 'deepseek-flash')
Assert 'gate off-peak reason recorded' ((@($sel.reasons) -join ' ') -match 'deepseek gate: off-peak')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-off2.json') -Depth 2 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'gate off-peak depth2: paid model is deepseek' ($sel.selected_model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and $sel.tier -eq 'deepseek-flash')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-off3.json') -Escalation 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'gate off-peak escalation: single deepseek candidate' ((@($sel.fallback_chain) -join ',') -eq 'commandcode/deepseek/deepseek-v4.1-flash')

# Inside a DeepSeek peak window (Wed 07:00Z, within 06:00-10:00) auto mode must stay on glm-5.3-flash.
$selOut = & $selectScript -RegistryDir $regNone -Now '2026-12-17T07:00:00Z' -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-peak.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'gate peak: paid model is glm-5.3-flash' ($sel.paid_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.selected_model -eq 'commandcode/z-ai/glm-5.3-flash' -and $sel.tier -eq 'glm-5.3-flash')
Assert 'gate peak reason recorded' ((@($sel.reasons) -join ' ') -match 'peak window')

# Gate config missing -> fail open to the peak paid model.
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-missing.json') -GateConfigPath (Join-Path $work 'no-such-gate.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'gate missing: fail open to glm-5.3-flash' ($sel.paid_model -eq 'commandcode/z-ai/glm-5.3-flash')
Assert 'gate missing reason recorded' ((@($sel.reasons) -join ' ') -match 'fail open')

# Explicit -PaidModel override wins over the gate.
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-pin.json') -PaidModel 'commandcode/z-ai/glm-5.3-flash' 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'explicit PaidModel override wins' ($sel.paid_model -eq 'commandcode/z-ai/glm-5.3-flash' -and ((@($sel.reasons) -join ' ') -match 'pinned by -PaidModel'))

# opencode-go/deepseek-v4.1-flash never appears (removed from all chains, owner directive 2026-12-26)
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -LeaseTtlMinutes 0 -CooldownStatePath $noCooldown -WorkerHealthFixturePath $workerHealthy -RotationStatePath (Join-Path $work 'rot-gate-nogo.json') 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'opencode-go/deepseek-v4.1-flash never in any chain' ((@($sel.fallback_chain) -join ',') -notmatch 'opencode-go/deepseek')

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
