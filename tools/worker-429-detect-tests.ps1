#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-429-detect.ps1')

$pass = 0; $fail = 0
function Assert-True($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }

# detection on simulated 429
$r = [pscustomobject]@{ StatusCode = 429 }
Assert-True (Test-Worker429Response -Response $r) 'status 429 detected'
Assert-True (Test-Worker429Response -Body 'HTTP 429 rate limit') 'body 429 detected'
Assert-True (-not (Test-Worker429Response -Body 'ok')) 'non-429 not detected'

# recording
$journal = Join-Path $PSScriptRoot 'worker-429-events.jsonl'
if (Test-Path $journal) { Remove-Item $journal }
$evt = Record-Worker429Event -TaskId 'T1' -SessionId 'ses-abc' -Model 'm' -Worktree 'w' -Source 'dispatch'
Assert-True ($evt.kind -eq 'http-429') 'event kind'
$evs = Get-Worker429Events
Assert-True ($evs.Count -eq 1) 'one recorded'
Assert-True ($evs[0].sessionId -eq 'ses-abc') 'session recorded'

Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
