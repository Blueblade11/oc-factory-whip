#Requires -Version 5.1
<#
.SYNOPSIS
    Fast preflight guard for module manifest digests and root/module drift.

.DESCRIPTION
    Fails fast (target <60s) on:
      (a) manifest digest mismatch (via factory-modules.ps1 verify),
      (b) raw-CRLF hash convention misuse (a shipped .ps1 whose manifest
          digest equals the raw Get-FileHash but differs from the LF-normalized
          digest),
      (c) compat-copy drift across the 18 root<->module pairs in
          module-layout-tests.ps1 (N check),
      (d) root installed-mirror drift (T1123): every manifest destination that
          is present at the repo root must be either a Compatibility shim whose
          $target forwards to the manifest module source, or a byte-identical
          mirror of that source (LF-normalized sha256 == manifest digest).

    Reuses Invoke-FactoryModuleVerify and Get-FactoryFileSha256 from
    factory-modules.ps1 instead of duplicating hashing.

    Dot-source to reuse Test-RootModuleDrift without running the CLI:
        . ./tools/root-module-drift-guard.ps1
        Test-RootModuleDrift -RepoRoot C:\repo

    Exit codes: 0 = clean, 1 = drift found, 2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$ModulesRoot = '',
    [object[]]$CompatPairs = $null,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
}
$RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

# Preserve our own parameter values: dot-sourcing factory-modules.ps1 runs its
# param() block in this scope and would otherwise clobber them.
$savedRepoRoot = $RepoRoot
$savedModulesRoot = $ModulesRoot
$savedCompatPairs = $CompatPairs
$savedJson = $Json

# Reuse the canonical factory module verifier/hashing.
. (Join-Path $scriptDir 'factory-modules.ps1')

$RepoRoot = $savedRepoRoot
$ModulesRoot = $savedModulesRoot
$CompatPairs = $savedCompatPairs
$Json = $savedJson

$script:RootModuleDriftCompatPairs = @(
    @{ Old = 'config\AGENTS.md'; New = 'modules\factory-config\config\AGENTS.md' },
    @{ Old = 'config\opencode.json.template'; New = 'modules\factory-config\template\opencode.json.template' },
    @{ Old = 'config\profile.schema.json'; New = 'modules\factory-config\schema\profile.schema.json' },
    # NOTE (T345/#426 via T583): config\profiles\legacy-basalt.json has NO module
    # counterpart anymore - it is an explicit opt-in host profile, never shipped by
    # the factory-config manifest (docs/host-profiles/README.md).
    @{ Old = 'config\local\README.md'; New = 'modules\factory-adapters\adapters\llama-swap\local-README.md' },
    @{ Old = 'config\local\llama-swap\README.md'; New = 'modules\factory-adapters\adapters\llama-swap\README.md' },
    @{ Old = 'config\local\llama-swap\swap.yaml'; New = 'modules\factory-adapters\adapters\llama-swap\swap.yaml' },
    @{ Old = 'tools\deepseek-gate\README.md'; New = 'modules\factory-adapters\adapters\deepseek-gate\README.md' },
    @{ Old = 'tools\deepseek-gate\gate-config.json'; New = 'modules\factory-adapters\adapters\deepseek-gate\gate-config.json' },
    @{ Old = 'tools\deepseek-gate\gate.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\gate.py' },
    @{ Old = 'tools\deepseek-gate\proxy.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\proxy.py' },
    @{ Old = 'tools\deepseek-gate\_gen_holidays.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\_gen_holidays.py' },
    @{ Old = 'tools\deepseek-gate\test_gate.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\test_gate.py' },
    @{ Old = 'tools\deepseek-gate\holidays-cn.json'; New = 'modules\factory-adapters\adapters\deepseek-gate\holidays-cn.json' },
    @{ Old = 'tools\deepseek-usage-audit.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\usage-audit.py' },
    @{ Old = 'tools\agent-session-gc.py'; New = 'modules\factory-tools\tools\agent-session-gc.py' },
    @{ Old = 'tools\agent-session-gc-tests.py'; New = 'modules\factory-tools\tools\agent-session-gc-tests.py' },
    @{ Old = 'tools\repo-access-baseline.json'; New = 'modules\factory-tools\tools\repo-access-baseline.json' }
)

# Root destinations that are intentionally pointer stubs rather than mirrors of
# the module source (module-move rework, T930 and the factory-core split). Each
# stub must still name its module directory; a stale allow-list entry fails.
$script:RootModuleDriftStubs = @(
    'orchestration/harness/README.md',
    'tools/dashboard/README.md'
)

