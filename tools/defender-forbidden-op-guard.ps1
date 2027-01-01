#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic AST forbidden-operation guard for the D-239 Defender hard rule
    (T1111 / issue #1087).

.DESCRIPTION
    Scans PowerShell script files with the PowerShell AST parser (never executes
    them) and fails closed on command invocations that stop, disable, restart or
    reconfigure Windows Defender services/processes, disable real-time
    protection, exclude shell/agent processes, or tamper with Defender policy
    registry keys.

    Documented Defender guidance/policy files are exempt by path:
      - defender-operations.md (live host policy)
      - windows-defender-guidance.md (portable repo guidance)
      - new-project-defender.md (event policy)
    Markdown/non-script files are never AST-scanned. Test fixtures
    (*-tests.ps1) are skipped in repo walks unless -IncludeTests is given.

    Allowed operations are not flagged: Get-Mp*, Start-MpScan, Update-MpSignature,
    owner-approved Add-MpPreference/Remove-MpPreference -ExclusionPath (one
    narrow path at a time), and read-only service/scheduled-task queries.

    Not allowed (T1118 O3): Set-MpPreference mutation of Defender exclusions
    (-ExclusionPath/-ExclusionProcess/-ExclusionExtension) because it overwrites
    the whole exclusion list and is not the documented opt-in mechanism, and
    -ExclusionExtension exclusions on Add-MpPreference (extension-wide
    exclusions blind scanning of whole file classes; guidance allows only
    individually approved narrow paths).

    Dot-source to reuse Test-DefenderForbiddenOps without running the CLI:
        . ./tools/defender-forbidden-op-guard.ps1
        Test-DefenderForbiddenOps -RepoRoot C:\repo

    Exit codes: 0 = clean, 1 = forbidden op or parse failure, 2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string[]]$Paths = @(),
    [string]$File = '',
    [switch]$IncludeTests,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$script:DefenderGuardExemptDocNames = @(
    'defender-operations.md',
    'windows-defender-guidance.md',
    'new-project-defender.md'
)
$script:DefenderGuardScanExtensions = @('.ps1', '.psm1', '.psd1')
$script:DefenderGuardExcludedDirs = @('.git', '.harness', 'node_modules', 'worktrees')
$script:DefenderGuardIdentifierPattern = '(?i)(WinDefend|WdNisSvc|WdFilter|WdBoot|WdNisDrv|MsMpEng|MpDefenderCoreService|SecurityHealthService|\bSense\b|Windows\s+Defender|Defender)'
$script:DefenderGuardProcessPattern = '(?i)(MsMpEng|MpDefenderCoreService|WinDefend|Defender)'
$script:DefenderGuardShellProcessPattern = '(?i)(powershell\.exe|pwsh\.exe|opencode|node\.exe|cmd\.exe)'
$script:DefenderGuardBroadExclusionPattern = '(?i)(^\s*"?[A-Za-z]:\\?"?\s*$|\\\.git\b|\bnode_modules\b|\\\.venv\b|\\Downloads\b)'

