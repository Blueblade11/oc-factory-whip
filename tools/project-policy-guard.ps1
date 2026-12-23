#Requires -Version 5.1
<#
.SYNOPSIS
    Opt-in project-scoped process-launch policy guard.

.DESCRIPTION
    Enforces process-launch constraints declared by the ACTIVE project only.

    Policy sources, in order (first existing file wins):
      1. <Project>/.harness/project-policy.json
      2. <Project>/.factory/project-policy.json

    No policy file -> ALLOW: the hook is opt-in and applies no restriction at
    all. There is deliberately NO harness-global, user-profile, environment or
    shipped-default policy source: a rule exists only while it sits inside the
    project directory it governs. A project without a policy file is never
    restricted by another project's rules.

    Policy schema (schema 1):

      {
        "schema": 1,
        "rules": [
          {
            "id": "unique-rule-id",
            "executables": ["MyApp*.exe"],
            "requireArgs": ["--safe-mode"],
            "forbidArgs": ["--interactive"],
            "reason": "why the rule exists"
          }
        ]
      }

      id           Required. Unique (case-insensitively) rule label.
      executables  Required. File-name wildcard patterns, matched
                   case-insensitively against the executable's leaf name; a
                   full path is accepted and reduced to its file name.
      requireArgs  Optional. Every token must be present in the launch
                   arguments (exact, case-sensitive token match).
      forbidArgs   Optional. No token may be present.
      reason       Optional. Carried into the decision for humans.

    A rule must declare at least one of requireArgs / forbidArgs. Invalid
    policy content fails closed: the launch is refused with an error and the
    CLI exits 2.

    Determinism: rules are evaluated in id-sorted order and every matching
    rule is evaluated. Matched rule ids, required arguments, missing
    arguments, forbidden arguments, present forbidden arguments and reasons
    are sorted (ordinal) and de-duplicated, so the decision never depends on
    JSON member order, file enumeration order or the wall clock. No timestamp
    is emitted anywhere.

    Pure decision function: Get-ProjectPolicyDecision takes the project path,
    executable, arguments and -Policy (already-parsed policy content, or a
    JSON string). When -Policy is supplied no file is read at all, which also
    makes the hook injectable by callers and tests.

    Exit codes (CLI): 0 allow, 1 refuse, 2 usage/IO/invalid-policy error.

    CLI argument passing: -Arguments takes one token per value. A single
    dash-prefixed token binds directly (-Arguments --headless); several
    tokens use PowerShell comma syntax when the guard is invoked from a
    PowerShell session (-Arguments --headless,--editor). Across a native
    process boundary each argv element stays one token, so multi-token
    launches should be evaluated in-process or through
    Get-ProjectPolicyDecision, which takes a string array.

.EXAMPLE
    pwsh tools/project-policy-guard.ps1 -Project D:\my-project -Executable MyApp.exe -Arguments '--safe-mode'

.EXAMPLE
    . .\tools\project-policy-guard.ps1
    $policy = @{ schema = 1; rules = @(
        @{ id = 'no-interactive'; executables = @('MyApp*.exe'); forbidArgs = @('--interactive') }
    ) }
    Get-ProjectPolicyDecision -ProjectPath D:\my-project -Executable MyApp.exe -Arguments @('--interactive') -Policy $policy
#>
[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$Executable = '',
    [string[]]$Arguments = @(),
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Resolve-ProjectPolicyFullPath {
    # Absolute path for a project directory; relative input resolves against the
    # PowerShell location (not the process CWD, which can differ).
    [CmdletBinding()]
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return (Get-Location).Path }
    $candidate = $Path
    if (-not [System.IO.Path]::IsPathRooted($candidate)) {
        $candidate = Join-Path (Get-Location).Path $candidate
    }
    return [System.IO.Path]::GetFullPath($candidate)
}

function Get-ProjectPolicyMember {
    # Edition-safe member read for PSCustomObject (ConvertFrom-Json) and IDictionary
    # (hashtable) policy content. Returns $null when the member is absent.
    [CmdletBinding()]
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Test-ProjectPolicyMember {
    # Distinguishes an absent member from a present-but-empty one (an empty array
    # returned from Get-ProjectPolicyMember collapses to $null).
    [CmdletBinding()]
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return $Object.Contains($Name) }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function Sort-ProjectPolicyOrdinal {
    # Stable insertion sort on ordinal string comparison: deterministic across
    # cultures and PowerShell editions (Sort-Object is culture-sensitive).
    [CmdletBinding()]
    param([string[]]$Items)
    $arr = @()
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }
        $arr += [string]$item
    }
    for ($i = 1; $i -lt $arr.Count; $i++) {
        $j = $i
        while ($j -gt 0 -and ([string]::CompareOrdinal([string]$arr[$j - 1], [string]$arr[$j]) -gt 0)) {
            $tmp = $arr[$j - 1]
            $arr[$j - 1] = $arr[$j]
            $arr[$j] = $tmp
            $j--
        }
    }
    return $arr
}

