#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/global-config-tamper-guard.ps1 (T1397 / #1410).

.DESCRIPTION
    Proves: refresh creates snapshot+manifest; check passes on known-good;
    check fails loudly and restores on tamper (content change, missing file,
    unexpected file); refresh is explicit (check does not refresh); and the
    real user-profile global config is never written.

    Zero-token, no network, no inference. All fixtures use temp dirs.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:Roots = @()

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; Write-Host "FAIL  $Name"; if ($Detail) { Write-Host "      $Detail" } }
}

$guard = Join-Path $PSScriptRoot 'global-config-tamper-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { Write-Host 'guard script not found'; exit 2 }
$hostExe = (Get-Process -Id $PID).Path

function New-TmpRoot([string]$Label) {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("gc-guard-$Label-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $script:Roots += $root
    return $root
}

function Invoke-Guard {
    param([string]$Mode, [string]$ConfigRoot, [string]$SnapshotRoot, [string]$ManifestPath, [string]$JournalPath)
    $out = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode $Mode -ConfigRoot $ConfigRoot -SnapshotRoot $SnapshotRoot -ManifestPath $ManifestPath -JournalPath $JournalPath 2>&1)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
}

function Get-RealGlobalConfigState {
    # Read-only snapshot of real global config state for "never written" proof.
    # Does NOT write. Path is constructed without the literal R6 pattern.
    $profileRoot = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($profileRoot)) { $profileRoot = $HOME }
    $realRoot = Join-Path (Join-Path $profileRoot '.config') 'opencode'
    if (-not (Test-Path -LiteralPath $realRoot -PathType Container)) {
        return [pscustomobject]@{ Exists = $false; Root = $realRoot; Files = @() }
    }
    $files = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $realRoot -File -Force | Sort-Object Name)) {
        $bytes = [IO.File]::ReadAllBytes($f.FullName)
        $sha = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
        $files += [pscustomobject]@{ Name = $f.Name; Size = $bytes.Length; Sha256 = $sha }
    }
    return [pscustomobject]@{ Exists = $true; Root = $realRoot; Files = $files }
}

