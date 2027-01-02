# factory.ps1 - Factory CLI: project layer install / uninstall (T069, phase 4).
#
# Creates or removes a self-contained Factory project layer at <project>/.factory/:
#
#   <project>/.factory/
#     factory.json       project manifest: schema, project, mode, engine pin,
#                        module snapshot, createdAt, recorded file hashes
#     profile.json       project profile override scaffold (inherits the global
#                        profile; '@inherit' = keep the global value)
#     AGENTS.md          project-local portable instructions
#     engine/            vendored engine copy (only with -Mode vendored):
#                        orchestration/harness/* + orchestration/state/.gitignore
#
# Modes (design 04-inheritance-and-isolation.md, DECISIONS Q-1):
#   linked   (default) pin the global engine: version + manifest sha recorded,
#            nothing copied from factory-core. Requires a global install at run time.
#   vendored engine sources copied into .factory/engine/ (hash-verified against
#            the factory-core manifest), so the project runs with NO global install.
#
# Precedence is project > global > built-in defaults: a project overrides only
# the keys it declares (Merge-ProjectProfile is the reference implementation).
# Global updates never rewrite a project layer.
#
# Commands:
#   factory.ps1 install   -Project <path> [-Mode linked|vendored] [-DryRun] [-Force]
#             [-Registry <projects.json>] [-GlobalRoot <dir>] [-SourceRoot <dir>] [-NoRegister]
#   factory.ps1 uninstall -Project <path> [-DryRun] [-Force]
#             [-Registry <projects.json>] [-GlobalRoot <dir>] [-NoRegister]
#   factory.ps1 update   -Scope global|project -Module <name>|all [-From <repo|path>] [-Check] [-DryRun]
#   factory.ps1 help
#
# Behaviour:
#   * -Project must exist (exit 2 otherwise). Only <project>/.factory/ and the
#     central project registry are ever written - never project source files,
#     .harness/, global config or opencode.json.
#   * An existing .factory/ is refused without -Force; with -Force a differing
#     existing file is preserved as <file>.bak (first original only) before it
#     is replaced, and files recorded by the previous layer are carried into the
#     new manifest so uninstall can always remove what an earlier install wrote.
#   * The registry is orchestration/state/projects.json under the global install
#     root (same format/handling as `harness.ps1 init -Register`): idempotent,
#     existing entries preserved, corrupt registry refused fail-closed.
#   * uninstall removes only files recorded in factory.json, hash-verified; a
#     locally modified file is refused (exit 1) unless -Force. Missing .factory/
#     is a clean no-op (exit 0).
#   * -DryRun prints planned actions and writes nothing.
#
# Exit codes: 0 = ok, 1 = failure/refused, 2 = usage/IO error.
#
# Dot-sourceable: functions are exported; the CLI block only runs when executed
# directly (same pattern as factory-modules.ps1 / boundary-check.ps1).
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7 (no ternary, no ??,
# no -AsHashtable, no GetRelativePath, no pwsh-only cmdlets).

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Verb = 'help',
    [string]$Project,
    [string]$Mode = 'linked',
    [switch]$DryRun,
    [switch]$Force,
    # Registry path override; default <GlobalRoot>/orchestration/state/projects.json.
    [string]$Registry,
    # Global install root (the live opencode config dir by default).
    [string]$GlobalRoot = (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode'),
    # Source root override (repo checkout or live install); default from script location.
    [string]$SourceRoot,
    [switch]$NoRegister,
    # Module lifecycle (T070): per-module update/uninstall scope and selectors.
    [string]$Scope = 'global',
    [string]$Module,
    [switch]$Check,
    [Alias('Source')]
    [string]$From,
    # Installed-modules registry override (default <GlobalRoot>/orchestration/state/modules.json).
    [string]$ModulesRegistry,
    # Required reason when -Force is used to override a dependency or a modified-file refusal.
    [string]$Reason,
    # Harness-alias compat: target engine/install dir (global scope) override.
    [string]$TargetDir,
    # Projects registry override for safe-boundary scan (defaults to <GlobalRoot>/orchestration/state/projects.json).
    [string]$ProjectRegistry
)

$ErrorActionPreference = 'Stop'

# Captured at load time: when this file is dot-sourced, $PSScriptRoot inside
# functions called later must not be relied on (boundary-check.ps1 pattern).
$script:FactoryToolsDir = $PSScriptRoot
$script:FactoryInvokedDirectly = ($MyInvocation.InvocationName -ne '.')

function Assert-FactoryHelper {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($script:FactoryInvokedDirectly) {
            Write-Host "[factory][ERROR] helper not found: $Path" -ForegroundColor Red
            exit 2
        }
        throw "helper not found: $Path"
    }
}

# Module manifest loader/verifier (hashing, module set, path safety).
$moduleHelper = Join-Path $script:FactoryToolsDir 'factory-modules.ps1'
Assert-FactoryHelper -Path $moduleHelper
. $moduleHelper

# Pure profile helpers (JSON object access, canonical writer, deep copy).
$renderHelper = Join-Path $script:FactoryToolsDir 'profile-render.ps1'
Assert-FactoryHelper -Path $renderHelper
. $renderHelper

# ---------------------------------------------------------------- output

function Write-FactoryInfo { param([string]$Message) Write-Host "[factory] $Message" }
function Write-FactoryWarn { param([string]$Message) Write-Host "[factory][WARN] $Message" -ForegroundColor Yellow }
function Write-FactoryError { param([string]$Message) Write-Host "[factory][ERROR] $Message" -ForegroundColor Red }

# ---------------------------------------------------------------- generic helpers

