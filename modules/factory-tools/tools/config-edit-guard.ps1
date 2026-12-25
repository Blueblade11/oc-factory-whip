# config-edit-guard.ps1 - deterministic, fail-closed safe config writer (T483/#614).
#
# Prevents a live config from being blanked by a scripting error. Incident: a
# -replace error under $ErrorActionPreference='Continue' set $raw to $null,
# Set-Content -Value $null blanked the 9817-byte live opencode.json; a follow-up
# "JSON parse: OK" check falsely passed because ConvertFrom-Json on $null returns
# $null without throwing.
#
# Guarantees (all enforced fail-closed, $ErrorActionPreference='Stop'):
#   - backup-first (timestamped) before ANY write; refuse if backup fails
#   - atomic write: temp file in same dir, validate, then Move-Item -Force
#   - non-empty + size floor (default 90% of original unless overridden)
#   - real JSON validation that rejects $null/empty/whitespace (the null
#     ConvertFrom-Json trap) and requires a parsed object with top-level structure
#   - structural invariants for opencode.json (providers.basalt.models.'qwen4-local'
#     and >=1 agents) when requested
#   - rollback on failure: temp removed, original byte-for-byte unchanged
#   - -WhatIf support (no backup, no write, no mutation)
#
# Usage:
#   . tools/config-edit-guard.ps1                        # dot-source for functions
#   Write-ConfigSafe -Path <file> -Content <string> [-MinLength <int>] [-RequireJson] [-Invariants opencode] [-BackupDir <dir>] [-WhatIf]
#   Invoke-ConfigEditGuard -Path <file> -Content <string> ...   # script entrypoint
#
# Runs on Windows PowerShell 5.1 and PowerShell 7+.

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Path,
    [AllowNull()][AllowEmptyString()][string]$Content,
    [int]$MinLength = -1,
    [switch]$RequireJson,
    [string[]]$Invariants = @(),
    [string]$BackupDir,
    [switch]$PassThru
)

# Do not leak StrictMode/ErrorActionPreference into a dot-sourcing caller.
# Functions set their own ErrorActionPreference='Stop'.
if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
}

function Get-ConfigEditGuardTimestamp {
    # Deterministic-enough for uniqueness but readable; caller may pass their own
    # backup dir for full control. Format is filesystem-safe.
    return [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
}

function New-ConfigBackup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [string]$BackupDirectory
    )
    $ErrorActionPreference = 'Stop'

    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        throw "config-edit-guard: backup refused: source does not exist: $SourcePath"
    }

    $resolvedSource = (Resolve-Path -LiteralPath $SourcePath).Path
    $sourceDir = Split-Path -Parent $resolvedSource
    $leaf = Split-Path -Leaf $resolvedSource
    if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
        $BackupDirectory = Join-Path $sourceDir 'config-backups'
    }

    if (-not (Test-Path -LiteralPath $BackupDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null
    }
    $resolvedBackupDir = (Resolve-Path -LiteralPath $BackupDirectory).Path

    $stamp = Get-ConfigEditGuardTimestamp
    $backupName = "{0}.{1}.bak" -f $leaf, $stamp
    $backupPath = Join-Path $resolvedBackupDir $backupName

    # Guarantee uniqueness even within the same timestamp tick.
    if (Test-Path -LiteralPath $backupPath) {
        $i = 0
        do {
            $i++
            $backupPath = Join-Path $resolvedBackupDir ("{0}.{1}-{2}.bak" -f $leaf, $stamp, $i)
        } while (Test-Path -LiteralPath $backupPath)
    }

    Copy-Item -LiteralPath $resolvedSource -Destination $backupPath -Force -ErrorAction Stop

    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
        throw "config-edit-guard: backup failed: backup file missing after copy: $backupPath"
    }

    $srcBytes = [System.IO.File]::ReadAllBytes($resolvedSource)
    $bakBytes = [System.IO.File]::ReadAllBytes($backupPath)
    if ($srcBytes.Length -ne $bakBytes.Length) {
        throw "config-edit-guard: backup failed: size mismatch (source=$($srcBytes.Length) backup=$($bakBytes.Length))"
    }
    # Byte-for-byte compare for small config files (configs are small).
    for ($i = 0; $i -lt $srcBytes.Length; $i++) {
        if ($srcBytes[$i] -ne $bakBytes[$i]) {
            throw "config-edit-guard: backup failed: byte mismatch at offset $i"
        }
    }

    return $backupPath
}

