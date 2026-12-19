# Hermetic tests for tools/agent-budget.ps1
$ErrorActionPreference = 'Stop'
$script:Pass = 0; $script:Fail = 0; $script:Failures = @()
function Assert-True { param($name,$cond) if ($cond) { $script:Pass++; Write-Host "PASS  $name" } else { $script:Fail++; $script:Failures += $name; Write-Host "FAIL  $name" } }
$tool = Join-Path $PSScriptRoot 'agent-budget.ps1'
function New-TempState { $p = Join-Path $env:TEMP "ab-$([guid]::NewGuid()).json"; return $p }
function Invoke-Budget {
    param([string[]]$A)
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool) + $A
    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
    $out = (Get-Content $o -Raw) -split "`r?`n"
    $err = (Get-Content $e -Raw)
    if ($err) { $out = $out + ($err -split "`r?`n") }
    Remove-Item $o,$e -Force -ErrorAction SilentlyContinue
    return @{ Out=$out; Code=$proc.ExitCode }
}

# 1. basic acquire/release
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
Assert-True 'acquire returns slot' ($r.Code -eq 0 -and $r.Out -match '^slot-')
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Release','-Slot',$slot,'-StatePath',$sp)
Assert-True 'release ok' ($r2.Code -eq 0)
$r3 = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'status empty after release' (($r3.Out | ConvertFrom-Json).activeCount -eq 0)

# 2. capacity exhaustion
$sp = New-TempState
$slots = @()
for ($i=0;$i -lt 6;$i++) {
  $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner',"o$i",'-TaskId',"T$i",'-StatePath',$sp,'-MaxTotal','6')
  $slots += ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
}
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','x','-TaskId','Tx','-StatePath',$sp,'-MaxTotal','6')
Assert-True 'capacity exhausted nonzero' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'capacity exhausted')

# 3. child cap 2 -> third refused
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp)
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
for ($i=0;$i -lt 2;$i++) {
  $r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner',"c$i",'-TaskId','T','-StatePath',$sp)
  Assert-True "child $i acquired" ($r.Code -eq 0)
}
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c3','-TaskId','T','-StatePath',$sp)
Assert-True 'third child refused' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'capacity exhausted')

# 4. child cannot parent
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp)
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c','-TaskId','T','-StatePath',$sp)
$child = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$child,'-Owner','g','-TaskId','T','-StatePath',$sp)
Assert-True 'grandchild refused' ($r.Code -ne 0)

# 5. idempotency
$sp = New-TempState
$r1 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
$s1 = ($r1.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
$s2 = ($r2.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'idempotent slot id' ($s1 -eq $s2)

# 6. reap stale
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp,'-LeaseSeconds','1')
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
Assert-True 'reap removes expired' ([int](($r.Out | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)) -ge 1)
$r = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'status empty after reap' (($r.Out | ConvertFrom-Json).activeCount -eq 0)

# 7. corrupt state fail-closed
$sp = New-TempState
Set-Content -LiteralPath $sp -Value '{ broken' -Encoding UTF8
$r = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'corrupt state fails' ($r.Code -ne 0)

# C1: concurrency
$sp = New-TempState
$procs = @()
for ($i=0;$i -lt 4;$i++) {
    $o=[System.IO.Path]::GetTempFileName()
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool,'-Acquire','-Kind','top-level','-Owner',"o$i",'-TaskId',"T$i",'-StatePath',$sp,'-MaxTotal','2')
    $procs += Start-Process -FilePath $psExe -ArgumentList $argList -PassThru -NoNewWindow -RedirectStandardOutput $o
}
$procs | Wait-Process
$ids = @()
$ok = 0
foreach ($pr in $procs) {
    if ($pr.ExitCode -eq 0) { $ok++ }
}
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
$active = ($bs.Out | ConvertFrom-Json).activeCount
Assert-True 'C1 concurrency success<=2' ($ok -le 2 -and $active -le 2)

# C2: renew
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T','-StatePath',$sp,'-LeaseSeconds','1')
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Start-Sleep -Seconds 1
$r = Invoke-Budget @('-Renew','-Slot',$slot,'-StatePath',$sp,'-LeaseSeconds','60')
Assert-True 'C2 renew ok' ($r.Code -eq 0)
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'C2 slot survives after renew' (($bs.Out | ConvertFrom-Json).activeCount -ge 1)

# C3: idempotent release unknown
$sp = New-TempState
$r = Invoke-Budget @('-Release','-Slot','slot-doesnotexist','-StatePath',$sp)
Assert-True 'C3 idempotent release unknown' ($r.Code -eq 0)

# C4: child of expired parent refused
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp,'-LeaseSeconds','1')
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c','-TaskId','T','-StatePath',$sp)
Assert-True 'C4 child of expired parent refused' ($r.Code -ne 0)

# C5: verify-session pattern
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','verifier-x','-TaskId','TV','-StatePath',$sp)
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Invoke-Budget @('-Release','-Slot',$slot,'-StatePath',$sp) | Out-Null
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'C5 verify session released' (($bs.Out | ConvertFrom-Json).activeCount -eq 0)

# C6: ReleaseAll without Force refused
$sp = New-TempState
Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T','-StatePath',$sp) | Out-Null
$r = Invoke-Budget @('-ReleaseAll','-StatePath',$sp)
Assert-True 'C6 ReleaseAll without Force refused' ($r.Code -ne 0)

# C7: default state path matches the engine resolution (T121 #239)
# Simulate the installed layout in a temp root (<root>\tools\agent-budget.ps1)
# so the default path is exercised hermetically: exactly one Split-Path -Parent
# from <root>\tools must land on <root>\orchestration\state\agent-budget.json -
# the same file the engine resolves from <root>\orchestration\harness
# (Get-AgentBudgetStatePath). No live state is touched.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "ab-default-$([guid]::NewGuid())"
$rootTools = Join-Path $root 'tools'
New-Item -ItemType Directory -Path $rootTools -Force | Out-Null
Copy-Item -LiteralPath $tool -Destination (Join-Path $rootTools 'agent-budget.ps1')
$o = [System.IO.Path]::GetTempFileName()
$e = [System.IO.Path]::GetTempFileName()
$psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
$argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $rootTools 'agent-budget.ps1'),'-Status')
$proc = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
$defaultPath = $null
try { $defaultPath = (Get-Content $o -Raw | ConvertFrom-Json).statePath } catch { }
$expected = Join-Path $root 'orchestration\state\agent-budget.json'
Assert-True 'C7 default state path matches engine' ($proc.ExitCode -eq 0 -and $defaultPath -eq $expected)
Remove-Item $o,$e,$root -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Results: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" }; exit 1 } else { exit 0 }