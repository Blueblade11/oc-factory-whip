#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic hygiene tests for T506 / #655 (dispatch-turbo runtime state must not ship).

.DESCRIPTION
    Verifies that tools/dispatch-turbo.json is not tracked by git, that the
    runtime-state artifacts written by the dispatch gate family are git-ignored
    (while source policy files stay tracked), and that dispatch-gate.ps1 fails
    closed when the turbo policy file is ABSENT: no turbo-ON short-circuit, and
    normal throttle/queue evaluation with the helper scripts present.

    All runtime fixtures live in a temp directory; no live config, deployed dir
    or process is touched. Runs under both Windows PowerShell 5.1 and PowerShell 7.

    Run with either edition:
      pwsh -NoProfile -File tools/turbo-state-hygiene-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/turbo-state-hygiene-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$gate = Join-Path $root 'dispatch-gate.ps1'
if (-not (Test-Path -LiteralPath $gate)) { Write-Error "missing $gate"; exit 2 }

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Gate {
    param([string[]]$ArgList, [string]$Exe = $hostExe)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($ArgList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"','\"') + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

$work = Join-Path $env:TEMP ('turbo-state-hygiene-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$now = '2026-12-22T10:00:00Z'

try {
    # ========================================================================
    Write-Host 'A. repo tracking / gitignore hygiene'
    $tracked = (& git ls-files -- 'tools/dispatch-turbo.json' 2>&1 | Out-String).Trim()
    $gitExit = $LASTEXITCODE
    Assert 'A1 tools/dispatch-turbo.json is not tracked by git' ($gitExit -eq 0 -and [string]::IsNullOrWhiteSpace($tracked)) "tracked='$tracked'"

    $null = (& git check-ignore -q 'tools/dispatch-turbo.json' 2>&1)
    Assert 'A2 tools/dispatch-turbo.json is git-ignored' ($LASTEXITCODE -eq 0)

    foreach ($artifact in @(
        'tools/dispatch-baseline.json',
        'tools/dispatch-gate-state.json',
        'tools/dispatch-queue.json',
        'tools/dispatch-telemetry-cache.json'
    )) {
        $null = (& git check-ignore -q $artifact 2>&1)
        Assert "A3 runtime artifact ignored: $artifact" ($LASTEXITCODE -eq 0)
    }

    $null = (& git check-ignore -q 'tools/dispatch-exempt.json' 2>&1)
    Assert 'A4 source policy tools/dispatch-exempt.json is NOT ignored' ($LASTEXITCODE -ne 0)

    # ========================================================================
    Write-Host 'B. absent turbo policy -> fail-closed default (no turbo ON)'
    # Guaranteed absent via explicit -TurboPolicyPath in an isolated temp dir.
    $policy = Join-Path $work 'dispatch-turbo.json'
    Assert 'B1 fixture turbo policy is absent' (-not (Test-Path -LiteralPath $policy))
    $state = Join-Path $work 'gate-state.json'
    $queue = Join-Path $work 'gate-queue.json'
    $baseline = Join-Path $work 'gate-baseline.json'
    $common = @('-StatePath', $state, '-QueuePath', $queue, '-BaselinePath', $baseline, '-Now', $now, '-NoRecord', '-TurboPolicyPath', $policy, '-Json')
    $saturated = @('-CpuPercent', '99', '-WaveThreads', '999', '-WaveProcs', '99', '-LogicalCpus', '28')

    $r = Invoke-Gate -ArgList (@('-File', $gate) + $common + $saturated)
    $j = $r.Stdout | ConvertFrom-Json
    Assert 'B2 absent turbo policy + saturation -> HOLD exit 2 (no silent turbo-ON)' ($r.ExitCode -eq 2 -and $j.verdict -eq 'HOLD' -and (-not $j.turbo)) "exit=$($r.ExitCode) verdict=$($j.verdict) reason=$($j.reason)"
    Assert 'B3 absent turbo policy + saturation -> throttle reason, no TURBO banner' ($r.Stdout -notmatch '"turbo"\s*:\s*true' -and $r.Stderr -notmatch '\[TURBO\]' -and $j.reason -match 'CPU|wave|load') "reason=$($j.reason)"

    $rTxt = Invoke-Gate -ArgList (@('-File', $gate) + @('-StatePath', $state, '-QueuePath', $queue, '-BaselinePath', $baseline, '-Now', $now, '-NoRecord', '-TurboPolicyPath', $policy) + $saturated)
    Assert 'B4 absent turbo policy + saturation -> text output has no [TURBO] banner' ($rTxt.Stdout -notmatch '\[TURBO\]' -and $rTxt.Stdout -match '\[HOLD\]') "exit=$($rTxt.ExitCode)"

    # ========================================================================
    Write-Host 'C. absent turbo policy -> normal throttle / queue evaluation'
    $light = @('-CpuPercent', '5', '-WaveThreads', '4', '-WaveProcs', '0', '-LogicalCpus', '28', '-PagesInputPerSec', '20', '-AvailableMB', '24000', '-TotalMB', '32000', '-MemoryCompressionMB', '0')
    $r = Invoke-Gate -ArgList (@('-File', $gate) + $common + $light)
    $j = $r.Stdout | ConvertFrom-Json
    Assert 'C1 absent turbo policy + light load -> GO exit 0 via throttle' ($r.ExitCode -eq 0 -and $j.verdict -eq 'GO' -and (-not $j.turbo)) "exit=$($r.ExitCode) verdict=$($j.verdict)"
    Assert 'C2 throttle output present (helpers evaluated, not short-circuited)' ($null -ne $j.consecutiveHighSamples -and $null -ne $j.statePath -and ($j.PSObject.Properties.Name -notcontains 'taskAgnostic')) "keys=$($j.PSObject.Properties.Name -join ',')"

    $r = Invoke-Gate -ArgList (@('-File', $gate) + $common + @('-QueueStatus'))
    $j = $r.Stdout | ConvertFrom-Json
    Assert 'C3 absent turbo policy + -QueueStatus -> queue helper evaluated' ($r.ExitCode -eq 0 -and $j.queueDepth -eq 0 -and (-not $j.turbo)) "exit=$($r.ExitCode) queueDepth=$($j.queueDepth)"

    # ========================================================================
    Write-Host 'D. PS5.1 / PS7 parity with absent turbo policy'
    $otherHost = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    } else {
        $c = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    if ($otherHost) {
        $satArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gate) + $common + $saturated
        $r1 = Invoke-Gate -ArgList $satArgs -Exe $hostExe
        $r2 = Invoke-Gate -ArgList $satArgs -Exe $otherHost
        Assert 'D1 absent turbo policy -> HOLD parity across PS editions' ($r1.ExitCode -eq 2 -and $r2.ExitCode -eq 2 -and $r1.Stdout -eq $r2.Stdout -and $r1.Stdout -notmatch '"turbo"\s*:\s*true') "hostExit=$($r1.ExitCode) otherExit=$($r2.ExitCode)"

        $lightArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gate) + $common + $light
        $r1 = Invoke-Gate -ArgList $lightArgs -Exe $hostExe
        $r2 = Invoke-Gate -ArgList $lightArgs -Exe $otherHost
        Assert 'D2 absent turbo policy -> GO parity across PS editions' ($r1.ExitCode -eq 0 -and $r2.ExitCode -eq 0 -and $r1.Stdout -eq $r2.Stdout -and $r1.Stdout -notmatch '"turbo"\s*:\s*true') "hostExit=$($r1.ExitCode) otherExit=$($r2.ExitCode)"
    } else {
        Write-Host '  SKIP  D1/D2 other PowerShell edition (not installed)'
    }

    # ========================================================================
    Write-Host 'E. repo default turbo policy path (when absent in this checkout)'
    $defaultPath = Join-Path $root 'dispatch-turbo.json'
    if (-not (Test-Path -LiteralPath $defaultPath)) {
        $defaultCommon = @('-StatePath', $state, '-QueuePath', $queue, '-BaselinePath', $baseline, '-Now', $now, '-NoRecord', '-Json')
        $r = Invoke-Gate -ArgList (@('-File', $gate) + $defaultCommon + $saturated)
        $j = $r.Stdout | ConvertFrom-Json
        Assert 'E1 default tools/dispatch-turbo.json absent -> HOLD (fail closed)' ($r.ExitCode -eq 2 -and $j.verdict -eq 'HOLD' -and (-not $j.turbo)) "exit=$($r.ExitCode) verdict=$($j.verdict)"
    } else {
        Write-Host '  SKIP  E1 machine-local ignored tools/dispatch-turbo.json present in worktree'
    }

    foreach ($f in @($gate, $PSCommandPath)) {
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
        Assert "E parses: $(Split-Path -Leaf $f)" (@($errors).Count -eq 0) ((@($errors) | ForEach-Object { $_.Message }) -join '; ')
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
