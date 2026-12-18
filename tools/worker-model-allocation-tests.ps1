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
Assert 'cheaper top3 count 2 (fixture candidates)' (@($cheap.top_three).Count -eq 2)
Assert 'cheaper top1 paid-cheap' ($cheap.top_three[0].model_id -eq 'paid-cheap')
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

# Selector tests
# tier1 present
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -BasaltModelsFixturePath (Join-Path $work 'nope.json') 2>&1
# Basalt fixture unreachable marker? We'll pass a fixture for basalt loaded
$basaltFixture = Join-Path $work 'basalt.json'
[System.IO.File]::WriteAllText($basaltFixture, '{"data":[{"id":"qwen4-local","status":"loaded"}]}')
$workerUnreach = Join-Path $work 'worker_unreach.txt'
[System.IO.File]::WriteAllText($workerUnreach, 'UNREACHABLE')
$selOut = & $selectScript -RegistryDir $regDir -Now $now2 -BasaltModelsFixturePath $basaltFixture -WorkerHealthFixturePath $workerUnreach 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'tier1 selected when present' ($sel.tier -eq 'infinite-quota')
Assert 'tier1 model opencode-go/free-a' ($sel.selected_model -eq 'opencode-go/free-a')

# tier1 absent + local available
$regEmpty = Join-Path $work 'regEmpty'
New-Item -ItemType Directory -Force -Path $regEmpty | Out-Null
# create registry with no eligible (all stale) by using old now? Instead modify infinite registry eligibility
$infCopy = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
foreach ($e in $infCopy.entries) { $e.eligibility_status = 'ineligible' }
$infCopy | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $regEmpty 'infinite-quota-registry.json')
Copy-Item (Join-Path $regDir 'cheaper-models-audit.json') (Join-Path $regEmpty 'cheaper-models-audit.json')
$selOut = & $selectScript -RegistryDir $regEmpty -Now $now2 -BasaltModelsFixturePath $basaltFixture -WorkerHealthFixturePath $workerUnreach 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'local chosen when no tier1' ($sel.tier -eq 'local')
Assert 'local selected basalt/qwen4-local' ($sel.selected_model -eq 'basalt/qwen4-local')

# worker healthy path
$workerHealthy = Join-Path $work 'worker_healthy.txt'
[System.IO.File]::WriteAllText($workerHealthy, 'ok')
$selOut = & $selectScript -RegistryDir $regEmpty -Now $now2 -BasaltModelsFixturePath (Join-Path $work 'basalt_unreach.json') -WorkerHealthFixturePath $workerHealthy 2>&1
# basalt fixture missing -> unreachable; but we pass a non-existent file path -> read fails -> unreachable
$sel = $selOut | ConvertFrom-Json
Assert 'worker chosen when basalt unreachable' ($sel.tier -eq 'local' -and $sel.selected_model -eq 'llama-server/qwen3.5-4b')

# no tier1/no local => cheaper
$selOut = & $selectScript -RegistryDir $regEmpty -Now $now2 -BasaltModelsFixturePath (Join-Path $work 'nope.json') -WorkerHealthFixturePath $workerUnreach 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'cheaper chosen when no tier1/local' ($sel.tier -eq 'cheaper-audited')

# nothing eligible => non-zero + escalate
$regNone = Join-Path $work 'regNone'
New-Item -ItemType Directory -Force -Path $regNone | Out-Null
# empty registries
'{ "schema_version":"1.0","max_age_days":7,"entries":[] }' | Set-Content (Join-Path $regNone 'infinite-quota-registry.json')
'{ "schema_version":"1.0","max_age_days":7,"audit_at":"2020-01-01T00:00:00Z","top_three":[] }' | Set-Content (Join-Path $regNone 'cheaper-models-audit.json')
$selOut = & $selectScript -RegistryDir $regNone -Now $now2 -BasaltModelsFixturePath (Join-Path $work 'nope.json') -WorkerHealthFixturePath $workerUnreach 2>&1
Assert 'nothing eligible non-zero' ($LASTEXITCODE -ne 0)
$sel = $selOut | ConvertFrom-Json
Assert 'tier none' ($sel.tier -eq 'none')
Assert 'escalate message present' (($sel.reasons -join ' ') -match 'escalate')

# stale tier1 skipped: make eligible entry old
$regStale = Join-Path $work 'regStale'
New-Item -ItemType Directory -Force -Path $regStale | Out-Null
$infStale = Get-Content (Join-Path $regDir 'infinite-quota-registry.json') | ConvertFrom-Json
foreach ($e in $infStale.entries) { if ($e.model_id -eq 'free-a') { $e.last_verified_at = '2020-01-01T00:00:00Z'; $e.eligibility_status='eligible' } else { $e.eligibility_status='ineligible' } }
$infStale | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $regStale 'infinite-quota-registry.json')
Copy-Item (Join-Path $regDir 'cheaper-models-audit.json') (Join-Path $regStale 'cheaper-models-audit.json')
$selOut = & $selectScript -RegistryDir $regStale -Now $now2 -BasaltModelsFixturePath (Join-Path $work 'nope.json') -WorkerHealthFixturePath $workerUnreach 2>&1
$sel = $selOut | ConvertFrom-Json
Assert 'stale tier1 skipped -> cheaper' ($sel.tier -ne 'infinite-quota')

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }