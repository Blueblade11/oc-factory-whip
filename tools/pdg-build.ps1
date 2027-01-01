# pdg-build.ps1 - canonical Package Dependency Graph (PDG) builder.
#
# Derives packages/layers/edges from modules/*/manifest.json + explicit overrides,
# canonicalizes (sorted keys, UTF-8 no BOM, stable SHA-256), and writes
# .harness/pdg.json + .harness/pdg.lock.json ONLY when absent (never silently
# rewriting an existing locked graph). Journals one baseline event on project init.
#
# Commands (CLI):
#   pdg-build.ps1 build    [-RepoRoot <path>] [-ConfigPath <path>] [-OutDir <path>]
#                          [-BaselineOut <path>] [-BaselineConfig <path>] [-Json]
#   pdg-build.ps1 baseline [-RepoRoot <path>] [-ConfigPath <path>] [-OutDir <path>]
#                          [-BaselineOut <path>] [-LockOut <path>] [-Json]
#
# build:    generates .harness/pdg.json + .harness/pdg.lock.json if absent.
# baseline: generates a factory baseline graph (+ optional lock) to explicit paths.
#
# Exit codes: 0 = ok/written, 1 = refused (graph exists / validation), 2 = usage/IO error.
#
# Determinism: canonical JSON (sorted keys, sorted arrays, 2-space indent, LF,
# UTF-8 no BOM, single trailing LF) + SHA-256 body hash. No wall clock is read
# except the lockedAt/journal timestamp which is injectable via -Now.
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7.

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'build',
    [string]$RepoRoot = '',
    [string]$ConfigPath = '',
    [string]$OutDir = '',
    [string]$BaselineOut = '',
    [string]$LockOut = '',
    [string]$BaselineConfig = '',
    [string]$Now = '',
    [switch]$Force,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Write-PdgError {
    param([string]$Message)
    [Console]::Error.WriteLine("[pdg-build][ERROR] $Message")
}

