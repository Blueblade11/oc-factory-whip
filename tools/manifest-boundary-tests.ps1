# manifest-boundary-tests.ps1 - acyclic requires-graph + canonical single-ownership
# boundary test for the Factory module manifests (T387 / #477).
#
# Covers:
# - real modules/ requires graph is acyclic (independent DFS, not just the
#   installer order), with every dependency declared and satisfiable
# - every managed file/dest is owned by exactly one manifest entry, every
#   canonical module source is claimed once, and every declared sha256 matches
#   the LF-normalized Get-FactoryFileSha256 digest of that source
# - hermetic TEMP fixtures: 2-node and 3-node cycles, self-requires, unknown
#   requires, duplicate dest, duplicate src ownership, stale and raw-CRLF digests
#   all fail; a valid acyclic graph with a CRLF source hashed LF-normalized passes
#
# Hermetic: failure/success fixtures are built in TEMP; only the final real-repo
# assertions read modules/.
#
# Run with either edition:
#   pwsh tools/manifest-boundary-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/manifest-boundary-tests.ps1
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

$work = Join-Path $env:TEMP ('manifest-boundary-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Get-RequiresGraphReport {
    # Independent requires-graph analysis (DFS three-colour cycle detection).
    # Returns Errors (malformed/self/unknown requires) and Cycles (path strings).
    param([object[]]$Modules)
    $errors = @()
    $cycles = @()
    $byName = @{}
    foreach ($m in $Modules) { $byName[$m.Name] = $m }
    $adj = @{}
    foreach ($m in $Modules) {
        $deps = @()
        foreach ($req in @($m.Requires)) {
            $reqStr = [string]$req
            $at = $reqStr.IndexOf('@')
            if ($at -lt 1) { $errors += "module '$($m.Name)': requires '$reqStr' is not name@range"; continue }
            $dep = $reqStr.Substring(0, $at)
            if ($dep -eq $m.Name) {
                $errors += "module '$($m.Name)' requires itself"
                $deps += $dep
                continue
            }
            if (-not $byName.ContainsKey($dep)) { $errors += "module '$($m.Name)': requires unknown module '$dep'"; continue }
            $deps += $dep
        }
        $adj[$m.Name] = @($deps | Sort-Object -Unique)
    }

    $state = @{}
    foreach ($name in @($byName.Keys | Sort-Object)) {
        if ($state.ContainsKey($name) -and $state[$name] -ne 0) { continue }
        $state[$name] = 1
        $path = New-Object System.Collections.ArrayList
        $frames = New-Object System.Collections.ArrayList
        [void]$path.Add($name)
        [void]$frames.Add(@{ Node = $name; Deps = @($adj[$name]); Index = 0 })
        while ($frames.Count -gt 0) {
            $frame = $frames[$frames.Count - 1]
            $frameDeps = @($frame.Deps)
            if ($frame.Index -ge $frameDeps.Count) {
                $state[$frame.Node] = 2
                [void]$frames.RemoveAt($frames.Count - 1)
                [void]$path.RemoveAt($path.Count - 1)
                continue
            }
            $dep = [string]$frameDeps[$frame.Index]
            $frame.Index = $frame.Index + 1
            $s = 0
            if ($state.ContainsKey($dep)) { $s = [int]$state[$dep] }
            if ($s -eq 1) {
                $idx = $path.IndexOf($dep)
                $cycleParts = @()
                if ($idx -ge 0) {
                    for ($k = $idx; $k -lt $path.Count; $k++) { $cycleParts += [string]$path[$k] }
                }
                else { $cycleParts += $dep }
                $cycleParts += $dep
                $cycles += ($cycleParts -join ' -> ')
            }
            elseif ($s -eq 0) {
                $state[$dep] = 1
                [void]$path.Add($dep)
                [void]$frames.Add(@{ Node = $dep; Deps = @($adj[$dep]); Index = 0 })
            }
        }
    }
    return [pscustomobject]@{ Errors = @($errors); Cycles = @($cycles) }
}