function Test-ConfigJsonContent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][string]$Content,
        [string[]]$RequiredInvariants = @()
    )
    $ErrorActionPreference = 'Stop'

    # Explicit null/empty/whitespace rejection (guards the ConvertFrom-Json-null trap).
    if ($null -eq $Content) {
        return [pscustomobject]@{ Ok = $false; Error = 'content is null'; Parsed = $null }
    }
    if ($Content.Length -eq 0) {
        return [pscustomobject]@{ Ok = $false; Error = 'content is empty'; Parsed = $null }
    }
    if ([string]::IsNullOrWhiteSpace($Content)) {
        return [pscustomobject]@{ Ok = $false; Error = 'content is whitespace-only'; Parsed = $null }
    }

    $parsed = $null
    try {
        # ConvertFrom-Json: in PS5.1 a JSON literal "null" / empty pipeline can yield $null.
        # Parse via .NET for consistent behavior, then also accept ConvertFrom-Json object form.
        $parsed = $Content | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Error = ("invalid JSON: " + $_.Exception.Message); Parsed = $null }
    }

    # The critical trap: ConvertFrom-Json can return $null for JSON "null" or in some
    # null-input cases without throwing. Reject any null parsed result.
    if ($null -eq $parsed) {
        return [pscustomobject]@{ Ok = $false; Error = 'parsed JSON is null (ConvertFrom-Json null trap)'; Parsed = $null }
    }

    # Require a top-level object/structure (not a bare string/number/bool).
    $isObject = $parsed -is [System.Management.Automation.PSCustomObject]
    $isHashtable = $parsed -is [System.Collections.IDictionary]
    $isArray = $parsed -is [System.Array] -or $parsed -is [System.Collections.IList]
    if (-not ($isObject -or $isHashtable -or $isArray)) {
        # Accept PSCustomObject-like deserialized objects; reject bare primitives.
        $typeName = $parsed.GetType().FullName
        return [pscustomobject]@{ Ok = $false; Error = "parsed JSON top-level type is not an object/array ($typeName)"; Parsed = $parsed }
    }

    foreach ($inv in @($RequiredInvariants)) {
        switch ($inv) {
            'opencode' {
                $op = Test-OpencodeJsonInvariant -Parsed $parsed
                if (-not $op.Ok) { return $op }
            }
            default {
                return [pscustomobject]@{ Ok = $false; Error = "unknown invariant: $inv"; Parsed = $parsed }
            }
        }
    }

    return [pscustomobject]@{ Ok = $true; Error = $null; Parsed = $parsed }
}

function Get-JsonPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Test-OpencodeJsonInvariant {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Parsed)
    $ErrorActionPreference = 'Stop'

    # Require providers.basalt.models.'qwen4-local'
    $providers = Get-JsonPropertyValue -Object $Parsed -Name 'providers'
    if ($null -eq $providers) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: missing providers"; Parsed = $Parsed }
    }
    $basalt = Get-JsonPropertyValue -Object $providers -Name 'basalt'
    if ($null -eq $basalt) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: missing providers.basalt"; Parsed = $Parsed }
    }
    $models = Get-JsonPropertyValue -Object $basalt -Name 'models'
    if ($null -eq $models) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: missing providers.basalt.models"; Parsed = $Parsed }
    }
    $qwen = Get-JsonPropertyValue -Object $models -Name 'qwen4-local'
    if ($null -eq $qwen) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: missing providers.basalt.models.'qwen4-local'"; Parsed = $Parsed }
    }

    # Require >=1 agents
    $agents = Get-JsonPropertyValue -Object $Parsed -Name 'agents'
    if ($null -eq $agents) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: missing agents"; Parsed = $Parsed }
    }
    $agentCount = 0
    if ($agents -is [System.Collections.IDictionary]) {
        $agentCount = @($agents.Keys).Count
    } elseif ($agents -is [System.Management.Automation.PSCustomObject]) {
        $agentCount = @($agents.PSObject.Properties).Count
    } elseif ($agents -is [System.Array] -or $agents -is [System.Collections.IList]) {
        $agentCount = @($agents).Count
    } else {
        # Unknown shape - treat as present but not countable; fail closed.
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: agents has unsupported shape"; Parsed = $Parsed }
    }
    if ($agentCount -lt 1) {
        return [pscustomobject]@{ Ok = $false; Error = "opencode invariant failed: agents must contain >=1 entry (found $agentCount)"; Parsed = $Parsed }
    }

    return [pscustomobject]@{ Ok = $true; Error = $null; Parsed = $Parsed }
}

