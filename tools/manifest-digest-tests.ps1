# manifest-digest-tests.ps1 - tests for module manifest digest convention (T512 / #673).
#
# Covers:
# - Get-FactoryFileSha256 returns the LF-normalized digest (canonical)
# - -RefreshManifest recomputes sha256 entries using canonical helper, normalizes
#   entry shape, writes only when changed, and reports counts
# - -CheckConvention passes after refresh and FAILS on raw-CRLF digest or stale digest
# - helper rejects mismatched/missing src/dest shapes gracefully
#
# Hermetic: all fixtures are built in TEMP.
#
# Run with either edition:
#   pwsh tools/manifest-digest-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/manifest-digest-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$modulesTool = Join-Path $repoRoot 'modules\factory-tools\tools\factory-modules.ps1'
if (-not (Test-Path -LiteralPath $modulesTool)) { throw "factory-modules.ps1 not found: $modulesTool" }
. $modulesTool

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('manifest-digest-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Get-RawSha256 {
    param([string]$Path)
    return ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant())
}

function New-CrlfFile {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    # Write with explicit CRLF bytes.
    $normalized = $Content.Replace("`r`n", "`n").Replace("`n", "`r`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8NoBom)
}

function New-ManifestJson {
    param([string]$Path, [object]$Manifest)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $json = ($Manifest | ConvertTo-Json -Depth 10) + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

try {
    # ========================================================================
    Write-Host 'A. Get-FactoryFileSha256 canonical LF-normalized digest'
    $crlfFile = Join-Path $work 'a-crlf.txt'
    New-CrlfFile -Path $crlfFile -Content "line1`nline2`nline3`n"
    $lfFile = Join-Path $work 'a-lf.txt'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($lfFile, "line1`nline2`nline3`n", $utf8NoBom)

    $rawCrlf = Get-RawSha256 -Path $crlfFile
    $rawLf = Get-RawSha256 -Path $lfFile
    $canonCrlf = Get-FactoryFileSha256 -Path $crlfFile
    $canonLf = Get-FactoryFileSha256 -Path $lfFile

    Assert 'A1 CRLF raw hash differs from LF raw hash (fixture is valid)' ($rawCrlf -ne $rawLf) "crlf=$rawCrlf lf=$rawLf"
    Assert 'A2 canonical hash for CRLF file equals LF raw hash' ($canonCrlf -eq $rawLf) "canon=$canonCrlf lf=$rawLf"
    Assert 'A3 canonical hash for LF file equals LF raw hash' ($canonLf -eq $rawLf) "canon=$canonLf lf=$rawLf"
    Assert 'A4 canonical hash is stable across CRLF/LF' ($canonCrlf -eq $canonLf)
    Assert 'A5 canonical hash is uppercase 64-hex' ($canonCrlf -match '^[0-9A-F]{64}$') $canonCrlf

    # ========================================================================
    Write-Host 'B. RefreshManifest fixes raw-CRLF digest and normalizes shape'
    $modRoot = Join-Path $work 'mods-b'
    $modDir = Join-Path $modRoot 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDir 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDir 'tools\a.ps1') -Content "Write-Host 'hello'`n# line2`n"
    New-CrlfFile -Path (Join-Path $modDir 'tools\b.ps1') -Content "Write-Host 'world'`n"

    $rawA = Get-RawSha256 -Path (Join-Path $modDir 'tools\a.ps1')
    $rawB = Get-RawSha256 -Path (Join-Path $modDir 'tools\b.ps1')
    $canonA = Get-FactoryFileSha256 -Path (Join-Path $modDir 'tools\a.ps1')
    $canonB = Get-FactoryFileSha256 -Path (Join-Path $modDir 'tools\b.ps1')
    Assert 'B0 fixture raw hashes differ from canonical (CRLF files)' (($rawA -ne $canonA) -and ($rawB -ne $canonB)) "rawA=$rawA canonA=$canonA"

    # Manifest with wrong (raw CRLF) digests and one entry with dst alias (shape variant).
    $manifest = [ordered]@{
        name = 'factory-testmod'
        version = '1.0.0'
        schema = 1
        kind = 'tools'
        install = [ordered]@{ target = 'either' }
        requires = @()
        files = @(
            [ordered]@{ src = 'tools/a.ps1'; dest = 'tools/a.ps1'; sha256 = $rawA },
            [ordered]@{ src = 'tools/b.ps1'; dst = 'tools/b.ps1'; sha256 = $rawB }
        )
    }
    New-ManifestJson -Path (Join-Path $modDir 'manifest.json') -Manifest $manifest

    $refresh = Invoke-FactoryModuleRefreshManifest -ModulesRoot $modRoot
    Assert 'B1 refresh OK' ($refresh.Ok) ((@($refresh.Errors) -join '; '))
    Assert 'B2 refresh scanned 1 manifest' ($refresh.ManifestsScanned -eq 1) "got $($refresh.ManifestsScanned)"
    Assert 'B3 refresh changed 1 manifest' ($refresh.ManifestsChanged -eq 1) "got $($refresh.ManifestsChanged)"
    Assert 'B4 refresh updated 2 entries' ($refresh.EntriesUpdated -eq 2) "got $($refresh.EntriesUpdated)"

    $m2 = Get-Content -LiteralPath (Join-Path $modDir 'manifest.json') -Raw | ConvertFrom-Json
    $fA = @($m2.files)[0]
    $fB = @($m2.files)[1]
    Assert 'B5 entry A sha256 is canonical LF-normalized' (([string]$fA.sha256).ToUpperInvariant() -eq $canonA) "got $($fA.sha256) expected $canonA"
    Assert 'B6 entry B sha256 is canonical LF-normalized' (([string]$fB.sha256).ToUpperInvariant() -eq $canonB) "got $($fB.sha256) expected $canonB"
    $propsA = @($fA.PSObject.Properties.Name)
    $propsB = @($fB.PSObject.Properties.Name)
    Assert 'B7 entry A shape normalized to src,dest,sha256' (($propsA -join ',') -eq 'src,dest,sha256') ($propsA -join ',')
    Assert 'B8 entry B shape normalized (dst -> dest)' (($propsB -join ',') -eq 'src,dest,sha256') ($propsB -join ',')
    Assert 'B9 entry B dest value preserved' ([string]$fB.dest -eq 'tools/b.ps1') ([string]$fB.dest)

    # Idempotent: second refresh writes nothing.
    $refresh2 = Invoke-FactoryModuleRefreshManifest -ModulesRoot $modRoot
    Assert 'B10 second refresh OK' ($refresh2.Ok) ((@($refresh2.Errors) -join '; '))
    Assert 'B11 second refresh changed 0 manifests' ($refresh2.ManifestsChanged -eq 0) "got $($refresh2.ManifestsChanged)"
    Assert 'B12 second refresh updated 0 entries' ($refresh2.EntriesUpdated -eq 0) "got $($refresh2.EntriesUpdated)"

    # ========================================================================
    Write-Host 'C. CheckConvention PASS after refresh'
    $convOk = Invoke-FactoryModuleCheckConvention -ModulesRoot $modRoot
    Assert 'C1 convention PASS after refresh' ($convOk.Ok) ((@($convOk.Errors) -join '; '))
    Assert 'C2 convention scanned 1 manifest' ($convOk.ManifestsScanned -eq 1)
    Assert 'C3 convention checked 2 entries' ($convOk.EntriesChecked -eq 2) "got $($convOk.EntriesChecked)"
    Assert 'C4 convention no stale' (@($convOk.Stale).Count -eq 0)
    Assert 'C5 convention no rawCrlf' (@($convOk.RawCrlf).Count -eq 0)

    # ========================================================================
    Write-Host 'D. CheckConvention FAILS on raw-CRLF digest'
    $modRootD = Join-Path $work 'mods-d'
    $modDirD = Join-Path $modRootD 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDirD 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDirD 'tools\a.ps1') -Content "Write-Host 'hello'`n# line2`n"
    $rawD = Get-RawSha256 -Path (Join-Path $modDirD 'tools\a.ps1')
    $canonD = Get-FactoryFileSha256 -Path (Join-Path $modDirD 'tools\a.ps1')
    New-ManifestJson -Path (Join-Path $modDirD 'manifest.json') -Manifest ([ordered]@{
        name='factory-testmod'; version='1.0.0'; schema=1; kind='tools'
        install=[ordered]@{target='either'}; requires=@()
        files=@([ordered]@{ src='tools/a.ps1'; dest='tools/a.ps1'; sha256=$rawD })
    })
    Assert 'D0 fixture raw != canonical' ($rawD -ne $canonD)
    $convRaw = Invoke-FactoryModuleCheckConvention -ModulesRoot $modRootD
    Assert 'D1 convention FAILS on raw-CRLF digest' (-not $convRaw.Ok)
    Assert 'D2 error mentions raw CRLF' ((@($convRaw.Errors) -join "`n") -match 'raw CRLF') ((@($convRaw.Errors) -join '; '))
    Assert 'D3 RawCrlf list populated' (@($convRaw.RawCrlf).Count -ge 1)

    # ========================================================================
    Write-Host 'E. CheckConvention FAILS on stale digest'
    $modRootE = Join-Path $work 'mods-e'
    $modDirE = Join-Path $modRootE 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDirE 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDirE 'tools\a.ps1') -Content "Write-Host 'hello'`n"
    $staleSha = '0' * 64
    New-ManifestJson -Path (Join-Path $modDirE 'manifest.json') -Manifest ([ordered]@{
        name='factory-testmod'; version='1.0.0'; schema=1; kind='tools'
        install=[ordered]@{target='either'}; requires=@()
        files=@([ordered]@{ src='tools/a.ps1'; dest='tools/a.ps1'; sha256=$staleSha })
    })
    $convStale = Invoke-FactoryModuleCheckConvention -ModulesRoot $modRootE
    Assert 'E1 convention FAILS on stale digest' (-not $convStale.Ok)
    Assert 'E2 error mentions stale digest' ((@($convStale.Errors) -join "`n") -match 'stale digest') ((@($convStale.Errors) -join '; '))
    Assert 'E3 Stale list populated' (@($convStale.Stale).Count -ge 1)

    # ========================================================================
    Write-Host 'F. helper rejects mismatched/missing src/dest shapes gracefully'
    $badEntry1 = [pscustomobject]@{ dest = 'tools/a.ps1'; sha256 = ('A' * 64) } # missing src
    $badEntry2 = [pscustomobject]@{ src = 'tools/a.ps1'; sha256 = ('A' * 64) }  # missing dest
    $threw1 = $false; $msg1 = ''
    try { ConvertTo-FactoryNormalizedManifestEntry -Entry $badEntry1 -CanonicalSha256 ('B' * 64) } catch { $threw1 = $true; $msg1 = $_.Exception.Message }
    $threw2 = $false; $msg2 = ''
    try { ConvertTo-FactoryNormalizedManifestEntry -Entry $badEntry2 -CanonicalSha256 ('B' * 64) } catch { $threw2 = $true; $msg2 = $_.Exception.Message }
    Assert 'F1 missing src throws' $threw1 $msg1
    Assert 'F2 missing src message is clear' ($msg1 -match 'missing src') $msg1
    Assert 'F3 missing dest throws' $threw2 $msg2
    Assert 'F4 missing dest message is clear' ($msg2 -match 'missing dest') $msg2

    # CheckConvention also reports shape errors gracefully (no crash).
    $modRootF = Join-Path $work 'mods-f'
    $modDirF = Join-Path $modRootF 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDirF 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDirF 'tools\a.ps1') -Content "Write-Host 'x'`n"
    New-ManifestJson -Path (Join-Path $modDirF 'manifest.json') -Manifest ([ordered]@{
        name='factory-testmod'; version='1.0.0'; schema=1; kind='tools'
        install=[ordered]@{target='either'}; requires=@()
        files=@([ordered]@{ dest='tools/a.ps1'; sha256=('A' * 64) })
    })
    $convShape = Invoke-FactoryModuleCheckConvention -ModulesRoot $modRootF
    Assert 'F5 convention fails gracefully on missing src' (-not $convShape.Ok)
    Assert 'F6 convention shape error mentions missing src' ((@($convShape.Errors) -join "`n") -match 'missing src') ((@($convShape.Errors) -join '; '))

    # ========================================================================
    Write-Host 'G. RefreshManifest rejects missing src gracefully'
    $modRootG = Join-Path $work 'mods-g'
    $modDirG = Join-Path $modRootG 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDirG 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDirG 'tools\a.ps1') -Content "Write-Host 'x'`n"
    New-ManifestJson -Path (Join-Path $modDirG 'manifest.json') -Manifest ([ordered]@{
        name='factory-testmod'; version='1.0.0'; schema=1; kind='tools'
        install=[ordered]@{target='either'}; requires=@()
        files=@([ordered]@{ dest='tools/a.ps1'; sha256=('A' * 64) })
    })
    $refreshBad = Invoke-FactoryModuleRefreshManifest -ModulesRoot $modRootG
    Assert 'G1 refresh fails gracefully on missing src' (-not $refreshBad.Ok)
    Assert 'G2 refresh error mentions missing src' ((@($refreshBad.Errors) -join "`n") -match 'missing src') ((@($refreshBad.Errors) -join '; '))

    # ========================================================================
    Write-Host 'H. Real repo manifests pass convention check'
    $realRoot = Join-Path $repoRoot 'modules'
    $realConv = Invoke-FactoryModuleCheckConvention -ModulesRoot $realRoot
    Assert 'H1 real repo convention check PASS' ($realConv.Ok) ((@($realConv.Errors) -join '; '))
    $expectedManifestCount = @($script:FactoryExpectedModules).Count
    Assert 'H2 real repo scanned all expected manifests' ($realConv.ManifestsScanned -eq $expectedManifestCount) "got $($realConv.ManifestsScanned) expected $expectedManifestCount"
    Assert 'H3 real repo checked entries > 0' ($realConv.EntriesChecked -gt 0) "got $($realConv.EntriesChecked)"
}
finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("FAILURES: {0}" -f ($script:Failures -join ', '))
    exit 1
}
exit 0