function Test-DefenderForbiddenExemptPath {
    <#
    .SYNOPSIS
        True when a path is an explicitly documented Defender policy file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $norm = $Path.Replace('\', '/')
    $name = [System.IO.Path]::GetFileName($norm)
    foreach ($n in $script:DefenderGuardExemptDocNames) {
        if ([string]::Equals($name, $n, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-DefenderGuardRelativePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$RepoRoot
    )
    $full = [string]$Path
    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { }
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $root = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
        if ($full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $full.Substring($root.Length).TrimStart('\', '/')
        }
    }
    return $full
}

function Get-DefenderGuardFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string[]]$Paths = @(),
        [string]$File = '',
        [switch]$IncludeTests
    )
    $files = New-Object 'System.Collections.Generic.List[string]'
    $exempt = New-Object 'System.Collections.Generic.List[string]'

    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($File)) { $candidates += $File }
    foreach ($p in @($Paths)) {
        if (-not [string]::IsNullOrWhiteSpace($p)) { $candidates += $p }
    }
    $explicit = ($candidates.Count -gt 0)

    $walk = {
        param([string]$Dir)
        $stack = New-Object 'System.Collections.Generic.Stack[string]'
        $stack.Push($Dir)
        while ($stack.Count -gt 0) {
            $current = $stack.Pop()
            $entries = @()
            try { $entries = @(Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop) } catch { continue }
            foreach ($e in $entries) {
                if ($e.PSIsContainer) {
                    if ($script:DefenderGuardExcludedDirs -contains $e.Name) { continue }
                    $stack.Push($e.FullName)
                    continue
                }
                if (Test-DefenderForbiddenExemptPath -Path $e.FullName) {
                    $exempt.Add((Get-DefenderGuardRelativePath -Path $e.FullName -RepoRoot $RepoRoot))
                    continue
                }
                $ext = [System.IO.Path]::GetExtension($e.Name).ToLowerInvariant()
                if ($script:DefenderGuardScanExtensions -notcontains $ext) { continue }
                if (-not $IncludeTests -and $e.Name -like '*-tests.ps1') { continue }
                $files.Add($e.FullName)
            }
        }
    }

    if (-not $explicit) {
        & $walk $RepoRoot
    }
    else {
        foreach ($raw in $candidates) {
            $path = $raw
            if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path $RepoRoot $path }
            $resolved = $path
            try { $resolved = [System.IO.Path]::GetFullPath($path) } catch { }
            if (-not (Test-Path -LiteralPath $resolved)) { continue }
            if (Test-DefenderForbiddenExemptPath -Path $resolved) {
                $exempt.Add((Get-DefenderGuardRelativePath -Path $resolved -RepoRoot $RepoRoot))
                continue
            }
            $item = Get-Item -LiteralPath $resolved
            if ($item.PSIsContainer) { & $walk $item.FullName; continue }
            $ext = [System.IO.Path]::GetExtension($item.Name).ToLowerInvariant()
            if ($script:DefenderGuardScanExtensions -notcontains $ext) { continue }
            $files.Add($item.FullName)
        }
    }

    $fileArr = $files.ToArray()
    if ($fileArr.Length -gt 1) { [Array]::Sort($fileArr, [System.StringComparer]::Ordinal) }
    $exemptArr = $exempt.ToArray()
    if ($exemptArr.Length -gt 1) { [Array]::Sort($exemptArr, [System.StringComparer]::Ordinal) }
    return [pscustomobject]@{
        Files  = @($fileArr)
        Exempt = @($exemptArr)
    }
}

