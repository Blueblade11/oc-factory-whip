# T1187 benchmark: default vs -FailFast on a synthetic suite tree.
# Applies .harness/evidence/T1187/check-failfast.patch to a throwaway copy of
# tools/check.ps1 (the live file is edit-guarded) and times both modes.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$evidence = $PSScriptRoot
$repo = (Resolve-Path (Join-Path $evidence '..\..\..')).Path
$toolsDir = Join-Path $repo 'tools'
$patchPath = Join-Path $evidence 'check-failfast.patch'

function Apply-UnifiedPatch {
    param([string]$Text, [string]$PatchFilePath)
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $src = $Text -split "`r?`n"
    $plines = @(Get-Content -LiteralPath $PatchFilePath)
    $out = New-Object System.Collections.Generic.List[string]
    $pos = 0; $pi = 0
    while ($pi -lt $plines.Count) {
        $line = $plines[$pi]
        if ($line -match '^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@') {
            $oldStart = [int]$Matches[1] - 1
            while ($pos -lt $oldStart -and $pos -lt $src.Count) { $out.Add($src[$pos]); $pos++ }
            $pi++
            while ($pi -lt $plines.Count) {
                $pl = $plines[$pi]
                if ($pl.StartsWith('@@') -or $pl.StartsWith('diff --git')) { break }
                if ($pl.StartsWith(' ')) { $out.Add($pl.Substring(1)); $pos++ }
                elseif ($pl.StartsWith('-')) { $pos++ }
                elseif ($pl.StartsWith('+')) { $out.Add($pl.Substring(1)) }
                $pi++
            }
            continue
        }
        $pi++
    }
    while ($pos -lt $src.Count) { $out.Add($src[$pos]); $pos++ }
    return ($out -join $nl)
}

$work = Join-Path $evidence ("bench-" + [guid]::NewGuid().ToString('N'))
$benchTools = Join-Path $work 'tools'
$tree = Join-Path $work 'tree'
$treeTools = Join-Path $tree 'tools'
$null = New-Item -ItemType Directory -Path $benchTools, $treeTools -Force
Copy-Item -LiteralPath (Join-Path $toolsDir 'defender-forbidden-op-guard.ps1') -Destination (Join-Path $benchTools 'defender-forbidden-op-guard.ps1')
$patched = Apply-UnifiedPatch -Text ([System.IO.File]::ReadAllText((Join-Path $toolsDir 'check.ps1'))) -PatchFilePath $patchPath
[System.IO.File]::WriteAllText((Join-Path $benchTools 'check.ps1'), $patched, (New-Object System.Text.UTF8Encoding($true)))
$checkPath = Join-Path $benchTools 'check.ps1'

# 1 failing suite first (alphabetical), then 10 slow passing suites (~0.7s each).
Set-Content -LiteralPath (Join-Path $treeTools 'a-fail-tests.ps1') -Value "Write-Host 'SYNTH-FAIL'; exit 4" -Encoding UTF8
1..10 | ForEach-Object {
    $name = 'b{0:d2}-slow-tests.ps1' -f $_
    Set-Content -LiteralPath (Join-Path $treeTools $name) -Value "Start-Sleep -Milliseconds 700; Write-Host 'ok $_'; exit 0" -Encoding UTF8
}

$pwshExe = (Get-Command 'pwsh').Source
$swDefault = [System.Diagnostics.Stopwatch]::StartNew()
$outDefault = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $checkPath -Root $tree -Quiet 2>&1
$codeDefault = $LASTEXITCODE
$swDefault.Stop()

$swFast = [System.Diagnostics.Stopwatch]::StartNew()
$outFast = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $checkPath -Root $tree -Quiet -FailFast 2>&1
$codeFast = $LASTEXITCODE
$swFast.Stop()

$report = @(
    "T1187 benchmark: 1 failing suite + 10 slow suites (0.7s each, 11 suites)"
    ("default    exit={0} elapsed_ms={1} summary={2}" -f $codeDefault, $swDefault.ElapsedMilliseconds, ((@($outDefault) | Where-Object { "$_" -match 'check: \d+ passed' }) -join ' | '))
    ("-FailFast  exit={0} elapsed_ms={1} summary={2}" -f $codeFast, $swFast.ElapsedMilliseconds, ((@($outFast) | Where-Object { "$_" -match 'check: \d+ passed' }) -join ' | '))
    ("failfast notice: " + ((@($outFast) | Where-Object { "$_" -match 'FAILFAST' }) -join ' | '))
)
$saved = $swDefault.ElapsedMilliseconds - $swFast.ElapsedMilliseconds
$report += ("elapsed_ms_saved={0}" -f $saved)
$report | ForEach-Object { Write-Host $_ }
$report | Set-Content -LiteralPath (Join-Path $evidence 'benchmark-results.txt') -Encoding UTF8

if ($codeDefault -eq 0 -or $codeFast -eq 0) { Write-Host 'BENCHMARK FAIL: expected failure exit in both modes'; exit 1 }
exit 0
