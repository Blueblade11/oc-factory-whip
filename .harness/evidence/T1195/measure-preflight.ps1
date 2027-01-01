# T1195: deterministic preflight step-latency aggregation from gh-api job JSON.
# Read-only: consumes .harness/evidence/T1195/raw/jobs-*.json (no network).
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$files = Get-ChildItem (Join-Path $here 'raw') -Filter 'jobs-*.json' | Sort-Object Name

function ConvertTo-Dto($v) {
  if ($null -eq $v -or "$v" -eq '') { return $null }
  if ($v -is [datetimeoffset]) { return $v }
  if ($v -is [datetime]) { return [datetimeoffset]$v }
  return [datetimeoffset]::Parse([string]$v, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
}
function Get-Sec($a, $b) {
  $da = ConvertTo-Dto $a; $db = ConvertTo-Dto $b
  if ($null -eq $da -or $null -eq $db) { return 0.0 }
  return [math]::Round(($da - $db).TotalSeconds, 1)
}

$rows = @()
$jobRows = @()
foreach ($f in $files) {
  $runId = $f.BaseName -replace '^jobs-', ''
  $data = Get-Content $f.FullName -Raw | ConvertFrom-Json
  foreach ($job in $data.jobs) {
    $jobSec = Get-Sec $job.completed_at $job.started_at
    $startedAt = $job.started_at
    $jobRows += [pscustomobject]@{
      run = $runId; job = $job.name; conclusion = $job.conclusion
      seconds = $jobSec; started_at = $startedAt
    }
    if ($job.name -notmatch 'preflight') { continue }
    foreach ($s in $job.steps) {
      $sec = Get-Sec $s.completed_at $s.started_at
      $rows += [pscustomobject]@{
        run = $runId; step_number = $s.number; step = $s.name
        conclusion = $s.conclusion; seconds = $sec
      }
    }
  }
}

# Runs whose preflight step set matches current origin/main ci.yml (16 steps:
# 12 guard steps + setup + checkout + post-checkout + complete). Two PR runs
# carried branch-local extra steps (17 steps) and are excluded from the
# main-comparable aggregate, reported separately.
$mainStepPattern = '^(Set up job|Run actions/checkout@|Post Run actions/checkout@|Complete job|Manifest \+ root-module drift guard|Defender forbidden-op guard|Decision-ID citation guard|PowerShell syntax / BOM / native-stderr guard|Shell command preflight guard tests|PS1 BOM guard self-tests|Policy registry validator|AGENTS invariant lint|Context budget lint|Rules token audit|README docs drift check|Advisory ledger guard)'
$perRunCounts = @()
foreach ($g in ($rows | Group-Object run)) {
  $st = @($g.Group)
  $extra = @($st | Where-Object { $_.step -notmatch $mainStepPattern } | ForEach-Object { $_.step })
  $perRunCounts += [pscustomobject]@{ run = $g.Name; steps = $st.Count; extra = ($extra -join '; ') }
}
$mainRuns = @($perRunCounts | Where-Object { $_.steps -eq 16 } | ForEach-Object { $_.run })
$mainRows = @($rows | Where-Object { $_.run -in $mainRuns })

function Get-Agg($src) {
  $src | Group-Object step | ForEach-Object {
    $secs = @($_.Group | ForEach-Object { $_.seconds })
    [pscustomobject]@{
      step = $_.Name
      n = $secs.Count
      total_s = [math]::Round(($secs | Measure-Object -Sum).Sum, 1)
      mean_s = [math]::Round(($secs | Measure-Object -Average).Average, 2)
      min_s = ($secs | Measure-Object -Minimum).Minimum
      max_s = ($secs | Measure-Object -Maximum).Maximum
    }
  } | Sort-Object mean_s -Descending
}
$agg = Get-Agg $rows
$aggMain = Get-Agg $mainRows

$jobAgg = $jobRows | Group-Object job | ForEach-Object {
  $secs = @($_.Group | ForEach-Object { $_.seconds })
  [pscustomobject]@{
    job = $_.Name
    n = $secs.Count
    mean_s = [math]::Round(($secs | Measure-Object -Average).Average, 2)
    min_s = ($secs | Measure-Object -Minimum).Minimum
    max_s = ($secs | Measure-Object -Maximum).Maximum
  }
} | Sort-Object mean_s -Descending

$out = [ordered]@{
  main_matching_runs = $mainRuns
  excluded_runs = @($perRunCounts | Where-Object { $_.steps -ne 16 })
  aggregated_steps_all = $agg
  aggregated_steps_main = $aggMain
  aggregated_jobs = $jobAgg
  per_run_preflight = @($jobRows | Where-Object { $_.job -match 'preflight' })
  raw_steps = $rows
}
$out | ConvertTo-Json -Depth 6 | Out-File (Join-Path $here 'measured.json') -Encoding utf8

Write-Host "main-matching runs (n=$($mainRuns.Count)): $($mainRuns -join ', ')"
Write-Host "excluded: $((@($perRunCounts | Where-Object { $_.steps -ne 16 } | ForEach-Object { "$($_.run) extra=[$($_.extra)]" })) -join ' | ')"
Write-Host '--- main-matching step aggregate (n=8) ---'
$aggMain | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
Write-Host '--- job totals ---'
$jobAgg | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
Write-Host '--- preflight per run ---'
($jobRows | Where-Object { $_.job -match 'preflight' } | Sort-Object run | Format-Table -AutoSize | Out-String -Width 200) | Write-Host
