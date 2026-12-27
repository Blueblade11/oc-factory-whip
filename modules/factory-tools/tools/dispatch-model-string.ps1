#Requires -Version 5.1
<#
.SYNOPSIS
    Validate a dispatch model argument is a clean provider/model string.

.DESCRIPTION
    Fail-closed validation for any subagent/session model argument:
      - non-empty, <= 120 chars
      - no whitespace/newlines or forbidden chars (< > " { } = \)
      - one or more non-empty path segments separated by /
      - each segment matches [A-Za-z0-9][A-Za-z0-9._:-]*
      - optional trailing #variant where variant in
        none|low|medium|high|xhigh|max
    Returns a normalized string on success; a reason on failure.

    Dot-sourceable: defines Test-DispatchModelString.
    CLI: dispatch-model-string.ps1 -Model <string> [-Json]
         exit 0 on valid (prints normalized string, or JSON), 1 on invalid.
#>
[CmdletBinding()]
param(
    [AllowNull()][AllowEmptyString()]
    [string]$Model = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:DispatchModelStringAllowedVariants = @('none', 'low', 'medium', 'high', 'xhigh', 'max')
$script:DispatchModelStringSegmentPattern = '^[A-Za-z0-9][A-Za-z0-9._:-]*$'

function Test-DispatchModelString {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()]
        [string]$Model
    )
    $result = [ordered]@{
        valid      = $false
        normalized = ''
        reason     = ''
    }
    if ($null -eq $Model) { $Model = '' }

    if ([string]::IsNullOrWhiteSpace($Model)) {
        $result.reason = 'model string is empty or whitespace'
        return [pscustomobject]$result
    }
    if ($Model.Length -gt 120) {
        $result.reason = "model string too long ($($Model.Length) > 120)"
        return [pscustomobject]$result
    }

    # Forbidden characters (whitespace/newlines explicitly).
    if ($Model -match '\s') {
        $result.reason = 'model string contains whitespace or newline'
        return [pscustomobject]$result
    }
    if ($Model -match '[<>"{}=\\]') {
        $result.reason = 'model string contains forbidden character (< > " { } = \)'
        return [pscustomobject]$result
    }

    # Split optional variant suffix.
    $core = $Model
    $variant = ''
    $hashCount = ([regex]::Matches($Model, '#')).Count
    if ($hashCount -gt 1) {
        $result.reason = 'model string contains more than one #'
        return [pscustomobject]$result
    }
    if ($hashCount -eq 1) {
        $idx = $Model.LastIndexOf('#')
        $core = $Model.Substring(0, $idx)
        $variant = $Model.Substring($idx + 1)
        if ($variant -notin $script:DispatchModelStringAllowedVariants) {
            $result.reason = "unknown variant '#$variant' (allowed: none, low, medium, high, xhigh, max)"
            return [pscustomobject]$result
        }
        if ([string]::IsNullOrWhiteSpace($core)) {
            $result.reason = 'model string missing provider/model before #variant'
            return [pscustomobject]$result
        }
    }

    # Segment validation.
    if ($core.StartsWith('/') -or $core.EndsWith('/')) {
        $result.reason = 'model string has leading or trailing slash'
        return [pscustomobject]$result
    }
    if ($core -match '//') {
        $result.reason = 'model string contains empty path segment (//)'
        return [pscustomobject]$result
    }
    $segments = $core -split '/'
    if ($segments.Count -lt 2) {
        $result.reason = 'model string must be provider/model'
        return [pscustomobject]$result
    }
    foreach ($seg in $segments) {
        if ($seg -notmatch $script:DispatchModelStringSegmentPattern) {
            $result.reason = "invalid segment '$seg' (allowed: [A-Za-z0-9][A-Za-z0-9._:-]*)"
            return [pscustomobject]$result
        }
    }

    $result.valid = $true
    $result.normalized = $Model
    if (-not $result.reason) { $result.reason = 'ok' }
    return [pscustomobject]$result
}

if ($MyInvocation.InvocationName -eq '.') { return }

# CLI
$res = Test-DispatchModelString -Model $Model
if ($Json) {
    $res | ConvertTo-Json -Depth 5
    if ($res.valid) { exit 0 } else { exit 1 }
} else {
    if ($res.valid) {
        Write-Output $res.normalized
        exit 0
    } else {
        Write-Error "dispatch-model-string: $($res.reason)"
        exit 1
    }
}
