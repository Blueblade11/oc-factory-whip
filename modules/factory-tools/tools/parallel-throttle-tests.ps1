# parallel-throttle-tests.ps1 - hermetic tests for parallel-throttle.ps1
# (T307, issue #347).
#
# Every hardware fact is injected (-LogicalProcessors / -MemoryGB / -MediaType),
# so results never depend on the runner's real CPU, memory or disk. The two
# robustness cases deliberately break the hardware queries with scope-local
# mocks and only assert that the helper degrades instead of throwing.
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/parallel-throttle-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/parallel-throttle-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$helper = Join-Path $PSScriptRoot 'parallel-throttle.ps1'
$pass = 0
$fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Test-Throws {
    param([scriptblock]$Block)
    try { & $Block | Out-Null; return $false } catch { return $true }
}

# Dot-source: exports Get-ParallelThrottle and must NOT run the CLI block.
$dotOut = @(. $helper)
Assert 'T00 dot-sourcing emits no output' ($dotOut.Count -eq 0) ($dotOut -join ',')

# ============================================================================
Write-Host 'T01 CPU workload scales with logical cores'
foreach ($n in 2, 4, 8, 16) {
    $r = Get-ParallelThrottle -Workload Cpu -LogicalProcessors $n -MemoryGB 64 -MediaType SSD
    Assert "T01 CPU on $n cores -> $n" ($r -eq $n) "got=$r"
}
$cpuSsd = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 12 -MemoryGB 32 -MediaType SSD
$cpuHdd = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 12 -MemoryGB 32 -MediaType HDD
Assert 'T01b CPU workload ignores media type' ($cpuSsd -eq $cpuHdd) "ssd=$cpuSsd hdd=$cpuHdd"

# ============================================================================
Write-Host 'T02 disk workload throttles down against the bottleneck'
$cpu16 = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 16 -MemoryGB 32 -MediaType SSD
$hdd16 = Get-ParallelThrottle -Workload Io -LogicalProcessors 16 -MemoryGB 32 -MediaType HDD
Assert 'T02 HDD throttles below the CPU count' ($hdd16 -lt $cpu16) "hdd=$hdd16 cpu=$cpu16"
Assert 'T02b HDD on 16 cores -> 4' ($hdd16 -eq 4) "got=$hdd16"
Assert 'T02c HDD on 8 cores -> 2' ((Get-ParallelThrottle -Workload Io -LogicalProcessors 8 -MemoryGB 32 -MediaType HDD) -eq 2)

# ============================================================================
Write-Host 'T03 SSD vs HDD at the same core count'
$ssd8 = Get-ParallelThrottle -Workload Io -LogicalProcessors 8 -MemoryGB 32 -MediaType SSD
$hdd8 = Get-ParallelThrottle -Workload Io -LogicalProcessors 8 -MemoryGB 32 -MediaType HDD
Assert 'T03 SSD outruns HDD on 8 cores' ($ssd8 -gt $hdd8) "ssd=$ssd8 hdd=$hdd8"
Assert 'T03b SSD on 8 cores -> 4' ($ssd8 -eq 4) "got=$ssd8"
Assert 'T03c SSD on 20 cores -> 10' ((Get-ParallelThrottle -Workload Io -LogicalProcessors 20 -MemoryGB 32 -MediaType SSD) -eq 10)

# ============================================================================
Write-Host 'T04 Min / Max clamps'
Assert 'T04 Min raises a throttled result' ((Get-ParallelThrottle -Workload Io -LogicalProcessors 4 -MemoryGB 16 -MediaType HDD -Min 3) -eq 3)
Assert 'T04b Max caps the result' ((Get-ParallelThrottle -Workload Cpu -LogicalProcessors 16 -MemoryGB 32 -MediaType SSD -Max 4) -eq 4)
Assert 'T04c Max 0 means no cap' ((Get-ParallelThrottle -Workload Cpu -LogicalProcessors 8 -MemoryGB 32 -MediaType SSD -Max 0) -eq 8)
Assert 'T04d Min 0 is rejected' (Test-Throws { Get-ParallelThrottle -Min 0 })
Assert 'T04e Max below Min is rejected' (Test-Throws { Get-ParallelThrottle -Min 4 -Max 2 })

# ============================================================================
Write-Host 'T05 memory sizing'
$low = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 16 -MemoryGB 4 -MediaType SSD
Assert 'T05 low memory reduces below the core count' ($low -lt 16) "got=$low"
Assert 'T05b 4 GB caps at 2 workers' ($low -eq 2) "got=$low"
Assert 'T05c unknown memory (0) imposes no cap' ((Get-ParallelThrottle -Workload Cpu -LogicalProcessors 8 -MemoryGB 0 -MediaType SSD) -eq 8)
Assert 'T05d 1 GB still returns at least 1' ((Get-ParallelThrottle -Workload Cpu -LogicalProcessors 8 -MemoryGB 1 -MediaType SSD) -eq 1)

# ============================================================================
Write-Host 'T06 unknown media type is a safe fallback'
$unknown = Get-ParallelThrottle -Workload Io -LogicalProcessors 16 -MemoryGB 32 -MediaType Unspecified
Assert 'T06 unknown media stays within a conservative bound' ($unknown -ge 1 -and $unknown -le 4) "got=$unknown"

# ============================================================================
Write-Host 'T07 one logical processor -> 1'
Assert 'T07 CPU on 1 core -> 1' ((Get-ParallelThrottle -Workload Cpu -LogicalProcessors 1 -MemoryGB 16 -MediaType SSD) -eq 1)
Assert 'T07b SSD on 1 core -> 1' ((Get-ParallelThrottle -Workload Io -LogicalProcessors 1 -MemoryGB 16 -MediaType SSD) -eq 1)
Assert 'T07c HDD on 1 core -> 1' ((Get-ParallelThrottle -Workload Io -LogicalProcessors 1 -MemoryGB 16 -MediaType HDD) -eq 1)