function Get-PdgTimestamp {
    param([string]$Now)
    if ($Now) {
        $t = [DateTimeOffset]::Parse($Now, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
        return $t.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    }
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-PdgFileSha256 {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $ms = New-Object System.IO.MemoryStream
    try {
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 13 -and ($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 10) { continue }
            $ms.WriteByte($bytes[$i])
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash($ms.ToArray()) } finally { $sha.Dispose() }
    } finally { $ms.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Get-PdgStringSha256 {
    param([string]$Text)
    $t = [string]$Text
    $t = $t -replace "`r`n", "`n"
    $t = $t -replace "`r", "`n"
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes($t)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function ConvertTo-PdgJsonValue {
    param($Value, [int]$Depth = 10, [int]$Level = 0)
    $indent = '  ' * $Level
    $childIndent = '  ' * ($Level + 1)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint32] -or $Value -is [uint64]) {
        return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture))
    }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        return ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture))
    }
    if ($Value -is [string]) {
        $s = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`b", '\b').Replace("`f", '\f').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return '"' + $s + '"'
    }
    if ($Depth -le 0) { return 'null' }
    $isDict = ($Value -is [System.Collections.IDictionary]) -or ($Value -is [System.Management.Automation.PSCustomObject])
    if (-not $isDict) {
        $isEnum = $false
        try { if ($Value -is [System.Collections.IEnumerable]) { $isEnum = $true } } catch { $isEnum = $false }
        if ($isEnum) {
            $items = @()
            foreach ($item in $Value) { $items += (ConvertTo-PdgJsonValue -Value $item -Depth ($Depth - 1) -Level ($Level + 1)) }
            if ($items.Count -eq 0) { return '[]' }
            return "[`n" + ($childIndent + ($items -join (",`n" + $childIndent))) + "`n" + $indent + "]"
        }
    }
    $pairs = @()
    $keys = @()
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)
        foreach ($k in $keys) {
            $pairs += ($childIndent + (ConvertTo-PdgJsonValue -Value $k -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-PdgJsonValue -Value $Value[$k] -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    } else {
        $keys = @($Value.PSObject.Properties | ForEach-Object { [string]$_.Name } | Sort-Object)
        foreach ($k in $keys) {
            $prop = $Value.PSObject.Properties[$k]
            $v = $null
            if ($null -ne $prop) { $v = $prop.Value }
            $pairs += ($childIndent + (ConvertTo-PdgJsonValue -Value $k -Depth ($Depth - 1) -Level ($Level + 1)) + ': ' + (ConvertTo-PdgJsonValue -Value $v -Depth ($Depth - 1) -Level ($Level + 1)))
        }
    }
    if ($pairs.Count -eq 0) { return '{}' }
    return "{`n" + ($pairs -join (",`n")) + "`n" + $indent + "}"
}

function ConvertTo-PdgCanonicalJson {
    param($Object, [int]$Depth = 10)
    $json = ConvertTo-PdgJsonValue -Value $Object -Depth $Depth -Level 0
    if ($null -eq $json) { $json = '' }
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    if (-not $json.EndsWith("`n")) { $json += "`n" }
    return $json
}

function Write-PdgCanonicalText {
    param([string]$Path, [string]$Text)
    if (-not $Path) { throw 'pdg path is required' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $t = [string]$Text
    $t = $t -replace "`r`n", "`n"
    $t = $t -replace "`r", "`n"
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $t, $enc)
}

function Read-PdgJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if (-not $raw) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Get-PdgProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function Get-PdgRelativePath {
    param([string]$Root, [string]$Path)
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    $pathFull = [System.IO.Path]::GetFullPath($Path)
    if ($pathFull.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $pathFull.Substring($rootFull.Length).TrimStart('\','/')
        return ($rel -replace '\\', '/')
    }
    return ($Path -replace '\\', '/')
}

function Get-PdgModules {
    param([string]$ModulesRoot)
    $out = @()
    if (-not (Test-Path -LiteralPath $ModulesRoot -PathType Container)) { return @() }
    foreach ($dir in @(Get-ChildItem -LiteralPath $ModulesRoot -Directory | Sort-Object Name)) {
        $manifestPath = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
        $manifest = Read-PdgJsonFile $manifestPath
        $requires = @()
        $reqRaw = Get-PdgProp $manifest 'requires' @()
        foreach ($r in @($reqRaw)) { $requires += [string]$r }
        $out += [ordered]@{
            name = [string](Get-PdgProp $manifest 'name' $dir.Name)
            dirName = $dir.Name
            version = [string](Get-PdgProp $manifest 'version' '')
            kind = 'module'
            path = ('modules/' + $dir.Name)
            manifest = ('modules/' + $dir.Name + '/manifest.json')
            manifestPath = $manifestPath
            requires = $requires
        }
    }
    return @($out)
}

function ConvertTo-PdgLayerInt {
    param($Value, [int]$Default = 0)
    if ($null -eq $Value) { return $Default }
    try { return [int]$Value } catch { return $Default }
}

function Get-PdgDerivedLayer {
    # Longest runtime-dependency path from a foundation (no runtime deps in-graph).
    param([string]$Name, [hashtable]$RuntimeDeps, [hashtable]$Memo, [System.Collections.Generic.HashSet[string]]$Visiting)
    if ($Memo.ContainsKey($Name)) { return [int]$Memo[$Name] }
    if ($Visiting.Contains($Name)) { return 0 } # cycle guard; cycle reported separately
    $null = $Visiting.Add($Name)
    $deps = @()
    if ($RuntimeDeps.ContainsKey($Name)) { $deps = @($RuntimeDeps[$Name]) }
    if ($deps.Count -eq 0) {
        $Memo[$Name] = 0
        $null = $Visiting.Remove($Name)
        return 0
    }
    $maxDep = -1
    foreach ($d in $deps) {
        $dl = Get-PdgDerivedLayer -Name ([string]$d) -RuntimeDeps $RuntimeDeps -Memo $Memo -Visiting $Visiting
        if ($dl -gt $maxDep) { $maxDep = $dl }
    }
    $layer = $maxDep + 1
    $Memo[$Name] = $layer
    $null = $Visiting.Remove($Name)
    return $layer
}

function Get-PdgSortedUniqueStrings {
    param($Items)
    $seen = @{}
    $out = @()
    foreach ($it in @($Items)) {
        if ($null -eq $it) { continue }
        $s = [string]$it
        if (-not $seen.ContainsKey($s)) { $seen[$s] = $true; $out += $s }
    }
    return @($out | Sort-Object)
}

function Get-PdgEdgeKey {
    param([string]$From, [string]$To, [string]$Type)
    return ($From + "`0" + $To + "`0" + $Type)
}

function Find-PdgClassCycles {
    param([object[]]$Edges, [string]$Class)
    $adj = @{}
    $indeg = @{}
    $nodes = @{}
    foreach ($e in @($Edges)) {
        if ([string]$e.type -ne $Class) { continue }
        $f = [string]$e.from; $t = [string]$e.to
        $nodes[$f] = $true; $nodes[$t] = $true
        if (-not $adj.ContainsKey($f)) { $adj[$f] = @() }
        if (-not ($adj[$f] -contains $t)) { $adj[$f] += $t }
        if (-not $indeg.ContainsKey($t)) { $indeg[$t] = 0 }
        if (-not $indeg.ContainsKey($f)) { $indeg[$f] = 0 }
        $indeg[$t] = [int]$indeg[$t] + 1
    }
    $q = New-Object System.Collections.Generic.Queue[string]
    foreach ($n in @($nodes.Keys | Sort-Object)) {
        if (-not $indeg.ContainsKey($n)) { $indeg[$n] = 0 }
        if ([int]$indeg[$n] -eq 0) { $q.Enqueue([string]$n) }
    }
    $visited = 0
    while ($q.Count -gt 0) {
        $n = $q.Dequeue(); $visited++
        $nbrs = @(); if ($adj.ContainsKey($n)) { $nbrs = @($adj[$n] | Sort-Object) }
        foreach ($m in $nbrs) {
            $indeg[$m] = [int]$indeg[$m] - 1
            if ([int]$indeg[$m] -eq 0) { $q.Enqueue([string]$m) }
        }
    }
    if ($visited -ge $nodes.Count) { return @() }
    $inCycle = @($nodes.Keys | Where-Object { [int]$indeg[$_] -gt 0 } | Sort-Object)
    if ($inCycle.Count -eq 0) { return @() }
    return @([ordered]@{
        packages = $inCycle
        edgeClasses = @($Class)
        severity = $(if ($Class -eq 'runtime') { 'error' } else { 'platform' })
    })
}

function Find-PdgCycles {
    param([object[]]$Edges)
    $cycles = @()
    $classes = @($Edges | ForEach-Object { [string]$_.type } | Sort-Object -Unique)
    foreach ($cls in $classes) {
        foreach ($c in @(Find-PdgClassCycles -Edges $Edges -Class $cls)) { $cycles += $c }
    }
    # cross-class (all edges together)
    $adj = @{}; $nodes = @{}
    foreach ($e in @($Edges)) {
        $f = [string]$e.from; $t = [string]$e.to
        $nodes[$f] = $true; $nodes[$t] = $true
        if (-not $adj.ContainsKey($f)) { $adj[$f] = @() }
        if (-not ($adj[$f] -contains $t)) { $adj[$f] += $t }
    }
    $indeg2 = @{}; foreach ($n in $nodes.Keys) { $indeg2[$n] = 0 }
    foreach ($f in $adj.Keys) { foreach ($t in @($adj[$f])) { $indeg2[$t] = [int]$indeg2[$t] + 1 } }
    $q = New-Object System.Collections.Generic.Queue[string]
    foreach ($n in @($nodes.Keys | Sort-Object)) { if ([int]$indeg2[$n] -eq 0) { $q.Enqueue([string]$n) } }
    $visited = 0
    while ($q.Count -gt 0) { $n = $q.Dequeue(); $visited++; $nbrs=@(); if($adj.ContainsKey($n)){ $nbrs=@($adj[$n]|Sort-Object) }; foreach($m in $nbrs){ $indeg2[$m]=[int]$indeg2[$m]-1; if([int]$indeg2[$m]-eq 0){ $q.Enqueue([string]$m) } } }
    if ($visited -lt $nodes.Count) {
        $inCycle = @($nodes.Keys | Where-Object { [int]$indeg2[$_] -gt 0 } | Sort-Object)
        $clsSet = @{}
        foreach ($e in @($Edges)) {
            $f=[string]$e.from; $t=[string]$e.to; $cls=[string]$e.type
            if (($inCycle -contains $f) -and ($inCycle -contains $t)) { $clsSet[$cls] = $true }
        }
        $clsList = @($clsSet.Keys | Sort-Object)
        if ($clsList.Count -gt 1) {
            $cycles += [ordered]@{ packages = $inCycle; edgeClasses = $clsList; severity = 'platform' }
        }
    }
    return @($cycles)
}

function Build-PdgGraph {
    param(
        [string]$RepoRoot,
        [object]$Config,
        [string]$Now
    )
    $repoFull = [System.IO.Path]::GetFullPath($RepoRoot)
    $modulesRoot = Join-Path $repoFull 'modules'
    $config = $Config
    if ($null -eq $config) { $config = [pscustomobject]@{} }

    $id = [string](Get-PdgProp $config 'id' '')
    if (-not $id) { $id = [System.IO.Path]::GetFileName($repoFull.TrimEnd('\','/')) }

    # 1) packages from manifests (manifest-driven)
    $packages = @{}
    $manifestModules = @(Get-PdgModules -ModulesRoot $modulesRoot)
    foreach ($m in $manifestModules) {
        $name = [string]$m.name
        $pkg = [ordered]@{
            name = $name
            kind = 'module'
            layer = 0
            path = [string]$m.path
            manifest = [string]$m.manifest
            version = [string]$m.version
            sha256 = ''
            layerOverride = $false
        }
        $packages[$name] = $pkg
    }

    # 2) explicit package additions/overrides from config
    $configPkgs = @(Get-PdgProp $config 'packages' @())
    foreach ($cp in $configPkgs) {
        $name = [string](Get-PdgProp $cp 'name' '')
        if (-not $name) { continue }
        if ($packages.ContainsKey($name)) {
            # override fields
            $p = $packages[$name]
            foreach ($k in @('kind','path','manifest','version','sha256')) {
                $v = Get-PdgProp $cp $k $null
                if ($null -ne $v -and [string]$v -ne '') { $p[$k] = [string]$v }
            }
            $lv = Get-PdgProp $cp 'layer' $null
            if ($null -ne $lv) { $p['layer'] = ConvertTo-PdgLayerInt $lv 0; $p['layerOverride'] = $true }
            $lo = Get-PdgProp $cp 'layerOverride' $null
            if ($null -ne $lo) { $p['layerOverride'] = [bool]$lo }
            $packages[$name] = $p
        } else {
            $lv = Get-PdgProp $cp 'layer' 0
            $pkg = [ordered]@{
                name = $name
                kind = [string](Get-PdgProp $cp 'kind' 'package')
                layer = ConvertTo-PdgLayerInt $lv 0
                path = [string](Get-PdgProp $cp 'path' '')
                manifest = [string](Get-PdgProp $cp 'manifest' '')
                version = [string](Get-PdgProp $cp 'version' '')
                sha256 = [string](Get-PdgProp $cp 'sha256' '')
                layerOverride = $true
            }
            $packages[$name] = $pkg
        }
    }

    # 3) edges from manifest requires (runtime, declared)
    $edges = @()
    $edgeSeen = @{}
    foreach ($m in $manifestModules) {
        $from = [string]$m.name
        foreach ($req in @($m.requires)) {
            $depName = ([string]$req -split '@')[0].Trim()
            if (-not $depName) { continue }
            $key = Get-PdgEdgeKey $from $depName 'runtime'
            if ($edgeSeen.ContainsKey($key)) { continue }
            $edgeSeen[$key] = $true
            $edges += [ordered]@{
                from = $from
                to = $depName
                type = 'runtime'
                declared = $true
                evidence = @([string]$m.manifest + '#requires')
                layerExempt = $false
                exemptReason = $null
                uncertain = $false
            }
        }
    }

    # 4) explicit edges from config
    $configEdges = @(Get-PdgProp $config 'edges' @())
    foreach ($ce in $configEdges) {
        $from = [string](Get-PdgProp $ce 'from' '')
        $to = [string](Get-PdgProp $ce 'to' '')
        $type = [string](Get-PdgProp $ce 'type' 'runtime')
        if (-not $from -or -not $to) { continue }
        $key = Get-PdgEdgeKey $from $to $type
        $evidence = @()
        foreach ($ev in @(Get-PdgProp $ce 'evidence' @())) { $evidence += [string]$ev }
        $exempt = [bool](Get-PdgProp $ce 'layerExempt' $false)
        $reason = Get-PdgProp $ce 'exemptReason' $null
        $uncertain = [bool](Get-PdgProp $ce 'uncertain' $false)
        $declared = [bool](Get-PdgProp $ce 'declared' $false)
        $edgeObj = [ordered]@{
            from = $from
            to = $to
            type = $type
            declared = $declared
            evidence = $evidence
            layerExempt = $exempt
            exemptReason = $reason
            uncertain = $uncertain
        }
        if ($edgeSeen.ContainsKey($key)) {
            # override existing
            $newEdges = @()
            foreach ($ex in $edges) {
                $ek = Get-PdgEdgeKey ([string]$ex.from) ([string]$ex.to) ([string]$ex.type)
                if ($ek -eq $key) { $newEdges += $edgeObj } else { $newEdges += $ex }
            }
            $edges = $newEdges
        } else {
            $edgeSeen[$key] = $true
            $edges += $edgeObj
        }
    }

    # 5) layer derivation for packages not explicitly overridden
    $runtimeDeps = @{}
    foreach ($name in $packages.Keys) { $runtimeDeps[$name] = @() }
    foreach ($e in $edges) {
        if ([string]$e.type -ne 'runtime') { continue }
        $f = [string]$e.from; $t = [string]$e.to
        if (-not $runtimeDeps.ContainsKey($f)) { $runtimeDeps[$f] = @() }
        # only count deps that exist as packages
        if ($packages.ContainsKey($t)) { $runtimeDeps[$f] += $t }
    }
    $memo = @{}
    foreach ($name in @($packages.Keys | Sort-Object)) {
        $p = $packages[$name]
        if (-not [bool]$p.layerOverride) {
            $visiting = New-Object 'System.Collections.Generic.HashSet[string]'
            $p.layer = Get-PdgDerivedLayer -Name $name -RuntimeDeps $runtimeDeps -Memo $memo -Visiting $visiting
            $packages[$name] = $p
        }
    }

    # 6) build layers list
    $layerDefs = @{}
    $configLayers = @(Get-PdgProp $config 'layers' @())
    foreach ($cl in $configLayers) {
        $lid = ConvertTo-PdgLayerInt (Get-PdgProp $cl 'id' 0) 0
        $layerDefs[[string]$lid] = [ordered]@{
            id = $lid
            label = [string](Get-PdgProp $cl 'label' ("Layer $lid"))
            rationale = [string](Get-PdgProp $cl 'rationale' '')
        }
    }
    # ensure all used layers exist
    foreach ($name in $packages.Keys) {
        $lid = ConvertTo-PdgLayerInt $packages[$name].layer 0
        $k = [string]$lid
        if (-not $layerDefs.ContainsKey($k)) {
            $layerDefs[$k] = [ordered]@{ id = $lid; label = "Layer $lid"; rationale = '' }
        }
    }
    $layers = @($layerDefs.Values | Sort-Object { [int]$_.id })

    # 7) compute layerLegal for edges
    $pkgLayer = @{}
    foreach ($name in $packages.Keys) { $pkgLayer[$name] = ConvertTo-PdgLayerInt $packages[$name].layer 0 }
    $finalEdges = @()
    foreach ($e in $edges) {
        $from = [string]$e.from; $to = [string]$e.to; $type = [string]$e.type
        $fromL = 0; $toL = 0
        if ($pkgLayer.ContainsKey($from)) { $fromL = [int]$pkgLayer[$from] }
        if ($pkgLayer.ContainsKey($to)) { $toL = [int]$pkgLayer[$to] }
        $layerLegal = $true
        if ($type -eq 'runtime' -and -not [bool]$e.layerExempt) {
            # downward only means from.layer > to.layer? Or from.layer >= to.layer is illegal when pointing upward.
            # Owner spec: "edges run consumer -> dep, downward only" => consumer layer must be >= dep layer? No.
            # Downward means dep is at a LOWER layer number? Wait - Layer 0 foundations, Layer N products.
            # "downward only" => consumer (higher layer) depends on dep (lower layer). So from.layer > to.layer is legal.
            # Equal layer? same layer - ambiguous. Design says "from.layer <= to.layer" is inversion (section 3.2 check 7).
            # That means from.layer must be > to.layer (strictly downward) OR exempt.
            $layerLegal = ($fromL -gt $toL)
        }
        $finalEdges += [ordered]@{
            from = $from
            to = $to
            type = $type
            declared = [bool]$e.declared
            evidence = @($e.evidence)
            layerLegal = $layerLegal
            layerExempt = [bool]$e.layerExempt
            exemptReason = $e.exemptReason
            uncertain = [bool]$e.uncertain
        }
    }
    # sort edges
    $finalEdges = @($finalEdges | Sort-Object { [string]$_.from }, { [string]$_.to }, { [string]$_.type })

    # 8) sort packages
    $finalPackages = @($packages.Keys | Sort-Object | ForEach-Object {
        $p = $packages[$_]
        [ordered]@{
            name = [string]$p.name
            kind = [string]$p.kind
            layer = ConvertTo-PdgLayerInt $p.layer 0
            path = [string]$p.path
            manifest = [string]$p.manifest
            version = [string]$p.version
            sha256 = [string]$p.sha256
            layerOverride = [bool]$p.layerOverride
        }
    })

    # 9) metrics
    $fanIn = @{}
    $fanOut = @{}
    foreach ($p in $finalPackages) { $fanIn[$p.name] = 0; $fanOut[$p.name] = 0 }
    foreach ($e in $finalEdges) {
        $f = [string]$e.from; $t = [string]$e.to
        if (-not $fanOut.ContainsKey($f)) { $fanOut[$f] = 0 }
        if (-not $fanIn.ContainsKey($t)) { $fanIn[$t] = 0 }
        $fanOut[$f] = [int]$fanOut[$f] + 1
        $fanIn[$t] = [int]$fanIn[$t] + 1
    }
    # blast radius (transitive dependents) and dependency cone (transitive deps) on runtime+control+doc? use all edges
    $forward = @{}; $reverse = @{}
    foreach ($p in $finalPackages) { $forward[$p.name] = @(); $reverse[$p.name] = @() }
    foreach ($e in $finalEdges) {
        $f=[string]$e.from; $t=[string]$e.to
        if (-not $forward.ContainsKey($f)) { $forward[$f] = @() }
        if (-not $reverse.ContainsKey($t)) { $reverse[$t] = @() }
        if (-not ($forward[$f] -contains $t)) { $forward[$f] += $t }
        if (-not ($reverse[$t] -contains $f)) { $reverse[$t] += $f }
    }
    function Get-PdgClosure([string]$Start, [hashtable]$Adj) {
        $seen = @{}; $q = New-Object System.Collections.Generic.Queue[string]
        $nbrs0 = @(); if ($Adj.ContainsKey($Start)) { $nbrs0 = @($Adj[$Start]) }
        foreach ($n in $nbrs0) { if (-not $seen.ContainsKey($n)) { $seen[$n] = $true; $q.Enqueue([string]$n) } }
        while ($q.Count -gt 0) {
            $cur = $q.Dequeue()
            $nbrs = @(); if ($Adj.ContainsKey($cur)) { $nbrs = @($Adj[$cur]) }
            foreach ($n in $nbrs) { if (-not $seen.ContainsKey($n)) { $seen[$n] = $true; $q.Enqueue([string]$n) } }
        }
        return @($seen.Keys | Sort-Object)
    }
    $blastRadius = [ordered]@{}
    $depCone = [ordered]@{}
    foreach ($p in $finalPackages) {
        $blastRadius[$p.name] = @(Get-PdgClosure -Start $p.name -Adj $reverse)
        $depCone[$p.name] = @(Get-PdgClosure -Start $p.name -Adj $forward)
    }
    $cycles = @(Find-PdgCycles -Edges $finalEdges)
    $violations = @()
    foreach ($e in $finalEdges) {
        if ([string]$e.type -eq 'runtime' -and -not [bool]$e.layerExempt -and -not [bool]$e.layerLegal) {
            $violations += [ordered]@{
                kind = 'layer-inversion'
                edge = ([string]$e.from + '->' + [string]$e.to)
                detail = ('runtime edge points upward or same-layer: ' + [string]$e.from + '(' + $pkgLayer[[string]$e.from] + ') -> ' + [string]$e.to + '(' + $pkgLayer[[string]$e.to] + ')')
            }
        }
    }

    # sort metric maps by key for determinism
    $fanInSorted = [ordered]@{}; foreach ($k in @($fanIn.Keys | Sort-Object)) { $fanInSorted[$k] = [int]$fanIn[$k] }
    $fanOutSorted = [ordered]@{}; foreach ($k in @($fanOut.Keys | Sort-Object)) { $fanOutSorted[$k] = [int]$fanOut[$k] }
    $blastSorted = [ordered]@{}; foreach ($k in @($blastRadius.Keys | Sort-Object)) { $blastSorted[$k] = @($blastRadius[$k]) }
    $coneSorted = [ordered]@{}; foreach ($k in @($depCone.Keys | Sort-Object)) { $coneSorted[$k] = @($depCone[$k]) }

    $mostDependedUpon = @($fanInSorted.Keys | Sort-Object { -[int]$fanInSorted[$_] }, { $_ } | Where-Object { [int]$fanInSorted[$_] -gt 0 })
    $widestBlast = @($blastSorted.Keys | Sort-Object { -@($blastSorted[$_]).Count }, { $_ } | Where-Object { @($blastSorted[$_]).Count -gt 0 })
    $largestCone = @($coneSorted.Keys | Sort-Object { -@($coneSorted[$_]).Count }, { $_ } | Where-Object { @($coneSorted[$_]).Count -gt 0 })

    $metrics = [ordered]@{
        fanIn = $fanInSorted
        fanOut = $fanOutSorted
        blastRadius = $blastSorted
        dependencyCone = $coneSorted
        cycles = @($cycles)
        violations = @($violations)
        mostDependedUpon = @($mostDependedUpon)
        widestBlastRadius = @($widestBlast)
        largestCone = @($largestCone)
    }

    $body = [ordered]@{
        schema = 1
        id = $id
        layers = @($layers)
        packages = @($finalPackages)
        edges = @($finalEdges)
    }
    $bodyJson = ConvertTo-PdgCanonicalJson -Object $body -Depth 10
    $bodySha = Get-PdgStringSha256 -Text $bodyJson

    $ts = Get-PdgTimestamp -Now $Now
    $metadata = [ordered]@{
        generatedAt = $ts
        generator = 'pdg-build.ps1'
        generatorVersion = '1.0.0'
        sourceRevision = ''
        bodySha256 = $bodySha
        immutable = $true
    }
    # try to get git revision
    try {
        $git = Get-Command git -ErrorAction SilentlyContinue
        if ($git) {
            $rev = (& git -C $repoFull rev-parse --short=8 HEAD 2>$null)
            if ($LASTEXITCODE -eq 0 -and $rev) { $metadata.sourceRevision = ([string]$rev).Trim() }
        }
    } catch { }

    $graph = [ordered]@{
        schema = 1
        id = $id
        layers = @($layers)
        packages = @($finalPackages)
        edges = @($finalEdges)
        metrics = $metrics
        metadata = $metadata
    }

    return [pscustomobject]@{
        Graph = $graph
        Body = $body
        BodyJson = $bodyJson
        BodySha256 = $bodySha
        Timestamp = $ts
    }
}

function New-PdgLock {
    param([string]$BodySha256, [string]$BaselineSha256, [string]$LockedAt)
    return [ordered]@{
        schema = 1
        bodySha256 = [string]$BodySha256
        baselineSha256 = [string]$BaselineSha256
        lockedAt = [string]$LockedAt
    }
}

function Write-PdgJournalEvent {
    param([string]$JournalPath, [object]$Event)
    $dir = Split-Path -Parent $JournalPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $line = (ConvertTo-PdgCanonicalJson -Object $Event -Depth 10).TrimEnd("`n")
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes($line + "`n")
    $stream = [System.IO.File]::Open($JournalPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
}

function Invoke-PdgBuild {
    param(
        [string]$RepoRoot,
        [string]$ConfigPath,
        [string]$OutDir,
        [string]$BaselineOut,
        [string]$LockOut,
        [string]$BaselineConfig,
        [string]$Now,
        [switch]$Json
    )
    $repoFull = [System.IO.Path]::GetFullPath($RepoRoot)
    $outDirFull = if ($OutDir) { [System.IO.Path]::GetFullPath($OutDir) } else { Join-Path $repoFull '.harness' }
    $graphPath = Join-Path $outDirFull 'pdg.json'
    $lockPath = Join-Path $outDirFull 'pdg.lock.json'
    $journalPath = Join-Path $outDirFull 'pdg-journal.jsonl'

    # immutability: never silently rewrite existing locked graph
    if ((Test-Path -LiteralPath $graphPath -PathType Leaf) -or (Test-Path -LiteralPath $lockPath -PathType Leaf)) {
        $result = [ordered]@{
            ok = $false
            action = 'refused'
            reason = 'pdg graph or lock already exists (immutable; use architecture-update flow)'
            graphPath = $graphPath
            lockPath = $lockPath
        }
        if ($Json) { [Console]::Out.WriteLine((ConvertTo-PdgCanonicalJson -Object $result -Depth 10).TrimEnd("`n")) } else { Write-PdgError $result.reason }
        return 1
    }

    $config = $null
    $configResolved = ''
    if ($ConfigPath) { $configResolved = $ConfigPath }
    elseif (Test-Path -LiteralPath (Join-Path $outDirFull 'pdg.config.json') -PathType Leaf) { $configResolved = Join-Path $outDirFull 'pdg.config.json' }
    elseif (Test-Path -LiteralPath (Join-Path $repoFull 'orchestration/harness/pdg.factory.config.json') -PathType Leaf) { $configResolved = Join-Path $repoFull 'orchestration/harness/pdg.factory.config.json' }
    if ($configResolved -and (Test-Path -LiteralPath $configResolved -PathType Leaf)) {
        $config = Read-PdgJsonFile $configResolved
    }

    $built = Build-PdgGraph -RepoRoot $repoFull -Config $config -Now $Now

    # resolve baseline sha (if a baseline exists)
    $baselineSha = ''
    $baselinePath = Join-Path $repoFull 'orchestration/harness/pdg.baseline.json'
    if (Test-Path -LiteralPath $baselinePath -PathType Leaf) {
        $baselineObj = Read-PdgJsonFile $baselinePath
        if ($null -ne $baselineObj) {
            $bMeta = Get-PdgProp $baselineObj 'metadata' $null
            $baselineSha = [string](Get-PdgProp $bMeta 'bodySha256' '')
            if (-not $baselineSha) {
                # compute from body
                $bBody = [ordered]@{
                    schema = Get-PdgProp $baselineObj 'schema' 1
                    id = Get-PdgProp $baselineObj 'id' ''
                    layers = Get-PdgProp $baselineObj 'layers' @()
                    packages = Get-PdgProp $baselineObj 'packages' @()
                    edges = Get-PdgProp $baselineObj 'edges' @()
                }
                $baselineSha = Get-PdgStringSha256 -Text (ConvertTo-PdgCanonicalJson -Object $bBody -Depth 10)
            }
        }
    }

    $lock = New-PdgLock -BodySha256 $built.BodySha256 -BaselineSha256 $baselineSha -LockedAt $built.Timestamp
    $graphJson = ConvertTo-PdgCanonicalJson -Object $built.Graph -Depth 10
    $lockJson = ConvertTo-PdgCanonicalJson -Object $lock -Depth 10

    Write-PdgCanonicalText -Path $graphPath -Text $graphJson
    Write-PdgCanonicalText -Path $lockPath -Text $lockJson

    $event = [ordered]@{
        kind = 'pdg-baseline-init'
        at = $built.Timestamp
        graphPath = (Get-PdgRelativePath -Root $repoFull -Path $graphPath)
        lockPath = (Get-PdgRelativePath -Root $repoFull -Path $lockPath)
        bodySha256 = $built.BodySha256
        baselineSha256 = $baselineSha
        packageCount = @($built.Graph.packages).Count
        edgeCount = @($built.Graph.edges).Count
        violationCount = @($built.Graph.metrics.violations).Count
        generator = 'pdg-build.ps1'
    }
    Write-PdgJournalEvent -JournalPath $journalPath -Event $event

    $result = [ordered]@{
        ok = $true
        action = 'written'
        graphPath = $graphPath
        lockPath = $lockPath
        journalPath = $journalPath
        bodySha256 = $built.BodySha256
        baselineSha256 = $baselineSha
        packageCount = $event.packageCount
        edgeCount = $event.edgeCount
        violationCount = $event.violationCount
    }
    if ($Json) { [Console]::Out.WriteLine((ConvertTo-PdgCanonicalJson -Object $result -Depth 10).TrimEnd("`n")) }
    else {
        [Console]::Out.WriteLine("pdg-build: wrote $graphPath")
        [Console]::Out.WriteLine("pdg-build: wrote $lockPath")
        [Console]::Out.WriteLine("pdg-build: journal $journalPath")
        [Console]::Out.WriteLine(("pdg-build: packages={0} edges={1} violations={2} bodySha256={3}" -f $event.packageCount, $event.edgeCount, $event.violationCount, $built.BodySha256))
    }
    return 0
}

function Invoke-PdgBaseline {
    param(
        [string]$RepoRoot,
        [string]$ConfigPath,
        [string]$OutDir,
        [string]$BaselineOut,
        [string]$LockOut,
        [string]$Now,
        [switch]$Json,
        [switch]$Force
    )
    $repoFull = [System.IO.Path]::GetFullPath($RepoRoot)
    $outDirFull = if ($OutDir) { [System.IO.Path]::GetFullPath($OutDir) } else { Join-Path $repoFull '.harness' }
    if (-not $BaselineOut) {
        Write-PdgError "-BaselineOut is required for baseline command"
        return 2
    }
    $baselinePath = [System.IO.Path]::GetFullPath($BaselineOut)
    if ((Test-Path -LiteralPath $baselinePath -PathType Leaf) -and -not $Force) {
        $result = [ordered]@{ ok = $false; action = 'refused'; reason = 'baseline file already exists (use -Force to overwrite explicitly)'; baselinePath = $baselinePath }
        if ($Json) { [Console]::Out.WriteLine((ConvertTo-PdgCanonicalJson -Object $result -Depth 10).TrimEnd("`n")) } else { Write-PdgError $result.reason }
        return 1
    }
    $config = $null
    $configResolved = ''
    if ($ConfigPath) { $configResolved = $ConfigPath }
    elseif (Test-Path -LiteralPath (Join-Path $outDirFull 'pdg.config.json') -PathType Leaf) { $configResolved = Join-Path $outDirFull 'pdg.config.json' }
    elseif (Test-Path -LiteralPath (Join-Path $repoFull 'orchestration/harness/pdg.factory.config.json') -PathType Leaf) { $configResolved = Join-Path $repoFull 'orchestration/harness/pdg.factory.config.json' }
    if ($configResolved -and (Test-Path -LiteralPath $configResolved -PathType Leaf)) { $config = Read-PdgJsonFile $configResolved }
    $built = Build-PdgGraph -RepoRoot $repoFull -Config $config -Now $Now
    $graphJson = ConvertTo-PdgCanonicalJson -Object $built.Graph -Depth 10
    Write-PdgCanonicalText -Path $baselinePath -Text $graphJson

    $lockPath = ''
    $lockSha = ''
    if ($LockOut) {
        $lockPath = [System.IO.Path]::GetFullPath($LockOut)
        $lock = New-PdgLock -BodySha256 $built.BodySha256 -BaselineSha256 $built.BodySha256 -LockedAt $built.Timestamp
        $lockSha = $lock.bodySha256
        Write-PdgCanonicalText -Path $lockPath -Text (ConvertTo-PdgCanonicalJson -Object $lock -Depth 10)
    }

    $result = [ordered]@{
        ok = $true
        action = 'written'
        baselinePath = $baselinePath
        lockPath = $lockPath
        bodySha256 = $built.BodySha256
        packageCount = @($built.Graph.packages).Count
        edgeCount = @($built.Graph.edges).Count
        violationCount = @($built.Graph.metrics.violations).Count
    }
    if ($Json) { [Console]::Out.WriteLine((ConvertTo-PdgCanonicalJson -Object $result -Depth 10).TrimEnd("`n")) }
    else {
        [Console]::Out.WriteLine("pdg-build: wrote baseline $baselinePath")
        if ($lockPath) { [Console]::Out.WriteLine("pdg-build: wrote lock $lockPath") }
        [Console]::Out.WriteLine(("pdg-build: packages={0} edges={1} violations={2} bodySha256={3}" -f $result.packageCount, $result.edgeCount, $result.violationCount, $result.bodySha256))
    }
    return 0
}

function Invoke-PdgBuildCli {
    param(
        [string]$Command,
        [string]$RepoRoot,
        [string]$ConfigPath,
        [string]$OutDir,
        [string]$BaselineOut,
        [string]$LockOut,
        [string]$Now,
        [switch]$Json,
        [switch]$Force
    )
    $cmd = ([string]$Command).Trim().ToLowerInvariant()
    $root = $RepoRoot
    if (-not $root) { $root = (Get-Location).Path }
    switch ($cmd) {
        'build' {
            return (Invoke-PdgBuild -RepoRoot $root -ConfigPath $ConfigPath -OutDir $OutDir -Now $Now -Json:$Json)
        }
        'baseline' {
            return (Invoke-PdgBaseline -RepoRoot $root -ConfigPath $ConfigPath -OutDir $OutDir -BaselineOut $BaselineOut -LockOut $LockOut -Now $Now -Json:$Json -Force:$Force)
        }
        'help' {
            Write-Output "Usage: pdg-build.ps1 <build|baseline> [-RepoRoot <path>] [-ConfigPath <path>] [-OutDir <path>] [-BaselineOut <path>] [-LockOut <path>] [-Now <iso8601>] [-Json] [-Force]"
            return 0
        }
        default {
            Write-PdgError "unknown command '$Command' (expected build|baseline|help)"
            return 2
        }
    }
}

# CLI entry (skipped when dot-sourced)
if ($MyInvocation.InvocationName -ne '.') {
    $force = $false
    # Support -Force passed as switch in splat scenarios; also check bound params
    if ($PSBoundParameters.ContainsKey('Force')) { $force = [bool]$PSBoundParameters['Force'] }
    $exitCode = Invoke-PdgBuildCli -Command $Command -RepoRoot $RepoRoot -ConfigPath $ConfigPath -OutDir $OutDir -BaselineOut $BaselineOut -LockOut $LockOut -Now $Now -Json:$Json -Force:$force
    exit $exitCode
}