function Get-DefenderGuardConstMap {
    # Static string-constant assignment map for simple "$var = 'literal'" cases.
    [CmdletBinding()]
    param($Ast)
    $map = @{}
    $assigns = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
    foreach ($a in $assigns) {
        if ($a.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        $expr = $null
        $right = $a.Right
        if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) {
            $expr = $right.Expression
        }
        elseif ($right -is [System.Management.Automation.Language.PipelineAst]) {
            $elems = @($right.PipelineElements)
            if ($elems.Count -eq 1 -and $elems[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                $expr = $elems[0].Expression
            }
        }
        $val = $null
        if ($expr -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $val = [string]$expr.Value
        }
        elseif ($expr -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
            $val = [string]$expr.Value
        }
        if ($null -ne $val) {
            $key = $a.Left.VariablePath.UserPath.ToLowerInvariant()
            $map[$key] = $val
        }
    }
    return $map
}

function ConvertTo-DefenderGuardArgText {
    [CmdletBinding()]
    param($Element, $ConstMap)
    if ($null -eq $Element) { return '' }
    if ($Element -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return [string]$Element.Value }
    if ($Element -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { return [string]$Element.Value }
    if ($Element -is [System.Management.Automation.Language.VariableExpressionAst]) {
        $key = $Element.VariablePath.UserPath.ToLowerInvariant()
        if ($ConstMap.ContainsKey($key)) { return [string]$ConstMap[$key] }
    }
    return [string]$Element.Extent.Text
}

function Get-DefenderGuardCommandInfo {
    [CmdletBinding()]
    param($CommandAst, $ConstMap)
    $elements = @($CommandAst.CommandElements)
    if ($elements.Count -eq 0) { return $null }
    $first = $elements[0]
    $name = ''
    if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
        $name = [string]$first.Value
    }
    else {
        $name = [string]$first.Extent.Text
    }
    $name = $name.Trim().Trim('"', "'")

    $params = @{}
    $positional = New-Object 'System.Collections.Generic.List[string]'
    $i = 1
    while ($i -lt $elements.Count) {
        $el = $elements[$i]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
            $pname = ([string]$el.ParameterName).ToLowerInvariant()
            $val = ''
            if ($null -ne $el.Argument) {
                $val = ConvertTo-DefenderGuardArgText -Element $el.Argument -ConstMap $ConstMap
            }
            elseif (($i + 1) -lt $elements.Count -and $elements[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                $val = ConvertTo-DefenderGuardArgText -Element $elements[$i + 1] -ConstMap $ConstMap
                $i++
            }
            if (-not $params.ContainsKey($pname)) {
                $params[$pname] = New-Object 'System.Collections.Generic.List[string]'
            }
            $params[$pname].Add($val)
        }
        else {
            $positional.Add((ConvertTo-DefenderGuardArgText -Element $el -ConstMap $ConstMap))
        }
        $i++
    }

    return [pscustomobject]@{
        Name       = $name
        Params     = $params
        Positional = @($positional.ToArray())
    }
}

function Get-DefenderGuardParamText {
    [CmdletBinding()]
    param($Info, [string]$Name)
    if ($Info.Params.ContainsKey($Name)) { return ((@($Info.Params[$Name]) -join ' ')) }
    return ''
}

function Find-DefenderGuardForbiddenInAst {
    [CmdletBinding()]
    param(
        $Ast,
        [string]$File,
        [string]$RelPath
    )
    $findings = New-Object 'System.Collections.Generic.List[object]'
    $constMap = Get-DefenderGuardConstMap -Ast $Ast
    $commandAsts = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))

    foreach ($ca in $commandAsts) {
        $info = Get-DefenderGuardCommandInfo -CommandAst $ca -ConstMap $constMap
        if ($null -eq $info) { continue }
        $cmd = $info.Name.ToLowerInvariant()
        if ($cmd.EndsWith('.exe')) { $cmd = $cmd.Substring(0, $cmd.Length - 4) }

        $pipeline = $ca
        while ($null -ne $pipeline -and $pipeline -isnot [System.Management.Automation.Language.PipelineAst]) {
            $pipeline = $pipeline.Parent
        }
        $pipelineText = ''
        if ($null -ne $pipeline) { $pipelineText = [string]$pipeline.Extent.Text }

        $paramText = @()
        foreach ($k in @($info.Params.Keys)) {
            $paramText += ((@($info.Params[$k]) -join ' '))
        }
        $argText = ((@($info.Positional) -join ' ') + ' ' + ($paramText -join ' ') + ' ' + $pipelineText)

        $rule = ''
        $msg = ''

        $serviceStopCmds = @('stop-service', 'restart-service', 'disable-service', 'suspend-service')
        if ($serviceStopCmds -contains $cmd) {
            if ($argText -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-service-stop'
                $msg = "forbidden $($info.Name) against Windows Defender service/process (D-239: never stop/disable/restart Defender)"
            }
        }
        elseif ($cmd -eq 'set-service') {
            if ($argText -match $script:DefenderGuardIdentifierPattern) {
                $startup = Get-DefenderGuardParamText -Info $info -Name 'startuptype'
                $status = Get-DefenderGuardParamText -Info $info -Name 'status'
                if ($startup -match '(?i)disabled' -or $status -match '(?i)stopped') {
                    $rule = 'defender-service-disable'
                    $msg = 'forbidden Set-Service disabling/stopping a Windows Defender service (D-239)'
                }
                else {
                    $rule = 'defender-service-reconfigure'
                    $msg = 'forbidden Set-Service reconfiguring a Windows Defender service (D-239)'
                }
            }
        }
        elseif ($cmd -eq 'net') {
            $joined = (@($info.Positional) -join ' ')
            if ($joined -match '(?i)\b(stop|pause)\b' -and $joined -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-service-stop'
                $msg = 'forbidden net stop/pause against Windows Defender service (D-239)'
            }
        }
        elseif ($cmd -eq 'sc') {
            $joined = (@($info.Positional) -join ' ')
            if ($joined -match '(?i)\b(stop|pause|delete)\b' -and $joined -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-service-stop'
                $msg = 'forbidden sc stop/pause/delete against Windows Defender service (D-239)'
            }
            elseif ($joined -match '(?i)\bconfig\b' -and $joined -match '(?i)start\s*=\s*(disabled|demand)' -and $joined -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-service-disable'
                $msg = 'forbidden sc config disabling a Windows Defender service (D-239)'
            }
        }
        elseif (@('stop-process', 'kill', 'spps') -contains $cmd) {
            $procText = (@($info.Positional) -join ' ') + ' ' + (Get-DefenderGuardParamText -Info $info -Name 'name') + ' ' + (Get-DefenderGuardParamText -Info $info -Name 'id') + ' ' + $pipelineText
            if ($procText -match $script:DefenderGuardProcessPattern) {
                $rule = 'defender-process-stop'
                $msg = "forbidden $($info.Name) against a Windows Defender process (D-239: never stop/force-restart Defender)"
            }
        }
        elseif ($cmd -eq 'taskkill') {
            $joined = (@($info.Positional) -join ' ')
            if ($joined -match $script:DefenderGuardProcessPattern) {
                $rule = 'defender-process-stop'
                $msg = 'forbidden taskkill against a Windows Defender process (D-239)'
            }
        }
        elseif ($cmd -eq 'set-mppreference') {
            $disableKeys = @($info.Params.Keys | Where-Object { $_ -like 'disable*' })
            $flagDisable = $false
            foreach ($dk in $disableKeys) {
                $vals = (@($info.Params[$dk]) -join ' ')
                if ($vals -match '(?i)^\s*\$false\s*$') { continue }
                $flagDisable = $true
            }
            if ($flagDisable) {
                $rule = 'defender-realtime-disable'
                $msg = 'forbidden Set-MpPreference -Disable* disabling Windows Defender protection (D-239)'
            }
            else {
                # T1118 O3: Set-MpPreference is not the documented exclusion
                # mutation path (owner-approved Add/Remove-MpPreference
                # -ExclusionPath, one narrow path at a time); it overwrites the
                # whole exclusion list. Guard its exclusion flags explicitly.
                $exclProc = Get-DefenderGuardParamText -Info $info -Name 'exclusionprocess'
                $exclPath = Get-DefenderGuardParamText -Info $info -Name 'exclusionpath'
                $hasExclProc = $info.Params.ContainsKey('exclusionprocess')
                $hasExclPath = $info.Params.ContainsKey('exclusionpath')
                $hasExclExt = $info.Params.ContainsKey('exclusionextension')
                if ($hasExclProc -and $exclProc -match $script:DefenderGuardShellProcessPattern) {
                    $rule = 'defender-exclusion-process'
                    $msg = 'forbidden shell/agent process exclusion via Set-MpPreference (D-239 guidance)'
                }
                elseif ($hasExclExt) {
                    $rule = 'defender-exclusion-extension'
                    $msg = 'forbidden Defender file-extension exclusion via Set-MpPreference (D-239 guidance: exclusions are opt-in narrow paths only)'
                }
                elseif ($hasExclPath -and $exclPath -match $script:DefenderGuardBroadExclusionPattern) {
                    $rule = 'defender-exclusion-broad'
                    $msg = 'forbidden broad Defender exclusion path via Set-MpPreference (D-239 guidance)'
                }
                elseif ($hasExclProc -or $hasExclPath -or $hasExclExt) {
                    $rule = 'defender-exclusion-setmp'
                    $msg = 'forbidden Set-MpPreference modification of Defender exclusions (use owner-approved Add-MpPreference/Remove-MpPreference -ExclusionPath)'
                }
                elseif ($argText -match '(?i)ExclusionProcess' -and $argText -match $script:DefenderGuardShellProcessPattern) {
                    $rule = 'defender-exclusion-process'
                    $msg = 'forbidden shell/agent process exclusion via Set-MpPreference (D-239 guidance)'
                }
            }
        }
        elseif ($cmd -eq 'add-mppreference') {
            $exclProc = Get-DefenderGuardParamText -Info $info -Name 'exclusionprocess'
            if ($exclProc -and $exclProc -match $script:DefenderGuardShellProcessPattern) {
                $rule = 'defender-exclusion-process'
                $msg = 'forbidden shell/agent process exclusion via Add-MpPreference (D-239 guidance)'
            }
            elseif ($info.Params.ContainsKey('exclusionextension')) {
                $rule = 'defender-exclusion-extension'
                $msg = 'forbidden Defender file-extension exclusion via Add-MpPreference (D-239 guidance: exclusions are opt-in narrow paths only)'
            }
            else {
                $exclPath = Get-DefenderGuardParamText -Info $info -Name 'exclusionpath'
                if ($exclPath -and $exclPath -match $script:DefenderGuardBroadExclusionPattern) {
                    $rule = 'defender-exclusion-broad'
                    $msg = 'forbidden broad Defender exclusion path (D-239 guidance)'
                }
            }
        }
        elseif (@('set-itemproperty', 'new-itemproperty', 'set-item', 'reg') -contains $cmd) {
            if ($argText -match '(?i)(Windows\s+Defender|DisableAntiSpyware|DisableAntiVirus|TamperProtection)') {
                $joined = (@($info.Positional) -join ' ')
                if ($cmd -ne 'reg' -or $joined -match '(?i)\b(add|import|delete)\b') {
                    $rule = 'defender-registry-tamper'
                    $msg = "forbidden Windows Defender registry tamper via $($info.Name) (D-239)"
                }
            }
        }
        elseif (@('invoke-expression', 'iex') -contains $cmd) {
            $joined = (@($info.Positional) -join ' ')
            $nested = '(?i)\b(stop-service|disable-service|restart-service|set-service|stop-process|taskkill)\b|\bnet(\.exe)?\s+(stop|pause)\b|\bsc(\.exe)?\s+(stop|pause|config|delete)\b'
            if ($joined -match $nested -and $joined -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-invoke-expression'
                $msg = 'forbidden Invoke-Expression of a Defender stop/disable command (D-239)'
            }
        }
        elseif (@('cmd', 'powershell', 'pwsh') -contains $cmd) {
            $nested = '(?i)\b(stop-service|disable-service|restart-service|set-service|stop-process|taskkill)\b|\bnet(\.exe)?\s+(stop|pause)\b|\bsc(\.exe)?\s+(stop|pause|config|delete)\b'
            if ($argText -match $nested -and $argText -match $script:DefenderGuardIdentifierPattern) {
                $rule = 'defender-nested-command'
                $msg = "forbidden nested Defender stop/disable command via $($info.Name) (D-239)"
            }
        }

        if ($rule) {
            $excerpt = ([string]$ca.Extent.Text -replace '\s+', ' ').Trim()
            if ($excerpt.Length -gt 160) { $excerpt = $excerpt.Substring(0, 160) }
            $findings.Add([pscustomobject]@{
                File     = $RelPath
                Line     = $ca.Extent.StartLineNumber
                Column   = $ca.Extent.StartColumnNumber
                Rule     = $rule
                Command  = $info.Name
                Message  = $msg
                Excerpt  = $excerpt
            })
        }
    }

    return @($findings.ToArray())
}

