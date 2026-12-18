# Hermetic tests for tools/agent-budget.ps1
$ErrorActionPreference = 'Stop'
$script:Pass = 0; $script:Fail = 0; $script:Failures = @()
function Assert-True { param($name,$cond) if ($cond) { $script:Pass++; Write-Host "PASS  $name" } else { $script:Fail++; $script:Failures += $name; Write-Host "FAIL  $name" } }
$tool = Join-Path $PSScriptRoot 'agent-budget.ps1'
function New-TempState { $p = Join-Path $env:TEMP "ab-$([guid]::NewGuid()).json"; return $p }
function Invoke-Budget {
    param([string[]]$A)
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    $argStr = (@('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool) + $A) -join ' '
    $proc = Start-Process -FilePath 'pwsh' -ArgumentList $argStr -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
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

Write-Host ""
Write-Host "Results: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" }; exit 1 } else { exit 0 }