function Get-ProjectPolicyDistinctOrdinal {
    # De-duplicate case-sensitively, preserving first-seen order (callers pass
    # already-sorted input when order matters).
    [CmdletBinding()]
    param([string[]]$Items)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $out = @()
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }
        if ($seen.Add([string]$item)) { $out += [string]$item }
    }
    return $out
}

function Test-ProjectPolicyExecutableMatch {
    # Case-insensitive wildcard match against the executable's leaf file name.
    [CmdletBinding()]
    param([string]$Executable, [string]$Pattern)
    if ([string]::IsNullOrWhiteSpace($Executable) -or [string]::IsNullOrWhiteSpace($Pattern)) { return $false }
    $leaf = $Executable
    try { $leaf = [System.IO.Path]::GetFileName($Executable) } catch { return $false }
    if ([string]::IsNullOrEmpty($leaf)) { $leaf = $Executable }
    $wildcard = [System.Management.Automation.WildcardPattern]::new($Pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
    return $wildcard.IsMatch($leaf)
}

function Test-ProjectPolicyArgPresent {
    # Exact, case-sensitive token presence (fail closed: a differently-cased
    # token does not satisfy a required argument).
    [CmdletBinding()]
    param([string[]]$Arguments, [string]$Token)
    foreach ($arg in @($Arguments)) {
        if ($null -eq $arg) { continue }
        if ([string]::Equals([string]$arg, [string]$Token, [System.StringComparison]::Ordinal)) { return $true }
    }
    return $false
}

function Get-ProjectPolicyPath {
    # First existing policy file inside the project directory, or $null. Never
    # looks above the project root and never at global/user locations.
    [CmdletBinding()]
    param([string]$ProjectPath)
    $root = Resolve-ProjectPolicyFullPath -Path $ProjectPath
    foreach ($rel in @(@('.harness', 'project-policy.json'), @('.factory', 'project-policy.json'))) {
        $candidate = Join-Path (Join-Path $root $rel[0]) $rel[1]
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function New-ProjectPolicyModelError {
    [CmdletBinding()]
    param([string]$Message)
    return [pscustomobject][ordered]@{ Ok = $false; Error = $Message; Rules = @() }
}

function ConvertTo-ProjectPolicyModel {
    # Validate + normalize policy content into sorted rules. Returns
    #   Ok    : $true when the policy is usable
    #   Error : first validation problem (policy authoring is fail-closed)
    #   Rules : @(sorted rule objects with sorted member arrays)
    [CmdletBinding()]
    param($Policy)
    if ($null -eq $Policy) { return (New-ProjectPolicyModelError "policy content is null") }
    $schema = Get-ProjectPolicyMember -Object $Policy -Name 'schema'
    if ($null -ne $schema -and ([string]$schema) -ne '1') {
        return (New-ProjectPolicyModelError "unsupported policy schema '$schema' (expected 1)")
    }
    $rawRules = Get-ProjectPolicyMember -Object $Policy -Name 'rules'
    if (-not (Test-ProjectPolicyMember -Object $Policy -Name 'rules')) {
        return (New-ProjectPolicyModelError "policy has no 'rules' array")
    }

    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $rules = @()
    $index = 0
    foreach ($rawRule in @($rawRules)) {
        $label = "rules[$index]"
        $index++
        if ($null -eq $rawRule) { return (New-ProjectPolicyModelError "$label is null") }
        $id = [string](Get-ProjectPolicyMember -Object $rawRule -Name 'id')
        if ([string]::IsNullOrWhiteSpace($id)) { return (New-ProjectPolicyModelError "$label has no non-empty 'id'") }
        if (-not $seenIds.Add($id)) { return (New-ProjectPolicyModelError "$label duplicates rule id '$id'") }

        $executables = @()
        foreach ($pattern in @(Get-ProjectPolicyMember -Object $rawRule -Name 'executables')) {
            if ($null -eq $pattern) { continue }
            if ([string]::IsNullOrWhiteSpace([string]$pattern)) {
                return (New-ProjectPolicyModelError "$label ('$id') has an empty 'executables' entry")
            }
            try {
                $null = [System.Management.Automation.WildcardPattern]::new([string]$pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
            }
            catch {
                return (New-ProjectPolicyModelError "$label ('$id') has an invalid executable pattern '$pattern': $($_.Exception.Message)")
            }
            $executables += [string]$pattern
        }
        if ($executables.Count -eq 0) { return (New-ProjectPolicyModelError "$label ('$id') has no 'executables' patterns") }

        $requireArgs = @()
        foreach ($arg in @(Get-ProjectPolicyMember -Object $rawRule -Name 'requireArgs')) {
            if ($null -eq $arg) { continue }
            if ([string]::IsNullOrWhiteSpace([string]$arg)) {
                return (New-ProjectPolicyModelError "$label ('$id') has an empty 'requireArgs' entry")
            }
            $requireArgs += [string]$arg
        }
        $forbidArgs = @()
        foreach ($arg in @(Get-ProjectPolicyMember -Object $rawRule -Name 'forbidArgs')) {
            if ($null -eq $arg) { continue }
            if ([string]::IsNullOrWhiteSpace([string]$arg)) {
                return (New-ProjectPolicyModelError "$label ('$id') has an empty 'forbidArgs' entry")
            }
            $forbidArgs += [string]$arg
        }
        if ($requireArgs.Count -eq 0 -and $forbidArgs.Count -eq 0) {
            return (New-ProjectPolicyModelError "$label ('$id') must declare requireArgs and/or forbidArgs")
        }

        $rules += [pscustomobject][ordered]@{
            Id          = $id
            Executables = @(Sort-ProjectPolicyOrdinal -Items $executables)
            RequireArgs = @(Sort-ProjectPolicyOrdinal -Items $requireArgs)
            ForbidArgs  = @(Sort-ProjectPolicyOrdinal -Items $forbidArgs)
            Reason      = [string](Get-ProjectPolicyMember -Object $rawRule -Name 'reason')
        }
    }

    # Deterministic rule order: ordinal id sort (ids are unique case-insensitively).
    for ($i = 1; $i -lt $rules.Count; $i++) {
        $j = $i
        while ($j -gt 0 -and ([string]::CompareOrdinal([string]$rules[$j - 1].Id, [string]$rules[$j].Id) -gt 0)) {
            $tmp = $rules[$j - 1]
            $rules[$j - 1] = $rules[$j]
            $rules[$j] = $tmp
            $j--
        }
    }
    return [pscustomobject][ordered]@{ Ok = $true; Error = $null; Rules = @($rules) }
}

function Get-ProjectPolicyDecision {
    <#
    .SYNOPSIS
        Pure, injectable decision for one process launch.
    .DESCRIPTION
        Reads the project policy only when -Policy is not supplied. Every
        matching rule is evaluated; the launch is refused when any matching
        rule has a missing required argument or a present forbidden argument.
    #>
    [CmdletBinding()]
    param(
        [string]$ProjectPath = '',
        [string]$Executable = '',
        [string[]]$Arguments = @(),
        $Policy = $null
    )
    $decision = [ordered]@{
        schema                = 1
        decision              = 'allow'
        executable            = $Executable
        arguments             = @()
        projectPath           = ''
        policyPath            = ''
        policyLoaded          = $false
        matchedRules          = @()
        requiredArgs          = @()
        missingArgs           = @()
        forbiddenArgs         = @()
        presentForbiddenArgs  = @()
        reasons               = @()
        error                 = $null
    }

    $argList = @()
    foreach ($arg in @($Arguments)) {
        if ($null -ne $arg) { $argList += [string]$arg }
    }
    $decision['arguments'] = @($argList)
    if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
        $decision['projectPath'] = Resolve-ProjectPolicyFullPath -Path $ProjectPath
    }

    if ($null -eq $Policy) {
        $policyPath = Get-ProjectPolicyPath -ProjectPath $ProjectPath
        if ($null -eq $policyPath) { return [pscustomobject]$decision }
        $decision['policyPath'] = $policyPath
        try {
            $rawText = [System.IO.File]::ReadAllText($policyPath)
            $Policy = $rawText | ConvertFrom-Json
        }
        catch {
            $decision['decision'] = 'refuse'
            $decision['error'] = "invalid policy JSON at '$policyPath': $($_.Exception.Message)"
            return [pscustomobject]$decision
        }
    }
    elseif ($Policy -is [string]) {
        try { $Policy = $Policy | ConvertFrom-Json }
        catch {
            $decision['decision'] = 'refuse'
            $decision['error'] = "invalid policy JSON: $($_.Exception.Message)"
            return [pscustomobject]$decision
        }
    }
    $decision['policyLoaded'] = $true

    $model = ConvertTo-ProjectPolicyModel -Policy $Policy
    if (-not $model.Ok) {
        $decision['decision'] = 'refuse'
        $decision['error'] = [string]$model.Error
        return [pscustomobject]$decision
    }
    if ([string]::IsNullOrWhiteSpace($Executable)) {
        $decision['decision'] = 'refuse'
        $decision['error'] = 'no executable supplied'
        return [pscustomobject]$decision
    }

    $matched = @()
    foreach ($rule in @($model.Rules)) {
        foreach ($pattern in @($rule.Executables)) {
            if (Test-ProjectPolicyExecutableMatch -Executable $Executable -Pattern $pattern) {
                $matched += $rule
                break
            }
        }
    }

    $matchedIds = @()
    $required = @()
    $missing = @()
    $forbidden = @()
    $present = @()
    $reasons = @()
    foreach ($rule in $matched) {
        $matchedIds += [string]$rule.Id
        foreach ($arg in @($rule.RequireArgs)) {
            $required += [string]$arg
            if (-not (Test-ProjectPolicyArgPresent -Arguments $argList -Token ([string]$arg))) { $missing += [string]$arg }
        }
        foreach ($arg in @($rule.ForbidArgs)) {
            $forbidden += [string]$arg
            if (Test-ProjectPolicyArgPresent -Arguments $argList -Token ([string]$arg)) { $present += [string]$arg }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$rule.Reason)) { $reasons += [string]$rule.Reason }
    }

    $decision['matchedRules'] = @(Get-ProjectPolicyDistinctOrdinal -Items $matchedIds)
    $decision['requiredArgs'] = @(Sort-ProjectPolicyOrdinal -Items (Get-ProjectPolicyDistinctOrdinal -Items $required))
    $decision['missingArgs'] = @(Sort-ProjectPolicyOrdinal -Items (Get-ProjectPolicyDistinctOrdinal -Items $missing))
    $decision['forbiddenArgs'] = @(Sort-ProjectPolicyOrdinal -Items (Get-ProjectPolicyDistinctOrdinal -Items $forbidden))
    $decision['presentForbiddenArgs'] = @(Sort-ProjectPolicyOrdinal -Items (Get-ProjectPolicyDistinctOrdinal -Items $present))
    $decision['reasons'] = @(Sort-ProjectPolicyOrdinal -Items (Get-ProjectPolicyDistinctOrdinal -Items $reasons))

    if ((@($decision['missingArgs']).Count -gt 0) -or (@($decision['presentForbiddenArgs']).Count -gt 0)) {
        $decision['decision'] = 'refuse'
    }
    return [pscustomobject]$decision
}

# ---------------------------------------------------------------------------
# CLI (skipped when dot-sourced for the functions)
# ---------------------------------------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    if ([string]::IsNullOrWhiteSpace($Executable)) {
        Write-Host '[project-policy] ERROR: -Executable is required' -ForegroundColor Red
        exit 2
    }
    $launchArgs = @()
    foreach ($arg in @($Arguments)) { if ($null -ne $arg) { $launchArgs += [string]$arg } }
    $decision = Get-ProjectPolicyDecision -ProjectPath $Project -Executable $Executable -Arguments $launchArgs
    if ($Json) {
        Write-Output ($decision | ConvertTo-Json -Depth 8)
    }
    else {
        Write-Host '[project-policy] opt-in project-scoped process-launch policy'
        if ($decision.projectPath) { Write-Host ("[project-policy] project: {0}" -f $decision.projectPath) }
        if ($decision.policyPath) { Write-Host ("[project-policy] policy:  {0}" -f $decision.policyPath) }
        else { Write-Host '[project-policy] policy:  (none - no restriction)' }
        $launch = (@($decision.executable) + @($decision.arguments)) -join ' '
        if ($decision.decision -eq 'allow') {
            Write-Host ("[project-policy] ALLOW: {0}" -f $launch)
        }
        else {
            Write-Host ("[project-policy] REFUSE: {0}" -f $launch) -ForegroundColor Red
            foreach ($id in @($decision.matchedRules)) { Write-Host ("[project-policy]   rule: {0}" -f $id) }
            foreach ($arg in @($decision.missingArgs)) { Write-Host ("[project-policy]   missing required arg: {0}" -f $arg) }
            foreach ($arg in @($decision.presentForbiddenArgs)) { Write-Host ("[project-policy]   forbidden arg present: {0}" -f $arg) }
        }
        if ($decision.error) { Write-Host ("[project-policy] ERROR: {0}" -f $decision.error) -ForegroundColor Red }
    }
    if ($decision.error) { exit 2 }
    if ($decision.decision -eq 'refuse') { exit 1 }
    exit 0
}
