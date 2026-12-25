<#
.SYNOPSIS
    Reusable secret-redaction helpers (T063 / issue #106).

.DESCRIPTION
    Provides Redact-SecretText, Redact-SecretObject, Redact-ProcessCommandLine and
    Redact-EnvironmentDump. Compatible with Windows PowerShell 5.1 and PowerShell 7.

    Dot-source to use the functions:
        . .\tools\secret-redaction.ps1
    Or invoke directly for a short usage note.

    Secrets are never returned. Known runtime secret values may be passed via
    -KnownSecret / -KnownSecrets (never persisted by this helper).
#>
[CmdletBinding()]
param()

Set-StrictMode -Off

function Test-SecretName {
    param([AllowNull()][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $n = $Name.ToLowerInvariant()
    foreach ($pat in @('*key*','*token*','*secret*','*password*','*passwd*','*pwd*','*cookie*','*credential*','*auth*','*connectionstring*','*privatekey*')) {
        if ($n -like $pat) { return $true }
    }
    return $false
}

function Get-KnownSecrets {
    param([string]$KnownSecret, [string[]]$KnownSecrets)
    $list = @()
    if (-not [string]::IsNullOrEmpty($KnownSecret)) { $list += $KnownSecret }
    if ($KnownSecrets) { $list += $KnownSecrets }
    # longest first for safe replacement
    return ($list | Sort-Object { $_.Length } -Descending | Select-Object -Unique)
}

function Redact-SecretText {
    [CmdletBinding()]
    param(
        [AllowNull()][string]$Text,
        [string]$KnownSecret,
        [string[]]$KnownSecrets
    )
    if ([string]::IsNullOrEmpty($Text)) { return $Text }

    $result = $Text
    foreach ($s in (Get-KnownSecrets -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)) {
        if (-not [string]::IsNullOrEmpty($s) -and $s.Length -ge 1) {
            $result = $result.Replace($s, '***REDACTED***')
        }
    }

    # PEM private-key blocks
    $result = [regex]::Replace($result, '-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----', '-----BEGIN PRIVATE KEY-----' + "`n" + '***REDACTED***' + "`n" + '-----END PRIVATE KEY-----', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

    # Authorization: Bearer <token>
    $result = [regex]::Replace($result, '(?i)Authorization\s*:\s*Bearer\s+\S+', 'Authorization: Bearer ***REDACTED***')

    # Bearer <token>
    $result = [regex]::Replace($result, '(?i)\bBearer\s+[A-Za-z0-9\-_\.~+/]+=*', 'Bearer ***REDACTED***')

    # URL userinfo scheme://user:pass@host
    $result = [regex]::Replace($result, '(?i)([a-z][a-z0-9+.\-]*://)[^/\s@]+:[^/\s@]+@', '$1***REDACTED***@')

    # GitHub tokens
    $result = [regex]::Replace($result, 'gh[pousr]_[A-Za-z0-9]{20,}', '***REDACTED***')
    $result = [regex]::Replace($result, 'github_pat_[A-Za-z0-9_]{20,}', '***REDACTED***')

    # sk- style tokens
    $result = [regex]::Replace($result, 'sk-[A-Za-z0-9\-_]{16,}', '***REDACTED***')

    # JWTs (three base64url segments)
    $result = [regex]::Replace($result, '\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b', '***REDACTED***')

    # Connection strings Password=/Pwd=
    $result = [regex]::Replace($result, '(?i)\b(Password|Pwd)\s*=\s*[^;''"\s]+', '$1=***REDACTED***')

    # JSON-style "field": "value" for secret-ish field names
    $result = [regex]::Replace($result, '(?i)"(api[-_]?key|apikey|password|passwd|pwd|token|secret|cookie|set-cookie|credential[s]?|auth(?:entication|orization)?|connection[-_]?string|private[-_]?key)"\s*:\s*"[^"]*"', '"$1": "***REDACTED***"')

    # key=value / key: value forms (set-cookie: included)
    $result = [regex]::Replace($result, '(?i)\b(set-cookie|cookie|api[-_]?key|apikey|password|passwd|pwd|token|secret)\s*[:=]\s*([^\s,;&"''<>]+)', '$1=***REDACTED***')

    # CLI args: --api-key <val>, -ApiKey <val>, --password=<val>, --token=<val>, etc.
    $result = [regex]::Replace($result, '(?i)(?<![A-Za-z0-9-])(--api[-_]?key|-apikey|--password|--passwd|--pwd|--token|--secret|--cookie)\s*[= ]\s*\S+', '$1 ***REDACTED***')

    return $result
}

function Redact-SecretObject {
    [CmdletBinding()]
    param(
        [AllowNull()]$InputObject,
        [string]$KnownSecret,
        [string[]]$KnownSecrets
    )
    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [string]) {
        return (Redact-SecretText -Text $InputObject -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
    }
    if ($InputObject -is [bool] -or $InputObject -is [ValueType]) {
        return $InputObject
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($key in $InputObject.Keys) {
            if (Test-SecretName -Name ([string]$key)) {
                $out[$key] = '***REDACTED***'
            } else {
                $out[$key] = Redact-SecretObject -InputObject $InputObject[$key] -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets
            }
        }
        return $out
    }
    if ($InputObject -is [System.Collections.IEnumerable]) {
        $arr = @()
        foreach ($item in $InputObject) {
            $arr += ,(Redact-SecretObject -InputObject $item -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
        }
        return $arr
    }
    if ($InputObject.PSObject -and $InputObject.PSObject.Properties.Count -gt 0 -and $InputObject -isnot [string]) {
        # PSCustomObject / complex object
        $out = [ordered]@{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            if (Test-SecretName -Name $prop.Name) {
                $out[$prop.Name] = '***REDACTED***'
            } else {
                $out[$prop.Name] = Redact-SecretObject -InputObject $prop.Value -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets
            }
        }
        return [pscustomobject]$out
    }
    return $InputObject
}

function Redact-ProcessCommandLine {
    [CmdletBinding()]
    param(
        [AllowNull()][string]$CommandLine,
        [string]$KnownSecret,
        [string[]]$KnownSecrets
    )
    if ([string]::IsNullOrEmpty($CommandLine)) { return $CommandLine }
    return (Redact-SecretText -Text $CommandLine -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
}

function Redact-EnvironmentDump {
    [CmdletBinding()]
    param(
        [AllowNull()]$InputObject,
        [string]$KnownSecret,
        [string[]]$KnownSecrets
    )
    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [string]) {
        $lines = $InputObject -split "`r?`n"
        $out = @()
        foreach ($line in $lines) {
            if ($line -match '^\s*([^=]+)=(.*)$') {
                $name = $Matches[1].Trim()
                if (Test-SecretName -Name $name) {
                    $out += ($name + '=***REDACTED***')
                } else {
                    $out += (Redact-SecretText -Text $line -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
                }
            } else {
                $out += (Redact-SecretText -Text $line -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
            }
        }
        return ($out -join [Environment]::NewLine)
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($key in $InputObject.Keys) {
            if (Test-SecretName -Name ([string]$key)) {
                $out[$key] = '***REDACTED***'
            } else {
                $out[$key] = Redact-SecretObject -InputObject $InputObject[$key] -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets
            }
        }
        return $out
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        $arr = @()
        foreach ($item in $InputObject) {
            $arr += ,(Redact-EnvironmentDump -InputObject $item -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
        }
        return $arr
    }
    return (Redact-SecretObject -InputObject $InputObject -KnownSecret $KnownSecret -KnownSecrets $KnownSecrets)
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Host "secret-redaction.ps1 loaded. Functions: Redact-SecretText, Redact-SecretObject, Redact-ProcessCommandLine, Redact-EnvironmentDump"
}