function New-FixtureModuleTree {
    # Build a temp modules root. $Modules: name -> @{ Kind; Version; Requires;
    # Files = @( @{ Src; Dest; Content; Crlf?; Sha? } ) } (Sha overrides the hash).
    param([string]$RootName, [hashtable]$Modules)
    $root = Join-Path $work $RootName
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    foreach ($mn in @($Modules.Keys | Sort-Object)) {
        $spec = $Modules[$mn]
        $mroot = Join-Path $root $mn
        New-Item -ItemType Directory -Force -Path $mroot | Out-Null
        $entries = @()
        foreach ($f in @($spec.Files)) {
            $srcPath = Join-Path $mroot $f.Src
            $parent = Split-Path -Parent $srcPath
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            $content = [string]$f.Content
            if ($f.ContainsKey('Crlf') -and $f.Crlf) { $content = $content.Replace("`r`n", "`n").Replace("`n", "`r`n") }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($srcPath, $content, $utf8NoBom)
            $hash = Get-FactoryFileSha256 -Path $srcPath
            if ($f.ContainsKey('Sha')) { $hash = [string]$f.Sha }
            $entries += [ordered]@{ src = $f.Src; dest = $f.Dest; sha256 = $hash }
        }
        $version = '1.0.0'
        if ($spec.ContainsKey('Version')) { $version = [string]$spec.Version }
        $requires = @()
        if ($spec.ContainsKey('Requires')) { $requires = @($spec.Requires) }
        $kind = 'tools'
        if ($spec.ContainsKey('Kind')) { $kind = [string]$spec.Kind }
        $manifest = [ordered]@{
            name     = $mn
            version  = $version
            schema   = 1
            kind     = $kind
            install  = [ordered]@{ target = 'either' }
            requires = @($requires)
            files    = @($entries)
        }
        $json = ($manifest | ConvertTo-Json -Depth 6) + "`n"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $mroot 'manifest.json'), $json, $utf8NoBom)
    }
    return $root
}

function Get-VerifyErrors {
    param([string]$ModulesRoot)
    $r = Invoke-FactoryModuleVerify -ModulesRoot $ModulesRoot
    return (@($r.Errors) -join "`n")
}