function Test-RootModuleDrift {
    param(
        [string]$RepoRoot = '',
        [string]$ModulesRoot = '',
        [object[]]$CompatPairs = $null
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = $script:RepoRoot }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
    if ([string]::IsNullOrWhiteSpace($ModulesRoot)) { $ModulesRoot = Join-Path $RepoRoot 'modules' }
    $ModulesRoot = [System.IO.Path]::GetFullPath($ModulesRoot)
    if ($null -eq $CompatPairs) { $CompatPairs = $script:RootModuleDriftCompatPairs }

    $errors = @()
    $fixes = @()

    # (a) manifest digest mismatch + structural verify.
    $verify = Invoke-FactoryModuleVerify -ModulesRoot $ModulesRoot
    foreach ($e in @($verify.Errors)) {
        $errors += "[manifest] $e"
    }
    if (@($verify.Errors).Count -gt 0) {
        $fixes += "Run: pwsh -NoProfile -File tools/factory-modules.ps1 verify"
    }

    # (b) raw-CRLF hash convention misuse for shipped .ps1 entries.
    if (Test-Path -LiteralPath $ModulesRoot -PathType Container) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $ModulesRoot -Directory | Sort-Object Name)) {
            $manifestPath = Join-Path $dir.FullName 'manifest.json'
            if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
            try {
                $manifest = (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8) | ConvertFrom-Json
            }
            catch { continue }
            $files = @()
            if ($manifest.PSObject.Properties['files']) { $files = @($manifest.files) }
            foreach ($f in $files) {
                $src = [string]$f.src
                if (-not $src.ToLowerInvariant().EndsWith('.ps1')) { continue }
                $full = [System.IO.Path]::GetFullPath((Join-Path $dir.FullName $src))
                if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
                $rawBytes = [System.IO.File]::ReadAllBytes($full)
                $rawSha = [System.Security.Cryptography.SHA256]::Create()
                try { $rawHash = (($rawSha.ComputeHash($rawBytes)) | ForEach-Object { $_.ToString('X2') }) -join '' } finally { $rawSha.Dispose() }
                $lfHash = Get-FactoryFileSha256 -Path $full
                $manifestHash = ([string]$f.sha256).ToUpperInvariant()
                if ($rawHash -ne $lfHash -and $manifestHash -eq $rawHash) {
                    $errors += "[raw-hash] modules/$($dir.Name)/$src : manifest digest was computed with raw Get-FileHash ($rawHash) instead of LF-normalized ($lfHash)"
                }
            }
        }
    }
    if ($errors -match '\[raw-hash\]') {
        $fixes += "Refresh manifest digests with LF-normalized Get-FactoryFileSha256 (never raw Get-FileHash on CRLF checkouts)."
    }

    # (c) compat-copy drift across the root/module compat pairs.
    $driftFound = $false
    foreach ($pair in @($CompatPairs)) {
        $oldPath = Join-Path $RepoRoot $pair.Old
        $newPath = Join-Path $RepoRoot $pair.New
        if (-not (Test-Path -LiteralPath $oldPath -PathType Leaf)) {
            $errors += "[compat-copy] missing root copy: $($pair.Old)"
            $driftFound = $true
            continue
        }
        if (-not (Test-Path -LiteralPath $newPath -PathType Leaf)) {
            $errors += "[compat-copy] missing module source: $($pair.New)"
            $driftFound = $true
            continue
        }
        $oldBytes = [System.IO.File]::ReadAllBytes($oldPath)
        $newBytes = [System.IO.File]::ReadAllBytes($newPath)
        if ($oldBytes.Length -ne $newBytes.Length) {
            $errors += "[compat-copy] drift: $($pair.Old) vs $($pair.New) (size differs)"
            $driftFound = $true
            continue
        }
        $differs = $false
        for ($i = 0; $i -lt $oldBytes.Length; $i++) {
            if ($oldBytes[$i] -ne $newBytes[$i]) { $differs = $true; break }
        }
        if ($differs) {
            $errors += "[compat-copy] drift: $($pair.Old) vs $($pair.New) (content differs)"
            $driftFound = $true
        }
    }
    if ($driftFound) {
        $fixes += "Mirror the module source path onto the root compat-copy path (byte-identical)."
    }

    # (d) root installed-mirror drift (T1123): factory-modules verify hashes only
    # module sources, so a root/dest copy edited directly (or synced only on one
    # side) passed silently. Every manifest destination present at the repo root
    # must be a Compatibility shim forwarding to the manifest source or a
    # byte-identical mirror of it; absent dests are simply not installed here.
    $rootMirrorDrift = $false
    $stubSet = @{}
    foreach ($s in @($script:RootModuleDriftStubs)) { $stubSet[$s.ToLowerInvariant()] = $true }
    if (Test-Path -LiteralPath $ModulesRoot -PathType Container) {
        $mirrorModules = @()
        try { $mirrorModules = @(Get-FactoryModules -ModulesRoot $ModulesRoot) } catch { $mirrorModules = @() }
        foreach ($m in $mirrorModules) {
            foreach ($f in @($m.Files)) {
                if (-not $f.PSObject.Properties['dest'] -or -not $f.PSObject.Properties['src']) { continue }
                $normDest = Test-FactoryRelativeDest ([string]$f.dest)
                if (-not $normDest) { continue }
                $destFull = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $normDest))
                if (-not (Test-Path -LiteralPath $destFull -PathType Leaf)) { continue }
                $srcRel = 'modules/' + $m.DirName + '/' + ([string]$f.src -replace '\\', '/')
                $srcFull = [System.IO.Path]::GetFullPath((Join-Path $m.Root ([string]$f.src)))
                if ($stubSet.ContainsKey($normDest.ToLowerInvariant())) {
                    $stubText = [System.IO.File]::ReadAllText($destFull, [System.Text.Encoding]::UTF8)
                    $needle = 'modules/' + $m.DirName + '/'
                    if ($stubText.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                        $errors += "[root-stub] ${normDest}: allow-listed pointer stub no longer references '$needle' (stale allow-list entry)"
                    }
                    continue
                }
                $destText = [System.IO.File]::ReadAllText($destFull, [System.Text.Encoding]::UTF8)
                $shimMatch = [regex]::Match($destText, "(?im)^\s*\`$target\s*=\s*Join-Path\s+\`$PSScriptRoot\s+['""]([^'""]+)['""]")
                if ($shimMatch.Success) {
                    $shimRel = $shimMatch.Groups[1].Value
                    $shimFull = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $destFull) $shimRel))
                    if ($destText -notmatch '(?i)Compatibility shim') {
                        $errors += "[root-mirror] ${normDest}: has a `$target forwarder but no 'Compatibility shim' marker; expected a byte-identical mirror of $srcRel"
                        $rootMirrorDrift = $true
                    }
                    elseif ($shimFull -ne $srcFull) {
                        $errors += "[root-shim] ${normDest}: shim forwards to '$shimRel' (resolves to $shimFull), expected module source $srcRel"
                        $rootMirrorDrift = $true
                    }
                    elseif (-not (Test-Path -LiteralPath $shimFull -PathType Leaf)) {
                        $errors += "[root-shim] ${normDest}: shim target does not exist: $shimRel"
                        $rootMirrorDrift = $true
                    }
                    continue
                }
                $destHash = Get-FactoryFileSha256 -Path $destFull
                $manifestHash = ([string]$f.sha256).ToUpperInvariant()
                if ($destHash -ne $manifestHash) {
                    $errors += "[root-mirror] ${normDest}: root installed mirror drifted from module source $srcRel (root $destHash, manifest $manifestHash); sync the module source onto the root mirror or replace the root copy with a Compatibility shim"
                    $rootMirrorDrift = $true
                }
            }
        }
    }
    if ($rootMirrorDrift) {
        $fixes += "Sync stale root mirrors from their module source (then factory-modules.ps1 refresh-manifest), or make the root copy a Compatibility shim forwarding to the module source."
    }

    if ($errors.Count -eq 0) {
        $fixes = @("No action required.")
    }
    else {
        if ($fixes.Count -eq 0) { $fixes = @("Inspect the errors above and re-run this guard.") }
    }

    return [pscustomobject]@{
        Ok = ($errors.Count -eq 0)
        Errors = @($errors)
        FixCommands = @($fixes)
        RepoRoot = $RepoRoot
        ModulesRoot = $ModulesRoot
    }
}

# CLI entry point.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Test-RootModuleDrift -RepoRoot $RepoRoot -ModulesRoot $ModulesRoot -CompatPairs $CompatPairs
        if ($Json) {
            Write-Output ($result | ConvertTo-Json -Depth 6)
        }
        else {
            if ($result.Ok) {
                Write-Host "root-module-drift-guard: OK ($($result.Errors.Count) errors)"
            }
            else {
                Write-Host "root-module-drift-guard: FAIL ($($result.Errors.Count) error(s))" -ForegroundColor Red
                foreach ($e in @($result.Errors)) { Write-Host "  $e" -ForegroundColor Red }
                Write-Host "Fix commands:"
                foreach ($c in @($result.FixCommands)) { Write-Host "  - $c" }
            }
        }
        if ($result.Ok) { exit 0 } else { exit 1 }
    }
    catch {
        Write-Host "root-module-drift-guard: ERROR $($_.Exception.Message)" -ForegroundColor Red
        exit 2
    }
}
