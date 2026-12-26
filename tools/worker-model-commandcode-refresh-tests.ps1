#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for tools/worker-model-commandcode-refresh.ps1 (T584, #775).

    All fixtures and registry copies live in TEMP; no network and no mutation of
    the real registries. Exit 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$refreshScript = Join-Path $PSScriptRoot 'worker-model-commandcode-refresh.ps1'
$repoRoot = Split-Path -Parent $PSScriptRoot
$shippedReg = Join-Path $repoRoot 'docs\registries\worker-models'
$pass = 0; $fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Get-Iso {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [string]$Value
}
function New-CatalogFixture {
    param([string]$Path, [string[]]$FreeIds)
    $data = foreach ($id in $FreeIds) {
        [ordered]@{
            id = $id
            object = 'model'
            name = "Fixture $id"
            context_length = 1048576
            supported_endpoints = @('/chat/completions')
        }
    }
    [System.IO.File]::WriteAllText($Path, ([ordered]@{ object = 'list'; data = @($data) } | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
}

$work = Join-Path $env:TEMP ('commandcode-refresh-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
Copy-Item -LiteralPath (Join-Path $shippedReg 'infinite-quota-registry.json') -Destination (Join-Path $regDir 'infinite-quota-registry.json')
Copy-Item -LiteralPath (Join-Path $shippedReg 'model-category-buckets.json') -Destination (Join-Path $regDir 'model-category-buckets.json')

$initialFree = @(
    'recursive/flint-v1.1:free',
    'reflection/beam-contributor:free',
    'stealth/glyph-cluster:free',
    'stealth/crux-alpha:free'
)
$fixtureSame = Join-Path $work 'catalog-same.json'
New-CatalogFixture -Path $fixtureSame -FreeIds (@('z-ai/glm-5.3-flash') + $initialFree)

$infPath = Join-Path $regDir 'infinite-quota-registry.json'
$bucketPath = Join-Path $regDir 'model-category-buckets.json'
$snapDir = Join-Path $regDir 'snapshots'
$otherBefore = @((Get-Content -LiteralPath $infPath -Raw | ConvertFrom-Json).entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20)
$bucketOtherBefore = @((Get-Content -LiteralPath $bucketPath -Raw | ConvertFrom-Json).buckets.free.entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20)

# A. no-diff / -Check read-only / timestamps refresh
$snapCount0 = if (Test-Path -LiteralPath $snapDir) { @(Get-ChildItem -LiteralPath $snapDir).Count } else { 0 }
$outCheck = & $refreshScript -RegistryDir $regDir -ModelsFixturePath $fixtureSame -Now '2026-12-27T00:00:00Z' -Check 2>&1 | Out-String
Assert 'A1 -Check no-diff exits 0' ($LASTEXITCODE -eq 0)
$checkObj = $outCheck | ConvertFrom-Json
Assert 'A2 -Check reports check_only and 4 free models' ($checkObj.check_only -eq $true -and $checkObj.free_count -eq 4)
Assert 'A3 -Check reports empty added/removed/unchanged=4' ($checkObj.added.Count -eq 0 -and $checkObj.removed.Count -eq 0 -and $checkObj.unchanged.Count -eq 4)
Assert 'A4 -Check writes no snapshot' ((Test-Path -LiteralPath $snapDir) -eq $false -or @(Get-ChildItem -LiteralPath $snapDir).Count -eq $snapCount0)
$infCheckRaw = [System.IO.File]::ReadAllText($infPath)
Assert 'A5 -Check leaves registry untouched' ($infCheckRaw -eq (Get-Content -LiteralPath (Join-Path $shippedReg 'infinite-quota-registry.json') -Raw))

$outNoDiff = & $refreshScript -RegistryDir $regDir -ModelsFixturePath $fixtureSame -Now '2026-12-27T00:00:00Z' 2>&1 | Out-String
Assert 'A6 no-diff normal run exits 0' ($LASTEXITCODE -eq 0)
$ndObj = $outNoDiff | ConvertFrom-Json
Assert 'A7 no-diff status refreshed, diff_changed false' ($ndObj.status -eq 'refreshed' -and $ndObj.diff_changed -eq $false)
Assert 'A8 no-diff refreshes 4 commandcode timestamps' ($ndObj.refreshed_timestamps -eq 4)
Assert 'A9 no-diff writes no snapshot' ((Test-Path -LiteralPath $snapDir) -eq $false -or @(Get-ChildItem -LiteralPath $snapDir).Count -eq $snapCount0)
$infAfter = Get-Content -LiteralPath $infPath -Raw | ConvertFrom-Json
$ccEntries = @($infAfter.entries | Where-Object { $_.provider -eq 'commandcode' })
Assert 'A10 all 4 commandcode entries last_verified_at refreshed' (@($ccEntries | Where-Object { (Get-Iso $_.last_verified_at) -ne '2026-12-27T00:00:00Z' }).Count -eq 0)
Assert 'A11 all 4 commandcode entries retrieved_at refreshed' (@($ccEntries | Where-Object { (Get-Iso $_.retrieved_at) -ne '2026-12-27T00:00:00Z' }).Count -eq 0)
$otherAfter = @($infAfter.entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20)
Assert 'A12 other registry providers unchanged' (($otherAfter -join "`n") -eq ($otherBefore -join "`n"))
$bucketAfter = Get-Content -LiteralPath $bucketPath -Raw | ConvertFrom-Json
$bucketOtherAfter = @($bucketAfter.buckets.free.entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20)
Assert 'A13 other bucket free entries unchanged' (($bucketOtherAfter -join "`n") -eq ($bucketOtherBefore -join "`n"))

# B. add + remove diff -> snapshot + diff record + atomic surgical updates
$fixtureDiff = Join-Path $work 'catalog-diff.json'
New-CatalogFixture -Path $fixtureDiff -FreeIds @(
    'z-ai/glm-5.3-flash',
    'recursive/flint-v1.1:free',
    'reflection/beam-contributor:free',
    'stealth/glyph-cluster:free',
    'recursive/new-free:free',
    'stealth/nova:free'
)
$infBeforeDiff = [System.IO.File]::ReadAllText($infPath)
$bucketBeforeDiff = [System.IO.File]::ReadAllText($bucketPath)
$outDiffCheck = & $refreshScript -RegistryDir $regDir -ModelsFixturePath $fixtureDiff -Now '2026-12-27T01:00:00Z' -Check 2>&1 | Out-String
Assert 'B1 -Check with diff exits 1' ($LASTEXITCODE -eq 1)
$dc = $outDiffCheck | ConvertFrom-Json
Assert 'B2 -Check diff lists added and removed' (($dc.added -join ',') -eq 'recursive/new-free:free,stealth/nova:free' -and ($dc.removed -join ',') -eq 'stealth/crux-alpha:free')
Assert 'B3 -Check diff writes nothing' ([System.IO.File]::ReadAllText($infPath) -eq $infBeforeDiff -and [System.IO.File]::ReadAllText($bucketPath) -eq $bucketBeforeDiff)

$outApply = & $refreshScript -RegistryDir $regDir -ModelsFixturePath $fixtureDiff -Now '2026-12-27T01:00:00Z' 2>&1 | Out-String
Assert 'B4 apply diff exits 0' ($LASTEXITCODE -eq 0)
$ap = $outApply | ConvertFrom-Json
Assert 'B5 apply reports diff_changed and counts' ($ap.diff_changed -eq $true -and $ap.added.Count -eq 2 -and $ap.removed.Count -eq 1 -and $ap.unchanged.Count -eq 3)
Assert 'B6 immutable snapshot + diff record exist' ((Test-Path -LiteralPath $ap.snapshot -PathType Leaf) -and (Test-Path -LiteralPath $ap.diff_record -PathType Leaf))
$snaps = @(Get-ChildItem -LiteralPath $snapDir)
Assert 'B7 exactly 2 snapshot files created' ($snaps.Count -eq ($snapCount0 + 2))
$diffRec = Get-Content -LiteralPath $ap.diff_record -Raw | ConvertFrom-Json
Assert 'B8 diff record format + fields' ($diffRec.kind -eq 'commandcode-free-model-diff' -and $diffRec.provider -eq 'commandcode' -and $diffRec.diff_changed -eq $true -and (Get-Iso $diffRec.generated_at) -eq '2026-12-27T01:00:00Z' -and $diffRec.snapshot -eq $ap.snapshot)
Assert 'B9 diff record added/removed match' (($diffRec.added -join ',') -eq 'recursive/new-free:free,stealth/nova:free' -and ($diffRec.removed -join ',') -eq 'stealth/crux-alpha:free')
$snapCatalog = Get-Content -LiteralPath $ap.snapshot -Raw | ConvertFrom-Json
Assert 'B10 snapshot holds full catalog (paid + free)' (@($snapCatalog.data).Count -eq 6 -and (@($snapCatalog.data | Where-Object { $_.id -eq 'z-ai/glm-5.3-flash' }).Count -eq 1))

$infDiff = Get-Content -LiteralPath $infPath -Raw | ConvertFrom-Json
$ccDiff = @($infDiff.entries | Where-Object { $_.provider -eq 'commandcode' })
$eligibleCc = @($ccDiff | Where-Object { $_.eligibility_status -eq 'eligible' } | ForEach-Object { $_.model_id })
$crux = @($ccDiff | Where-Object { $_.model_id -eq 'stealth/crux-alpha:free' })
Assert 'B11 registry eligible commandcode set equals live set' ((($eligibleCc | Sort-Object) -join ',') -eq ((@('recursive/flint-v1.1:free','reflection/beam-contributor:free','stealth/glyph-cluster:free','recursive/new-free:free','stealth/nova:free') | Sort-Object) -join ','))
Assert 'B12 removed crux-alpha marked ineligible in registry' ($crux.Count -eq 1 -and $crux[0].eligibility_status -eq 'ineligible')
Assert 'B13 added entries are eligible + $0 + source url + fresh' (@($ccDiff | Where-Object { $_.model_id -in @('recursive/new-free:free','stealth/nova:free') -and $_.eligibility_status -eq 'eligible' -and $_.cost_input_per_1m -eq 0 -and $_.cost_output_per_1m -eq 0 -and $_.source_urls[0] -eq 'https://api.commandcode.ai/provider/v1/models' -and (Get-Iso $_.last_verified_at) -eq '2026-12-27T01:00:00Z' }).Count -eq 2)
Assert 'B14 matched entries refreshed to now' (@($ccDiff | Where-Object { $_.model_id -in $initialFree -and $_.eligibility_status -eq 'eligible' -and (Get-Iso $_.last_verified_at) -eq '2026-12-27T01:00:00Z' }).Count -eq 3)
$bucketDiff = Get-Content -LiteralPath $bucketPath -Raw | ConvertFrom-Json
$bucketCc = @($bucketDiff.buckets.free.entries | Where-Object { $_.provider -eq 'commandcode' } | ForEach-Object { $_.model })
Assert 'B15 bucket free commandcode entries match live set (crux removed, 2 added)' ((($bucketCc | Sort-Object) -join ',') -eq ((@('commandcode/recursive/flint-v1.1:free','commandcode/reflection/beam-contributor:free','commandcode/stealth/glyph-cluster:free','commandcode/recursive/new-free:free','commandcode/stealth/nova:free') | Sort-Object) -join ','))
Assert 'B16 cheap GLM pin untouched' (@($bucketDiff.buckets.cheap.entries | Where-Object { $_.model -eq 'commandcode/z-ai/glm-5.3-flash' }).Count -eq 1 -and @($bucketDiff.buckets.cheap.entries | Where-Object { $_.provider -eq 'commandcode' }).Count -eq 1)
Assert 'B17 other registry providers still unchanged' ((@($infDiff.entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20) -join "`n") -eq ($otherBefore -join "`n"))
Assert 'B18 other bucket free entries still unchanged' ((@($bucketDiff.buckets.free.entries | Where-Object { $_.provider -ne 'commandcode' } | ConvertTo-Json -Depth 20) -join "`n") -eq ($bucketOtherBefore -join "`n"))

# C. repeat no-diff after apply: no extra snapshots, freshness still refreshed
$outAfter = & $refreshScript -RegistryDir $regDir -ModelsFixturePath $fixtureDiff -Now '2026-12-27T02:00:00Z' 2>&1 | Out-String
Assert 'C1 repeat run exits 0' ($LASTEXITCODE -eq 0)
$rep = $outAfter | ConvertFrom-Json
Assert 'C2 repeat run no diff + refreshed 5 timestamps' ($rep.diff_changed -eq $false -and $rep.refreshed_timestamps -eq 5)
Assert 'C3 repeat run adds no snapshots' (@(Get-ChildItem -LiteralPath $snapDir).Count -eq ($snapCount0 + 2))
$infRep = Get-Content -LiteralPath $infPath -Raw | ConvertFrom-Json
Assert 'C4 repeat run refreshes all eligible commandcode timestamps' (@($infRep.entries | Where-Object { $_.provider -eq 'commandcode' -and $_.eligibility_status -eq 'eligible' -and (Get-Iso $_.last_verified_at) -ne '2026-12-27T02:00:00Z' }).Count -eq 0)

# D. error exit codes + no secrets
$infPreErr = [System.IO.File]::ReadAllText($infPath)
$outErr3 = & $refreshScript -RegistryDir $regDir -ModelsFixturePath (Join-Path $work 'missing.json') -Now '2026-12-27T03:00:00Z' 2>&1 | Out-String
Assert 'D1 missing fixture exits 3' ($LASTEXITCODE -eq 3)
Assert 'D2 missing fixture leaves registry untouched' ([System.IO.File]::ReadAllText($infPath) -eq $infPreErr)
$emptyReg = Join-Path $work 'empty-reg'
New-Item -ItemType Directory -Force -Path $emptyReg | Out-Null
$outErr2 = & $refreshScript -RegistryDir $emptyReg -ModelsFixturePath $fixtureSame -Now '2026-12-27T03:00:00Z' 2>&1 | Out-String
Assert 'D3 missing registry exits 2' ($LASTEXITCODE -eq 2)
$allText = ($outApply + $outCheck + $outDiffCheck + $outAfter + [System.IO.File]::ReadAllText($ap.snapshot) + [System.IO.File]::ReadAllText($ap.diff_record))
Assert 'D4 outputs contain no secrets' ($allText -notmatch '(?i)bearer|api-key|authorization|sk-[a-z0-9]{10}')

Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
