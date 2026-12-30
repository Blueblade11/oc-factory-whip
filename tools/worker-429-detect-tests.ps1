#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-429-detect.ps1')

# Hermetic home (T1105 integration): keep the host OpenCode spend DB and repo
# rotation state out of the selector invocation triggered by Classify-Failure.
$origUserProfile = $env:USERPROFILE
$origRotationState = $env:WORKER_ROTATION_STATE_PATH
$fakeHome = Join-Path $env:TEMP ('worker-429-home-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $fakeHome | Out-Null
$env:USERPROFILE = $fakeHome
$env:WORKER_ROTATION_STATE_PATH = Join-Path $fakeHome 'rotation.json'

$pass = 0; $fail = 0
function Assert-True($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }

# detection on simulated 429
$r = [pscustomobject]@{ StatusCode = 429 }
Assert-True (Test-Worker429Response -Response $r) 'status 429 detected'
Assert-True (Test-Worker429Response -Body 'HTTP 429 rate limit') 'body 429 detected'
Assert-True (-not (Test-Worker429Response -Body 'ok')) 'non-429 not detected'

# Status (not StatusCode)
$r2 = [pscustomobject]@{ Status = 429 }
Assert-True (Test-Worker429Response -Response $r2) 'Status property detected'

# each body pattern
foreach ($p in @('rate limit','quota exceeded','too many requests','usage limit','429')) {
    Assert-True (Test-Worker429Response -Body $p) "body pattern: $p"
}

# null-response + body-only
Assert-True (Test-Worker429Response -Response $null -Body 'rate limit') 'null response body-only detected'
Assert-True (-not (Test-Worker429Response -Response $null -Body 'ok')) 'null response non-429 not detected'

# non-429 numeric status records nothing (detection false)
$r500 = [pscustomobject]@{ StatusCode = 500 }
Assert-True (-not (Test-Worker429Response -Response $r500 -Body 'server error')) 'non-429 status not detected'

# D-224 (#1064): swap-eligible provider error classes
Assert-True ((Get-WorkerSwapErrorClass -ErrMessage 'OpenCode Go is active. Switch to an OpenCode Go model to keep going.') -eq 'provider.go-active') 'class: go-active'
Assert-True ((Get-WorkerSwapErrorClass -ErrType 'provider.go-active') -eq 'provider.go-active') 'class: go-active by type'
Assert-True ((Get-WorkerSwapErrorClass -ErrMessage 'Provider rejected this request') -eq 'provider.rejected') 'class: rejected'
Assert-True ((Get-WorkerSwapErrorClass -ErrMessage 'Upstream model provider is temporarily unavailable') -eq 'provider.unavailable') 'class: unavailable'
Assert-True ((Get-WorkerSwapErrorClass -ErrMessage 'provider health probe skipped; cached provider_health used') -eq 'provider.health-probe-skipped') 'class: health-probe-skipped'
Assert-True ((Get-WorkerSwapErrorClass -ErrStatus '429' -ErrMessage 'rate limit') -eq 'rate-limit') 'class: rate-limit'
Assert-True ($null -eq (Get-WorkerSwapErrorClass -ErrMessage 'internal server error')) 'class: unknown error ignored'
foreach ($p in @('OpenCode Go is active. Switch to an OpenCode Go model', 'Provider rejected this request', 'Upstream model provider is temporarily unavailable', 'provider health probe skipped')) {
    Assert-True (Test-Worker429Response -Body $p) "swap-eligible body detected: $p"
}

# recording
$journal = Join-Path $env:TEMP 'worker-429-events-test.jsonl'
if (Test-Path $journal) { Remove-Item $journal }
$evt = Record-Worker429Event -TaskId 'T1' -SessionId 'ses-abc' -Model 'm' -Worktree 'w' -Source 'dispatch' -JournalPath $journal
Assert-True ($evt.kind -eq 'http-429') 'event kind'
$evs = @(Get-Worker429Events -JournalPath $journal)
Assert-True ($evs.Count -eq 1) 'one recorded'
Assert-True ($evs[0].sessionId -eq 'ses-abc') 'session recorded'

# multi-event append
Record-Worker429Event -TaskId 'T2' -SessionId 'ses-def' -Model 'm' -Worktree 'w' -Source 'dispatch' -JournalPath $journal | Out-Null
$evs2 = Get-Worker429Events -JournalPath $journal
Assert-True ($evs2.Count -eq 2) 'multi-event append'

# integration: wired dispatch path records an event
$ijournal = Join-Path $env:TEMP 'worker-429-integration.jsonl'
if (Test-Path $ijournal) { Remove-Item $ijournal }
$env:WORKER_429_JOURNAL_PATH = $ijournal
. (Join-Path $PSScriptRoot 'worker-dispatch-retry.ps1')
$err = [pscustomobject]@{ status = '429'; type = ''; message = 'rate limit' }
Classify-Failure -Err $err | Out-Null
$iev = Get-Worker429Events -JournalPath $ijournal
Assert-True ($iev.Count -ge 1) 'integration: event recorded via wired path'

Write-Host "PASS=$pass FAIL=$fail"
if (Test-Path $journal) { Remove-Item $journal }
if (Test-Path $ijournal) { Remove-Item $ijournal }
$env:USERPROFILE = $origUserProfile
$env:WORKER_ROTATION_STATE_PATH = $origRotationState
if ($fail -gt 0) { exit 1 } else { exit 0 }