function Write-ConfigSafe {
    <#
    .SYNOPSIS
        Backup-first, atomic, validated config write. Never truncates the original in place.
    .PARAMETER Path
        Target config file path.
    .PARAMETER Content
        Full intended file content. Null/empty/whitespace is refused.
    .PARAMETER MinLength
        Minimum allowed content length in bytes (UTF-8). When -1 (default), uses 90% of
        the original file size (floor 1). Explicit value overrides the 90% rule.
    .PARAMETER RequireJson
        Parse and structurally validate JSON before replacing the original.
    .PARAMETER Invariants
        Named structural invariants to enforce (e.g. 'opencode').
    .PARAMETER BackupDir
        Directory for timestamped backups. Default: <target-dir>/config-backups.
    .PARAMETER WhatIf
        Show what would happen without mutating anything.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][string]$Content,
        [int]$MinLength = -1,
        [switch]$RequireJson,
        [string[]]$Invariants = @(),
        [string]$BackupDir
    )
    $ErrorActionPreference = 'Stop'

    $resolvedPath = $Path
    if (Test-Path -LiteralPath $Path) {
        $resolvedPath = (Resolve-Path -LiteralPath $Path).Path
    } else {
        # For a new file, resolve parent; but this tool is for safe edits of existing configs.
        $parent = Split-Path -Parent $Path
        if ([string]::IsNullOrWhiteSpace($parent)) { $parent = (Get-Location).Path }
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            throw "config-edit-guard: target directory does not exist: $parent"
        }
        $resolvedPath = Join-Path (Resolve-Path -LiteralPath $parent).Path (Split-Path -Leaf $Path)
    }

    $targetDir = Split-Path -Parent $resolvedPath
    $targetLeaf = Split-Path -Leaf $resolvedPath

    # --- validate content before any mutation ---
    # Note: PowerShell coerces [string]$null to '' at binding time; treat both as null/empty.
    if ($null -eq $Content -or $Content.Length -eq 0) {
        throw "config-edit-guard: refused: content is null or empty for $resolvedPath"
    }
    if ([string]::IsNullOrWhiteSpace($Content)) {
        throw "config-edit-guard: refused: content is whitespace-only for $resolvedPath"
    }

    $contentBytes = [System.Text.Encoding]::UTF8.GetBytes($Content)
    $contentByteLength = $contentBytes.Length
    if ($contentByteLength -le 0) {
        throw "config-edit-guard: refused: content encodes to 0 bytes for $resolvedPath"
    }

    $originalExists = Test-Path -LiteralPath $resolvedPath -PathType Leaf
    $originalLength = 0
    if ($originalExists) {
        $originalLength = (Get-Item -LiteralPath $resolvedPath).Length
    }

    $effectiveMinLength = $MinLength
    if ($effectiveMinLength -lt 0) {
        if ($originalExists) {
            # Default: 90% of original size, floor 1.
            $effectiveMinLength = [int][Math]::Floor($originalLength * 0.9)
            if ($effectiveMinLength -lt 1) { $effectiveMinLength = 1 }
        } else {
            $effectiveMinLength = 1
        }
    }

    $needsJson = $RequireJson.IsPresent -or (@($Invariants).Count -gt 0)
    # JSON validation first when required so the null/whitespace/invalid-JSON traps
    # are reported explicitly (including the ConvertFrom-Json-null trap) before the
    # size-floor check.
    if ($needsJson) {
        $jsonCheck = Test-ConfigJsonContent -Content $Content -RequiredInvariants $Invariants
        if (-not $jsonCheck.Ok) {
            throw "config-edit-guard: refused: $($jsonCheck.Error) for $resolvedPath"
        }
    }

    if ($contentByteLength -lt $effectiveMinLength) {
        throw "config-edit-guard: refused: content too small ($contentByteLength bytes < minimum $effectiveMinLength bytes) for $resolvedPath"
    }

    # --- WhatIf: report and exit without mutation ---
    if (-not $PSCmdlet.ShouldProcess($resolvedPath, "Write validated config ($contentByteLength bytes)")) {
        return [pscustomobject]@{
            Status = 'WhatIf'
            Path = $resolvedPath
            BackupPath = $null
            Bytes = $contentByteLength
            OriginalBytes = $originalLength
            MinLength = $effectiveMinLength
        }
    }

    # --- backup first (before ANY write) ---
    $backupPath = $null
    if ($originalExists) {
        $backupPath = New-ConfigBackup -SourcePath $resolvedPath -BackupDirectory $BackupDir
        if (-not $backupPath -or -not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
            throw "config-edit-guard: backup refused/failed for $resolvedPath"
        }
    }

    # --- atomic write: temp -> validate -> move ---
    $tempName = ".tmp.$targetLeaf.$([guid]::NewGuid().ToString('N'))"
    $tempPath = Join-Path $targetDir $tempName
    $moved = $false
    try {
        # Write temp file (never touch original).
        [System.IO.File]::WriteAllText($tempPath, $Content, (New-Object System.Text.UTF8Encoding($false)))

        if (-not (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
            throw "config-edit-guard: temp write failed: temp file missing: $tempPath"
        }

        # Re-read and validate the temp file (paranoia: prove what is on disk is valid).
        $tempBytes = [System.IO.File]::ReadAllBytes($tempPath)
        if ($tempBytes.Length -lt $effectiveMinLength) {
            throw "config-edit-guard: temp validation failed: size $($tempBytes.Length) < $effectiveMinLength"
        }
        if ($needsJson) {
            $tempText = [System.IO.File]::ReadAllText($tempPath)
            $tempCheck = Test-ConfigJsonContent -Content $tempText -RequiredInvariants $Invariants
            if (-not $tempCheck.Ok) {
                throw "config-edit-guard: temp validation failed: $($tempCheck.Error)"
            }
        }

        # Atomic replace (single rename/move in same directory).
        Move-Item -LiteralPath $tempPath -Destination $resolvedPath -Force -ErrorAction Stop
        $moved = $true

        # Post-move sanity check.
        if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
            throw "config-edit-guard: post-move missing target: $resolvedPath"
        }
        $finalBytes = [System.IO.File]::ReadAllBytes($resolvedPath)
        if ($finalBytes.Length -ne $contentByteLength) {
            throw "config-edit-guard: post-move size mismatch (expected $contentByteLength got $($finalBytes.Length))"
        }
    }
    catch {
        # Rollback: remove temp; never touch original.
        if (-not $moved -and (Test-Path -LiteralPath $tempPath)) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
        $msg = "config-edit-guard: ABORTED (original unchanged): $($_.Exception.Message)"
        # Write diagnostic to stderr and throw (non-zero exit for script callers).
        Write-Error -ErrorAction Continue -Message $msg
        throw $msg
    }
    finally {
        # Ensure no stray temp file remains on any failure path.
        if (-not $moved -and (Test-Path -LiteralPath $tempPath)) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }

    return [pscustomobject]@{
        Status = 'Written'
        Path = $resolvedPath
        BackupPath = $backupPath
        Bytes = $contentByteLength
        OriginalBytes = $originalLength
        MinLength = $effectiveMinLength
    }
}