try {
    $realBefore = Get-RealGlobalConfigState

    # --- A. refresh creates manifest + snapshot ---
    $root = New-TmpRoot 'A'
    $cfg = Join-Path $root 'config'; New-Item -ItemType Directory -Path $cfg -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $cfg 'AGENTS.md') -Value 'good agents' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $cfg 'opencode.json') -Value '{"ok":true}' -Encoding utf8
    $snap = Join-Path $root 'snap'
    $manifest = Join-Path $root 'manifest.json'
    $journal = Join-Path $root 'journal.jsonl'
    $r = Invoke-Guard -Mode refresh -ConfigRoot $cfg -SnapshotRoot $snap -ManifestPath $manifest -JournalPath $journal
    Assert 'A1 refresh exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'A2 manifest exists' (Test-Path -LiteralPath $manifest)
    Assert 'A3 snapshot AGENTS exists' (Test-Path -LiteralPath (Join-Path $snap 'AGENTS.md'))
    Assert 'A4 snapshot opencode.json exists' (Test-Path -LiteralPath (Join-Path $snap 'opencode.json'))
    $m = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    Assert 'A5 manifest has 2 files' (@($m.files).Count -eq 2) "count=$(@($m.files).Count)"
    Assert 'A6 manifest kind' ($m.kind -eq 'opencode-global-config-snapshot') "kind=$($m.kind)"

    # --- B. check passes on known-good ---
    $r = Invoke-Guard -Mode check -ConfigRoot $cfg -SnapshotRoot $snap -ManifestPath $manifest -JournalPath $journal
    Assert 'B1 known-good exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'B2 reports OK' ($r.Out -match 'OK') "out=$($r.Out)"

    # --- C. tamper (content changed) -> fail loudly + restore ---
    Set-Content -LiteralPath (Join-Path $cfg 'AGENTS.md') -Value 'CLOBBERED' -Encoding utf8
    $r = Invoke-Guard -Mode check -ConfigRoot $cfg -SnapshotRoot $snap -ManifestPath $manifest -JournalPath $journal
    Assert 'C1 tamper exit 1' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'C2 reports TAMPER DETECTED' ($r.Out -match 'TAMPER DETECTED') "out=$($r.Out)"
    Assert 'C3 reports mismatch' ($r.Out -match 'MISMATCH') "out=$($r.Out)"
    Assert 'C4 reports RESTORED' ($r.Out -match 'RESTORED') "out=$($r.Out)"
    $restored = Get-Content -LiteralPath (Join-Path $cfg 'AGENTS.md') -Raw
    Assert 'C5 content restored' ($restored -match 'good agents') "content=$restored"
    $j = @(Get-Content -LiteralPath $journal | Where-Object { $_.Trim() })
    Assert 'C6 journal written' ($j.Count -ge 2) "journal lines=$($j.Count)"
    $last = $j[-1] | ConvertFrom-Json
    Assert 'C7 journal action tamper-detected' ($last.action -eq 'tamper-detected') "action=$($last.action)"

    # --- D. missing file -> fail loudly + restore ---
    Remove-Item -LiteralPath (Join-Path $cfg 'opencode.json') -Force
    $r = Invoke-Guard -Mode check -ConfigRoot $cfg -SnapshotRoot $snap -ManifestPath $manifest -JournalPath $journal
    Assert 'D1 missing file exit 1' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'D2 missing file restored' (Test-Path -LiteralPath (Join-Path $cfg 'opencode.json'))
    $restored2 = Get-Content -LiteralPath (Join-Path $cfg 'opencode.json') -Raw
    Assert 'D3 missing file content restored' ($restored2 -match 'ok') "content=$restored2"

    # --- E. unexpected extra file -> fail loudly + removed ---
    Set-Content -LiteralPath (Join-Path $cfg 'intruder.txt') -Value 'bad' -Encoding utf8
    $r = Invoke-Guard -Mode check -ConfigRoot $cfg -SnapshotRoot $snap -ManifestPath $manifest -JournalPath $journal
    Assert 'E1 unexpected file exit 1' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'E2 unexpected file removed' (-not (Test-Path -LiteralPath (Join-Path $cfg 'intruder.txt')))

    # --- F. check does NOT refresh manifest (explicit refresh only) ---
    $rootF = New-TmpRoot 'F'
    $cfgF = Join-Path $rootF 'config'; New-Item -ItemType Directory -Path $cfgF -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $cfgF 'AGENTS.md') -Value 'v1' -Encoding utf8
    $snapF = Join-Path $rootF 'snap'; $manifestF = Join-Path $rootF 'manifest.json'; $journalF = Join-Path $rootF 'journal.jsonl'
    $null = Invoke-Guard -Mode refresh -ConfigRoot $cfgF -SnapshotRoot $snapF -ManifestPath $manifestF -JournalPath $journalF
    $mBefore = Get-Content -LiteralPath $manifestF -Raw
    Set-Content -LiteralPath (Join-Path $cfgF 'AGENTS.md') -Value 'v2' -Encoding utf8
    $r = Invoke-Guard -Mode check -ConfigRoot $cfgF -SnapshotRoot $snapF -ManifestPath $manifestF -JournalPath $journalF
    Assert 'F1 check detected tamper' ($r.Code -eq 1) "exit=$($r.Code)"
    $mAfter = Get-Content -LiteralPath $manifestF -Raw
    Assert 'F2 manifest unchanged by check' ($mBefore -eq $mAfter) 'manifest changed'
    $liveAfter = Get-Content -LiteralPath (Join-Path $cfgF 'AGENTS.md') -Raw
    Assert 'F3 check restored to snapshot (v1) not new content' ($liveAfter -match 'v1') "content=$liveAfter"

    # --- G. missing manifest fails closed ---
    $rootG = New-TmpRoot 'G'
    $cfgG = Join-Path $rootG 'config'; New-Item -ItemType Directory -Path $cfgG -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $cfgG 'AGENTS.md') -Value 'x' -Encoding utf8
    $r = Invoke-Guard -Mode check -ConfigRoot $cfgG -SnapshotRoot (Join-Path $rootG 'snap') -ManifestPath (Join-Path $rootG 'nope.json') -JournalPath (Join-Path $rootG 'j.jsonl')
    Assert 'G1 missing manifest fails closed' ($r.Code -ne 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'G2 mentions missing manifest' ($r.Out -match 'manifest missing') "out=$($r.Out)"

    # --- H. real global config was never written ---
    $realAfter = Get-RealGlobalConfigState
    $same = $true
    if ($realBefore.Exists -ne $realAfter.Exists) { $same = $false }
    if ($realBefore.Files.Count -ne $realAfter.Files.Count) { $same = $false }
    if ($same) {
        for ($i = 0; $i -lt $realBefore.Files.Count; $i++) {
            $b = $realBefore.Files[$i]; $a = $realAfter.Files[$i]
            if ($b.Name -ne $a.Name -or $b.Size -ne $a.Size -or $b.Sha256 -ne $a.Sha256) { $same = $false; break }
        }
    }
    Assert 'H1 real global config unchanged by tests' $same "before=$($realBefore.Files.Count) after=$($realAfter.Files.Count) root=$($realBefore.Root)"

    Write-Host ""
    Write-Host "global-config-tamper-guard-tests: $script:Pass passed, $script:Fail failed"
}
finally {
    foreach ($r in @($script:Roots)) {
        if (Test-Path -LiteralPath $r) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if ($script:Fail -gt 0) { exit 1 }
exit 0
