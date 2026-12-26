<#
.SYNOPSIS
    Offline fixture-based test suite for tools\model-schedule\sync-factory-live.ps1
    (board task T910 / issue #828).

.DESCRIPTION
    Exercises hash-parity sync, -Check drift detection, and fail-closed cases
    against TEMPORARY fixture directories. Never touches the live opencode.json
    and never runs against the real factory-live tree.

    Run:
        pwsh tools\model-schedule\sync-factory-live-tests.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File tools\model-schedule\sync-factory-live-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'sync-factory-live.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

$work = Join-Path $env:TEMP ('opencode\sync-factory-live-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-Sha256Hex {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function New-FixtureRepo {
    param([string]$Name)
    $root = Join-Path $work $Name
    $ms = Join-Path $root 'tools\model-schedule'
    $dg = Join-Path $root 'tools\deepseek-gate'
    New-Item -ItemType Directory -Force -Path $ms | Out-Null
    New-Item -ItemType Directory -Force -Path $dg | Out-Null
    # model-schedule files (small but realistic names/content)
    [System.IO.File]::WriteAllText((Join-Path $ms 'set-time-routed-model.ps1'), "# model-schedule stub`nWrite-Output 'ok'`n", (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $ms 'set-time-routed-model-tests.ps1'), "# tests stub`nexit 0`n", (New-Object System.Text.UTF8Encoding($false)))
    # deepseek-gate files (mix of extensions, like the real dir)
    [System.IO.File]::WriteAllText((Join-Path $dg 'gate.py'), "print('gate')`n", (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dg 'gate-config.json'), '{"enabled":true,"listenPort":8791}' + "`n", (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dg 'holidays-cn.json'), '{"2026":["2026-02-16"]}' + "`n", (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dg 'README.md'), "# gate`n", (New-Object System.Text.UTF8Encoding($false)))
    return $root
}

function Get-RepoFiles {
    param([string]$RepoRoot)
    $list = @()
    foreach ($sub in @('tools\model-schedule', 'tools\deepseek-gate')) {
        $dir = Join-Path $RepoRoot $sub
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -File | Sort-Object -Property Name)) {
            $list += [pscustomobject]@{
                RelativePath = (Join-Path $sub $f.Name)
                SourcePath   = $f.FullName
            }
        }
    }
    return $list
}

function Invoke-Sync {
    param(
        [string]$RepoRoot,
        [string]$FactoryLiveRoot,
        [switch]$Check,
        [switch]$QuietMode
    )
    $splat = @{ RepoRoot = $RepoRoot; FactoryLiveRoot = $FactoryLiveRoot }
    if ($Check) { $splat['Check'] = $true }
    if ($QuietMode) { $splat['Quiet'] = $true }
    $out = & $scriptPath @splat 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Output = $out }
}

function Assert-DestMatchesRepo {
    param([string]$Label, [string]$RepoRoot, [string]$FactoryLiveRoot)
    $files = Get-RepoFiles $RepoRoot
    $allMatch = $true
    foreach ($f in $files) {
        $dest = Join-Path $FactoryLiveRoot $f.RelativePath
        if (-not (Test-Path -LiteralPath $dest -PathType Leaf)) { $allMatch = $false; break }
        $srcHash = Get-Sha256Hex $f.SourcePath
        $dstHash = Get-Sha256Hex $dest
        if ($srcHash -ne $dstHash) { $allMatch = $false; break }
    }
    Assert $Label $allMatch "dest did not match repo"
}