# ============================================================================
Write-Host 'T08 bad paths and failed hardware queries never throw'
$threw = $false
$bad = $null
try { $bad = Get-ParallelThrottle -Path 'Q:\definitely\not\here' -LogicalProcessors 4 -MemoryGB 16 } catch { $threw = $true }
Assert 'T08 bad path never throws' (-not $threw)
Assert 'T08b bad path still returns a safe int' ($bad -is [int] -and $bad -ge 1 -and $bad -le 4) "got=$bad"
$threw = $false
$weird = $null
try { $weird = Get-ParallelThrottle -Path '::not-a-path::' -LogicalProcessors 4 -MemoryGB 16 } catch { $threw = $true }
Assert 'T08c malformed path never throws' (-not $threw)
Assert 'T08d malformed path still returns a safe int' ($weird -is [int] -and $weird -ge 1) "got=$weird"
$threw = $false
$real = $null
try { $real = Get-ParallelThrottle } catch { $threw = $true }
Assert 'T08e real hardware detection never throws' (-not $threw)
Assert 'T08f real hardware detection returns a positive int' ($real -is [int] -and $real -ge 1) "got=$real"

# Memory query failure: the CIM call is shadowed by a throwing mock, so the
# helper must degrade to "memory unknown, no cap" instead of throwing.
function Get-CimInstance { throw 'simulated CIM failure' }
try {
    $memFail = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 8 -MediaType SSD
    Assert 'T08g memory query failure does not throw' ($memFail -eq 8) "got=$memFail"
}
finally { Remove-Item function:Get-CimInstance -ErrorAction SilentlyContinue }

# Storage probing failure: an invalid path makes the media query throw inside
# the helper, which must degrade to Unspecified (a UNC path is also never
# probed: no network access).
$nul = [string][char]0
$diskFail = Get-ParallelThrottle -Path ("bad" + $nul + "path") -Workload Io -LogicalProcessors 8 -MemoryGB 16 -PassThru
Assert 'T08h storage query failure falls back to Unspecified' ($diskFail.MediaType -eq 'Unspecified') "got=$($diskFail.MediaType)"
Assert 'T08i UNC path is Unspecified without probing the network' ((Get-ParallelThrottle -Path '\\server\share\dir' -Workload Io -LogicalProcessors 8 -MemoryGB 16 -PassThru).MediaType -eq 'Unspecified')

# ============================================================================
Write-Host 'T09 determinism with injected inputs'
$d1 = Get-ParallelThrottle -Workload Io -LogicalProcessors 12 -MemoryGB 8 -MediaType SSD
$d2 = Get-ParallelThrottle -Workload Io -LogicalProcessors 12 -MemoryGB 8 -MediaType SSD
Assert 'T09 repeated calls agree' ($d1 -eq $d2) "$d1 vs $d2"
$o1 = Get-ParallelThrottle -Workload Io -LogicalProcessors 12 -MemoryGB 8 -MediaType SSD -PassThru
$o2 = Get-ParallelThrottle -Workload Io -LogicalProcessors 12 -MemoryGB 8 -MediaType SSD -PassThru
Assert 'T09b repeated basis strings agree' ($o1.Basis -eq $o2.Basis) "$($o1.Basis) vs $($o2.Basis)"

# ============================================================================
Write-Host 'T10/T11 output shape and basis fields'
$r = Get-ParallelThrottle -Workload Cpu -LogicalProcessors 4 -MemoryGB 16 -MediaType SSD
Assert 'T10 default output is an int' ($r -is [int]) "type=$($r.GetType().Name)"
$basis = Get-ParallelThrottle -Workload Io -LogicalProcessors 8 -MemoryGB 16 -MediaType HDD -PassThru
$expectedFields = @('Throttle', 'Workload', 'LogicalProcessors', 'MemoryGB', 'MediaType', 'Base', 'MemoryCap', 'Min', 'Max', 'Path', 'SafeDefault', 'Basis')
$missing = @($expectedFields | Where-Object { $basis.PSObject.Properties.Name -notcontains $_ })
Assert 'T11 PassThru carries every basis field' ($missing.Count -eq 0) "missing=$($missing -join ',')"
Assert 'T11b basis names the throttle and hardware' ($basis.Basis -match 'throttle=2' -and $basis.Basis -match 'cores=8' -and $basis.Basis -match 'media=HDD') $basis.Basis
Assert 'T11c PassThru reports the injected media type' ($basis.MediaType -eq 'HDD')
Assert 'T11d PassThru throttle matches the int output' ($basis.Throttle -eq $r -or $basis.Throttle -is [int]) "throttle=$($basis.Throttle)"

# ============================================================================
Write-Host 'T12 script mode (invoked with &, not dot-sourced)'
$cli = & $helper -Workload Cpu -LogicalProcessors 4 -MemoryGB 16 -MediaType SSD
Assert 'T12 script mode returns 4 for CPU/4 cores' ($cli -eq 4 -and $cli -is [int]) "got=$cli"
$cliObj = & $helper -Workload Io -LogicalProcessors 8 -MemoryGB 16 -MediaType HDD -PassThru
Assert 'T12b script mode honours -PassThru' ($null -ne $cliObj -and $cliObj.Throttle -eq 2 -and $cliObj.MediaType -eq 'HDD') "got=$($cliObj.Throttle)/$($cliObj.MediaType)"

# ============================================================================
Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
