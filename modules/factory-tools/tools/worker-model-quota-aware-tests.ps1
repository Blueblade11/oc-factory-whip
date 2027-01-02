[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$record = Join-Path $PSScriptRoot 'worker-model-record-exhaustion.ps1'
$select = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$rootShim = Join-Path $repoRoot 'tools\worker-model-record-exhaustion.ps1'
$work = Join-Path $env:TEMP ('wmq-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# T1200 (#1129): the tests must never touch the real repo cooldown state.
$realState = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json'
$realStateExisted = Test-Path -LiteralPath $realState -PathType Leaf
$realStateHash = $null
if ($realStateExisted) { $realStateHash = (Get-FileHash -LiteralPath $realState -Algorithm SHA256).Hash }

# Hermetic profile: keep the selector's paid-routing budget guard off the host
# spend DB (same pattern as worker-rate-limit-check-tests.ps1).
$origUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null

$w1 = 'You have used all 1000 free requests for today (reset 2026-12-31T00:00Z)'
$w2 = 'used all 50 free opencode-go requests for today; quota resets at 2027-01-03T00:00:00Z'

function Invoke-Record {
    param([string]$Script, [string]$Text, [string]$Model, [string]$StatePath)
    $a = @{ Text = $Text; Model = $Model }
    if ($StatePath) { $a['StatePath'] = $StatePath }
    $out = & $Script @a 2>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}
function Iso {
    param($V)
    if ($V -is [datetime]) { return ([datetime]$V).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    if ($V -is [DateTimeOffset]) { return $V.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    return [string]$V
}

$hostProfileFuture = Join-Path $work 'host-future.json'
[System.IO.File]::WriteAllText($hostProfileFuture, @'
{
  "schema_version": "1.0",
  "name": "wmq-future",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": { "depth1": ["opencode-go/wmq-future", "opencode-go/wmq-backup"], "depth2": ["opencode-go/wmq-backup"], "escalation": ["opencode-go/wmq-backup"] },
  "tiers": { "opencode-go/wmq-future": "", "opencode-go/wmq-backup": "" },
  "local": { "providers": [] }
}
'@)
$hostProfilePast = Join-Path $work 'host-past.json'
[System.IO.File]::WriteAllText($hostProfilePast, @'
{
  "schema_version": "1.0",
  "name": "wmq-past",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": { "depth1": ["opencode-go/wmq-past", "opencode-go/wmq-backup"], "depth2": ["opencode-go/wmq-backup"], "escalation": ["opencode-go/wmq-backup"] },
  "tiers": { "opencode-go/wmq-past": "", "opencode-go/wmq-backup": "" },
  "local": { "providers": [] }
}
'@)

$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$regNow = '2026-12-17T13:00:00Z'
$infReg = '{ "schema_version":"1.0","generated_at":"' + $regNow + '","retrieved_at":"' + $regNow + '","max_age_days":7,"entries":[ { "model_id":"wmq-past","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $regNow + '" }, { "model_id":"wmq-future","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $regNow + '" }, { "model_id":"wmq-backup","provider":"opencode-go","eligibility_status":"eligible","last_verified_at":"' + $regNow + '" } ] }'
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"' + $regNow + '","max_age_days":7,"top_three":[] }')

function Get-Selection {
    param([string]$StateFile, [string]$HostProfile)
    $raw = & $select -CooldownStatePath $StateFile -HostProfilePath $HostProfile -RegistryDir $regDir -Now $regNow -RotationStatePath (Join-Path $work 'rotation.json') -NoRotationAdvance -SkipLocalProbe 2>&1 | Out-String
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

try {
    # --- 1: real wordings record the expected quota-exhaustion entry ---
    $s1 = Join-Path $work 'state-w1.json'
    $r1 = Invoke-Record -Script $record -Text $w1 -Model 'opencode-go/free-one' -StatePath $s1
    Assert 'wording 1 (reset <ISO-min>) exits 0' ($r1.Exit -eq 0) ("exit=$($r1.Exit) out=$($r1.Out.Trim())")
    Assert 'wording 1 creates the state file' (Test-Path -LiteralPath $s1 -PathType Leaf)
    $j1 = Get-Content -LiteralPath $s1 -Raw | ConvertFrom-Json
    $e1 = $j1.models.'opencode-go/free-one'
    Assert 'wording 1 quota_reset_at = 2026-12-31T00:00:00Z' ($null -ne $e1 -and (Iso $e1.quota_reset_at) -eq '2026-12-31T00:00:00Z') ("got=$(Iso $e1.quota_reset_at)")
    Assert 'wording 1 cool_off_until = quota_reset_at' ($null -ne $e1 -and (Iso $e1.cool_off_until) -eq '2026-12-31T00:00:00Z') ("got=$(Iso $e1.cool_off_until)")
    Assert 'wording 1 blocks_selection true' ($null -ne $e1 -and $e1.blocks_selection -eq $true)
    Assert 'wording 1 source quota-exhaustion / last_status quota-exhausted' ($null -ne $e1 -and [string]$e1.source -eq 'quota-exhaustion' -and [string]$e1.last_status -eq 'quota-exhausted')
    Assert 'wording 1 quota_used = 1000' ($null -ne $e1 -and [int]$e1.quota_used -eq 1000) ("got=$($e1.quota_used)")
    Assert 'wording 1 rate_limited_at recorded' ($null -ne $e1 -and -not [string]::IsNullOrWhiteSpace([string]$e1.rate_limited_at))
    $b1 = [System.IO.File]::ReadAllBytes($s1)
    Assert 'state file is UTF-8 without BOM' (-not ($b1.Length -ge 3 -and $b1[0] -eq 0xEF -and $b1[1] -eq 0xBB -and $b1[2] -eq 0xBF))

    $s2 = Join-Path $work 'state-w2.json'
    $r2 = Invoke-Record -Script $record -Text $w2 -Model 'opencode-go/free-two' -StatePath $s2
    Assert 'wording 2 (quota resets at <ISO-sec>) exits 0' ($r2.Exit -eq 0) ("exit=$($r2.Exit) out=$($r2.Out.Trim())")
    $j2 = Get-Content -LiteralPath $s2 -Raw | ConvertFrom-Json
    $e2 = $j2.models.'opencode-go/free-two'
    Assert 'wording 2 quota_reset_at = 2027-01-03T00:00:00Z' ($null -ne $e2 -and (Iso $e2.quota_reset_at) -eq '2027-01-03T00:00:00Z') ("got=$(Iso $e2.quota_reset_at)")
    Assert 'wording 2 quota_used = 50' ($null -ne $e2 -and [int]$e2.quota_used -eq 50) ("got=$($e2.quota_used)")

    # root compat shim forwards args and exit code 0
    $s3 = Join-Path $work 'state-shim.json'
    $r3 = Invoke-Record -Script $rootShim -Text $w2 -Model 'opencode-go/via-shim' -StatePath $s3
    Assert 'root shim records wording 2 (exit 0)' ($r3.Exit -eq 0) ("exit=$($r3.Exit) out=$($r3.Out.Trim())")
    $j3 = $null
    if (Test-Path -LiteralPath $s3) { $j3 = Get-Content -LiteralPath $s3 -Raw | ConvertFrom-Json }
    Assert 'root shim state has quota_reset_at 2027-01-03T00:00:00Z' ($null -ne $j3 -and $null -ne $j3.models.'opencode-go/via-shim' -and (Iso $j3.models.'opencode-go/via-shim'.quota_reset_at) -eq '2027-01-03T00:00:00Z')

    # --- 2: selector excludes before reset, re-includes after reset ---
    $sFuture = Join-Path $work 'state-future.json'
    $futureModel = 'opencode-go/wmq-future'
    $futureText = 'used all 1000 free requests for today (resets at 2099-01-03T00:00Z)'
    $rf = Invoke-Record -Script $record -Text $futureText -Model $futureModel -StatePath $sFuture
    Assert 'future exhaustion recorded' ($rf.Exit -eq 0) ("exit=$($rf.Exit) out=$($rf.Out.Trim())")
    $selF = Get-Selection -StateFile $sFuture -HostProfile $hostProfileFuture
    Assert 'selector JSON parsed (future state)' ($null -ne $selF)
    Assert 'future-exhausted model not selected' ($null -ne $selF -and [string]$selF.selected_model -ne $futureModel) ("sel=$($selF.selected_model)")
    Assert 'future-exhausted model not in healthy_candidates' ($null -ne $selF -and -not (@($selF.healthy_candidates) -contains $futureModel))
    Assert 'future-exhausted model not in fallback_chain' ($null -ne $selF -and -not (@($selF.fallback_chain) -contains $futureModel))
    Assert 'future-exhausted model active in cooldown_state' ($null -ne $selF -and @($selF.cooldown_state.active) -contains $futureModel)
    Assert 'future state selects another eligible model' ($null -ne $selF -and [string]$selF.selected_model -eq 'opencode-go/wmq-past') ("sel=$($selF.selected_model)")

    $sPast = Join-Path $work 'state-past.json'
    $pastModel = 'opencode-go/wmq-past'
    $pastText = 'used all 1000 free requests for today (reset 2020-01-01T00:00Z)'
    $rp = Invoke-Record -Script $record -Text $pastText -Model $pastModel -StatePath $sPast
    Assert 'past exhaustion recorded' ($rp.Exit -eq 0) ("exit=$($rp.Exit) out=$($rp.Out.Trim())")
    $selP = Get-Selection -StateFile $sPast -HostProfile $hostProfilePast
    Assert 'selector JSON parsed (past state)' ($null -ne $selP)
    Assert 'past-reset model re-eligible after expiry (not active cooldown)' ($null -ne $selP -and -not (@($selP.cooldown_state.active) -contains $pastModel))
    Assert 'past-reset model selected again after reset' ($null -ne $selP -and [string]$selP.selected_model -eq $pastModel) ("sel=$($selP.selected_model)")

    # --- 3: negative fixtures exit 2 and leave the state file untouched ---
    $sNeg = Join-Path $work 'state-neg.json'
    $sentinel = '{"models":{"keep/model":{"cool_off_until":"2099-01-01T00:00:00Z","rate_limited_at":"2026-01-01T00:00:00Z","blocks_selection":true}}}'
    [System.IO.File]::WriteAllText($sNeg, $sentinel, (New-Object System.Text.UTF8Encoding($false)))
    $beforeBytes = [System.IO.File]::ReadAllText($sNeg)
    $n1 = Invoke-Record -Script $record -Text 'provider returned an unexpected error' -Model 'mNeg' -StatePath $sNeg
    Assert 'negative: no exhaustion signature exits 2' ($n1.Exit -eq 2) ("exit=$($n1.Exit) out=$($n1.Out.Trim())")
    Assert 'negative: no signature leaves state file unchanged' ([System.IO.File]::ReadAllText($sNeg) -eq $beforeBytes)
    $n2 = Invoke-Record -Script $record -Text 'used all 50 free opencode-go requests for today' -Model 'mNeg' -StatePath $sNeg
    Assert 'negative: cap without reset exits 2 (fail closed)' ($n2.Exit -eq 2) ("exit=$($n2.Exit) out=$($n2.Out.Trim())")
    Assert 'negative: missing reset leaves state file unchanged' ([System.IO.File]::ReadAllText($sNeg) -eq $beforeBytes)
    $n3 = Invoke-Record -Script $record -Text 'used all 50 free opencode-go requests for today; quota resets at 2027-13-45T99:99Z' -Model 'mNeg' -StatePath $sNeg
    Assert 'negative: unparseable reset timestamp exits 2' ($n3.Exit -eq 2) ("exit=$($n3.Exit) out=$($n3.Out.Trim())")
    Assert 'negative: unparseable reset leaves state file unchanged' ([System.IO.File]::ReadAllText($sNeg) -eq $beforeBytes)
    $nShim = Invoke-Record -Script $rootShim -Text 'not an exhaustion message' -Model 'mNeg' -StatePath $sNeg
    Assert 'negative: root shim forwards exit 2' ($nShim.Exit -eq 2) ("exit=$($nShim.Exit) out=$($nShim.Out.Trim())")
    $sCorrupt = Join-Path $work 'state-corrupt.json'
    [System.IO.File]::WriteAllText($sCorrupt, '{not valid json', (New-Object System.Text.UTF8Encoding($false)))
    $n4 = Invoke-Record -Script $record -Text $w2 -Model 'mNeg' -StatePath $sCorrupt
    Assert 'negative: unparseable existing state exits 2 (refuse)' ($n4.Exit -eq 2) ("exit=$($n4.Exit) out=$($n4.Out.Trim())")
    Assert 'negative: unparseable existing state file unchanged' ([System.IO.File]::ReadAllText($sCorrupt) -eq '{not valid json')

    # --- 4: state preservation (top-level props + other models + nested maps) ---
    $sKeep = Join-Path $work 'state-keep.json'
    $seed = @'
{
  "schema_version": "1.0",
  "updated_at": "2026-12-30T12:00:00Z",
  "last_check": { "checked_at": "2026-12-30T12:00:00Z", "sessions_scanned": 3 },
  "models": {
    "keep/model": { "cool_off_until": "2099-01-01T00:00:00Z", "rate_limited_at": "2026-12-30T00:00:00Z", "source": "session:ses_keep", "blocks_selection": true }
  },
  "soft_backoffs": { "soft/model": { "soft_backoff_until": "2099-01-01T00:00:00Z" } },
  "session_events": { "keep/model": { "ses_keep": "2026-12-30T00:00:00Z" } }
}
'@
    [System.IO.File]::WriteAllText($sKeep, $seed, (New-Object System.Text.UTF8Encoding($false)))
    $rk = Invoke-Record -Script $record -Text $w2 -Model 'new/model' -StatePath $sKeep
    Assert 'preserve: record into seeded state exits 0' ($rk.Exit -eq 0) ("exit=$($rk.Exit) out=$($rk.Out.Trim())")
    $jk = Get-Content -LiteralPath $sKeep -Raw | ConvertFrom-Json
    Assert 'preserve: schema_version kept' ([string]$jk.schema_version -eq '1.0')
    Assert 'preserve: updated_at kept' ($null -ne $jk.updated_at -and (Iso $jk.updated_at) -eq '2026-12-30T12:00:00Z') ("got=$(Iso $jk.updated_at)")
    Assert 'preserve: last_check kept' ($null -ne $jk.last_check -and [int]$jk.last_check.sessions_scanned -eq 3)
    Assert 'preserve: soft_backoffs kept' ($null -ne $jk.soft_backoffs -and $null -ne $jk.soft_backoffs.'soft/model')
    Assert 'preserve: session_events kept' ($null -ne $jk.session_events -and $null -ne $jk.session_events.'keep/model')
    Assert 'preserve: other model entry kept' ($null -ne $jk.models.'keep/model' -and [string]$jk.models.'keep/model'.source -eq 'session:ses_keep' -and (Iso $jk.models.'keep/model'.cool_off_until) -eq '2099-01-01T00:00:00Z') ("got=$(Iso $jk.models.'keep/model'.cool_off_until) src=$($jk.models.'keep/model'.source)")
    Assert 'preserve: new model merged alongside' ($null -ne $jk.models.'new/model' -and (Iso $jk.models.'new/model'.quota_reset_at) -eq '2027-01-03T00:00:00Z') ("got=$(Iso $jk.models.'new/model'.quota_reset_at)")
    $topKeys = @($jk.PSObject.Properties.Name)
    Assert 'preserve: all original top-level keys retained' ((@('schema_version','updated_at','last_check','models','soft_backoffs','session_events') | Where-Object { $topKeys -notcontains $_ }).Count -eq 0) ("keys=$($topKeys -join ',')")

    # --- 5: default-path resolution from module layout AND root-shim layout (temp fixtures) ---
    $modFixture = Join-Path $work 'mod-layout'
    $modTools = Join-Path $modFixture 'modules\factory-tools\tools'
    $modStateDir = Join-Path $modFixture 'orchestration\state'
    New-Item -ItemType Directory -Force -Path $modTools, $modStateDir | Out-Null
    Copy-Item -LiteralPath $record -Destination (Join-Path $modTools 'worker-model-record-exhaustion.ps1') -Force
    $dm = Invoke-Record -Script (Join-Path $modTools 'worker-model-record-exhaustion.ps1') -Text $w2 -Model 'opencode-go/fixture-mod' -StatePath ''
    Assert 'default path (module layout): exits 0' ($dm.Exit -eq 0) ("exit=$($dm.Exit) out=$($dm.Out.Trim())")
    $modDefaultState = Join-Path $modStateDir 'worker-model-cooldown.json'
    Assert 'default path (module layout): writes <fixture>/orchestration/state/worker-model-cooldown.json' (Test-Path -LiteralPath $modDefaultState -PathType Leaf)
    if (Test-Path -LiteralPath $modDefaultState) {
        $jm = Get-Content -LiteralPath $modDefaultState -Raw | ConvertFrom-Json
        Assert 'default path (module layout): records model in fixture state' ($null -ne $jm.models.'opencode-go/fixture-mod')
    }

    $rootFixture = Join-Path $work 'root-layout'
    $rootTools = Join-Path $rootFixture 'tools'
    $rootModTools = Join-Path $rootFixture 'modules\factory-tools\tools'
    $rootStateDir = Join-Path $rootFixture 'orchestration\state'
    New-Item -ItemType Directory -Force -Path $rootTools, $rootModTools, $rootStateDir | Out-Null
    Copy-Item -LiteralPath $record -Destination (Join-Path $rootModTools 'worker-model-record-exhaustion.ps1') -Force
    Copy-Item -LiteralPath $rootShim -Destination (Join-Path $rootTools 'worker-model-record-exhaustion.ps1') -Force
    $dr = Invoke-Record -Script (Join-Path $rootTools 'worker-model-record-exhaustion.ps1') -Text $w2 -Model 'opencode-go/fixture-root' -StatePath ''
    Assert 'default path (root shim layout): exits 0' ($dr.Exit -eq 0) ("exit=$($dr.Exit) out=$($dr.Out.Trim())")
    $rootDefaultState = Join-Path $rootStateDir 'worker-model-cooldown.json'
    Assert 'default path (root shim layout): writes <fixture>/orchestration/state/worker-model-cooldown.json' (Test-Path -LiteralPath $rootDefaultState -PathType Leaf)
    if (Test-Path -LiteralPath $rootDefaultState) {
        $jr = Get-Content -LiteralPath $rootDefaultState -Raw | ConvertFrom-Json
        Assert 'default path (root shim layout): records model in fixture state' ($null -ne $jr.models.'opencode-go/fixture-root')
    }

    # real repo state untouched
    $realExistedAfter = Test-Path -LiteralPath $realState -PathType Leaf
    $realHashAfter = $null
    if ($realExistedAfter) { $realHashAfter = (Get-FileHash -LiteralPath $realState -Algorithm SHA256).Hash }
    Assert 'real repo cooldown state untouched by tests' (($realExistedAfter -eq $realStateExisted) -and ($realHashAfter -eq $realStateHash))
}
finally {
    $env:USERPROFILE = $origUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
