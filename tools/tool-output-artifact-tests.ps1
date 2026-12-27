#Requires -Version 7.0
# Hermetic fixture tests for tools/tool-output-artifact.ps1 (T511, issue #667).
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$tool = Join-Path $PSScriptRoot 'tool-output-artifact.ps1'
$tmp = New-T511TempDir 't511-artifact'

# --- inline path -------------------------------------------------------------------
$small = "line1`nline2`nline3"
$inPath = Join-Path $tmp 'small.txt'
[System.IO.File]::WriteAllText($inPath, $small, (New-Object System.Text.UTF8Encoding($false)))
$r1 = Invoke-T511Script $tool @('-InFile', $inPath, '-Project', $tmp, '-ThresholdBytes', '1024')
Assert-T511 'A1 inline text exits 0 and is verbatim' ($r1.Exit -eq 0 -and ($r1.Out -replace "`r`n", "`n").TrimEnd("`n") -eq $small) $r1.Out
Assert-T511 'A2 inline writes no artifact' (-not (Test-Path (Join-Path $tmp '.harness/evidence/tool-output')))

# --- artifact path ------------------------------------------------------------------
$lines = @()
for ($i = 1; $i -le 60; $i++) { $lines += ("filler line {0:D3} - padding text" -f $i) }
$accept = 'Acceptance criteria: issue #667 -> board T511, stage implementation: PASS'
$hard = 'Hard rule: never edit C:\Users\<user>\.config\opencode\**; error: ACCESS IS DENIED'
$lines[30] = $accept
$lines[35] = $hard
$big = ($lines -join "`n") + "`n"
$bigPath = Join-Path $tmp 'big.txt'
[System.IO.File]::WriteAllText($bigPath, $big, (New-Object System.Text.UTF8Encoding($false)))
$r2 = Invoke-T511Script $tool @('-InFile', $bigPath, '-Project', $tmp, '-ThresholdBytes', '1024', '-HeadLines', '5', '-TailLines', '5', '-Json')
Assert-T511 'A3 over-threshold exits 0' ($r2.Exit -eq 0) $r2.Out
$j2 = $r2.Out | ConvertFrom-Json
Assert-T511 'A4 JSON status=artifact with hash and relative artifact path' ($j2.Status -eq 'artifact' -and $j2.Sha256.Length -eq 64 -and $j2.Artifact -eq ".harness/evidence/tool-output/$($j2.Sha256).txt") $r2.Out
$artPath = Join-Path $tmp $j2.Artifact
Assert-T511 'A5 full output stored byte-exact under evidence/tool-output/<hash>.txt' ((Test-Path -LiteralPath $artPath) -and ([System.IO.File]::ReadAllText($artPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n") -eq $big)
Assert-T511 'A6 summary carries head and tail markers' ($j2.Summary -match '--- head \(5 lines\) ---' -and $j2.Summary -match '--- tail \(5 lines\) ---')
Assert-T511 'A7 middle filler omitted from summary' (-not $j2.Summary.Contains('filler line 030'))
Assert-T511 'A8 summary bounded below full output' ($j2.Summary.Length -lt $big.Length)
Assert-T511 'A9 protected lines pass through untouched' ($j2.Summary.Contains($accept) -and $j2.Summary.Contains($hard) -and $j2.ProtectedLines -ge 2)
Assert-T511 'A10 summary carries size, hash and artifact path' ($j2.Summary.Contains("bytes=$($j2.Bytes)") -and $j2.Summary.Contains($j2.Sha256) -and $j2.Summary.Contains($j2.Artifact))

# --- idempotence + pipeline ---------------------------------------------------------
$beforeFiles = @(Get-ChildItem (Join-Path $tmp '.harness/evidence/tool-output') -File).Count
$r3 = Invoke-T511Script $tool @('-InFile', $bigPath, '-Project', $tmp, '-ThresholdBytes', '1024', '-HeadLines', '5', '-TailLines', '5', '-Json')
$j3 = $r3.Out | ConvertFrom-Json
$afterFiles = @(Get-ChildItem (Join-Path $tmp '.harness/evidence/tool-output') -File).Count
Assert-T511 'A11 repeat run reuses same artifact (idempotent)' ($j3.Artifact -eq $j2.Artifact -and $beforeFiles -eq $afterFiles -and $beforeFiles -eq 1)

$pipeIn = (@('start') + (1..40 | ForEach-Object { "pipe filler $_" }) + @('Acceptance criteria: issue #667 -> board T511')) -join "`n"
$pwshExe = (Get-Process -Id $PID).Path
$pipeOut = $pipeIn | & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $tool -Project $tmp -ThresholdBytes 100 -HeadLines 3 -TailLines 3 -Json 2>$null | Out-String
$jp = $pipeOut | ConvertFrom-Json
Assert-T511 'A12 pipeline stdin produces artifact + protected line' ($jp.Status -eq 'artifact' -and $jp.Summary.Contains('Acceptance criteria: issue #667 -> board T511')) $pipeOut

# --- usage errors -------------------------------------------------------------------
$r4 = Invoke-T511Script $tool @('-InFile', $inPath, '-Project', $tmp, '-ThresholdBytes', '-1')
Assert-T511 'A13 negative threshold fails closed (exit 2)' ($r4.Exit -eq 2) $r4.Out
$r5 = Invoke-T511Script $tool @('-InFile', (Join-Path $tmp 'missing.txt'), '-Project', $tmp)
Assert-T511 'A14 missing input fails closed (non-zero)' ($r5.Exit -ne 0) $r5.Out

Finish-T511Suite
