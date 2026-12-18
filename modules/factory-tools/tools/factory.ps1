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
#   factory.ps1 update     (phase 5 - not implemented yet)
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
    [switch]$NoRegister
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

# ---------------------------------------------------------------- CLI

function Show-FactoryHelp {
    Write-Output @"
factory.ps1 - Factory CLI for project layers (phase 4)

  install   -Project <path> [-Mode linked|vendored] [-DryRun] [-Force]
            [-Registry <projects.json>] [-GlobalRoot <dir>] [-SourceRoot <dir>] [-NoRegister]
            create <project>/.factory (linked default: pin the global engine;
            vendored: copy factory-core into .factory/engine) and register the project
  uninstall -Project <path> [-DryRun] [-Force]
            [-Registry <projects.json>] [-GlobalRoot <dir>] [-NoRegister]
            remove ONLY the recorded project layer (hash-verified) + its registry entry
  update    (phase 5 - not implemented yet; use harness.ps1 update for the engine)
  help

Exit codes: 0 = ok, 1 = failure/refused, 2 = usage/IO error.
"@
}

if ($script:FactoryInvokedDirectly) {
    try {
        $verb = $Verb.ToLowerInvariant()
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
                $src = Resolve-FactorySourceRoot -Root $SourceRoot
                $globalFull = [System.IO.Path]::GetFullPath($GlobalRoot)
                $regPath = Resolve-FactoryRegistryPath -Registry $Registry -GlobalRoot $globalFull
                $code = Invoke-FactoryInstall -ProjectPath $projectDir -Mode $modeNorm -DryRun:$DryRun -Force:$Force `
                    -RegistryPath $regPath -NoRegister:$NoRegister -SourceRoot $src -GlobalRoot $globalFull
                exit $code
            }
            'uninstall' {
                if (-not $Project) { Write-FactoryError 'uninstall requires -Project <path>'; exit 2 }
                $projectDir = Resolve-FactoryProjectPath -Path $Project
                if (-not $projectDir) { exit 2 }
                $globalFull = [System.IO.Path]::GetFullPath($GlobalRoot)
                $regPath = Resolve-FactoryRegistryPath -Registry $Registry -GlobalRoot $globalFull
                $code = Invoke-FactoryUninstall -ProjectPath $projectDir -DryRun:$DryRun -Force:$Force `
                    -RegistryPath $regPath -NoRegister:$NoRegister
                exit $code
            }
            'update' {
                Write-FactoryError 'update is not implemented yet (phase 5); for the engine file set use orchestration/harness/harness.ps1 update'
                exit 2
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
        exit 2
    }
}
