<#
.SYNOPSIS
    Static boundary check: factory-agents / factory-core carry no inference identity.

.DESCRIPTION
    Enforces the component-boundary rule from
    docs/investigation/oc-factory-restructure-investigation/02-component-boundaries.md (§4)
    and A4-coupling-checklist.md (§3, §9):

      * no `model:` frontmatter key in agent definitions;
      * no provider/model/endpoint/key-path identifier in agent or core text.

    Default targets under -Root:
      * agents/*.md (top-level Markdown only) when agents/ exists;
      * modules/factory-agents/** and modules/factory-core/** text files when the
        phase-3 module directories exist.
    The default -Root is discovered from the SCRIPT location (module checkout,
    live install or legacy checkout), never from the current directory; when no
    root can be resolved the check fails closed (exit 2) unless -Root is given.

    File handling rule: only files with a known text extension are scanned
    (Markdown, text, PowerShell, JSON, YAML, TOML, INI, XML and common source
    extensions). Everything else is treated as binary/unsupported and skipped.
    Files under a .git/ directory are ignored. Module manifest.json files are
    installer metadata and are skipped too (tools/factory-modules.ps1 verifies
    them; their src paths name agent identities like qwen35-worker.md, which is
    a role name, not an inference-identity claim). A skipped file is never a
    failure.

    Fail-closed: a missing root, a missing explicit target path, or an
    unreadable file is an IO error (exit 2), not a silent pass.

    -Paths <relative paths...> replaces the default target set (each path must
    exist; directories are scanned recursively for text files).

    Exit codes: 0 = clean, 1 = violations found, 2 = usage/IO error.

    Dot-sourceable: functions are exported, the CLI block only runs when the
    script is executed directly (tools/doctor.ps1 dot-sources it and calls
    Invoke-BoundaryCheck).

.EXAMPLE
    pwsh tools/boundary-check.ps1

.EXAMPLE
    pwsh tools/boundary-check.ps1 -Root . -Paths modules/factory-agents/agents/orchestrator.md
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string[]]$Paths
)

# Captured at load time: doctor dot-sources this file, so $PSScriptRoot inside
# functions called later must not be relied on for the tools directory.
$script:BoundaryToolsDir = $PSScriptRoot

function Get-BoundaryIdentifierRules {
    # Canonical, case-insensitive identifier rules; the order is the report order.
    # Keep in sync with 02-component-boundaries.md §4 / A4-coupling-checklist.md §3.
    return @(
        [pscustomobject]@{ Label = 'basalt';      Pattern = '(?i)basalt' },
        [pscustomobject]@{ Label = 'qwen4';       Pattern = '(?i)qwen4' },
        [pscustomobject]@{ Label = 'qwen3';       Pattern = '(?i)qwen3' },
        [pscustomobject]@{ Label = 'qwen35';      Pattern = '(?i)qwen35' },
        [pscustomobject]@{ Label = 'kimi-k3';     Pattern = '(?i)kimi-k3' },
        [pscustomobject]@{ Label = 'opencode-go'; Pattern = '(?i)opencode-go' },
        [pscustomobject]@{ Label = 'deepseek';    Pattern = '(?i)deepseek' },
        [pscustomobject]@{ Label = 'llama-local'; Pattern = '(?i)llama-local' },
        [pscustomobject]@{ Label = 'llama-server'; Pattern = '(?i)llama-server' },
        [pscustomobject]@{ Label = 'llama.cpp';   Pattern = '(?i)llama\.cpp' },
        [pscustomobject]@{ Label = '127.0.0.1';   Pattern = '127\.0\.0\.1' },
        [pscustomobject]@{ Label = '10.0.0.';     Pattern = '10\.0\.0\.' },
        [pscustomobject]@{ Label = ':8080';       Pattern = ':8080' },
        [pscustomobject]@{ Label = ':8081';       Pattern = ':8081' },
        [pscustomobject]@{ Label = ':8791';       Pattern = ':8791' },
        [pscustomobject]@{ Label = ':8090';       Pattern = ':8090' },
        [pscustomobject]@{ Label = 'api-key';     Pattern = '(?i)api-key' }
    )
}

function Get-BoundaryTextExtensions {
    # Documented text-file allowlist; anything else is treated as binary/unsupported.
    return @(
        '.md', '.markdown', '.txt',
        '.ps1', '.psm1', '.psd1',
        '.json', '.jsonc', '.yaml', '.yml', '.toml', '.ini', '.cfg', '.xml',
        '.js', '.mjs', '.cjs', '.ts', '.tsx', '.jsx',
        '.py', '.sh', '.bash', '.cmd', '.bat',
        '.gitignore', '.gitattributes'
    )
}

function Test-BoundaryTextFile {
    param([string]$Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    if (-not $ext) { return $false }
    return ((Get-BoundaryTextExtensions) -contains $ext.ToLowerInvariant())
}

function Test-BoundaryIgnoredPath {
    # Documented ignore rule: anything inside a .git/ directory.
    param([string]$RelativePath)
    $segs = @($RelativePath -split '[\\/]')
    return ($segs -contains '.git')
}

function Get-BoundaryRelativePath {
    param([string]$Path, [string]$RootFull)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.StartsWith($RootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($RootFull.Length) -replace '^[\\/]+', ''
        if (-not $rel) { return '.' }
        return ($rel -replace '\\', '/')
    }
    return ($full -replace '\\', '/')
}

function Get-BoundaryFilesFromTarget {
    # Enumerate the scannable text files of one target path.
    # Returns @{ Files = @(); Skipped = @(); Error = $null|string }.
    param(
        [string]$TargetPath,
        [string]$RootFull,
        [bool]$Recurse,
        [bool]$MarkdownOnly
    )
    $files = @()
    $skipped = @()
    if (Test-Path -LiteralPath $TargetPath -PathType Container) {
        try { $items = @(Get-ChildItem -LiteralPath $TargetPath -File -Recurse:$Recurse -ErrorAction Stop) }
        catch { return @{ Files = @(); Skipped = @(); Error = "cannot enumerate $TargetPath : $($_.Exception.Message)" } }
        foreach ($it in $items) {
            $rel = Get-BoundaryRelativePath -Path $it.FullName -RootFull $RootFull
            if (Test-BoundaryIgnoredPath -RelativePath $rel) { $skipped += $rel; continue }
            # Module manifest.json is installer metadata, not instruction/code content:
            # it is verified by tools/factory-modules.ps1 instead. (Its src paths name
            # agent identities such as qwen35-worker.md - a role name, not an
            # inference-identity claim.)
            if ($rel -match '(^|/)modules/[^/]+/manifest\.json$') { $skipped += $rel; continue }
            if ($MarkdownOnly -and ($it.Extension.ToLowerInvariant() -ne '.md')) { $skipped += $rel; continue }
            if (-not (Test-BoundaryTextFile -Path $it.FullName)) { $skipped += $rel; continue }
            $files += $it.FullName
        }
    }
    elseif (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
        $rel = Get-BoundaryRelativePath -Path $TargetPath -RootFull $RootFull
        if ((Test-BoundaryIgnoredPath -RelativePath $rel) -or (-not (Test-BoundaryTextFile -Path $TargetPath))) {
            $skipped += $rel
        }
        else {
            $files += ([System.IO.Path]::GetFullPath($TargetPath))
        }
    }
    else {
        return @{ Files = @(); Skipped = @(); Error = "target path not found: $TargetPath" }
    }
    return @{ Files = $files; Skipped = $skipped; Error = $null }
}

function Find-BoundaryFindings {
    # Scan one text file; returns finding objects @{ Path; Line; Pattern }.
    # Throws on an unreadable file (the caller turns that into an IO error).
    [CmdletBinding()]
    param([string]$Path, [string]$DisplayPath)

    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8) }
    catch { throw "cannot read ${DisplayPath}: $($_.Exception.Message)" }

    $rules = @(Get-BoundaryIdentifierRules)
    $modelRule = '^\s*model\s*:'
    $out = @()
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        $lineNo = $i + 1
        if ($line -match $modelRule) {
            $out += [pscustomobject]@{ Path = $DisplayPath; Line = $lineNo; Pattern = 'model:' }
        }
        foreach ($rule in $rules) {
            if ([regex]::IsMatch($line, $rule.Pattern)) {
                $out += [pscustomobject]@{ Path = $DisplayPath; Line = $lineNo; Pattern = $rule.Label }
            }
        }
    }
    return $out
}

function Resolve-BoundaryDefaultRoot {
    # Discover the repo/install root from the SCRIPT location (never the cwd) by
    # walking ancestors for a layout marker:
    #   module checkout : <root>/modules/factory-tools/tools -> <root> (modules/ + orchestration/)
    #   live install    : <root>/tools                       -> <root> (orchestration/)
    #   legacy checkout : <root>/tools                       -> <root> (agents/ + orchestration/)
    param([string]$StartDir)
    if (-not $StartDir) { return $null }
    $candidate = [System.IO.Path]::GetFullPath($StartDir)
    while ($candidate) {
        $hasModules = Test-Path -LiteralPath (Join-Path $candidate 'modules') -PathType Container
        $hasOrchestration = Test-Path -LiteralPath (Join-Path $candidate 'orchestration') -PathType Container
        $hasAgents = Test-Path -LiteralPath (Join-Path $candidate 'agents') -PathType Container
        if (($hasModules -and $hasOrchestration) -or $hasOrchestration -or $hasAgents) { return $candidate }
        $parent = Split-Path -Parent $candidate
        if (-not $parent -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
    return $null
}

function Invoke-BoundaryCheck {
    # Run the boundary check. Returns an object:
    #   ExitCode     0 clean / 1 violations / 2 usage or IO error
    #   Root         resolved root path
    #   ScannedFiles relative paths of scanned files (sorted, unique)
    #   SkippedFiles relative paths skipped as binary/unsupported/ignored
    #   Findings     @{ Path; Line; Pattern }
    #   Errors       human-readable IO/usage errors
    [CmdletBinding()]
    param(
        [string]$Root,
        [string[]]$Paths
    )

    $errors = @()
    $findings = @()
    $scanned = @()
    $skipped = @()

    if (-not $Root) {
        # Default root: discovered from the script location, so the check behaves
        # identically from the old shim path, the module path and any cwd.
        $Root = Resolve-BoundaryDefaultRoot -StartDir $script:BoundaryToolsDir
        if (-not $Root) {
            $errors += "could not resolve a repo/install root from the script location ($script:BoundaryToolsDir) - pass -Root explicitly"
        }
    }

    $rootFull = $null
    try { $rootFull = [System.IO.Path]::GetFullPath($Root) }
    catch { $errors += "invalid root path '$Root': $($_.Exception.Message)" }
    if ($errors.Count -eq 0) {
        if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) {
            $errors += "root path not found or not a directory: $rootFull"
        }
    }

    $targets = @()
    if ($errors.Count -eq 0) {
        if ($Paths -and @($Paths).Count -gt 0) {
            foreach ($p in @($Paths)) {
                $tp = $p
                if (-not [System.IO.Path]::IsPathRooted($tp)) { $tp = Join-Path $rootFull $tp }
                if (-not (Test-Path -LiteralPath $tp)) {
                    $errors += "target path not found: $p (under $rootFull)"
                }
                else {
                    $targets += [pscustomobject]@{ Path = $tp; Recurse = $true; MarkdownOnly = $false }
                }
            }
        }
        else {
            $agentsDir = Join-Path $rootFull 'agents'
            if (Test-Path -LiteralPath $agentsDir -PathType Container) {
                $targets += [pscustomobject]@{ Path = $agentsDir; Recurse = $false; MarkdownOnly = $true }
            }
            foreach ($m in @('modules/factory-agents', 'modules/factory-core')) {
                $mp = Join-Path $rootFull $m
                if (Test-Path -LiteralPath $mp -PathType Container) {
                    $targets += [pscustomobject]@{ Path = $mp; Recurse = $true; MarkdownOnly = $false }
                }
            }
            if ($targets.Count -eq 0) {
                $errors += "no boundary target found under $rootFull (expected agents/ or modules/factory-agents, modules/factory-core)"
            }
        }
    }

    if ($errors.Count -eq 0) {
        $fileMap = @{}
        foreach ($t in $targets) {
            $res = Get-BoundaryFilesFromTarget -TargetPath $t.Path -RootFull $rootFull -Recurse $t.Recurse -MarkdownOnly $t.MarkdownOnly
            if ($res.Error) { $errors += $res.Error; continue }
            foreach ($s in @($res.Skipped)) { $skipped += $s }
            foreach ($f in @($res.Files)) {
                $full = [System.IO.Path]::GetFullPath($f)
                if (-not $fileMap.ContainsKey($full)) { $fileMap[$full] = $true }
            }
        }
        foreach ($f in @($fileMap.Keys | Sort-Object)) {
            $rel = Get-BoundaryRelativePath -Path $f -RootFull $rootFull
            $scanned += $rel
            try { $findings += @(Find-BoundaryFindings -Path $f -DisplayPath $rel) }
            catch { $errors += $_.Exception.Message }
        }
    }

    $exitCode = 0
    if ($errors.Count -gt 0) { $exitCode = 2 }
    elseif ($findings.Count -gt 0) { $exitCode = 1 }

    return [pscustomobject]@{
        ExitCode     = $exitCode
        Root         = $rootFull
        ScannedFiles = @($scanned)
        SkippedFiles = @($skipped | Sort-Object -Unique)
        Findings     = @($findings)
        Errors       = @($errors)
    }
}

# --- CLI (skipped when dot-sourced) ----------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    $result = Invoke-BoundaryCheck -Root $Root -Paths $Paths
    Write-Host '[boundary] factory-agents / factory-core inference-identity check'
    if ($result.Root) { Write-Host ("[boundary] root: {0}" -f $result.Root) }
    foreach ($e in @($result.Errors)) {
        Write-Host ("[boundary] ERROR: {0}" -f $e) -ForegroundColor Red
    }
    foreach ($f in @($result.Findings)) {
        Write-Host ("{0}:{1}: {2}" -f $f.Path, $f.Line, $f.Pattern)
    }
    if ($result.ExitCode -eq 0) {
        Write-Host ("[boundary] PASS: {0} file(s) scanned; no inference identity found." -f @($result.ScannedFiles).Count)
    }
    elseif ($result.ExitCode -eq 1) {
        $badFiles = @($result.Findings | ForEach-Object { $_.Path } | Sort-Object -Unique)
        Write-Host ("[boundary] FAIL: {0} finding(s) in {1} file(s) ({2} file(s) scanned)." -f @($result.Findings).Count, $badFiles.Count, @($result.ScannedFiles).Count) -ForegroundColor Red
    }
    else {
        Write-Host '[boundary] ERROR: check could not run (usage/IO error).' -ForegroundColor Red
    }
    exit $result.ExitCode
}