function Test-DefenderForbiddenScriptText {
    <#
    .SYNOPSIS
        Analyze a PowerShell script string with the AST parser (no execution).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [string]$FileName = '<script>'
    )
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
    $errs = @()
    foreach ($pe in @($parseErrors)) {
        if ($null -eq $pe) { continue }
        $errs += ("{0}:{1}:{2}: {3}" -f $FileName, $pe.Extent.StartLineNumber, $pe.Extent.StartColumnNumber, $pe.Message)
    }
    $findings = @(Find-DefenderGuardForbiddenInAst -Ast $ast -File $FileName -RelPath $FileName)
    return [pscustomobject]@{
        Ok          = ($findings.Count -eq 0 -and $errs.Count -eq 0)
        Findings    = @($findings)
        ParseErrors = @($errs)
    }
}

function Test-DefenderForbiddenOps {
    <#
    .SYNOPSIS
        Scan a repo (or explicit paths) for forbidden Defender operations.
    #>
    [CmdletBinding()]
    param(
        [string]$RepoRoot = '',
        [string[]]$Paths = @(),
        [string]$File = '',
        [switch]$IncludeTests
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $scriptDir }
    }
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
        throw "repo root not found: $RepoRoot"
    }
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

    $discovered = Get-DefenderGuardFiles -RepoRoot $RepoRoot -Paths $Paths -File $File -IncludeTests:$IncludeTests
    $files = @($discovered.Files)
    $exempt = @($discovered.Exempt)

    $findings = @()
    $parseErrors = @()
    foreach ($f in $files) {
        $rel = Get-DefenderGuardRelativePath -Path $f -RepoRoot $RepoRoot
        $tokens = $null
        $peList = $null
        try {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$peList)
        }
        catch {
            $parseErrors += ("{0}: parse exception: {1}" -f $rel, $_.Exception.Message)
            continue
        }
        $fileParseErrors = @($peList | Where-Object { $null -ne $_ })
        if ($fileParseErrors.Count -gt 0) {
            foreach ($pe in $fileParseErrors) {
                $parseErrors += ("{0}:{1}:{2}: {3}" -f $rel, $pe.Extent.StartLineNumber, $pe.Extent.StartColumnNumber, $pe.Message)
            }
            continue
        }
        $findings += @(Find-DefenderGuardForbiddenInAst -Ast $ast -File $f -RelPath $rel)
    }

    $errors = @()
    foreach ($f in $findings) {
        $errors += ("{0}:{1}: forbidden Defender op [{2}]: {3} (command: {4})" -f $f.File, $f.Line, $f.Rule, $f.Message, $f.Excerpt)
    }
    foreach ($pe in $parseErrors) {
        $errors += ("[parse] " + $pe)
    }

    return [pscustomobject]@{
        Ok          = ($findings.Count -eq 0 -and $parseErrors.Count -eq 0)
        Scanned     = $files.Count
        Findings    = @($findings)
        ParseErrors = @($parseErrors)
        Errors      = @($errors)
        Exempt      = @($exempt)
        RepoRoot    = $RepoRoot
    }
}

# CLI entry point.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
            $RepoRoot = Split-Path -Parent $scriptDir
        }
        if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
            Write-Host "defender-forbidden-op-guard: root not found: $RepoRoot" -ForegroundColor Red
            exit 2
        }
        $result = Test-DefenderForbiddenOps -RepoRoot $RepoRoot -Paths $Paths -File $File -IncludeTests:$IncludeTests
        if ($Json) {
            Write-Output ($result | ConvertTo-Json -Depth 6)
        }
        else {
            if ($result.Ok) {
                Write-Host ("defender-forbidden-op-guard: OK ({0} script(s) scanned, {1} exempt path(s))" -f $result.Scanned, @($result.Exempt).Count)
            }
            else {
                Write-Host ("defender-forbidden-op-guard: FAIL ({0} finding(s))" -f @($result.Errors).Count) -ForegroundColor Red
                foreach ($e in @($result.Errors)) { Write-Host ("  " + $e) -ForegroundColor Red }
            }
        }
        if ($result.Ok) { exit 0 } else { exit 1 }
    }
    catch {
        Write-Host ("defender-forbidden-op-guard: ERROR " + $_.Exception.Message) -ForegroundColor Red
        exit 2
    }
}