function Get-FactoryBytesSha256 {
    # SHA-256 of a byte buffer with CRLF normalized to LF (same convention as
    # Get-FactoryFileSha256 in factory-modules.ps1, so planned and written
    # content compare equal across platforms).
    param([byte[]]$Bytes)
    $ms = New-Object System.IO.MemoryStream
    try {
        for ($i = 0; $i -lt $Bytes.Length; $i++) {
            if ($Bytes[$i] -eq 13 -and ($i + 1) -lt $Bytes.Length -and $Bytes[$i + 1] -eq 10) { continue }
            $ms.WriteByte($Bytes[$i])
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash($ms.ToArray()) } finally { $sha.Dispose() }
    }
    finally { $ms.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Write-FactoryBytes {
    # Write bytes verbatim (never line-ending-transformed), creating parents.
    param([string]$Path, [byte[]]$Bytes)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
}

function Remove-EmptyDirectories {
    # Prune empty directories below (and including nothing above) $Root.
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root)) { return }
    $dirs = @(Get-ChildItem -LiteralPath $Root -Directory -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending)
    foreach ($d in $dirs) {
        $entries = @(Get-ChildItem -LiteralPath $d.FullName -Force)
        if ($entries.Count -eq 0) { Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- project / source resolution

function Resolve-FactoryProjectPath {
    # Resolve -Project to an existing directory (usage/IO error when absent).
    param([string]$Path)
    if (-not $Path) { Write-FactoryError 'missing -Project <path>'; return $null }
    if (-not (Test-Path -LiteralPath $Path)) { Write-FactoryError "project path not found: $Path"; return $null }
    $item = Get-Item -LiteralPath $Path
    if (-not $item.PSIsContainer) { Write-FactoryError "project path is not a directory: $Path"; return $null }
    return $item.FullName
}

function Resolve-FactoryRegistryPath {
    # Explicit -Registry wins; otherwise the registry beside the global engine
    # (same default as harness.ps1 init -Register: <root>/orchestration/state/projects.json).
    param([string]$Registry, [string]$GlobalRoot)
    if ($Registry) { return $Registry }
    return (Join-Path (Join-Path (Join-Path $GlobalRoot 'orchestration') 'state') 'projects.json')
}

function Resolve-FactorySourceRoot {
    # Repo checkout root when modules/ is reachable from the script location,
    # otherwise the live install root (<LiveDir>, the parent of tools/).
    param([string]$Root)
    if ($Root) {
        if (-not (Test-Path -LiteralPath $Root)) { throw "source root not found: $Root" }
        return (Get-Item -LiteralPath $Root).FullName
    }
    $candidate = Split-Path -Parent $script:FactoryToolsDir
    while ($candidate) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'modules')) { return $candidate }
        $parent = Split-Path -Parent $candidate
        if (-not $parent -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
    return (Split-Path -Parent $script:FactoryToolsDir)
}

function Get-FactoryEngineVersion {
    # $script:EngineVersion from a harness.ps1 (module or live layout).
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $m = Select-String -LiteralPath $Path -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return $null
}

function Get-FactoryCoreInstall {
    # Engine identity and source file set of factory-core.
    # Module checkout first (manifest is authoritative); a live install (no
    # modules/) falls back to the deployed orchestration/harness tree.
    # Returns: Source Version ManifestSha256 HarnessSha256 Root Files(@{Src,Dest,Sha})
    param([string]$SourceRoot)
    $moduleRoot = Join-Path (Join-Path $SourceRoot 'modules') 'factory-core'
    $manifestPath = Join-Path $moduleRoot 'manifest.json'
    $harnessDir = Join-Path (Join-Path $SourceRoot 'orchestration') 'harness'

    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $files = @()
        foreach ($f in @($manifest.files)) {
            $files += [pscustomobject]@{
                Src  = (Join-Path $moduleRoot ([string]$f.src))
                Dest = ([string]$f.dest).Replace('\', '/')
                Sha  = ([string]$f.sha256).ToUpperInvariant()
            }
        }
        # Runtime state guard shipped beside the engine (not a manifest file: its
        # destination is orchestration/state, outside factory-core's install root).
        $stateGitignore = Join-Path $moduleRoot 'state\.gitignore'
        if (Test-Path -LiteralPath $stateGitignore -PathType Leaf) {
            $files += [pscustomobject]@{ Src = $stateGitignore; Dest = 'orchestration/state/.gitignore'; Sha = $null }
        }
        $harnessSrc = Join-Path $moduleRoot 'engine\harness.ps1'
        if (-not (Test-Path -LiteralPath $harnessSrc -PathType Leaf)) { throw "factory-core manifest has no engine/harness.ps1 at $moduleRoot" }
        return [pscustomobject]@{
            Source         = 'module'
            Version        = [string]$manifest.version
            ManifestSha256 = (Get-FactoryFileSha256 -Path $manifestPath)
            HarnessSha256  = (Get-FactoryFileSha256 -Path $harnessSrc)
            Root           = $moduleRoot
            Files          = @($files)
        }
    }

    $harnessPath = Join-Path $harnessDir 'harness.ps1'
    if (-not (Test-Path -LiteralPath $harnessPath -PathType Leaf)) {
        throw "cannot resolve a Factory engine: neither '$manifestPath' nor '$harnessPath' exists"
    }
    $files = @()
    $harnessFull = (Get-Item -LiteralPath $harnessDir).FullName.TrimEnd('\', '/')
    foreach ($file in @(Get-ChildItem -LiteralPath $harnessDir -File -Recurse | Sort-Object FullName)) {
        $rel = $file.FullName.Substring($harnessFull.Length).TrimStart('\', '/').Replace('\', '/')
        $files += [pscustomobject]@{ Src = $file.FullName; Dest = "orchestration/harness/$rel"; Sha = $null }
    }
    $stateGitignore = Join-Path (Join-Path $SourceRoot 'orchestration') 'state\.gitignore'
    if (Test-Path -LiteralPath $stateGitignore -PathType Leaf) {
        $files += [pscustomobject]@{ Src = $stateGitignore; Dest = 'orchestration/state/.gitignore'; Sha = $null }
    }
    return [pscustomobject]@{
        Source         = 'live'
        Version        = (Get-FactoryEngineVersion -Path $harnessPath)
        ManifestSha256 = $null
        HarnessSha256  = (Get-FactoryFileSha256 -Path $harnessPath)
        Root           = $harnessDir
        Files          = @($files)
    }
}

# ---------------------------------------------------------------- registry

function Read-FactoryRegistry {
    # $null when the registry does not exist (or is empty); throws when corrupt
    # (fail closed, exactly like harness.ps1 init -Register).
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if (-not $raw -or -not $raw.Trim()) { return $null }
    try { $reg = $raw | ConvertFrom-Json }
    catch { throw "Project registry corrupted at '$Path': $($_.Exception.Message). Fix or remove it, then re-run." }
    if ($null -eq $reg) { return $null }
    if (-not $reg.PSObject.Properties['projects']) {
        throw "Project registry at '$Path' has no 'projects' list. Fix or remove it, then re-run."
    }
    return $reg
}

function Get-FactoryRegistryEntries {
    param($Registry)
    $entries = @()
    if ($Registry) { foreach ($p in @($Registry.projects)) { if ($null -ne $p) { $entries += $p } } }
    return $entries
}

function Test-FactoryRegistryHasProject {
    param($Registry, [string]$ProjectPath)
    foreach ($p in (Get-FactoryRegistryEntries -Registry $Registry)) {
        if ($p -and $p.path -and ([string]$p.path -eq $ProjectPath)) { return $true }
    }
    return $false
}

function Write-FactoryRegistry {
    # Atomic write (tmp + move), preserving every existing entry.
    param([string]$Path, $Registry)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp"
    ($Registry | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Add-FactoryRegistryProject {
    # Idempotent: returns $true when the registry was changed, $false when the
    # project was already registered.
    param([string]$Path, [string]$ProjectPath)
    $reg = Read-FactoryRegistry -Path $Path
    if ($null -eq $reg) { $reg = [ordered]@{ version = 1; projects = @() } }
    if (Test-FactoryRegistryHasProject -Registry $reg -ProjectPath $ProjectPath) { return $false }
    $list = New-Object System.Collections.ArrayList
    foreach ($prev in (Get-FactoryRegistryEntries -Registry $reg)) { [void]$list.Add($prev) }
    [void]$list.Add([ordered]@{ path = $ProjectPath; registeredAt = (Get-Date).ToUniversalTime().ToString('o') })
    $reg.projects = @($list)
    Write-FactoryRegistry -Path $Path -Registry $reg
    return $true
}

function Remove-FactoryRegistryProject {
    # Remove every entry for the project; other entries are preserved verbatim.
    # Returns $true when the registry was changed.
    param([string]$Path, [string]$ProjectPath)
    $reg = Read-FactoryRegistry -Path $Path
    if ($null -eq $reg) { return $false }
    $kept = @()
    $removed = $false
    foreach ($p in (Get-FactoryRegistryEntries -Registry $reg)) {
        if ($p -and $p.path -and ([string]$p.path -eq $ProjectPath)) { $removed = $true }
        else { $kept += $p }
    }
    if (-not $removed) { return $false }
    $reg.projects = @($kept)
    Write-FactoryRegistry -Path $Path -Registry $reg
    return $true
}

# ---------------------------------------------------------------- precedence

function Merge-ProfileLayer {
    # One precedence step: $Override wins over $Base. '@inherit' keeps the base
    # value, JSON null removes the key, objects merge recursively, everything
    # else replaces.
    param($Base, $Override)
    $ok = Get-ValueKind $Override
    if ($ok -eq 'null') { return $null }
    if (($ok -eq 'string') -and ([string]$Override -eq '@inherit')) { return (Copy-JsonValue $Base) }
    $bk = Get-ValueKind $Base
    if (($ok -eq 'object') -and ($bk -eq 'object')) {
        $out = [ordered]@{}
        foreach ($n in (Get-ObjectMemberNames $Base)) { $out[$n] = Copy-JsonValue (Get-ObjectMember $Base $n) }
        foreach ($n in (Get-ObjectMemberNames $Override)) {
            $ov = Get-ObjectMember $Override $n
            $ovk = Get-ValueKind $ov
            if ($ovk -eq 'null') { if ($out.Contains($n)) { $out.Remove($n) }; continue }
            if (($ovk -eq 'string') -and ([string]$ov -eq '@inherit')) { continue }
            if ($out.Contains($n)) { $out[$n] = Merge-ProfileLayer -Base $out[$n] -Override $ov }
            else { $out[$n] = Copy-JsonValue $ov }
        }
        return $out
    }
    return (Copy-JsonValue $Override)
}

function Merge-ProjectProfile {
    # Compose defaults -> global -> project (project > global > built-in).
    # A layer overrides only the keys it declares; '@inherit' defers explicitly.
    param($Project, $Global, $Defaults)
    $merged = $null
    $merged = Merge-ProfileLayer -Base $merged -Override $Defaults
    $merged = Merge-ProfileLayer -Base $merged -Override $Global
    $merged = Merge-ProfileLayer -Base $merged -Override $Project
    return $merged
}

# ---------------------------------------------------------------- project layer

function Get-FactoryProjectAgentsText {
    # Portable project-local instructions: no model/provider identity.
    param([string]$ProjectName)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Project Instructions - Factory project layer')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Project: $ProjectName")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('This project carries a Factory project layer in `.factory/`. It inherits from')
    [void]$sb.AppendLine('the global Factory installation and overrides only what it declares.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Precedence')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('project > global > built-in defaults')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- `.factory/profile.json` is the project inference-profile override. A value of')
    [void]$sb.AppendLine('  `@inherit` keeps the global value; null removes a key; objects merge')
    [void]$sb.AppendLine('  recursively; everything else replaces.')
    [void]$sb.AppendLine('- Keys this project does not declare are inherited from the global install.')
    [void]$sb.AppendLine('- Global updates never rewrite this project layer or `.harness/` state.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Layout')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- `.factory/factory.json` - project manifest: mode, engine pin, recorded hashes')
    [void]$sb.AppendLine('- `.factory/profile.json` - project profile override scaffold')
    [void]$sb.AppendLine('- `.factory/engine/` - vendored engine copy (only with `-Mode vendored`)')
    [void]$sb.AppendLine('- `.harness/` - project task-board state (owned by this project, never global)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Rules')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- Keep secrets out of profiles: use a file or environment reference.')
    [void]$sb.AppendLine('- Factory commands write only `.factory/` and the central project registry;')
    [void]$sb.AppendLine('  they never touch project source files.')
    [void]$sb.AppendLine('- Remove this layer with `factory uninstall -Project <project>` (hash-verified;')
    [void]$sb.AppendLine('  locally modified files are refused unless `-Force`).')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('<!-- project-specific instructions below this line -->')
    return $sb.ToString()
}

function Get-FactoryProjectPlan {
    # Everything a project install writes, fully built and hash-checked BEFORE
    # any file is touched. Returns Core Files InstalledGlobal InstalledGlobalVersion Modules.
    param([string]$ProjectPath, [string]$Mode, [string]$SourceRoot, [string]$GlobalRoot)
    $core = Get-FactoryCoreInstall -SourceRoot $SourceRoot

    $globalHarness = Join-Path (Join-Path (Join-Path $GlobalRoot 'orchestration') 'harness') 'harness.ps1'
    $installedGlobal = Test-Path -LiteralPath $globalHarness -PathType Leaf
    $installedGlobalVersion = $null
    if ($installedGlobal) { $installedGlobalVersion = Get-FactoryEngineVersion -Path $globalHarness }

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $files = @()

    $profileDoc = [ordered]@{ schema = 1; model = '@inherit'; providers = [ordered]@{} }
    $profileText = (ConvertTo-CanonicalJson $profileDoc) + "`n"
    $files += [pscustomobject]@{ Rel = 'profile.json'; Bytes = $utf8.GetBytes($profileText); Origin = 'generated' }

    $agentsText = Get-FactoryProjectAgentsText -ProjectName (Split-Path -Leaf $ProjectPath)
    $files += [pscustomobject]@{ Rel = 'AGENTS.md'; Bytes = $utf8.GetBytes($agentsText); Origin = 'generated' }

    if ($Mode -eq 'vendored') {
        foreach ($entry in @($core.Files)) {
            if (-not (Test-Path -LiteralPath $entry.Src -PathType Leaf)) { throw "engine source missing: $($entry.Src)" }
            if ($entry.Sha) {
                $actual = Get-FactoryFileSha256 -Path $entry.Src
                if ($actual -ne $entry.Sha) { throw "engine source hash mismatch for '$($entry.Src)': manifest $($entry.Sha), actual $actual" }
            }
            $files += [pscustomobject]@{ Rel = ('engine/' + $entry.Dest); Bytes = [System.IO.File]::ReadAllBytes($entry.Src); Origin = 'engine' }
        }
        # T1396 (#1408): harness.ps1 resolves board maxParallel through the shared
        # board-max-parallel.ps1 resolver. Ship that runtime dependency beside
        # the vendored engine (tools/ under the engine root, matching the
        # installed-layout lookup) so the copy runs standalone without a repo
        # checkout or global Factory install.
        $resolverSrc = $null
        foreach ($cand in @(
            (Join-Path $PSScriptRoot 'board-max-parallel.ps1'),
            (Join-Path (Join-Path $SourceRoot 'tools') 'board-max-parallel.ps1'),
            (Join-Path (Join-Path (Join-Path $SourceRoot 'modules') 'factory-tools') 'tools\board-max-parallel.ps1')
        )) {
            if ($cand -and (Test-Path -LiteralPath $cand -PathType Leaf)) { $resolverSrc = $cand; break }
        }
        if (-not $resolverSrc) { throw 'vendored engine requires shared resolver source: board-max-parallel.ps1 not found' }
        $files += [pscustomobject]@{ Rel = 'engine/tools/board-max-parallel.ps1'; Bytes = [System.IO.File]::ReadAllBytes($resolverSrc); Origin = 'engine' }
    }

    $modules = @()
    $modulesRoot = Join-Path $SourceRoot 'modules'
    if ($core.Source -eq 'module') {
        $mods = Get-FactoryModules -ModulesRoot $modulesRoot
        $order = Resolve-FactoryModuleOrder -Modules $mods
        foreach ($name in @($order.Order)) {
            $m = @($mods | Where-Object { $_.Name -eq $name })[0]
            $modules += [ordered]@{ name = $m.Name; version = $m.Version }
        }
    }
    else {
        $modules += [ordered]@{ name = 'factory-core'; version = $core.Version }
    }

    return [pscustomobject]@{
        Core                   = $core
        Files                  = @($files)
        InstalledGlobal        = [bool]$installedGlobal
        InstalledGlobalVersion = $installedGlobalVersion
        Modules                = @($modules)
    }
}

function Read-FactoryProjectManifest {
    # Parse <project>/.factory/factory.json; throws when missing/corrupt.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "project manifest not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw "project manifest is not valid JSON (${Path}): $($_.Exception.Message)" }
    if ($null -eq $doc -or -not $doc.PSObject.Properties['files']) { throw "project manifest has no 'files' list: $Path" }
    return $doc
}

function Invoke-FactoryInstall {
    param(
        [string]$ProjectPath,
        [string]$Mode,
        [switch]$DryRun,
        [switch]$Force,
        [string]$RegistryPath,
        [switch]$NoRegister,
        [string]$SourceRoot,
        [string]$GlobalRoot
    )
    $factoryDir = Join-Path $ProjectPath '.factory'
    $manifestPath = Join-Path $factoryDir 'factory.json'

    if ((Test-Path -LiteralPath $factoryDir) -and (-not $Force)) {
        Write-FactoryError "project factory layer already exists: $factoryDir (re-run with -Force to reinstall)"
        return 1
    }

    # Registry validity is checked BEFORE any write (fail closed, like the harness).
    $registryNeedsUpdate = $false
    if (-not $NoRegister) {
        try {
            $reg = Read-FactoryRegistry -Path $RegistryPath
            $registryNeedsUpdate = -not (Test-FactoryRegistryHasProject -Registry $reg -ProjectPath $ProjectPath)
        }
        catch { Write-FactoryError $_.Exception.Message; return 1 }
    }

    $plan = Get-FactoryProjectPlan -ProjectPath $ProjectPath -Mode $Mode -SourceRoot $SourceRoot -GlobalRoot $GlobalRoot

    if ($Mode -eq 'linked') {
        if (-not $plan.InstalledGlobal) {
            Write-FactoryWarn "linked mode requires a global Factory install; none found at $GlobalRoot (use -Mode vendored for a self-contained project)"
        }
        elseif ($plan.InstalledGlobalVersion -and $plan.Core.Version -and ($plan.InstalledGlobalVersion -ne $plan.Core.Version)) {
            Write-FactoryWarn "global engine v$($plan.InstalledGlobalVersion) differs from the pinned factory-core v$($plan.Core.Version)"
        }
    }

    # Files recorded by a previous layer are carried into the new manifest so
    # uninstall can always remove what an earlier install wrote.
    $carried = @()
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $prior = Read-FactoryProjectManifest -Path $manifestPath
            $factoryFullForCarry = (Get-Item -LiteralPath $factoryDir).FullName
            $planned = @{}
            foreach ($f in $plan.Files) { $planned[$f.Rel.ToLowerInvariant()] = $true }
            foreach ($entry in @($prior.files)) {
                $rel = Test-FactoryRelativeDest ([string]$entry.path)
                if (-not $rel) { continue }
                if ($planned.ContainsKey($rel.ToLowerInvariant())) { continue }
                $full = [System.IO.Path]::GetFullPath((Join-Path $factoryFullForCarry ($rel -replace '/', '\')))
                if (Test-Path -LiteralPath $full -PathType Leaf) {
                    $carried += [pscustomobject]@{ Rel = $rel; Sha256 = (Get-FactoryFileSha256 -Path $full) }
                }
            }
        }
        catch {
            if (-not $Force) { Write-FactoryError $_.Exception.Message; return 1 }
            Write-FactoryWarn "existing factory.json is unreadable; -Force overwrites it (old files stay unrecorded): $($_.Exception.Message)"
        }
    }

    if ($DryRun) {
        Write-FactoryInfo "DRYRUN install ($Mode): $ProjectPath"
        foreach ($f in $plan.Files) { Write-FactoryInfo ("  DRYRUN write  .factory/{0}" -f $f.Rel) }
        foreach ($c in $carried) { Write-FactoryInfo ("  DRYRUN keep   .factory/{0} (recorded by the previous layer)" -f $c.Rel) }
        Write-FactoryInfo '  DRYRUN write  .factory/factory.json'
        if ($NoRegister) { Write-FactoryInfo '  DRYRUN registry: skipped (-NoRegister)' }
        elseif ($registryNeedsUpdate) { Write-FactoryInfo "  DRYRUN registry: add '$ProjectPath' to $RegistryPath" }
        else { Write-FactoryInfo "  DRYRUN registry: '$ProjectPath' already registered in $RegistryPath" }
        return 0
    }

    if (-not (Test-Path -LiteralPath $factoryDir)) { New-Item -ItemType Directory -Force -Path $factoryDir | Out-Null }

    # Write the planned files; a differing existing file is preserved as
    # <file>.bak (first original only) before it is replaced.
    $recorded = [ordered]@{}
    foreach ($c in $carried) { $recorded[$c.Rel] = $c.Sha256 }
    foreach ($f in $plan.Files) {
        $full = Join-Path $factoryDir ($f.Rel -replace '/', '\')
        $newSha = Get-FactoryBytesSha256 -Bytes $f.Bytes
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $oldSha = Get-FactoryFileSha256 -Path $full
            if ($oldSha -ne $newSha) {
                $bak = "$full.bak"
                if (-not (Test-Path -LiteralPath $bak)) {
                    Copy-Item -LiteralPath $full -Destination $bak
                    Write-FactoryInfo ("  backup       .factory/{0}.bak" -f $f.Rel)
                }
            }
        }
        Write-FactoryBytes -Path $full -Bytes $f.Bytes
        $recorded[$f.Rel] = (Get-FactoryFileSha256 -Path $full)
    }
    # Backups made above are part of the layer too (uninstall must remove them).
    foreach ($f in $plan.Files) {
        $bakRel = $f.Rel + '.bak'
        $bakFull = Join-Path $factoryDir ($bakRel -replace '/', '\')
        if ((Test-Path -LiteralPath $bakFull -PathType Leaf) -and (-not $recorded.Contains($bakRel))) {
            $recorded[$bakRel] = (Get-FactoryFileSha256 -Path $bakFull)
        }
    }

    $engine = [ordered]@{
        module         = 'factory-core'
        source         = $plan.Core.Source
        version        = $plan.Core.Version
        manifestSha256 = $plan.Core.ManifestSha256
        harnessSha256  = $plan.Core.HarnessSha256
        vendored       = ($Mode -eq 'vendored')
    }
    if ($Mode -eq 'linked') {
        $engine['globalRoot'] = $GlobalRoot
        $engine['installedGlobal'] = $plan.InstalledGlobal
        $engine['installedGlobalVersion'] = $plan.InstalledGlobalVersion
    }

    $fileEntries = @()
    foreach ($k in @($recorded.Keys | Sort-Object)) {
        $fileEntries += [ordered]@{ path = $k; sha256 = $recorded[$k] }
    }
    $doc = [ordered]@{
        schema    = 1
        project   = [ordered]@{ name = (Split-Path -Leaf $ProjectPath); path = $ProjectPath }
        mode      = $Mode
        engine    = $engine
        modules   = @($plan.Modules)
        createdAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        files     = @($fileEntries)
    }
    $text = (ConvertTo-CanonicalJson $doc) + "`n"
    Write-FactoryBytes -Path $manifestPath -Bytes ([System.Text.UTF8Encoding]::new($false)).GetBytes($text)

    if ($NoRegister) { Write-FactoryInfo 'registry: skipped (-NoRegister)' }
    else {
        try {
            if (Add-FactoryRegistryProject -Path $RegistryPath -ProjectPath $ProjectPath) {
                Write-FactoryInfo "registry: registered '$ProjectPath' in $RegistryPath"
            }
            else {
                Write-FactoryInfo "registry: '$ProjectPath' already registered in $RegistryPath (unchanged)"
            }
        }
        catch { Write-FactoryError $_.Exception.Message; return 1 }
    }

    Write-FactoryInfo ("install complete: {0} ({1} file(s) recorded, mode {2})" -f $factoryDir, ($recorded.Count + 1), $Mode)
    return 0
}

function Invoke-FactoryUninstall {
    param(
        [string]$ProjectPath,
        [switch]$DryRun,
        [switch]$Force,
        [string]$RegistryPath,
        [switch]$NoRegister
    )
    $factoryDir = Join-Path $ProjectPath '.factory'
    if (-not (Test-Path -LiteralPath $factoryDir -PathType Container)) {
        Write-FactoryInfo "nothing to uninstall: no project factory layer at $factoryDir"
        return 0
    }
    $manifestPath = Join-Path $factoryDir 'factory.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Write-FactoryError "no factory.json in $factoryDir - refusing to remove an unknown directory (remove it manually if it is not a Factory layer)"
        return 1
    }
    try { $manifest = Read-FactoryProjectManifest -Path $manifestPath }
    catch { Write-FactoryError $_.Exception.Message; return 1 }

    # Registry validity is checked BEFORE any removal (fail closed).
    if (-not $NoRegister) {
        try { $null = Read-FactoryRegistry -Path $RegistryPath }
        catch { Write-FactoryError $_.Exception.Message; return 1 }
    }

    $factoryFull = (Get-Item -LiteralPath $factoryDir).FullName.TrimEnd('\', '/')
    $manifestFull = [System.IO.Path]::GetFullPath($manifestPath)
    $seen = @{}
    $targets = @()
    $modified = @()
    foreach ($entry in @($manifest.files)) {
        $relRaw = [string]$entry.path
        $rel = Test-FactoryRelativeDest $relRaw
        if (-not $rel) { Write-FactoryError "refusing: recorded path is not a safe relative path: '$relRaw'"; return 1 }
        $full = [System.IO.Path]::GetFullPath((Join-Path $factoryFull ($rel -replace '/', '\')))
        if (-not $full.StartsWith($factoryFull + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-FactoryError "refusing: recorded path escapes the project layer: '$relRaw'"; return 1
        }
        if ($full -eq $manifestFull) { continue }
        $key = $full.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $targets += $full
        $actual = Get-FactoryFileSha256 -Path $full
        if ($actual -ne ([string]$entry.sha256).ToUpperInvariant()) { $modified += $rel }
    }

    if ($modified.Count -gt 0 -and -not $Force) {
        Write-FactoryError "refusing to remove locally modified file(s) (hash mismatch): $($modified -join ', ')"
        Write-FactoryError 'review them, then re-run with -Force to remove anyway'
        return 1
    }

    if ($DryRun) {
        Write-FactoryInfo "DRYRUN uninstall: $ProjectPath"
        foreach ($t in $targets) { Write-FactoryInfo ("  DRYRUN remove .factory/{0}" -f $t.Substring($factoryFull.Length).TrimStart('\', '/')) }
        Write-FactoryInfo '  DRYRUN remove .factory/factory.json'
        if ($NoRegister) { Write-FactoryInfo '  DRYRUN registry: skipped (-NoRegister)' }
        else { Write-FactoryInfo "  DRYRUN registry: remove '$ProjectPath' from $RegistryPath (if present)" }
        return 0
    }

    foreach ($t in $targets) { Remove-Item -LiteralPath $t -Force }
    Remove-Item -LiteralPath $manifestPath -Force
    Remove-EmptyDirectories -Root $factoryFull
    $left = @(Get-ChildItem -LiteralPath $factoryFull -Recurse -Force -File -ErrorAction SilentlyContinue)
    if ($left.Count -eq 0) { Remove-Item -LiteralPath $factoryFull -Recurse -Force -ErrorAction SilentlyContinue }
    else {
        $leftRel = @($left | ForEach-Object { $_.FullName.Substring($factoryFull.Length).TrimStart('\', '/') })
        Write-FactoryWarn "kept $($left.Count) unrecorded file(s) in $factoryDir (not part of the recorded layer): $($leftRel -join ', ')"
    }

    if (-not $NoRegister) {
        try {
            if (Remove-FactoryRegistryProject -Path $RegistryPath -ProjectPath $ProjectPath) {
                Write-FactoryInfo "registry: removed '$ProjectPath' from $RegistryPath"
            }
            else {
                Write-FactoryInfo "registry: '$ProjectPath' not present in $RegistryPath (nothing to remove)"
            }
        }
        catch { Write-FactoryError $_.Exception.Message; return 1 }
    }
    Write-FactoryInfo ("uninstall complete: removed {0} file(s) from {1}" -f ($targets.Count + 1), $factoryDir)
    return 0
}


# ---------------------------------------------------------------- modules registry (T070)
# Sibling registry (default <GlobalRoot>/orchestration/state/modules.json) records
# installed modules per scope. Journal-first + atomic writes; corrupt registry is
# refused fail-closed (never silently reset). Projects registry (projects.json)
# is NEVER touched by these helpers.

function Resolve-FactoryModulesRegistryPath {
    param([string]$ModulesRegistry, [string]$GlobalRoot)
    if ($ModulesRegistry) { return $ModulesRegistry }
    return (Join-Path (Join-Path (Join-Path $GlobalRoot 'orchestration') 'state') 'modules.json')
}

function Get-FactoryModulesJournalPath {
    param([string]$RegistryPath)
    return ([System.IO.Path]::ChangeExtension($RegistryPath, '.journal.jsonl'))
}

function Read-FactoryModulesRegistry {
    # $null when missing/empty; throws when corrupt (fail closed).
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if (-not $raw -or -not $raw.Trim()) { return $null }
    try { $reg = $raw | ConvertFrom-Json }
    catch { throw "Modules registry corrupted at '$Path': $($_.Exception.Message). Fix or remove it, then re-run." }
    if ($null -eq $reg) { return $null }
    if (-not $reg.PSObject.Properties['scopes']) {
        throw "Modules registry at '$Path' has no 'scopes' object. Fix or remove it, then re-run."
    }
    return $reg
}

function Write-FactoryModulesRegistry {
    # Atomic write (tmp + move).
    param([string]$Path, $Registry)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp"
    ($Registry | ConvertTo-Json -Depth 20) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Add-FactoryModulesJournal {
    # Journal-first: append before the state write. Best-effort directory create.
    param([string]$JournalPath, [string]$Event, $Detail)
    $dir = Split-Path -Parent $JournalPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $entry = [ordered]@{
        at     = (Get-Date).ToUniversalTime().ToString('o')
        event  = $Event
        detail = $Detail
    }
    Add-Content -LiteralPath $JournalPath -Value ($entry | ConvertTo-Json -Compress -Depth 20) -Encoding UTF8
}

function Get-FactoryScopeKey {
    param([string]$Scope, [string]$ProjectPath)
    if ($Scope -eq 'project') {
        if (-not $ProjectPath) { throw 'project scope requires -Project <path>' }
        return "project:$ProjectPath"
    }
    return 'global'
}

function New-FactoryModulesRegistry {
    return [pscustomobject]@{ version = 1; scopes = [pscustomobject]@{} }
}

function Ensure-FactoryScope {
    # Returns the scope object; creates it in-memory if missing.
    param($Registry, [string]$ScopeKey, [string]$Root)
    if (-not $Registry.scopes.PSObject.Properties[$ScopeKey]) {
        $scopeObj = [pscustomobject]@{ root = $Root; modules = [pscustomobject]@{} }
        $Registry.scopes | Add-Member -NotePropertyName $ScopeKey -NotePropertyValue $scopeObj
    }
    $scope = $Registry.scopes.PSObject.Properties[$ScopeKey].Value
    if (-not $scope.PSObject.Properties['modules']) {
        $scope | Add-Member -NotePropertyName 'modules' -NotePropertyValue ([pscustomobject]@{})
    }
    if (-not $scope.PSObject.Properties['root'] -or -not $scope.root) {
        if ($scope.PSObject.Properties['root']) { $scope.root = $Root }
        else { $scope | Add-Member -NotePropertyName 'root' -NotePropertyValue $Root }
    }
    return $scope
}

function Get-FactoryInstalledModuleRecord {
    param($Registry, [string]$ScopeKey, [string]$ModuleName)
    if (-not $Registry) { return $null }
    if (-not $Registry.scopes.PSObject.Properties[$ScopeKey]) { return $null }
    $scope = $Registry.scopes.PSObject.Properties[$ScopeKey].Value
    if (-not $scope.PSObject.Properties['modules']) { return $null }
    $mods = $scope.modules
    if (-not $mods.PSObject.Properties[$ModuleName]) { return $null }
    return $mods.PSObject.Properties[$ModuleName].Value
}

function Set-FactoryInstalledModuleRecord {
    param($Registry, [string]$ScopeKey, [string]$ModuleName, $Record, [string]$Root)
    $scope = Ensure-FactoryScope -Registry $Registry -ScopeKey $ScopeKey -Root $Root
    $mods = $scope.modules
    if ($mods.PSObject.Properties[$ModuleName]) { $mods.PSObject.Properties[$ModuleName].Value = $Record }
    else { $mods | Add-Member -NotePropertyName $ModuleName -NotePropertyValue $Record }
}

function Remove-FactoryInstalledModuleRecord {
    param($Registry, [string]$ScopeKey, [string]$ModuleName)
    if (-not $Registry) { return $false }
    if (-not $Registry.scopes.PSObject.Properties[$ScopeKey]) { return $false }
    $scope = $Registry.scopes.PSObject.Properties[$ScopeKey].Value
    if (-not $scope.PSObject.Properties['modules']) { return $false }
    $mods = $scope.modules
    if (-not $mods.PSObject.Properties[$ModuleName]) { return $false }
    $mods.PSObject.Properties.Remove($ModuleName)
    return $true
}

# ---------------------------------------------------------------- module resolution

function Get-FactoryModuleFileSet {
    # Returns @( @{Src; Dest; Sha256; Rel} ) for a module manifest.
    param([object]$Module, [switch]$VerifyHashes)
    $files = @()
    foreach ($f in @($Module.Files)) {
        $src = [System.IO.Path]::GetFullPath((Join-Path $Module.Root ([string]$f.src)))
        $dest = Test-FactoryRelativeDest ([string]$f.dest)
        if (-not $dest) { throw "module '$($Module.Name)': invalid dest '$($f.dest)'" }
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "module '$($Module.Name)': source missing: $src" }
        $sha = ([string]$f.sha256).ToUpperInvariant()
        if ($VerifyHashes) {
            $actual = Get-FactoryFileSha256 -Path $src
            if ($actual -ne $sha) { throw "module '$($Module.Name)': sha256 mismatch for '$($f.src)' (manifest $sha, actual $actual)" }
        }
        $files += [pscustomobject]@{ Src = $src; Dest = $dest; Sha256 = $sha; Rel = ([string]$f.src) }
    }
    return @($files)
}

function Resolve-FactoryModuleClosure {
    # Resolve requested module names to a dependency-closed, install-ordered list.
    param([object[]]$Modules, [string[]]$Requested)
    $byName = @{}
    foreach ($m in $Modules) { $byName[$m.Name] = $m }
    $names = @()
    if (-not $Requested -or $Requested.Count -eq 0 -or ($Requested.Count -eq 1 -and $Requested[0] -eq 'all')) {
        $names = @($Modules | ForEach-Object { $_.Name })
    }
    else {
        foreach ($r in $Requested) {
            if (-not $byName.ContainsKey($r)) { throw "unknown module '$r' (available: $((@($byName.Keys | Sort-Object) -join ', ')))" }
            $names += $r
        }
    }
    $expanded = @{}
    $queue = @($names)
    while ($queue.Count -gt 0) {
        $n = $queue[0]
        if ($queue.Count -gt 1) { $queue = @($queue[1..($queue.Count - 1)]) } else { $queue = @() }
        if ($expanded.ContainsKey($n)) { continue }
        if (-not $byName.ContainsKey($n)) { throw "unknown module '$n' in dependency closure" }
        $expanded[$n] = $true
        foreach ($req in @($byName[$n].Requires)) {
            $dep = ([string]$req -split '@')[0]
            if ($dep -and -not $expanded.ContainsKey($dep)) { $queue += $dep }
        }
    }
    $order = Resolve-FactoryModuleOrder -Modules $Modules
    if (@($order.Errors).Count -gt 0) { throw "module dependency resolution failed: $(@($order.Errors) -join '; ')" }
    $result = @()
    foreach ($n in @($order.Order)) { if ($expanded.ContainsKey($n)) { $result += $n } }
    foreach ($n in @($expanded.Keys | Sort-Object)) { if ($result -notcontains $n) { $result += $n } }
    return @($result)
}

function Get-FactoryModuleDependents {
    # Installed modules that require $ModuleName.
    param($Registry, [string]$ScopeKey, [string]$ModuleName, [object[]]$Modules)
    $deps = @()
    if (-not $Registry) { return @() }
    if (-not $Registry.scopes.PSObject.Properties[$ScopeKey]) { return @() }
    $scope = $Registry.scopes.PSObject.Properties[$ScopeKey].Value
    if (-not $scope.PSObject.Properties['modules']) { return @() }
    $modsObj = $scope.modules
    foreach ($prop in @($modsObj.PSObject.Properties)) {
        $other = $prop.Name
        if ($other -eq $ModuleName) { continue }
        $requires = @()
        $manifest = @($Modules | Where-Object { $_.Name -eq $other } | Select-Object -First 1)
        if ($manifest) { $requires = @($manifest.Requires) }
        else {
            $rec = $prop.Value
            if ($rec -and $rec.PSObject.Properties['requires']) { $requires = @($rec.requires) }
        }
        foreach ($req in $requires) {
            $dep = ([string]$req -split '@')[0]
            if ($dep -eq $ModuleName) { $deps += $other; break }
        }
    }
    return @($deps | Sort-Object -Unique)
}

# ---------------------------------------------------------------- safe boundary (factory-core)

function Test-FactorySafeBoundary {
    # Returns $null when safe, or a refusal message when active work exists.
    param([string]$ProjectRegistryPath, [string]$AnchorProjectPath)
    $boards = @()
    if ($ProjectRegistryPath -and (Test-Path -LiteralPath $ProjectRegistryPath)) {
        $raw = Get-Content -LiteralPath $ProjectRegistryPath -Raw -Encoding UTF8
        if ($raw -and $raw.Trim()) {
            try { $rj = $raw | ConvertFrom-Json }
            catch { return "Safe-boundary scan: cannot parse project registry '$ProjectRegistryPath' ($($_.Exception.Message)). Refusing update." }
            foreach ($p in @($rj.projects)) { if ($p -and $p.path) { $boards += [string]$p.path } }
        }
    }
    if ($AnchorProjectPath) {
        $anchorRoot = $AnchorProjectPath
        try { $anchorRoot = (Get-Item -LiteralPath $AnchorProjectPath).FullName } catch { }
        if ($boards -notcontains $anchorRoot) { $boards += $anchorRoot }
    }
    $busy = @()
    foreach ($root in $boards) {
        $stPath = Join-Path $root '.harness\tasks.json'
        if (-not (Test-Path -LiteralPath $stPath)) { continue }
        $st = $null
        try { $st = Get-Content -LiteralPath $stPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { return "Safe-boundary scan: cannot parse board at '$root' ($($_.Exception.Message)). Refusing to update while any registered board is unreadable." }
        foreach ($t in @($st.tasks)) {
            if ($t.status -in @('Assigned', 'InProgress') -and -not $t.paused) {
                $busy += "$($t.id) ($($t.status)) in $root"
            }
        }
    }
    if ($busy.Count -gt 0) {
        return "Safe boundary: refusing engine update while active work exists:`n  $(($busy | ForEach-Object { $_ }) -join "`n  ")"
    }
    return $null
}

# ---------------------------------------------------------------- atomic file swap

function Invoke-FactoryAtomicSwap {
    # Stage+verify+atomic swap with *.prev backups and automatic rollback.
    # FileMap items: @{ Src; DestFull; Rel }
    param(
        [object[]]$FileMap,
        [string]$StagingDir
    )
    if (Test-Path -LiteralPath $StagingDir) { Remove-Item -LiteralPath $StagingDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $StagingDir | Out-Null

    foreach ($f in $FileMap) {
        $stagePath = Join-Path $StagingDir ($f.Rel -replace '/', '\\')
        $stageParent = Split-Path -Parent $stagePath
        if ($stageParent -and -not (Test-Path -LiteralPath $stageParent)) { New-Item -ItemType Directory -Force -Path $stageParent | Out-Null }
        Copy-Item -LiteralPath $f.Src -Destination $stagePath -Force
        $hs = (Get-FileHash -LiteralPath $f.Src -Algorithm SHA256).Hash
        $hd = (Get-FileHash -LiteralPath $stagePath -Algorithm SHA256).Hash
        if ($hs -ne $hd) { throw "Staging hash mismatch for '$($f.Rel)'" }
    }

    $swapped = New-Object System.Collections.ArrayList
    try {
        try {
            foreach ($f in $FileMap) {
                $src = Join-Path $StagingDir ($f.Rel -replace '/', '\\')
                $dst = $f.DestFull
                $prev = "$dst.prev"
                $dstParent = Split-Path -Parent $dst
                if ($dstParent -and -not (Test-Path -LiteralPath $dstParent)) { New-Item -ItemType Directory -Force -Path $dstParent | Out-Null }
                $hadPrev = $false
                if (Test-Path -LiteralPath $dst) {
                    Move-Item -LiteralPath $dst -Destination $prev -Force
                    $hadPrev = $true
                }
                [void]$swapped.Add(@{ Dst = $dst; Prev = $prev; HadPrev = $hadPrev; Rel = $f.Rel })
                Move-Item -LiteralPath $src -Destination $dst -Force
            }
        }
        catch {
            for ($i = $swapped.Count - 1; $i -ge 0; $i--) {
                $rec = $swapped[$i]
                try {
                    if ($rec.HadPrev) { if (Test-Path -LiteralPath $rec.Prev) { Move-Item -LiteralPath $rec.Prev -Destination $rec.Dst -Force } }
                    elseif (Test-Path -LiteralPath $rec.Dst) { Remove-Item -LiteralPath $rec.Dst -Force }
                }
                catch { Write-FactoryWarn "ROLLBACK FAILED for '$($rec.Rel)': $($_.Exception.Message)" }
            }
            throw "Module update failed and was rolled back: $($_.Exception.Message)"
        }
    }
    finally {
        if (Test-Path -LiteralPath $StagingDir) { Remove-Item -LiteralPath $StagingDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}


# ---------------------------------------------------------------- engine-compat update (harness alias, T070/Q-5)

function Get-FactoryEngineUpdateFileSet {
    # Same file set as harness.ps1 Get-EngineUpdateFileSet.
    param([string]$EngineDir)
    $files = @()
    foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md')) {
        if (Test-Path -LiteralPath (Join-Path $EngineDir $rel)) { $files += $rel }
    }
    $tplPath = Join-Path $EngineDir 'templates'
    if (Test-Path -LiteralPath $tplPath) {
        $engineResolved = (Get-Item -LiteralPath $EngineDir).FullName
        $prefix = $engineResolved.Length + 1
        Get-ChildItem -LiteralPath $tplPath -Recurse -File | ForEach-Object {
            $fn = $_.FullName
            if (-not $fn.StartsWith($engineResolved, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Get-FactoryEngineUpdateFileSet: path form mismatch ('$fn' vs '$engineResolved') - refusing to guess a relative path"
            }
            $files += $fn.Substring($prefix)
        }
    }
    return @($files)
}

function Invoke-FactoryEngineCompatUpdate {
    # Canonical implementation for `harness.ps1 update` / `factory.ps1 update -Module factory-core`.
    # Preserves the proven safe-boundary + staging/hash/atomic/rollback behavior and output.
    param(
        [string]$Source,
        [string]$TargetEngineDir,
        [string]$ProjectRegistryPath,
        [string]$AnchorProjectPath,
        [switch]$CheckOnly,
        [switch]$DryRun
    )
    if (-not $Source) { throw 'update requires -From/-Source <repo checkout or its orchestration\harness dir>' }
    $srcEngine = $Source.TrimEnd('\', '/')
    $probe = Join-Path $srcEngine 'orchestration\harness\harness.ps1'
    if (Test-Path -LiteralPath $probe) { $srcEngine = Join-Path $srcEngine 'orchestration\harness' }
    if (-not (Test-Path -LiteralPath (Join-Path $srcEngine 'harness.ps1'))) {
        throw "Source engine not found at '$srcEngine' (expected harness.ps1)"
    }
    $tgtEngine = $TargetEngineDir
    if (-not $tgtEngine) { throw 'update requires -TargetDir <engine dir> (or a resolvable global install root)' }
    if (-not (Test-Path -LiteralPath $tgtEngine)) { throw "Target engine dir not found: '$tgtEngine'" }

    $files = Get-FactoryEngineUpdateFileSet -EngineDir $srcEngine
    if (-not $files.Count) { throw "No engine files found in source '$srcEngine'" }

    if ($CheckOnly) {
        $same = 0; $diff = 0; $new = 0
        foreach ($rel in $files) {
            $s = Join-Path $srcEngine $rel; $t = Join-Path $tgtEngine $rel
            if (-not (Test-Path -LiteralPath $t)) { $new++; Write-Output "new:      $rel" }
            elseif ((Get-FileHash -LiteralPath $s -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash) { $diff++; Write-Output "differs:  $rel" }
            else { $same++ }
        }
        Write-Output "update -Check: $same identical, $diff differing, $new new (no changes made)"
        return
    }

    if ($DryRun) {
        $same = 0; $diff = 0; $new = 0
        foreach ($rel in $files) {
            $s = Join-Path $srcEngine $rel; $t = Join-Path $tgtEngine $rel
            if (-not (Test-Path -LiteralPath $t)) { $new++; Write-Output "DRYRUN new:      $rel" }
            elseif ((Get-FileHash -LiteralPath $s -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash) { $diff++; Write-Output "DRYRUN differs:  $rel" }
            else { $same++ }
        }
        Write-Output "DRYRUN update: $same identical, $diff differing, $new new (no changes made)"
        return
    }

    # Safe-boundary scan (factory-core only): refuse while any registered board has active unpaused work.
    $regPath = $ProjectRegistryPath
    if (-not $regPath) { $regPath = Join-Path (Split-Path -Parent $tgtEngine) 'state\projects.json' }
    $refusal = Test-FactorySafeBoundary -ProjectRegistryPath $regPath -AnchorProjectPath $AnchorProjectPath
    if ($refusal) { throw $refusal }

    # Stage + hash-verify (clean stale staging first)
    $staging = Join-Path $tgtEngine 'update-staging'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $staging | Out-Null
    try {
        foreach ($rel in $files) {
            $dest = Join-Path $staging $rel
            $parent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -LiteralPath (Join-Path $srcEngine $rel) -Destination $dest -Force
            $hs = (Get-FileHash -LiteralPath (Join-Path $srcEngine $rel) -Algorithm SHA256).Hash
            $hd = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
            if ($hs -ne $hd) { throw "Staging hash mismatch for '$rel'" }
        }

        # Atomic swap with *.prev backups; automatic rollback on any failure.
        $versionBefore = Get-FactoryEngineVersion -Path (Join-Path $tgtEngine 'harness.ps1')
        $swapped = New-Object System.Collections.ArrayList
        try {
            foreach ($rel in $files) {
                $src = Join-Path $staging $rel
                $dst = Join-Path $tgtEngine $rel
                $prev = "$dst.prev"
                $dstParent = Split-Path -Parent $dst
                if ($dstParent -and -not (Test-Path -LiteralPath $dstParent)) { New-Item -ItemType Directory -Force -Path $dstParent | Out-Null }
                $hadPrev = $false
                if (Test-Path -LiteralPath $dst) {
                    Move-Item -LiteralPath $dst -Destination $prev -Force
                    $hadPrev = $true
                }
                [void]$swapped.Add(@{ rel = $rel; hadPrev = $hadPrev })
                Move-Item -LiteralPath $src -Destination $dst -Force
            }
        }
        catch {
            for ($i = $swapped.Count - 1; $i -ge 0; $i--) {
                $rec = $swapped[$i]
                $dst = Join-Path $tgtEngine $rec.rel
                $prev = "$($dst).prev"
                try {
                    if ($rec.hadPrev) { if (Test-Path -LiteralPath $prev) { Move-Item -LiteralPath $prev -Destination $dst -Force } }
                    elseif (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
                }
                catch { Write-Output "ROLLBACK FAILED for '$($rec.rel)': $_" }
            }
            throw "Engine update failed and was rolled back: $($_.Exception.Message)"
        }

        $stateDir = Join-Path (Split-Path -Parent $tgtEngine) 'state'
        if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
        $versionAfter = Get-FactoryEngineVersion -Path (Join-Path $tgtEngine 'harness.ps1')
        $entry = [ordered]@{
            at    = (Get-Date).ToUniversalTime().ToString('o')
            cmd   = 'update'
            from  = $versionBefore
            to    = $versionAfter
            files = $files.Count
            ok    = $true
        }
        Add-Content -LiteralPath (Join-Path $stateDir 'update-journal.jsonl') -Value ($entry | ConvertTo-Json -Compress -Depth 5) -Encoding UTF8

        $boards = @()
        if ($regPath -and (Test-Path -LiteralPath $regPath)) {
            try {
                $rj = Get-Content -LiteralPath $regPath -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($p in @($rj.projects)) { if ($p -and $p.path) { $boards += [string]$p.path } }
            } catch { }
        }
        if ($AnchorProjectPath) {
            $anchorRoot = $AnchorProjectPath
            try { $anchorRoot = (Get-Item -LiteralPath $AnchorProjectPath).FullName } catch { }
            if ($boards -notcontains $anchorRoot) { $boards += $anchorRoot }
        }
        foreach ($root in $boards) {
            $hd = Join-Path $root '.harness'
            $jPath = Join-Path $hd 'journal.jsonl'
            if (Test-Path -LiteralPath $jPath) {
                $ev = [ordered]@{
                    at     = (Get-Date).ToUniversalTime().ToString('o')
                    cmd    = 'engine-update'
                    taskId = ''
                    detail = "engine updated: $($files.Count) files replaced (v$versionBefore -> v$versionAfter; see orchestration\state\update-journal.jsonl)"
                }
                Add-Content -LiteralPath $jPath -Value ($ev | ConvertTo-Json -Compress -Depth 5) -Encoding UTF8
            }
        }

        Write-Output "Engine updated: $($files.Count) files (target '$tgtEngine'; v$versionBefore -> v$versionAfter)"
        return
    }
    finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- module-level update / uninstall (T070)

function Get-FactorySourceModuleSet {
    param([string]$From, [string]$SourceRoot)
    $root = $From
    if (-not $root) { $root = $SourceRoot }
    if (-not $root) { throw 'update requires -From <repo|path> (or a resolvable source root)' }
    if (-not (Test-Path -LiteralPath $root)) { throw "source not found: $root" }
    $root = (Get-Item -LiteralPath $root).FullName
    # Accept repo root, modules dir, or a harness dir (for compat - caller will use compat path)
    $modulesRoot = Join-Path $root 'modules'
    if (-not (Test-Path -LiteralPath $modulesRoot)) {
        # maybe the user passed modules/ directly
        if (Test-Path -LiteralPath (Join-Path $root 'factory-core\manifest.json')) { $modulesRoot = $root }
        else {
            $probe = Join-Path $root 'orchestration\harness\harness.ps1'
            if (Test-Path -LiteralPath $probe) { $modulesRoot = Join-Path $root 'modules' }
        }
    }
    if (-not (Test-Path -LiteralPath $modulesRoot)) {
        throw "cannot locate modules/ under source '$root'"
    }
    $verify = Invoke-FactoryModuleVerify -ModulesRoot $modulesRoot -ExpectedModules @()
    if (-not $verify.Ok) {
        throw "source module manifests are invalid: $(@($verify.Errors) -join '; ')"
    }
    return [pscustomobject]@{ Root = $root; ModulesRoot = $modulesRoot; Modules = @($verify.Modules) }
}

function Invoke-FactoryModuleUpdate {
    param(
        [string]$Scope,
        [string[]]$ModuleNames,
        [string]$From,
        [string]$SourceRoot,
        [string]$GlobalRoot,
        [string]$TargetDir,
        [string]$ProjectPath,
        [string]$ProjectRegistryPath,
        [string]$ModulesRegistryPath,
        [switch]$CheckOnly,
        [switch]$DryRun
    )
    $scopeNorm = $Scope.ToLowerInvariant()
    if (@('global','project') -notcontains $scopeNorm) { throw "invalid -Scope '$Scope' (expected global or project)" }

    # Engine-compat path: harness alias forwards factory-core with TargetDir = engine dir.
    $isEngineCompat = $false
    if ($scopeNorm -eq 'global' -and $TargetDir) {
        $tgtLooksLikeEngine = Test-Path -LiteralPath (Join-Path $TargetDir 'harness.ps1')
        $modIsCore = (-not $ModuleNames -or $ModuleNames.Count -eq 0 -or ($ModuleNames.Count -eq 1 -and ($ModuleNames[0] -eq '' -or $ModuleNames[0] -eq 'factory-core' -or $ModuleNames[0] -eq 'all')))
        # Use compat path when TargetDir is an engine dir. This preserves exact harness behavior/output.
        if ($tgtLooksLikeEngine -and $modIsCore) { $isEngineCompat = $true }
    }
    if ($isEngineCompat) {
        # Modules registry record is still updated (journal-first) unless -Check.
        $src = $From
        if (-not $src) { $src = $SourceRoot }
        Invoke-FactoryEngineCompatUpdate -Source $src -TargetEngineDir $TargetDir -ProjectRegistryPath $ProjectRegistryPath -AnchorProjectPath $ProjectPath -CheckOnly:$CheckOnly -DryRun:$DryRun
        if (-not $CheckOnly -and -not $DryRun) {
            # Record factory-core in modules registry (fail-closed on registry write failure).
            # Engine files were already swapped atomically above; a registry failure is reported
            # explicitly so the caller can reconcile (no silent drift).
            $srcEngine = $src.TrimEnd('\', '/')
            $probe = Join-Path $srcEngine 'orchestration\harness\harness.ps1'
            if (Test-Path -LiteralPath $probe) { $srcEngine = Join-Path $srcEngine 'orchestration\harness' }
            $srcModRoot = Split-Path -Parent (Split-Path -Parent $srcEngine)
            $manifestPath = Join-Path (Join-Path $srcModRoot 'factory-core') 'manifest.json'
            $manifestSha = $null
            $ver = Get-FactoryEngineVersion -Path (Join-Path $TargetDir 'harness.ps1')
            $fileRecs = [ordered]@{}
            if (Test-Path -LiteralPath $manifestPath) {
                $manifestSha = Get-FactoryFileSha256 -Path $manifestPath
            }
            # build file records from actual target
            $fileSet = Get-FactoryEngineUpdateFileSet -EngineDir $srcEngine
            foreach ($rel in $fileSet) {
                $tf = Join-Path $TargetDir $rel
                if (Test-Path -LiteralPath $tf) { $fileRecs[($rel -replace '\\','/')] = (Get-FactoryFileSha256 -Path $tf) }
            }
            $modReg = Read-FactoryModulesRegistry -Path $ModulesRegistryPath
            if ($null -eq $modReg) { $modReg = New-FactoryModulesRegistry }
            $scopeKey = 'global'
            $root = Split-Path -Parent $TargetDir
            $rec = [ordered]@{
                version = $ver
                source = $src
                installedAt = (Get-Date).ToUniversalTime().ToString('o')
                manifestSha256 = $manifestSha
                files = $fileRecs
            }
            $journal = Get-FactoryModulesJournalPath -RegistryPath $ModulesRegistryPath
            Add-FactoryModulesJournal -JournalPath $journal -Event 'update-module' -Detail ([ordered]@{ scope = $scopeKey; module = 'factory-core'; version = $ver; source = $src })
            Set-FactoryInstalledModuleRecord -Registry $modReg -ScopeKey $scopeKey -ModuleName 'factory-core' -Record $rec -Root $root
            Write-FactoryModulesRegistry -Path $ModulesRegistryPath -Registry $modReg
        }
        return
    }

    $srcSet = Get-FactorySourceModuleSet -From $From -SourceRoot $SourceRoot
    $requested = @()
    if ($ModuleNames) { $requested = @($ModuleNames | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() }) }
    if ($requested.Count -eq 0) { $requested = @('all') }
    $closure = Resolve-FactoryModuleClosure -Modules $srcSet.Modules -Requested $requested

    $scopeKey = Get-FactoryScopeKey -Scope $scopeNorm -ProjectPath $ProjectPath
    $targetRoot = $GlobalRoot
    if ($TargetDir) { $targetRoot = $TargetDir }
    if ($scopeNorm -eq 'project') {
        if (-not $ProjectPath) { throw 'project scope requires -Project <path>' }
        $targetRoot = (Join-Path $ProjectPath '.factory')
    }

    # Validate registry is readable before any writes (fail closed)
    $modulesReg = Read-FactoryModulesRegistry -Path $ModulesRegistryPath
    $journalPath = Get-FactoryModulesJournalPath -RegistryPath $ModulesRegistryPath

    $plan = @()
    foreach ($name in $closure) {
        $mod = @($srcSet.Modules | Where-Object { $_.Name -eq $name } | Select-Object -First 1)
        if (-not $mod) { throw "resolved module not found: $name" }
        $fileSet = Get-FactoryModuleFileSet -Module $mod -VerifyHashes
        $files = @()
        foreach ($f in $fileSet) {
            $destRel = $f.Dest
            $destFull = Join-Path $targetRoot ($destRel -replace '/', '\\')
            $files += [pscustomobject]@{ Src = $f.Src; DestFull = $destFull; DestRel = $destRel; Sha256 = $f.Sha256; Rel = $destRel }
        }
        $plan += [pscustomobject]@{ Name = $name; Version = $mod.Version; Module = $mod; Files = $files; ManifestPath = $mod.ManifestPath }
    }

    # Check mode: read-only version delta report
    if ($CheckOnly) {
        foreach ($p in $plan) {
            $installed = Get-FactoryInstalledModuleRecord -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $p.Name
            $oldVer = $null
            $oldManifest = $null
            if ($installed) {
                if ($installed.PSObject.Properties['version']) { $oldVer = [string]$installed.version }
                if ($installed.PSObject.Properties['manifestSha256']) { $oldManifest = [string]$installed.manifestSha256 }
            }
            $newManifest = Get-FactoryFileSha256 -Path $p.ManifestPath
            $changed = @()
            $newCount = 0; $diffCount = 0; $sameCount = 0
            foreach ($f in $p.Files) {
                if (-not (Test-Path -LiteralPath $f.DestFull)) { $newCount++; $changed += "new:      $($f.DestRel)" }
                else {
                    $actual = Get-FactoryFileSha256 -Path $f.DestFull
                    if ($actual -ne $f.Sha256) { $diffCount++; $changed += "differs:  $($f.DestRel)" }
                    else { $sameCount++ }
                }
            }
            $status = 'up-to-date'
            if ($newCount -gt 0 -or $diffCount -gt 0) { $status = 'update-available' }
            elseif (-not $installed) { $status = 'not-installed' }
            $fromVer = $(if ($oldVer) { $oldVer } else { '(none)' })
            Write-Output "module: $($p.Name)  installed=$fromVer  source=$($p.Version)  status=$status  ($sameCount identical, $diffCount differing, $newCount new)"
            foreach ($c in $changed) { Write-Output "  $c" }
        }
        return 0
    }

    # Safe-boundary scan for factory-core (global or project)
    $hasCore = @($plan | Where-Object { $_.Name -eq 'factory-core' }).Count -gt 0
    if ($hasCore) {
        $refusal = Test-FactorySafeBoundary -ProjectRegistryPath $ProjectRegistryPath -AnchorProjectPath $ProjectPath
        if ($refusal) { throw $refusal }
    }

    # Dry run
    if ($DryRun) {
        foreach ($p in $plan) {
            $installed = Get-FactoryInstalledModuleRecord -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $p.Name
            $oldVer = $(if ($installed -and $installed.PSObject.Properties['version']) { [string]$installed.version } else { '(none)' })
            Write-FactoryInfo "DRYRUN update module $($p.Name) ($oldVer -> $($p.Version)) scope=$scopeNorm"
            foreach ($f in $p.Files) { Write-FactoryInfo ("  DRYRUN write  {0}" -f $f.DestRel) }
        }
        return 0
    }

    if ($null -eq $modulesReg) { $modulesReg = New-FactoryModulesRegistry }

    foreach ($p in $plan) {
        # stage+verify+atomic swap
        $staging = Join-Path ([System.IO.Path]::GetTempPath()) ("factory-update-" + $p.Name + "-" + [guid]::NewGuid().ToString('N').Substring(0,8))
        # Journal-first
        $manifestSha = Get-FactoryFileSha256 -Path $p.ManifestPath
        Add-FactoryModulesJournal -JournalPath $journalPath -Event 'update-module' -Detail ([ordered]@{
            scope = $scopeKey; module = $p.Name; version = $p.Version; source = $srcSet.Root; manifestSha256 = $manifestSha
        })
        Invoke-FactoryAtomicSwap -FileMap $p.Files -StagingDir $staging

        # Build installed file record (from target after swap)
        $fileRecs = [ordered]@{}
        foreach ($f in $p.Files) {
            $fileRecs[$f.DestRel] = (Get-FactoryFileSha256 -Path $f.DestFull)
        }
        $rec = [ordered]@{
            version = $p.Version
            source = $srcSet.Root
            installedAt = (Get-Date).ToUniversalTime().ToString('o')
            manifestSha256 = $manifestSha
            files = $fileRecs
        }
        Set-FactoryInstalledModuleRecord -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $p.Name -Record $rec -Root $targetRoot
        Write-FactoryModulesRegistry -Path $ModulesRegistryPath -Registry $modulesReg
        Write-FactoryInfo ("updated module {0} v{1} ({2} file(s), scope={3})" -f $p.Name, $p.Version, $p.Files.Count, $scopeNorm)
    }

    return 0
}

function Invoke-FactoryModuleUninstall {
    param(
        [string]$Scope,
        [string]$ModuleName,
        [string]$From,
        [string]$SourceRoot,
        [string]$GlobalRoot,
        [string]$TargetDir,
        [string]$ProjectPath,
        [string]$ProjectRegistryPath,
        [string]$ModulesRegistryPath,
        [switch]$DryRun,
        [switch]$Force,
        [string]$Reason
    )
    $scopeNorm = $Scope.ToLowerInvariant()
    if (@('global','project') -notcontains $scopeNorm) { throw "invalid -Scope '$Scope' (expected global or project)" }
    if (-not $ModuleName) { throw 'uninstall -Module requires -Module <name>' }

    $scopeKey = Get-FactoryScopeKey -Scope $scopeNorm -ProjectPath $ProjectPath
    $targetRoot = $GlobalRoot
    if ($TargetDir) { $targetRoot = $TargetDir }
    if ($scopeNorm -eq 'project') {
        if (-not $ProjectPath) { throw 'project scope requires -Project <path>' }
        $targetRoot = (Join-Path $ProjectPath '.factory')
    }

    $modulesReg = Read-FactoryModulesRegistry -Path $ModulesRegistryPath
    $journalPath = Get-FactoryModulesJournalPath -RegistryPath $ModulesRegistryPath

    $record = Get-FactoryInstalledModuleRecord -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $ModuleName
    if (-not $record) {
        Write-FactoryInfo "nothing to uninstall: module '$ModuleName' is not installed in scope '$scopeNorm'"
        return 0
    }

    # Load source manifests if available (for dependency info / requires names). Optional.
    $mods = @()
    try {
        $srcSet = Get-FactorySourceModuleSet -From $From -SourceRoot $SourceRoot
        $mods = @($srcSet.Modules)
    } catch { $mods = @() }

    # Refuse if another installed module requires this one.
    $dependents = Get-FactoryModuleDependents -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $ModuleName -Modules $mods
    if ($dependents.Count -gt 0) {
        if (-not $Force) {
            throw "refusing to uninstall '$ModuleName': required by installed module(s): $($dependents -join ', ') (use -Force -Reason <why> to override)"
        }
        if (-not $Reason) { throw "refusing to uninstall '$ModuleName' with -Force: -Reason is required when overriding dependency refusal" }
        Write-FactoryWarn "force-uninstalling '$ModuleName' despite dependents ($($dependents -join ', ')): $Reason"
    }

    # Build file list from installed record (manifest-tracked only)
    $files = @()
    if ($record.PSObject.Properties['files'] -and $record.files) {
        foreach ($prop in @($record.files.PSObject.Properties)) {
            $rel = [string]$prop.Name
            $sha = [string]$prop.Value
            $files += [pscustomobject]@{ Rel = $rel; Sha256 = $sha.ToUpperInvariant() }
        }
    }
    if ($files.Count -eq 0) {
        # Fallback: try manifest from source if available
        $manifest = @($mods | Where-Object { $_.Name -eq $ModuleName } | Select-Object -First 1)
        if ($manifest) {
            foreach ($f in @($manifest.Files)) { $files += [pscustomobject]@{ Rel = ([string]$f.dest); Sha256 = ([string]$f.sha256).ToUpperInvariant() } }
        }
    }

    # Safety checks: refuse to delete files whose hash differs (user-modified) unless -Force.
    $modified = @()
    $targets = @()
    foreach ($f in $files) {
        $destRel = Test-FactoryRelativeDest $f.Rel
        if (-not $destRel) { throw "refusing: recorded path is not a safe relative path: '$($f.Rel)'" }
        $full = [System.IO.Path]::GetFullPath((Join-Path $targetRoot ($destRel -replace '/', '\\')))
        $rootFull = [System.IO.Path]::GetFullPath($targetRoot).TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar
        # allow exact root? no, files only
        if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "refusing: recorded path escapes target root: '$($f.Rel)'"
        }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $actual = (Get-FactoryFileSha256 -Path $full).ToUpperInvariant()
        if ($actual -ne $f.Sha256) { $modified += $destRel }
        $targets += [pscustomobject]@{ Full = $full; Rel = $destRel }
    }

    if ($modified.Count -gt 0) {
        if (-not $Force) {
            throw "refusing to remove user-modified file(s) for module '$ModuleName' (hash mismatch): $($modified -join ', ') (use -Force -Reason <why> to override)"
        }
        if (-not $Reason) { throw "refusing to remove modified file(s) with -Force: -Reason is required" }
        Write-FactoryWarn "force-removing modified file(s) for '$ModuleName': $($modified -join ', '); reason: $Reason"
    }

    if ($DryRun) {
        Write-FactoryInfo "DRYRUN uninstall module $ModuleName (scope=$scopeNorm)"
        foreach ($t in $targets) { Write-FactoryInfo ("  DRYRUN remove {0}" -f $t.Rel) }
        Write-FactoryInfo "  DRYRUN remove registry entry for $ModuleName"
        return 0
    }

    # Journal-first
    $detail = [ordered]@{ scope = $scopeKey; module = $ModuleName; source = $(if ($record.PSObject.Properties['source']) { [string]$record.source } else { $null }) }
    if ($Reason) { $detail['reason'] = $Reason }
    Add-FactoryModulesJournal -JournalPath $journalPath -Event 'uninstall-module' -Detail $detail

    foreach ($t in $targets) {
        Remove-Item -LiteralPath $t.Full -Force
    }

    # Prune empty dirs under target root (only within known dest directories of this module).
    $dirs = @()
    foreach ($t in $targets) {
        $p = Split-Path -Parent $t.Full
        while ($p -and $p.Length -gt $targetRoot.Length) {
            if ($dirs -notcontains $p) { $dirs += $p }
            $p = Split-Path -Parent $p
        }
    }
    foreach ($d in ($dirs | Sort-Object { $_.Length } -Descending)) {
        if (Test-Path -LiteralPath $d) {
            $entries = @(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue)
            if ($entries.Count -eq 0) { Remove-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue }
        }
    }

    # Update registry (remove entry only)
    if ($null -eq $modulesReg) { $modulesReg = New-FactoryModulesRegistry }
    [void](Remove-FactoryInstalledModuleRecord -Registry $modulesReg -ScopeKey $scopeKey -ModuleName $ModuleName)
    Write-FactoryModulesRegistry -Path $ModulesRegistryPath -Registry $modulesReg

    Write-FactoryInfo ("uninstall complete: module {0} removed ({1} file(s), scope={2})" -f $ModuleName, $targets.Count, $scopeNorm)
    return 0
}
# ---------------------------------------------------------------- CLI

function Show-FactoryHelp {
    Write-Output @"
factory.ps1 - Factory CLI (project layers + module lifecycle)

  install   -Project <path> [-Mode linked|vendored] [-DryRun] [-Force]
            [-Registry <projects.json>] [-GlobalRoot <dir>] [-SourceRoot <dir>] [-NoRegister]
            create <project>/.factory (linked default: pin the global engine;
            vendored: copy factory-core into .factory/engine) and register the project

  uninstall -Project <path> [-DryRun] [-Force]
            [-Registry <projects.json>] [-GlobalRoot <dir>] [-NoRegister]
            remove ONLY the recorded project layer (hash-verified) + its registry entry

  uninstall -Module <name> [-Scope global|project] [-Project <path>] [-DryRun] [-Force] [-Reason <why>]
            [-GlobalRoot <dir>] [-SourceRoot <dir>] [-From <repo|path>] [-ModulesRegistry <path>]
            remove ONLY the manifest-tracked files installed by that module + its registry entry.
            Refuses if another installed module requires it unless -Force -Reason is given.
            Refuses to remove user-modified files (hash mismatch) unless -Force -Reason.

  update    [-Scope global|project] [-Module <name>|all] [-Check] [-From <repo|path>]
            [-DryRun] [-Project <path>] [-GlobalRoot <dir>] [-SourceRoot <dir>]
            [-Registry <projects.json>] [-ModulesRegistry <modules.json>] [-TargetDir <dir>]
            per-module update: resolve module + dependency closure, stage+verify+atomic swap
            with *.prev backups and automatic rollback. factory-core updates run the
            safe-boundary scan (refuses while any registered board has unpaused active work).
            -Check reports version delta (read-only). journal-first + idempotent.

  help

Exit codes: 0 = ok, 1 = failure/refused, 2 = usage/IO error.
"@
}

if ($script:FactoryInvokedDirectly) {
    try {
        $verb = $Verb.ToLowerInvariant()
        $globalFull = [System.IO.Path]::GetFullPath($GlobalRoot)
        $src = Resolve-FactorySourceRoot -Root $SourceRoot
        $projRegPath = Resolve-FactoryRegistryPath -Registry $ProjectRegistry -GlobalRoot $globalFull
        # Back-compat: -Registry was the projects registry for install/uninstall -Project.
        if (-not $ProjectRegistry -and $Registry) { $projRegPath = Resolve-FactoryRegistryPath -Registry $Registry -GlobalRoot $globalFull }
        $modulesRegPath = Resolve-FactoryModulesRegistryPath -ModulesRegistry $ModulesRegistry -GlobalRoot $globalFull

        switch ($verb) {
            'install' {
                if (-not $Project) { Write-FactoryError 'install requires -Project <path>'; exit 2 }
                $projectDir = Resolve-FactoryProjectPath -Path $Project
                if (-not $projectDir) { exit 2 }
                $modeNorm = $Mode.ToLowerInvariant()
                if (@('linked', 'vendored') -notcontains $modeNorm) {
                    Write-FactoryError "invalid -Mode '$Mode' (expected linked or vendored)"
                    exit 2
                }
                $code = Invoke-FactoryInstall -ProjectPath $projectDir -Mode $modeNorm -DryRun:$DryRun -Force:$Force `
                    -RegistryPath $projRegPath -NoRegister:$NoRegister -SourceRoot $src -GlobalRoot $globalFull
                exit $code
            }
            'uninstall' {
                if ($Module) {
                    $scopeNorm = $Scope.ToLowerInvariant()
                    $projectDir = $null
                    if ($Project) {
                        $projectDir = Resolve-FactoryProjectPath -Path $Project
                        if (-not $projectDir) { exit 2 }
                    }
                    $code = Invoke-FactoryModuleUninstall -Scope $scopeNorm -ModuleName $Module -From $From -SourceRoot $src `
                        -GlobalRoot $globalFull -TargetDir $TargetDir -ProjectPath $projectDir -ProjectRegistryPath $projRegPath `
                        -ModulesRegistryPath $modulesRegPath -DryRun:$DryRun -Force:$Force -Reason $Reason
                    exit $code
                }
                if (-not $Project) { Write-FactoryError 'uninstall requires -Project <path> (or -Module <name> for module uninstall)'; exit 2 }
                $projectDir = Resolve-FactoryProjectPath -Path $Project
                if (-not $projectDir) { exit 2 }
                $code = Invoke-FactoryUninstall -ProjectPath $projectDir -DryRun:$DryRun -Force:$Force `
                    -RegistryPath $projRegPath -NoRegister:$NoRegister
                exit $code
            }
            'update' {
                $scopeNorm = $Scope.ToLowerInvariant()
                $projectDir = $Project
                if ($projectDir -and (Test-Path -LiteralPath $projectDir)) { $projectDir = (Get-Item -LiteralPath $projectDir).FullName }
                $moduleNames = @()
                if ($Module) { $moduleNames = @($Module -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                Invoke-FactoryModuleUpdate -Scope $scopeNorm -ModuleNames $moduleNames -From $From -SourceRoot $src `
                    -GlobalRoot $globalFull -TargetDir $TargetDir -ProjectPath $projectDir -ProjectRegistryPath $projRegPath `
                    -ModulesRegistryPath $modulesRegPath -CheckOnly:$Check -DryRun:$DryRun
                exit 0
            }
            'help' {
                Show-FactoryHelp
                exit 0
            }
            default {
                Write-FactoryError "unknown command '$Verb' (expected install|uninstall|update|help)"
                Show-FactoryHelp
                exit 2
            }
        }
    }
    catch {
        Write-FactoryError $_.Exception.Message
        $msg = $_.Exception.Message
        if ($msg -match '(?i)safe.boundary|corrupted|refusing to|refused|hash mismatch') { exit 1 }
        exit 2
    }
}
