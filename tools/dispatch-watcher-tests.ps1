#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic tests for tools/dispatch-watcher.ps1 (T542 / #712).
#>
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Watcher = Join-Path $PSScriptRoot 'dispatch-watcher.ps1'
$TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dispatch-watcher-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

$script:Pass = 0
$script:Fail = 0

function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        $script:Pass++
        Write-Host "  PASS  $Name"
    } else {
        $script:Fail++
        Write-Host "  FAIL  $Name"
    }
}

function New-FakeGate {
    param([string]$Name, [string]$Json, [int]$ExitCode)
    $p = Join-Path $TempDir $Name
    @(
        '$out = @''',
        $Json,
        '''@',
        'Write-Output $out',
        "exit $ExitCode"
    ) | Set-Content -LiteralPath $p -Encoding UTF8
    return $p
}

function New-FakeQueue {
    param([string]$Name, [object[]]$Tickets)
    $p = Join-Path $TempDir $Name
    [ordered]@{ schemaVersion = 1; sequence = @($Tickets).Count; tickets = @($Tickets) } |
        ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p -Encoding UTF8
    return $p
}

function Invoke-Watcher {
    param([string[]]$WatcherArgs)
    $out = & pwsh -NoProfile -File $Watcher @WatcherArgs 2>&1 | Out-String
    return [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
}

try {
    Write-Host '=== dispatch-watcher deterministic tests ==='

    $holdJson = '{"at":"2026-12-25T10:00:00Z","verdict":"HOLD","released":[],"queueDepth":1,"reason":"CPU load 90% >= threshold 75%"}'
    $gateHold = New-FakeGate -Name 'gate-hold.ps1' -Json $holdJson -ExitCode 2
    $q = New-FakeQueue -Name 'queue.json' -Tickets @([ordered]@{ seq = 1; id = 'T999-verifier'; ticket = 'T999-verifier'; childKind = 'standard'; priority = 1; timestamp = '2026-12-25T10:00:00Z'; briefHash = '' })
    $marker = Join-Path $TempDir 'T999-verifier-released.marker'

    $r = Invoke-Watcher -WatcherArgs @('-Once', '-Ticket', 'T999-verifier', '-GatePath', $gateHold, '-QueuePath', $q, '-MarkerPath', $marker, '-Json')
    Assert-True ($r.ExitCode -eq 2) 'W1: HOLD exits 2'
    Assert-True ($r.Output -match '"verdict":"HOLD"') 'W2: HOLD emits HOLD verdict JSON'
    Assert-True ($r.Output -match '"gateVerdict":"HOLD"') 'W3: HOLD propagates real gate verdict'
    Assert-True (-not (Test-Path -LiteralPath $marker)) 'W4: HOLD writes no marker'

    $goJson = '{"at":"2026-12-25T10:05:00Z","verdict":"GO","released":["T999-verifier"],"queueDepth":0}'
    $gateGo = New-FakeGate -Name 'gate-go.ps1' -Json $goJson -ExitCode 0
    $r = Invoke-Watcher -WatcherArgs @('-Once', '-Ticket', 'T999-verifier', '-GatePath', $gateGo, '-QueuePath', $q, '-MarkerPath', $marker, '-Json')
    Assert-True ($r.ExitCode -eq 0) 'W5: GO/released exits 0'
    Assert-True ($r.Output -match '"verdict":"RELEASED"') 'W6: GO emits RELEASED verdict JSON'
    Assert-True (Test-Path -LiteralPath $marker) 'W7: GO writes marker file'
    $markerObj = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
    Assert-True ($markerObj.ticket -eq 'T999-verifier') 'W8: marker carries ticket id'
    Assert-True ($markerObj.verdict -eq 'GO') 'W9: marker carries GO verdict'

    # Head protection: a lower-priority -Ticket must not consume the higher-priority head.
    $q2 = New-FakeQueue -Name 'queue2.json' -Tickets @(
        [ordered]@{ seq = 1; id = 'T022imp'; ticket = 'T022imp'; childKind = 'standard'; priority = 0; timestamp = '2026-12-25T09:00:00Z'; briefHash = '' },
        [ordered]@{ seq = 2; id = 'T999-verifier'; ticket = 'T999-verifier'; childKind = 'standard'; priority = 1; timestamp = '2026-12-25T10:00:00Z'; briefHash = '' }
    )
    $marker2 = Join-Path $TempDir 'other-released.marker'
    $r = Invoke-Watcher -WatcherArgs @('-Once', '-Ticket', 'T022imp', '-GatePath', $gateHold, '-QueuePath', $q2, '-MarkerPath', $marker2, '-Json')
    Assert-True ($r.ExitCode -eq 2) 'W10: non-head ticket HOLDs without dequeue'
    Assert-True ($r.Output -match '"head":"T999-verifier"') 'W11: reports higher-priority queue head'
    Assert-True (-not (Test-Path -LiteralPath $marker2)) 'W12: non-head ticket writes no marker'

    Write-Host "`nResults: $script:Pass passed, $script:Fail failed"
    if ($script:Fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
}
