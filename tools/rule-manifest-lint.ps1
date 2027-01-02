param([switch]$CI)
$ErrorActionPreference='Stop'
$manifestPath = Join-Path $PSScriptRoot 'rule-manifest.json'
try { $m = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch { Write-Host "invalid manifest"; exit 2 }
if (-not $m.rules) { Write-Host "invalid manifest"; exit 2 }
$globs = @('*lint*.ps1','*audit*.ps1','*guard*.ps1','dispatch-gate*.ps1')
$all = @()
foreach ($g in $globs) { $all += Get-ChildItem (Join-Path $PSScriptRoot $g) -File }
$all = $all | Sort-Object FullName -Unique
$missing = @()
foreach ($f in $all) { $rel = 'tools/' + $f.Name; if (-not $m.gate_exit_codes.$rel) { $missing += $rel } }
if ($missing.Count -gt 0) { Write-Host "missing gate scripts in manifest: $($missing -join ', ')"; exit 2 }
$uncovered = @()
foreach ($r in $m.rules) {
  if ($r.class -eq 'mechanical') {
    if (-not $r.check -or $r.check -eq 'true') { $uncovered += $r.id; continue }
    $checkPath = Join-Path (Split-Path $PSScriptRoot -Parent) $r.check
    if (-not (Test-Path $checkPath)) { $uncovered += $r.id; continue }
    Write-Host "disposition: $($r.id) -> no action (check $($r.check) exists)"
  }
}
if ($uncovered.Count -gt 0) {
  Write-Host "WARN: uncovered mechanical rules: $($uncovered -join ', ')"
  if ($CI) { exit 1 }
}
exit 0
