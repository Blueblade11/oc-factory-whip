#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'rules-token-audit.ps1'
if (-not (Test-Path -LiteralPath $script)) { Write-Host "FAIL: missing script $script"; exit 1 }

$pass = 0; $fail = 0
function Assert-True($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }
function Assert-Eq($a, $b, $msg) { if ($a -eq $b) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg (expected=$b actual=$a)" } }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("rules-token-audit-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
  # Fake project layout
  $proj = Join-Path $tmp 'proj'
  $null = New-Item -ItemType Directory -Path (Join-Path $proj 'config') -Force
  $null = New-Item -ItemType Directory -Path (Join-Path $proj 'skills/harness-rules/events') -Force
  $null = New-Item -ItemType Directory -Path (Join-Path $proj '.harness/evidence/token-audit') -Force

  $live = Join-Path $tmp 'live'
  $null = New-Item -ItemType Directory -Path (Join-Path $live 'skills/harness-rules/events') -Force

  # Small files
  Set-Content -LiteralPath (Join-Path $live 'AGENTS.md') -Value ("# Live`n" + ('a' * 400)) -Encoding UTF8  # 407 chars -> 102 tokens
  Set-Content -LiteralPath (Join-Path $proj 'config/AGENTS.md') -Value ("# Repo`n" + ('b' * 200)) -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $proj 'skills/harness-rules/SKILL.md') -Value "# Skill index`nshort" -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $proj 'skills/harness-rules/events/stop-all.md') -Value ("# Stop`n" + ('c' * 100)) -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $proj 'skills/harness-rules/events/merge.md') -Value "# Merge`nsmall" -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $live 'skills/harness-rules/SKILL.md') -Value "# Live skill`nlegacy" -Encoding UTF8

  $outDir = Join-Path $proj '.harness/evidence/token-audit'

  # --- Test 1: basic run writes report + json ---
  $out1 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $outDir -Date '2026-12-26' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -MaxAlwaysLoadedTokens 4000 2>&1 | Out-String
  $exit1 = $LASTEXITCODE
  Assert-Eq $exit1 0 'basic run exit 0'
  Assert-True (Test-Path -LiteralPath (Join-Path $outDir '2026-12-26.md')) 'report md written'
  Assert-True (Test-Path -LiteralPath (Join-Path $outDir '2026-12-26.json')) 'report json written'
  $json1 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-26.json') -Raw | ConvertFrom-Json
  Assert-Eq $json1.date '2026-12-26' 'json date'
  Assert-True ($json1.totals.alwaysLoadedTokens -gt 0) 'alwaysLoadedTokens > 0'
  Assert-True ($json1.totals.repoSkillTokens -gt 0) 'repoSkillTokens > 0'
  Assert-True (@($json1.metrics).Count -ge 5) 'metrics count includes files'
  $liveMetric = @($json1.metrics | Where-Object { $_.label -eq 'live/AGENTS.md' })[0]
  Assert-True ($liveMetric.exists -eq $true) 'live AGENTS measured'
  Assert-True ($liveMetric.estTokens -eq [int][Math]::Ceiling($liveMetric.chars / 4.0)) 'token estimate chars/4'
  $md1 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-26.md') -Raw
  Assert-True ($md1 -match 'Harness rules token-cost audit') 'md header'
  Assert-True ($md1 -match 'live/AGENTS.md') 'md contains live section'
  Assert-True ($md1 -match 'repo/harness-rules/events/stop-all.md') 'md contains event chunk'
  Assert-True ($out1 -match 'alwaysLoaded=') 'summary printed'
  Assert-True ($out1 -match 'WROTE:') 'write output'

  # --- Test 2: DryRun does not write files ---
  $dryOut = Join-Path $tmp 'dryout'
  $out2 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $dryOut -Date '2026-12-27' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -DryRun 2>&1 | Out-String
  $exit2 = $LASTEXITCODE
  Assert-Eq $exit2 0 'dryrun exit 0'
  Assert-True (-not (Test-Path -LiteralPath $dryOut)) 'dryrun did not create outdir'
  Assert-True ($out2 -match 'DRY-RUN:') 'dryrun marker'
  Assert-True ($out2 -match 'live/AGENTS.md') 'dryrun prints report'

  # --- Test 3: trend detection flags >10% growth and names section ---
  # Make live AGENTS grow >10% relative to 2026-12-26 baseline (102 tokens -> 200 tokens)
  Set-Content -LiteralPath (Join-Path $live 'AGENTS.md') -Value ("# Live grown`n" + ('a' * 800)) -Encoding UTF8
  $out3 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $outDir -Date '2026-12-28' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -MaxAlwaysLoadedTokens 4000 2>&1 | Out-String
  $exit3 = $LASTEXITCODE
  Assert-Eq $exit3 0 'growth run exit 0 (flags are non-fatal)'
  $json3 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-28.json') -Raw | ConvertFrom-Json
  Assert-True (@($json3.flags).Count -ge 1) 'growth flag present'
  $flagText = ($json3.flags -join "`n")
  Assert-True ($flagText -match 'GROWTH') 'flag says GROWTH'
  Assert-True ($flagText -match 'live/AGENTS.md') 'flag names section'
  $md3 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-28.md') -Raw
  Assert-True ($md3 -match 'GROWTH') 'md shows growth'
  Assert-True ($md3 -match 'live/AGENTS.md') 'md names grown section'

  # --- Test 4: threshold breach flagged ---
  $out4 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $outDir -Date '2026-12-29' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -MaxAlwaysLoadedTokens 50 2>&1 | Out-String
  $exit4 = $LASTEXITCODE
  Assert-Eq $exit4 0 'threshold breach exit 0 (non-fatal)'
  $json4 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-29.json') -Raw | ConvertFrom-Json
  $flag4 = ($json4.flags -join "`n")
  Assert-True ($flag4 -match 'THRESHOLD BREACH') 'threshold breach flagged'
  Assert-True ($flag4 -match 'always-loaded') 'threshold names always-loaded set'

  # --- Test 5: offload candidate listed for large section ---
  # live AGENTS is already large (800+ chars = 200+ tokens); lower candidate threshold
  $out5 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $outDir -Date '2026-12-30' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -MaxAlwaysLoadedTokens 4000 -OffloadCandidateTokens 100 2>&1 | Out-String
  $exit5 = $LASTEXITCODE
  Assert-Eq $exit5 0 'candidate run exit 0'
  $json5 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-30.json') -Raw | ConvertFrom-Json
  Assert-True (@($json5.candidates).Count -ge 1) 'offload candidate present'
  $candLabels = @($json5.candidates | ForEach-Object { $_.label }) -join ','
  Assert-True ($candLabels -match 'live/AGENTS.md') 'large live AGENTS is candidate'
  $md5 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-30.md') -Raw
  Assert-True ($md5 -match 'Offload candidates') 'md has candidates section'

  # --- Test 6: missing files handled gracefully ---
  $out6 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir (Join-Path $tmp 'missing-out') -Date '2026-12-31' -LiveAgentsPath (Join-Path $tmp 'nope/AGENTS.md') -RepoAgentsPath (Join-Path $tmp 'nope/repo.md') -RepoSkillRoot (Join-Path $tmp 'nope/skill') -LiveSkillRoot (Join-Path $tmp 'nope/live-skill') 2>&1 | Out-String
  $exit6 = $LASTEXITCODE
  Assert-Eq $exit6 0 'missing files exit 0'
  $json6 = Get-Content -LiteralPath (Join-Path $tmp 'missing-out/2026-12-31.json') -Raw | ConvertFrom-Json
  $missing = @($json6.metrics | Where-Object { $_.exists -eq $false })
  Assert-True ($missing.Count -ge 2) 'missing files reported as exists=false'
  Assert-Eq $json6.totals.grandTokens 0 'grand total 0 when nothing exists'

  # --- Test 7: previous report selection skips same-date and picks latest prior ---
  # 2026-12-30 exists; run 2026-12-30 again with different out dir context not needed - just confirm prev selection by making 2026-12-25
  Set-Content -LiteralPath (Join-Path $outDir '2026-12-25.json') -Value (@{ date='2026-12-25'; metrics=@(@{label='live/AGENTS.md'; estTokens=10}); totals=@{} } | ConvertTo-Json -Depth 6) -Encoding UTF8
  # run for 2026-12-26 already exists; run 2026-12-27 should pick 2026-12-26 as prev (latest prior), not 2026-12-25
  $out7 = & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -ProjectRoot $proj -OutDir $outDir -Date '2026-12-27' -LiveAgentsPath (Join-Path $live 'AGENTS.md') -LiveSkillRoot (Join-Path $live 'skills/harness-rules') -MaxAlwaysLoadedTokens 4000 2>&1 | Out-String
  $json7 = Get-Content -LiteralPath (Join-Path $outDir '2026-12-27.json') -Raw | ConvertFrom-Json
  Assert-Eq $json7.previousReport '2026-12-26.json' 'picks latest prior report'

  Write-Host "PASS=$pass FAIL=$fail"
  if ($fail -gt 0) { exit 1 } else { exit 0 }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
