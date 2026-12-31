#Requires -Version 5.1
<#
.SYNOPSIS
    Host test adapter loader for host-specific test fixtures (T360 / #441, T340 FU-19).

.DESCRIPTION
    Separation principle (T340/#417): host identity (provider, model, endpoint,
    key path, user path) enters only via a host profile, live user config or an
    explicitly installed adapter. Test fixtures follow the same rule: suites that
    must assert or exercise host-specific behaviour load the values from this
    host test adapter instead of embedding literals in test source.

    Adapter discovery order:
      1. -AdapterPath <path> (explicit)
      2. OPENCODE_TEST_HOST_ADAPTER environment variable
      3. tests/fixtures/host-adapter.json beside this loader (opt-in repo fixture)

    Fails closed (throws) when the adapter is missing, unreadable or malformed,
    or when a required section is absent. Suites that only need synthetic values
    do not call this loader at all - they use neutral demo/*/test-* values.

    Dot-source and call:
        . (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
        $hostAdapter = Get-HostTestAdapter
        $hostAdapter.providers.resident   # e.g. host resident provider key
        $hostAdapter.models.resident      # e.g. <provider>/<model>
        $hostAdapter.rolePool.freeRotation
#>
$script:HostTestAdapterLoaderDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:HostTestAdapterLoaderDir)) {
    $script:HostTestAdapterLoaderDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}

function Get-HostTestAdapter {
    [CmdletBinding()]
    param(
        [string]$AdapterPath = '',
        [string]$RepoRoot = ''
    )

    $here = $script:HostTestAdapterLoaderDir
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $here '..\..'))
    }

    $path = ''
    if (-not [string]::IsNullOrWhiteSpace($AdapterPath)) { $path = $AdapterPath }
    elseif (-not [string]::IsNullOrWhiteSpace($env:OPENCODE_TEST_HOST_ADAPTER)) { $path = [string]$env:OPENCODE_TEST_HOST_ADAPTER }
    else { $path = Join-Path $here 'host-adapter.json' }

    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $msg = ("host test adapter not found: {0}. Provide -AdapterPath / OPENCODE_TEST_HOST_ADAPTER " +
            "or install tests/fixtures/host-adapter.json (host identity belongs in an adapter, not in test source).") -f $path
        throw $msg
    }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $raw = [System.IO.File]::ReadAllText($path, $utf8)
    if (-not $raw -or -not $raw.Trim()) { throw "host test adapter is empty: $path" }
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw ("host test adapter is not valid JSON: {0}: {1}" -f $path, $_.Exception.Message) }

    if ($null -eq $doc -or $doc.schema -ne 1) {
        throw ("host test adapter schema must be 1 (got '{0}'): {1}" -f ([string]$doc.schema), $path)
    }
    foreach ($section in @('providers', 'models')) {
        if ($null -eq $doc.PSObject.Properties[$section] -or $null -eq $doc.$section) {
            throw ("host test adapter missing required section '{0}': {1}" -f $section, $path)
        }
    }
    foreach ($field in @('remote', 'resident', 'localGpu')) {
        $v = $doc.providers.PSObject.Properties[$field]
        if ($null -eq $v -or [string]::IsNullOrWhiteSpace([string]$v.Value)) {
            throw ("host test adapter missing providers.{0}: {1}" -f $field, $path)
        }
    }
    foreach ($field in @('resident', 'localGpu', 'localGpuAlt', 'remoteDefault', 'remoteFree', 'managedRemote')) {
        $v = $doc.models.PSObject.Properties[$field]
        if ($null -eq $v -or [string]::IsNullOrWhiteSpace([string]$v.Value)) {
            throw ("host test adapter missing models.{0}: {1}" -f $field, $path)
        }
    }

    if ($null -eq $doc.PSObject.Properties['path']) {
        $doc | Add-Member -NotePropertyName path -NotePropertyValue $path
    }
    else {
        $doc.path = $path
    }
    return $doc
}
