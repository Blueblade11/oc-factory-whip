#Requires -Version 5.1
<#
.SYNOPSIS
    C005 / mission test 7: multi-project central-engine demonstration.

.DESCRIPTION
    Hermetic (all temp dirs; nothing outside $env:TEMP is written, the repo engine
    is read-only):

      * two INDEPENDENT sandbox projects (projA, projB) with their own .harness
        state + journals, registered in a temporary central registry;
      * one shared fake "live" engine starting at version 0.0.1;
      * the repo engine's `update` verb is applied ONCE to that live engine;
      * asserts: both projects' tasks.json are byte-identical after the update,
        each journal gained exactly one engine-update event (prior lines intact),
        the updated engine runs `stats` successfully for BOTH projects and
        reports the source engine version (both inherited the update), the
        update journal was written, and the source engine is unchanged.

    Exit 0 = all checks pass; 1 = any failure. Run after any engine change:
        pwsh tools/demo-central-engine.ps1

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. See
    docs/features/central-engine-design.md (mission test 7).
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0; $script:Fail = 0
function Check { param([string]$Name, [bool]$Ok)
    if ($Ok) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; Write-Host "FAIL  $Name" }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$srcEngine = Join-Path $repoRoot 'modules\factory-core\engine'
$realEngine = Join-Path $srcEngine 'harness.ps1'
if (-not (Test-Path -LiteralPath $realEngine)) { throw "Repo engine not found at $realEngine" }
# Native invocation (separate process): sets $LASTEXITCODE reliably and isolates
# the engine from this script's ErrorActionPreference.
$psExe = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' })
$srcVersion = (Select-String -LiteralPath $realEngine -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value

# --- fixture -------------------------------------------------------------------------
# File set = exactly what the engine's update replaces (harness.ps1, harness-tests.ps1,
# README.md + templates\*) - derived dynamically, never hardcoded.
$files = @('harness.ps1', 'harness-tests.ps1', 'README.md')
$tplDir = Join-Path $srcEngine 'templates'
if (Test-Path -LiteralPath $tplDir) {
    # Anchor the prefix math at the RESOLVED engine dir (same 8.3 short-vs-long
    # FullName mismatch the engine guards in Get-EngineUpdateFileSet; 2026-12-14
    # CI failure). Keeps the 'templates\...' part in the relative path.
    $engineResolved = (Get-Item -LiteralPath $srcEngine).FullName
    $prefix = $engineResolved.Length + 1
    Get-ChildItem -LiteralPath $tplDir -Recurse -File | ForEach-Object { $files += $_.FullName.Substring($prefix) }
}

$root = Join-Path $env:TEMP ("central-demo-" + (Get-Date).ToString('yyyyMMdd-HHmmss') + "-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$liveEngine = Join-Path $root 'live\orchestration\harness'
# Fake old live engine: the same file set at version 0.0.1 (stub content).
foreach ($rel in $files) {
    $dest = Join-Path $liveEngine $rel
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Set-Content -LiteralPath $dest -Value "# demo stub v0.0.1 for $rel" -Encoding UTF8
}
Set-Content -LiteralPath (Join-Path $liveEngine 'harness.ps1') -Value "`$script:EngineVersion = '0.0.1'`n# demo stub v0.0.1" -Encoding UTF8

function New-SandboxProject { param([string]$Path)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    & $psExe -NoProfile -File $realEngine init -Project $Path *>$null
    if ($LASTEXITCODE -ne 0) { throw "init failed for $Path" }
}
$projA = Join-Path $root 'projA'; $projB = Join-Path $root 'projB'
New-SandboxProject $projA
New-SandboxProject $projB

# temporary central registry (both projects)
$regPath = Join-Path $root 'live\orchestration\state\projects.json'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $regPath) | Out-Null
@{ projects = @(@{ path = $projA }, @{ path = $projB }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $regPath -Encoding UTF8

# --- pre-state -----------------------------------------------------------------------
$srcHashes = @{}
foreach ($rel in $files) { $srcHashes[$rel] = (Get-FileHash -LiteralPath (Join-Path $srcEngine $rel) -Algorithm SHA256).Hash }
$tasksHashA = (Get-FileHash -LiteralPath (Join-Path $projA '.harness\tasks.json') -Algorithm SHA256).Hash
$tasksHashB = (Get-FileHash -LiteralPath (Join-Path $projB '.harness\tasks.json') -Algorithm SHA256).Hash
$jrnA = @(Get-Content -LiteralPath (Join-Path $projA '.harness\journal.jsonl'))
$jrnB = @(Get-Content -LiteralPath (Join-Path $projB '.harness\journal.jsonl'))

# --- apply the update ONCE (real engine, real repo source) ---------------------------
& $psExe -NoProfile -File $realEngine update -Project $projA -Source $srcEngine -TargetDir $liveEngine -Registry $regPath *>$null
$updExit = $LASTEXITCODE
Check 'D0 update applied once (exit 0)' ($updExit -eq 0)

# --- assertions ----------------------------------------------------------------------
$liveV = (Select-String -LiteralPath (Join-Path $liveEngine 'harness.ps1') -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value
Check 'D1 live engine now at source version' ($liveV -eq $srcVersion)

$swapOk = $true
foreach ($rel in $files) {
    $hs = (Get-FileHash -LiteralPath (Join-Path $srcEngine $rel) -Algorithm SHA256).Hash
    $hl = (Get-FileHash -LiteralPath (Join-Path $liveEngine $rel) -Algorithm SHA256).Hash
    if ($hs -ne $hl) { $swapOk = $false }
    if (-not (Test-Path -LiteralPath (Join-Path $liveEngine "$rel.prev"))) { $swapOk = $false }
}
Check 'D2 target == source with .prev backups' $swapOk

$tasksOk = ((Get-FileHash -LiteralPath (Join-Path $projA '.harness\tasks.json') -Algorithm SHA256).Hash -eq $tasksHashA) -and
           ((Get-FileHash -LiteralPath (Join-Path $projB '.harness\tasks.json') -Algorithm SHA256).Hash -eq $tasksHashB)
Check 'D3 both projects tasks.json byte-identical' $tasksOk

function Test-JournalAppended { param([string]$Dir, [string[]]$Before)
    $after = @(Get-Content -LiteralPath (Join-Path $Dir '.harness\journal.jsonl'))
    if ($after.Count -ne ($Before.Count + 1)) { return $false }
    $prefixOk = $true
    for ($i = 0; $i -lt $Before.Count; $i++) { if ($after[$i] -ne $Before[$i]) { $prefixOk = $false } }
    return $prefixOk -and (@($after | Where-Object { $_ -like '*"cmd":"engine-update"*' }).Count -eq 1)
}
Check 'D4 projA journal: one engine-update appended, prior lines intact' (Test-JournalAppended $projA $jrnA)
Check 'D5 projB journal: one engine-update appended, prior lines intact' (Test-JournalAppended $projB $jrnB)

$srcOk = $true
foreach ($rel in $files) {
    if ((Get-FileHash -LiteralPath (Join-Path $srcEngine $rel) -Algorithm SHA256).Hash -ne $srcHashes[$rel]) { $srcOk = $false }
}
Check 'D6 source engine unchanged (read-only)' $srcOk

$upg = Join-Path (Join-Path $root 'live\orchestration\state') 'update-journal.jsonl'
Check 'D7 central update journal written' ((Test-Path -LiteralPath $upg) -and (@(Get-Content -LiteralPath $upg).Count -ge 1))

# --- both projects inherit: run the UPDATED live engine against each project ----------
$inheritOk = $true
foreach ($proj in @($projA, $projB)) {
    $out = & $psExe -NoProfile -File (Join-Path $liveEngine 'harness.ps1') stats -Project $proj 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $out -notmatch [regex]::Escape($srcVersion)) { $inheritOk = $false }
}
Check "D8 updated engine serves BOTH projects (stats exit 0, reports v$srcVersion)" $inheritOk

# --- cleanup + summary -----------------------------------------------------------------
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
Write-Host "Demo result: $($script:Pass) passed, $($script:Fail) failed (mission test 7)."
if ($script:Fail -gt 0) { exit 1 }
exit 0