try {
    # ---- T01: happy path sync + hash parity ---------------------------------
    Write-Host 'T01 sync happy path -> copies both dirs, SHA256 parity'
    $repo = New-FixtureRepo 't01-repo'
    $live = Join-Path $work 't01-live'
    New-Item -ItemType Directory -Force -Path $live | Out-Null
    $r = Invoke-Sync -RepoRoot $repo -FactoryLiveRoot $live -QuietMode
    Assert 'T01 exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Output)"
    Assert-DestMatchesRepo 'T01 dest hashes match source' $repo $live
    # layout preserved
    Assert 'T01 model-schedule dir exists' (Test-Path -LiteralPath (Join-Path $live 'tools\model-schedule\set-time-routed-model.ps1') -PathType Leaf)
    Assert 'T01 deepseek-gate dir exists' (Test-Path -LiteralPath (Join-Path $live 'tools\deepseek-gate\gate.py') -PathType Leaf)

    # ---- T02: idempotent second sync ----------------------------------------
    Write-Host 'T02 idempotent re-sync'
    $r2 = Invoke-Sync -RepoRoot $repo -FactoryLiveRoot $live -QuietMode
    Assert 'T02 second sync exit 0' ($r2.Exit -eq 0) "exit=$($r2.Exit) out=$($r2.Output)"
    Assert-DestMatchesRepo 'T02 dest still matches source after re-sync' $repo $live

    # ---- T03: -Check reports in-sync ----------------------------------------
    Write-Host 'T03 -Check in-sync -> exit 0'
    $r3 = Invoke-Sync -RepoRoot $repo -FactoryLiveRoot $live -Check -QuietMode
    Assert 'T03 -Check exit 0 when in sync' ($r3.Exit -eq 0) "exit=$($r3.Exit) out=$($r3.Output)"

    # ---- T04: -Check detects missing file -----------------------------------
    Write-Host 'T04 -Check detects missing file -> exit 1'
    $repo4 = New-FixtureRepo 't04-repo'
    $live4 = Join-Path $work 't04-live'
    New-Item -ItemType Directory -Force -Path $live4 | Out-Null
    $null = Invoke-Sync -RepoRoot $repo4 -FactoryLiveRoot $live4 -QuietMode
    $missing = Join-Path $live4 'tools\deepseek-gate\gate.py'
    Remove-Item -LiteralPath $missing -Force
    $r4 = Invoke-Sync -RepoRoot $repo4 -FactoryLiveRoot $live4 -Check
    Assert 'T04 -Check exit 1 on missing' ($r4.Exit -eq 1) "exit=$($r4.Exit)"
    # drift reported (exit 1 is the contract; message goes to stderr)

    # ---- T05: -Check detects drifted content --------------------------------
    Write-Host 'T05 -Check detects drift -> exit 1'
    $repo5 = New-FixtureRepo 't05-repo'
    $live5 = Join-Path $work 't05-live'
    New-Item -ItemType Directory -Force -Path $live5 | Out-Null
    $null = Invoke-Sync -RepoRoot $repo5 -FactoryLiveRoot $live5 -QuietMode
    $drifted = Join-Path $live5 'tools\model-schedule\set-time-routed-model.ps1'
    [System.IO.File]::WriteAllText($drifted, "# STALE / DRIFTED`n", (New-Object System.Text.UTF8Encoding($false)))
    $r5 = Invoke-Sync -RepoRoot $repo5 -FactoryLiveRoot $live5 -Check
    Assert 'T05 -Check exit 1 on drift' ($r5.Exit -eq 1) "exit=$($r5.Exit)"
    # drift reported (exit 1 is the contract; message goes to stderr)

    # ---- T06: fail-closed on missing source dir, dest unchanged -------------
    Write-Host 'T06 fail-closed on missing source dir -> exit 1, dest unchanged'
    $repo6 = New-FixtureRepo 't06-repo'
    $live6 = Join-Path $work 't06-live'
    New-Item -ItemType Directory -Force -Path $live6 | Out-Null
    $null = Invoke-Sync -RepoRoot $repo6 -FactoryLiveRoot $live6 -QuietMode
    # capture sentinel hashes
    $sentinel = Join-Path $live6 'tools\model-schedule\set-time-routed-model.ps1'
    $sentinelHash = Get-Sha256Hex $sentinel
    # break source by removing a required dir
    Remove-Item -LiteralPath (Join-Path $repo6 'tools\deepseek-gate') -Recurse -Force
    $r6 = Invoke-Sync -RepoRoot $repo6 -FactoryLiveRoot $live6 -QuietMode
    Assert 'T06 exit 1 on missing source dir' ($r6.Exit -eq 1) "exit=$($r6.Exit)"
    Assert 'T06 dest sentinel unchanged (no partial state)' ((Test-Path -LiteralPath $sentinel) -and ((Get-Sha256Hex $sentinel) -eq $sentinelHash)) "hash changed or missing"

    # ---- T07: fail-closed on bad FactoryLiveRoot (relative) -----------------
    Write-Host 'T07 fail-closed on relative FactoryLiveRoot -> exit 1'
    $repo7 = New-FixtureRepo 't07-repo'
    $r7 = Invoke-Sync -RepoRoot $repo7 -FactoryLiveRoot 'relative\path' -QuietMode
    Assert 'T07 exit 1 on relative FactoryLiveRoot' ($r7.Exit -eq 1) "exit=$($r7.Exit)"
    # fail-closed (exit 1 is the contract)

    # ---- T08: fail-closed when staging cannot be created (no partial state) --
    Write-Host 'T08 fail-closed when FactoryLiveRoot is a file (cannot stage) -> exit 1, no writes outside'
    $repo8 = New-FixtureRepo 't08-repo'
    $live8 = Join-Path $work 't08-live-as-file'
    # Create a FILE at the FactoryLiveRoot path so staging dir creation fails.
    [System.IO.File]::WriteAllText($live8, "I am a file, not a dir`n", (New-Object System.Text.UTF8Encoding($false)))
    $before = Get-Sha256Hex $live8
    $r8 = Invoke-Sync -RepoRoot $repo8 -FactoryLiveRoot $live8 -QuietMode
    Assert 'T08 exit 1 when staging cannot be created' ($r8.Exit -eq 1) "exit=$($r8.Exit)"
    Assert 'T08 file at FactoryLiveRoot unchanged (no partial state)' ((Get-Sha256Hex $live8) -eq $before) "content changed"

    # ---- T09: -Check is read-only (no dest created) -------------------------
    Write-Host 'T09 -Check is read-only -> no writes'
    $repo9 = New-FixtureRepo 't09-repo'
    $live9 = Join-Path $work 't09-live-nonexistent'
    # do NOT create $live9
    $r9 = Invoke-Sync -RepoRoot $repo9 -FactoryLiveRoot $live9 -Check
    Assert 'T09 -Check exit 1 when dest missing' ($r9.Exit -eq 1) "exit=$($r9.Exit)"
    Assert 'T09 -Check did not create FactoryLiveRoot' (-not (Test-Path -LiteralPath $live9)) "FactoryLiveRoot was created"

    # ---- T10: fail-closed on empty source dir --------------------------------
    Write-Host 'T10 fail-closed on empty source dir -> exit 1'
    $repo10 = New-FixtureRepo 't10-repo'
    $live10 = Join-Path $work 't10-live'
    New-Item -ItemType Directory -Force -Path $live10 | Out-Null
    # empty out one source dir
    Get-ChildItem -LiteralPath (Join-Path $repo10 'tools\model-schedule') -File | Remove-Item -Force
    $r10 = Invoke-Sync -RepoRoot $repo10 -FactoryLiveRoot $live10 -QuietMode
    Assert 'T10 exit 1 on empty source dir' ($r10.Exit -eq 1) "exit=$($r10.Exit)"
    # fail-closed (exit 1 is the contract)

    # ---- T11: sync creates target dirs as needed -----------------------------
    Write-Host 'T11 sync creates target dirs when FactoryLiveRoot exists but subdirs do not'
    $repo11 = New-FixtureRepo 't11-repo'
    $live11 = Join-Path $work 't11-live'
    New-Item -ItemType Directory -Force -Path $live11 | Out-Null
    $r11 = Invoke-Sync -RepoRoot $repo11 -FactoryLiveRoot $live11 -QuietMode
    Assert 'T11 exit 0' ($r11.Exit -eq 0) "exit=$($r11.Exit) out=$($r11.Output)"
    Assert-DestMatchesRepo 'T11 dest matches repo' $repo11 $live11

    # ---- T12: only writes under FactoryLiveRoot (no repo mutation) -----------
    Write-Host 'T12 sync does not mutate repo root'
    $repo12 = New-FixtureRepo 't12-repo'
    $live12 = Join-Path $work 't12-live'
    New-Item -ItemType Directory -Force -Path $live12 | Out-Null
    # snapshot repo hashes
    $beforeHashes = @{}
    foreach ($f in (Get-RepoFiles $repo12)) { $beforeHashes[$f.RelativePath] = Get-Sha256Hex $f.SourcePath }
    $r12 = Invoke-Sync -RepoRoot $repo12 -FactoryLiveRoot $live12 -QuietMode
    Assert 'T12 exit 0' ($r12.Exit -eq 0) "exit=$($r12.Exit)"
    $mutated = $false
    foreach ($f in (Get-RepoFiles $repo12)) { if ((Get-Sha256Hex $f.SourcePath) -ne $beforeHashes[$f.RelativePath]) { $mutated = $true } }
    Assert 'T12 repo files unchanged after sync' (-not $mutated)

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