try {
    # ========================================================================
    Write-Host 'A. real repo requires graph is acyclic (independent DFS)'
    $realRoot = Join-Path $repoRoot 'modules'
    $realModules = @(Get-FactoryModules -ModulesRoot $realRoot)
    Assert 'A1 real repo loads the 9 canonical modules' ($realModules.Count -eq @($script:FactoryExpectedModules).Count) "got $($realModules.Count)"
    $realGraph = Get-RequiresGraphReport -Modules $realModules
    Assert 'A2 every requires declaration is well-formed and targets a known module' (@($realGraph.Errors).Count -eq 0) ((@($realGraph.Errors) -join '; '))
    Assert 'A3 requires graph has no cycle' (@($realGraph.Cycles).Count -eq 0) ((@($realGraph.Cycles) -join '; '))
    $realOrder = Resolve-FactoryModuleOrder -Modules $realModules
    Assert 'A4 dependency-respecting order has no errors' (@($realOrder.Errors).Count -eq 0) ((@($realOrder.Errors) -join '; '))
    Assert 'A5 dependency order covers every module' (@($realOrder.Order).Count -eq $realModules.Count) "order=$(@($realOrder.Order).Count) modules=$($realModules.Count)"

    # ========================================================================
    Write-Host 'B. real repo canonical single-ownership + LF-normalized SHA-256'
    $destSeen = @{}
    $srcSeen = @{}
    $dupDest = @()
    $dupSrc = @()
    $digestMismatch = @()
    $nonCanonicalSha = @()
    $entryCount = 0
    $toolEntryCount = 0
    $modulesWithoutFiles = @()
    foreach ($m in $realModules) {
        if (@($m.Files).Count -eq 0) { $modulesWithoutFiles += $m.Name }
        foreach ($f in @($m.Files)) {
            $entryCount++
            $srcRel = ''
            $destRel = ''
            $sha = ''
            if ($f.PSObject.Properties['src']) { $srcRel = [string]$f.src }
            if ($f.PSObject.Properties['dest']) { $destRel = [string]$f.dest }
            if ($f.PSObject.Properties['sha256']) { $sha = [string]$f.sha256 }
            $destKey = $destRel.ToLowerInvariant()
            if ($destSeen.ContainsKey($destKey)) { $dupDest += "$destRel ($($destSeen[$destKey]), $($m.Name))" }
            else { $destSeen[$destKey] = $m.Name }
            $fullSrc = [System.IO.Path]::GetFullPath((Join-Path $m.Root $srcRel))
            $srcKey = $fullSrc.ToLowerInvariant()
            if ($srcSeen.ContainsKey($srcKey)) { $dupSrc += "$($m.Name):$srcRel" }
            else { $srcSeen[$srcKey] = $m.Name }
            if ($srcRel -like 'tools/*' -or $destRel -like 'tools/*') { $toolEntryCount++ }
            if ($sha -cnotmatch '^[0-9A-F]{64}$') { $nonCanonicalSha += "$($m.Name):$srcRel=$sha" }
            if (-not (Test-Path -LiteralPath $fullSrc -PathType Leaf)) { $digestMismatch += "$($m.Name):$srcRel missing" }
            else {
                $actual = Get-FactoryFileSha256 -Path $fullSrc
                if ($sha -cne $actual) { $digestMismatch += "$($m.Name):$srcRel manifest=$sha actual=$actual" }
            }
        }
    }
    Assert 'B1 real repo has managed manifest entries to check' ($entryCount -ge 100) "entries=$entryCount"
    Assert 'B2 every module declares at least one managed file' (@($modulesWithoutFiles).Count -eq 0) ((@($modulesWithoutFiles) -join ', '))
    Assert 'B3 every managed dest has exactly one owner' (@($dupDest).Count -eq 0) ((@($dupDest | Select-Object -First 5) -join '; '))
    Assert 'B4 every canonical module source is claimed exactly once' (@($dupSrc).Count -eq 0) ((@($dupSrc | Select-Object -First 5) -join '; '))
    Assert 'B5 every manifest sha256 matches LF-normalized SHA-256 of its source' (@($digestMismatch).Count -eq 0) ((@($digestMismatch | Select-Object -First 5) -join '; '))
    Assert 'B6 every manifest sha256 is canonical uppercase 64-hex' (@($nonCanonicalSha).Count -eq 0) ((@($nonCanonicalSha | Select-Object -First 5) -join '; '))
    Assert 'B7 managed tool entries exist and are covered' ($toolEntryCount -gt 0) "tool entries=$toolEntryCount"
    $realVerify = Invoke-FactoryModuleVerify -ModulesRoot $realRoot -ExpectedModules $script:FactoryExpectedModules
    Assert 'B8 real repo factory-modules verify PASS' ($realVerify.Ok) ((@($realVerify.Errors) -join '; '))
    Assert 'B9 real repo verify reports no duplicate src ownership' ((@($realVerify.Errors) -join "`n") -notmatch 'duplicate src')

    # ========================================================================
    Write-Host 'C. hermetic valid fixture: acyclic graph + LF-normalized CRLF digest passes'
    $cRoot = New-FixtureModuleTree 'valid-acyclic' @{
        'factory-core'  = @{ Kind = 'core'; Files = @(@{ Src = 'engine/harness.ps1'; Dest = 'orchestration/harness/harness.ps1'; Content = "core`n" }) }
        'factory-tools' = @{ Kind = 'tools'; Requires = @('factory-core@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "line1`nline2`n"; Crlf = $true }) }
    }
    $cVerify = Invoke-FactoryModuleVerify -ModulesRoot $cRoot
    Assert 'C1 valid acyclic fixture verify PASS' ($cVerify.Ok) ((@($cVerify.Errors) -join '; '))
    $cGraph = Get-RequiresGraphReport -Modules @(Get-FactoryModules -ModulesRoot $cRoot)
    Assert 'C2 valid fixture independent graph: no errors' (@($cGraph.Errors).Count -eq 0) ((@($cGraph.Errors) -join '; '))
    Assert 'C3 valid fixture independent graph: no cycles' (@($cGraph.Cycles).Count -eq 0)
    $cSrc = Join-Path $cRoot 'factory-tools\tools\a.ps1'
    $cRaw = Get-FactoryRawFileSha256 -Path $cSrc
    $cCanon = Get-FactoryFileSha256 -Path $cSrc
    $cManifest = (Get-Content -LiteralPath (Join-Path $cRoot 'factory-tools\manifest.json') -Raw) | ConvertFrom-Json
    $cSha = [string]@($cManifest.files)[0].sha256
    Assert 'C4 fixture CRLF raw digest differs from LF-normalized digest' ($cRaw -ne $cCanon)
    Assert 'C5 manifest digest equals LF-normalized digest (not raw CRLF)' (($cSha -eq $cCanon) -and ($cSha -ne $cRaw)) "manifest=$cSha raw=$cRaw canon=$cCanon"

    # ========================================================================
    Write-Host 'D. hermetic requires-graph failures'
    $d2Root = New-FixtureModuleTree 'cycle-2' @{
        'factory-tools'    = @{ Kind = 'tools'; Requires = @('factory-commands@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n" }) }
        'factory-commands' = @{ Kind = 'commands'; Requires = @('factory-tools@>=1.0'); Files = @(@{ Src = 'commands/c.md'; Dest = 'commands/c.md'; Content = "c`n" }) }
    }
    $d2Err = Get-VerifyErrors $d2Root
    Assert 'D1 2-node cycle fails verify' ($d2Err -match 'dependency cycle') $d2Err
    $d2Graph = Get-RequiresGraphReport -Modules @(Get-FactoryModules -ModulesRoot $d2Root)
    Assert 'D2 2-node cycle detected by independent DFS' (@($d2Graph.Cycles).Count -ge 1) ((@($d2Graph.Cycles) -join '; '))

    $d3Root = New-FixtureModuleTree 'cycle-3' @{
        'factory-core'     = @{ Kind = 'core'; Requires = @('factory-tools@>=1.0'); Files = @(@{ Src = 'engine/harness.ps1'; Dest = 'orchestration/harness/harness.ps1'; Content = "core`n" }) }
        'factory-tools'    = @{ Kind = 'tools'; Requires = @('factory-commands@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n" }) }
        'factory-commands' = @{ Kind = 'commands'; Requires = @('factory-core@>=1.0'); Files = @(@{ Src = 'commands/c.md'; Dest = 'commands/c.md'; Content = "c`n" }) }
    }
    $d3Err = Get-VerifyErrors $d3Root
    Assert 'D3 3-node cycle fails verify' ($d3Err -match 'dependency cycle') $d3Err
    $d3Graph = Get-RequiresGraphReport -Modules @(Get-FactoryModules -ModulesRoot $d3Root)
    Assert 'D4 3-node cycle detected by independent DFS' (@($d3Graph.Cycles).Count -ge 1) ((@($d3Graph.Cycles) -join '; '))

    $dSelfRoot = New-FixtureModuleTree 'self-require' @{
        'factory-tools' = @{ Kind = 'tools'; Requires = @('factory-tools@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n" }) }
    }
    $dSelfErr = Get-VerifyErrors $dSelfRoot
    Assert 'D5 self-require fails verify' ($dSelfErr -match 'requires itself') $dSelfErr
    $dSelfGraph = Get-RequiresGraphReport -Modules @(Get-FactoryModules -ModulesRoot $dSelfRoot)
    Assert 'D6 self-require detected as a cycle' (@($dSelfGraph.Cycles).Count -ge 1) ((@($dSelfGraph.Cycles) -join '; '))

    $dUnknownRoot = New-FixtureModuleTree 'unknown-require' @{
        'factory-tools' = @{ Kind = 'tools'; Requires = @('factory-nope@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n" }) }
    }
    $dUnknownErr = Get-VerifyErrors $dUnknownRoot
    Assert 'D7 unknown requires fails verify' ($dUnknownErr -match 'requires unknown module') $dUnknownErr
    $dUnknownGraph = Get-RequiresGraphReport -Modules @(Get-FactoryModules -ModulesRoot $dUnknownRoot)
    Assert 'D8 unknown requires reported by independent graph' (@($dUnknownGraph.Errors).Count -ge 1) ((@($dUnknownGraph.Errors) -join '; '))

    # ========================================================================
    Write-Host 'E. hermetic ownership and digest failures'
    $eDupDestRoot = New-FixtureModuleTree 'dup-dest' @{
        'factory-tools'    = @{ Kind = 'tools'; Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/same.ps1'; Content = "a`n" }) }
        'factory-commands' = @{ Kind = 'commands'; Files = @(@{ Src = 'commands/c.md'; Dest = 'tools/same.ps1'; Content = "c`n" }) }
    }
    $eDupDestErr = Get-VerifyErrors $eDupDestRoot
    Assert 'E1 duplicate dest owner fails verify' ($eDupDestErr -match 'duplicate dest') $eDupDestErr

    $eDupSrcRoot = New-FixtureModuleTree 'dup-src' @{
        'factory-tools' = @{ Kind = 'tools'; Files = @(
            @{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n" },
            @{ Src = 'tools/a.ps1'; Dest = 'tools/b.ps1'; Content = "a`n" }
        ) }
    }
    $eDupSrcErr = Get-VerifyErrors $eDupSrcRoot
    Assert 'E2 duplicate canonical src ownership fails verify' ($eDupSrcErr -match 'duplicate src') $eDupSrcErr

    $eStaleRoot = New-FixtureModuleTree 'stale-digest' @{
        'factory-tools' = @{ Kind = 'tools'; Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "a`n"; Sha = ('0' * 64) }) }
    }
    $eStaleErr = Get-VerifyErrors $eStaleRoot
    Assert 'E3 stale manifest digest fails verify' ($eStaleErr -match 'sha256 mismatch') $eStaleErr

    $eRawRoot = New-FixtureModuleTree 'raw-crlf-digest' @{
        'factory-tools' = @{ Kind = 'tools'; Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = "line1`nline2`n"; Crlf = $true }) }
    }
    $eRawFile = Join-Path $eRawRoot 'factory-tools\tools\a.ps1'
    $eRawHash = Get-FactoryRawFileSha256 -Path $eRawFile
    $eCanonHash = Get-FactoryFileSha256 -Path $eRawFile
    Assert 'E4 raw-CRLF fixture raw digest differs from LF-normalized digest' ($eRawHash -ne $eCanonHash)
    $eRawManifestPath = Join-Path $eRawRoot 'factory-tools\manifest.json'
    $eRawManifest = (Get-Content -LiteralPath $eRawManifestPath -Raw) | ConvertFrom-Json
    $eRawFiles = @($eRawManifest.files)
    $eRawFiles[0].sha256 = $eRawHash
    $eJson = ($eRawManifest | ConvertTo-Json -Depth 6) + "`n"
    [System.IO.File]::WriteAllText($eRawManifestPath, $eJson, (New-Object System.Text.UTF8Encoding($false)))
    $eRawErr = Get-VerifyErrors $eRawRoot
    Assert 'E5 raw CRLF manifest digest fails verify (LF-normalized required)' ($eRawErr -match 'sha256 mismatch') $eRawErr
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
