$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pass = 0; $fail = 0
function Assert($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }

$tmpDir = Join-Path $env:TEMP "t547-$PID"
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
$stubSelector = Join-Path $tmpDir "stub-selector.ps1"
$marker = Join-Path $tmpDir "marker.txt"
$rotState = Join-Path $tmpDir "rot.json"
'{"schema_version":"1.0","cursor":0}' | Set-Content -Path $rotState -Encoding UTF8
@"
`$argsLine = (`$args -join ' ')
Set-Content -Path '$marker' -Value `$argsLine -Encoding UTF8
`$idx = [Array]::IndexOf(`$args, '-RotationStatePath')
if (`$idx -ge 0 -and (`$idx + 1) -lt `$args.Count) {
  `$p = `$args[`$idx + 1]
  if (Test-Path `$p) {
    `$o = Get-Content `$p | ConvertFrom-Json
    `$o.cursor = [int]`$o.cursor + 1
    `$o | ConvertTo-Json | Set-Content -Path `$p -Encoding UTF8
  }
}
Write-Output '{"selected_model":"rotated-model-x"}'
exit 0
"@ | Set-Content -Path $stubSelector -Encoding UTF8

$env:WORKER_SWAP_SELECTOR = $stubSelector
$env:WORKER_ROTATION_STATE_PATH = $rotState
$journal = Join-Path $tmpDir "journal.jsonl"
$env:WORKER_429_JOURNAL_PATH = $journal
"" | Set-Content -Path $journal -Encoding UTF8

. (Join-Path $root 'tools\worker-dispatch-retry.ps1') 2>&1 | Out-Null

# Build simulated 429 error
$errObj = [pscustomobject]@{ status = '429'; type = 'rate_limit'; message = 'HTTP 429'; model = 'failed-model-y' }

# TEST 1
$before = (Get-Content $rotState | ConvertFrom-Json).cursor
$ret = Classify-Failure $errObj
$after = (Get-Content $rotState | ConvertFrom-Json).cursor
Assert (Test-Path $marker) "TEST1: stub selector invoked"
$markerContent = Get-Content $marker -Raw
Assert ($markerContent -match 'failed-model-y') "TEST1: stub received failed-model-y"
Assert ($markerContent -match '-ExcludeModel') "TEST1: stub received -ExcludeModel"
Assert ($after -gt $before) "TEST1: cursor strictly advanced ($before -> $after)"
# journal check
$journalText = Get-Content $journal -Raw
Assert ($journalText -match 'swap-model') "TEST1: journal contains swap-model record"

# TEST 2: no duplicate sessions - Classify-Failure returns classification, not spawn handle
Assert ($ret.classification -eq 'provider.rate-limit') "TEST2: returns rate-limit classification (no spawn handle)"

# TEST 3: exclusion/pin boundary
Assert ($markerContent -match '-ExcludeModel\s+failed-model-y') "TEST3: failed model passed via -ExcludeModel"

# cleanup
Remove-Item $env:WORKER_SWAP_SELECTOR -ErrorAction SilentlyContinue | Out-Null
$env:WORKER_SWAP_SELECTOR = $null
$env:WORKER_ROTATION_STATE_PATH = $null
$env:WORKER_429_JOURNAL_PATH = $null

Write-Host "RESULTS: $pass passed, $fail failed"
exit $(if ($fail -eq 0) { 0 } else { 1 })