# Hermetic tests for the stop-all sentinel contract in tools/global-pause.ps1 (T1085 / #1061).
# Run with either edition:
#   pwsh -NoProfile -File tools/global-pause-stopall-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/global-pause-stopall-tests.ps1
# Exit code 0 = all pass, 1 = at least one failure.
param()
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
}
$gp = Join-Path $repoRoot 'tools\global-pause.ps1'

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('global-pause-stopall-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$sa = Join-Path $work 'stop-all.json'
$gpState = Join-Path $work 'global-pause.json'
$baseArgs = @('-StopAllPath', $sa, '-StatePath', $gpState)

function Invoke-GP {
    param([string[]]$Arguments = @())
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gp) + $Arguments
    # Child stderr (fail-closed diagnostics) is expected output, not a test-abort.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & powershell @all 2>&1 }
    finally { $ErrorActionPreference = $prevEap }
    $code = $LASTEXITCODE
    $text = (@($out | ForEach-Object { [string]$_ }) -join "`n")
    return [pscustomobject]@{ Code = $code; Out = $text }
}

function Read-State {
    return (Get-Content -LiteralPath $sa -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-FileText {
    param([string]$Path)
    $v = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
    if ($null -eq $v) { return '' }
    return [string]$v
}

try {
    # --- G1: absent marker reads as clear, creates nothing
    $r = Invoke-GP (@('-ReadStopAll') + $baseArgs)
    Assert 'G1 read absent: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G1 read absent: reports clear' ($r.Out -match 'STOP-ALL clear') "out=$($r.Out)"
    Assert 'G1 read absent: no file created' (-not (Test-Path -LiteralPath $sa))

    # --- G2: set writes active=true + reason + time (UTC ISO-8601)
    $t1 = '2026-01-02T03:04:05Z'
    $r = Invoke-GP (@('-StopAll', '-Reason', 'owner stop-all test', '-Now', $t1) + $baseArgs)
    Assert 'G2 set: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G2 set: file written' (Test-Path -LiteralPath $sa)
    $st = Read-State
    Assert 'G2 set: active true' ($st.active -eq $true)
    Assert 'G2 set: reason recorded' ($st.reason -eq 'owner stop-all test') "got=$($st.reason)"
    Assert 'G2 set: setAt recorded from -Now' ($st.setAt -eq '2026-01-02T03:04:05.0000000+00:00') "got=$($st.setAt)"

    # --- G3: repeated set is idempotent (no state change without -Force)
    $t2 = '2026-01-02T05:06:07Z'
    $r = Invoke-GP (@('-StopAll', '-Reason', 'second reason', '-Now', $t2) + $baseArgs)
    Assert 'G3 repeat set: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G3 repeat set: reports already active' ($r.Out -match 'Already STOP-ALL active') "out=$($r.Out)"
    $st = Read-State
    Assert 'G3 repeat set: reason unchanged' ($st.reason -eq 'owner stop-all test') "got=$($st.reason)"
    Assert 'G3 repeat set: setAt unchanged' ($st.setAt -eq '2026-01-02T03:04:05.0000000+00:00') "got=$($st.setAt)"

    # --- G4: -Force rewrites reason/time
    $r = Invoke-GP (@('-StopAll', '-Force', '-Reason', 'forced reason', '-Now', $t2) + $baseArgs)
    Assert 'G4 forced set: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    $st = Read-State
    Assert 'G4 forced set: reason updated' ($st.reason -eq 'forced reason') "got=$($st.reason)"
    Assert 'G4 forced set: setAt updated' ($st.setAt -eq '2026-01-02T05:06:07.0000000+00:00') "got=$($st.setAt)"

    # --- G5: read active exits 4 and reports reason/setAt
    $r = Invoke-GP (@('-ReadStopAll') + $baseArgs)
    Assert 'G5 read active: exit 4' ($r.Code -eq 4) "code=$($r.Code) out=$($r.Out)"
    Assert 'G5 read active: reports ACTIVE + reason' ($r.Out -match 'STOP-ALL ACTIVE' -and $r.Out -match 'forced reason') "out=$($r.Out)"
    Assert 'G5 read active: reports setAt' ($r.Out -match '2026-01-02T05:06:07') "out=$($r.Out)"

    # --- G6: clear writes active=false + clearedAt (reason retained for audit)
    $t3 = '2026-01-02T07:08:09Z'
    $r = Invoke-GP (@('-ClearStopAll', '-Now', $t3) + $baseArgs)
    Assert 'G6 clear: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    $st = Read-State
    Assert 'G6 clear: active false' ($st.active -eq $false)
    Assert 'G6 clear: clearedAt recorded' ($st.clearedAt -eq '2026-01-02T07:08:09.0000000+00:00') "got=$($st.clearedAt)"
    Assert 'G6 clear: clearedReason retained' ($st.clearedReason -eq 'forced reason') "got=$($st.clearedReason)"

    # --- G7: read clear exits 0
    $r = Invoke-GP (@('-ReadStopAll') + $baseArgs)
    Assert 'G7 read clear: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G7 read clear: clear output' ($r.Out -match 'STOP-ALL clear') "out=$($r.Out)"

    # --- G8: clear when already clear is idempotent (no rewrite)
    $r = Invoke-GP (@('-ClearStopAll', '-Now', '2026-01-02T09:00:00Z') + $baseArgs)
    Assert 'G8 repeat clear: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G8 repeat clear: reports not active' ($r.Out -match 'not active') "out=$($r.Out)"
    $st = Read-State
    Assert 'G8 repeat clear: clearedAt unchanged' ($st.clearedAt -eq '2026-01-02T07:08:09.0000000+00:00') "got=$($st.clearedAt)"

    # --- G9: corrupt / malformed markers fail closed on read
    $badCases = @(
        @{ Name = 'corrupt json'; Text = '{not valid json' },
        @{ Name = 'empty'; Text = '' },
        @{ Name = 'missing active'; Text = '{"reason":"x"}' },
        @{ Name = 'non-boolean active'; Text = '{"active":"yes"}' }
    )
    foreach ($bc in $badCases) {
        [System.IO.File]::WriteAllText($sa, $bc.Text, (New-Object System.Text.UTF8Encoding($false)))
        $r = Invoke-GP (@('-ReadStopAll') + $baseArgs)
        Assert "G9 read $($bc.Name): exit 2 fail closed" ($r.Code -eq 2) "code=$($r.Code) out=$($r.Out)"
        Assert "G9 read $($bc.Name): reports unreadable/corrupt" ($r.Out -match 'fail closed') "out=$($r.Out)"
        $r = Invoke-GP (@('-ClearStopAll') + $baseArgs)
        Assert "G9 clear $($bc.Name): exit 2, not cleared" ($r.Code -eq 2 -and (Get-FileText $sa) -eq $bc.Text) "code=$($r.Code)"
        $r = Invoke-GP (@('-StopAll', '-Reason', 'x') + $baseArgs)
        Assert "G9 set $($bc.Name): exit 2 without -Force" ($r.Code -eq 2 -and (Get-FileText $sa) -eq $bc.Text) "code=$($r.Code)"
    }

    # --- G10: -Force recovers a corrupt marker
    [System.IO.File]::WriteAllText($sa, '{corrupt', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-GP (@('-StopAll', '-Force', '-Reason', 'recovered', '-Now', $t1) + $baseArgs)
    Assert 'G10 forced set over corrupt: exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Out)"
    $st = Read-State
    Assert 'G10 forced set over corrupt: active true + reason' ($st.active -eq $true -and $st.reason -eq 'recovered')

    # --- G11: at most one stop-all mode per invocation
    $r = Invoke-GP (@('-StopAll', '-ClearStopAll') + $baseArgs)
    Assert 'G11 conflicting modes: non-zero exit' ($r.Code -ne 0) "code=$($r.Code) out=$($r.Out)"
    Assert 'G11 conflicting modes: error names the options' ($r.Out -match 'at most one') "out=$($r.Out)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }; exit 1 }
exit 0