function Invoke-ConfigEditGuard {
    <#
    .SYNOPSIS
        Script entrypoint wrapper around Write-ConfigSafe.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][string]$Content,
        [int]$MinLength = -1,
        [switch]$RequireJson,
        [string[]]$Invariants = @(),
        [string]$BackupDir
    )
    $ErrorActionPreference = 'Stop'
    return Write-ConfigSafe -Path $Path -Content $Content -MinLength $MinLength -RequireJson:$RequireJson -Invariants $Invariants -BackupDir $BackupDir -WhatIf:$WhatIfPreference
}

# Script-mode entrypoint: when invoked with -Path/-Content, run the guard.
# When dot-sourced, only functions are defined.
if ($MyInvocation.InvocationName -ne '.') {
    if ($PSBoundParameters.ContainsKey('Path') -or $PSBoundParameters.ContainsKey('Content')) {
        if (-not $PSBoundParameters.ContainsKey('Path') -or -not $PSBoundParameters.ContainsKey('Content')) {
            Write-Error "config-edit-guard: -Path and -Content are required together."
            exit 2
        }
        try {
            $result = Write-ConfigSafe -Path $Path -Content $Content -MinLength $MinLength -RequireJson:$RequireJson -Invariants $Invariants -BackupDir $BackupDir -WhatIf:$WhatIfPreference
            if ($PassThru) { $result | ConvertTo-Json -Depth 6 }
            exit 0
        }
        catch {
            Write-Error -ErrorAction Continue -Message $_.Exception.Message
            exit 1
        }
    }
    # No args: print usage hint and exit 0 (safe no-op for sourcing checks).
}

