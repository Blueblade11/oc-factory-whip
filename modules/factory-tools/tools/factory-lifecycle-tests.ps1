# factory-lifecycle-tests.ps1 - tests for Factory per-module lifecycle (T070, phase 5).
#
# Hermetic: every fixture lives under $env:TEMP and is removed at the end.
# No network, no live config, no servers, no scheduled tasks.
#
# Run with either edition:
#   pwsh tools/factory-lifecycle-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/factory-lifecycle-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$hostExe = (Get-Process -Id $PID).Path
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'modules'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$factoryTool = Join-Path $PSScriptRoot 'factory.ps1'
$harnessModule = Join-Path $repoRoot 'modules\factory-core\engine\harness.ps1'
$harnessOld = Join-Path $repoRoot 'orchestration\harness\harness.ps1'
$modulesRoot = Join-Path $repoRoot 'modules'
if (-not (Test-Path -LiteralPath $factoryTool)) { throw "factory.ps1 not found: $factoryTool" }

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

$work = Join-Path $env:TEMP ('factory-lifecycle-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Invoke-ScriptFile {
    param([string]$Path, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $out }
}

function New-TestProject {
    param([string]$Name)
    $p = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $p 'src') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $p '.harness') | Out-Null
    Set-Content -LiteralPath (Join-Path $p 'notes.txt') -Value 'project notes - must survive Factory operations' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $p 'src\main.ps1') -Value 'Write-Output "project source"' -Encoding UTF8
    return $p
}

function New-Board {
    # Minimal harness board with one task in a given state.
    param([string]$ProjectPath, [string]$TaskStatus = 'Pending', [bool]$Paused = $false)
    $h = Join-Path $ProjectPath '.harness'
    New-Item -ItemType Directory -Force -Path (Join-Path $h 'evidence') | Out-Null
    $task = [ordered]@{
        id = 'T001'; title = 't'; description = ''; outcome = ''; acceptance = @(); agent = 'implementer'
        status = $TaskStatus; paused = $Paused; deps = @(); priority = 1; files = @(); verify = @()
        attempts = 0; maxAttempts = 3; claimedBy = $null; claimedAt = $null; startedAt = $null
        completedAt = $null; failedAt = $null; failureReason = $null; failureKind = $null
        note = $null; evidence = @(); handoff = $null; lastVerifiedAt = $null; lastVerifiedBy = $null
        verificationResults = @{}; createdAt = '2026-01-01T00:00:00Z'; updatedAt = '2026-01-01T00:00:00Z'
    }
    $state = [ordered]@{ version = 1; project = $ProjectPath; createdAt = '2026-01-01T00:00:00Z'; updatedAt = '2026-01-01T00:00:00Z'; maxParallel = 1; tasks = @($task) }
    ($state | ConvertTo-Json -Depth 20) | Set-Content -LiteralPath (Join-Path $h 'tasks.json') -Encoding UTF8
    '{"at":"2026-01-01T00:00:00Z","cmd":"init","taskId":"","detail":"test"}' | Set-Content -LiteralPath (Join-Path $h 'journal.jsonl') -Encoding UTF8
}

function Get-FileMap {
    param([string]$Root)
    $map = @{}
    if (-not (Test-Path -LiteralPath $Root)) { return $map }
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName)) {
        $rel = $f.FullName.Substring((Get-Item -LiteralPath $Root).FullName.Length).TrimStart('\','/').Replace('\','/')
        $map[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToUpperInvariant()
    }
    return $map
}

function Hash-File {
    param([string]$Path)
    # LF-normalized SHA-256 (matches factory-modules.ps1 convention)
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

function Read-Json {
    param([string]$Path)
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-InstalledModuleRecord {
    param([string]$RegistryPath, [string]$ScopeKey, [string]$ModuleName)
    if (-not (Test-Path -LiteralPath $RegistryPath)) { return $null }
    $reg = Read-Json $RegistryPath
    $scopes = $reg.scopes
    if (-not $scopes) { return $null }
    $scopeProp = $scopes.PSObject.Properties[$ScopeKey]
    if (-not $scopeProp) { return $null }
    $mods = $scopeProp.Value.modules
    if (-not $mods) { return $null }
    $mp = $mods.PSObject.Properties[$ModuleName]
    if (-not $mp) { return $null }
    return $mp.Value
}

try {
    # ========================================================================
    Write-Host 'A. per-module update installs files independently (global scope)'
    $gA = Join-Path $work 'global-A'
    New-Item -ItemType Directory -Force -Path $gA | Out-Null
    $modRegA = Join-Path $work 'modules-A.json'
    $projRegA = Join-Path $work 'projects-A.json'
    # update only factory-skills
    $r = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gA,'-ProjectRegistry',$projRegA,'-ModulesRegistry',$modRegA)
    Assert 'A1 factory-skills update exits 0' ($r.ExitCode -eq 0) "exit=$($r.ExitCode) out=$($r.Output)"
    $skillsManifest = Read-Json (Join-Path $modulesRoot 'factory-skills\manifest.json')
    $allSkills = $true
    foreach ($f in @($skillsManifest.files)) {
        $dest = Join-Path $gA (([string]$f.dest) -replace '/','\')
        if (-not (Test-Path -LiteralPath $dest)) { $allSkills = $false; break }
        $h = Hash-File $dest
        if ($h -ne ([string]$f.sha256).ToUpperInvariant()) { $allSkills = $false; break }
    }
    Assert 'A2 factory-skills files installed and hash-match manifest' $allSkills
    # other module files must not exist
    $corePresent = Test-Path -LiteralPath (Join-Path $gA 'orchestration\harness\harness.ps1')
    $agentsPresent = Test-Path -LiteralPath (Join-Path $gA 'agents\orchestrator.md')
    Assert 'A3 factory-core files not written by skills-only update' (-not $corePresent)
    Assert 'A4 factory-agents files not written by skills-only update' (-not $agentsPresent)
    $rec = Get-InstalledModuleRecord -RegistryPath $modRegA -ScopeKey 'global' -ModuleName 'factory-skills'
    Assert 'A5 modules registry records factory-skills' ($null -ne $rec)
    Assert 'A6 registry record has version/source/installedAt/manifestSha256/files' ($rec.version -and $rec.source -and $rec.installedAt -and $rec.manifestSha256 -and $rec.files)

    # update factory-commands (depends on factory-tools per manifest, but update should resolve closure)
    $r2 = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-commands','-From',$repoRoot,'-GlobalRoot',$gA,'-ProjectRegistry',$projRegA,'-ModulesRegistry',$modRegA)
    Assert 'A7 factory-commands update exits 0 (closure resolved)' ($r2.ExitCode -eq 0) "exit=$($r2.ExitCode) out=$($r2.Output)"
    $cmdManifest = Read-Json (Join-Path $modulesRoot 'factory-commands\manifest.json')
    $cmdOk = $true
    foreach ($f in @($cmdManifest.files)) {
        $dest = Join-Path $gA (([string]$f.dest) -replace '/','\')
        if (-not (Test-Path -LiteralPath $dest)) { $cmdOk = $false }
        elseif ((Hash-File $dest) -ne ([string]$f.sha256).ToUpperInvariant()) { $cmdOk = $false }
    }
    Assert 'A8 factory-commands files installed and hash-match' $cmdOk
    # dependency factory-tools should also be installed due to closure
    $toolsRec = Get-InstalledModuleRecord -RegistryPath $modRegA -ScopeKey 'global' -ModuleName 'factory-tools'
    Assert 'A9 dependency closure installed factory-tools' ($null -ne $toolsRec)
    # skills still intact
    $skillsStill = $true
    foreach ($f in @($skillsManifest.files)) {
        $dest = Join-Path $gA (([string]$f.dest) -replace '/','\')
        if (-not (Test-Path -LiteralPath $dest)) { $skillsStill = $false }
        elseif ((Hash-File $dest) -ne ([string]$f.sha256).ToUpperInvariant()) { $skillsStill = $false }
    }
    Assert 'A10 skills files untouched by commands update' $skillsStill

    # ========================================================================
    Write-Host 'B. -Check is read-only (no writes)'
    $gB = Join-Path $work 'global-B'
    New-Item -ItemType Directory -Force -Path $gB | Out-Null
    $modRegB = Join-Path $work 'modules-B.json'
    $projRegB = Join-Path $work 'projects-B.json'
    $before = @(Get-ChildItem -LiteralPath $gB -Recurse -Force -ErrorAction SilentlyContinue).Count
    $rc = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gB,'-ProjectRegistry',$projRegB,'-ModulesRegistry',$modRegB,'-Check')
    $after = @(Get-ChildItem -LiteralPath $gB -Recurse -Force -ErrorAction SilentlyContinue).Count
    Assert 'B1 check exits 0' ($rc.ExitCode -eq 0) "exit=$($rc.ExitCode) out=$($rc.Output)"
    Assert 'B2 check writes nothing' ($after -eq $before) "before=$before after=$after"
    Assert 'B3 check reports module status' ($rc.Output -match 'factory-skills' -and ($rc.Output -match 'new:' -or $rc.Output -match 'update-available' -or $rc.Output -match 'not-installed'))
    Assert 'B4 check did not create modules registry' (-not (Test-Path -LiteralPath $modRegB))

    # ========================================================================
    Write-Host 'C. safe-boundary refusal for factory-core update while board has active work'
    $gC = Join-Path $work 'global-C'
    New-Item -ItemType Directory -Force -Path $gC | Out-Null
    $modRegC = Join-Path $work 'modules-C.json'
    $projRegC = Join-Path $work 'projects-C.json'
    $projC = New-TestProject 'proj-C'
    New-Board -ProjectPath $projC -TaskStatus 'InProgress' -Paused $false
    # register project
    $regC = [ordered]@{ version = 1; projects = @([ordered]@{ path = $projC; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($regC | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegC -Encoding UTF8
    $ru = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-core','-From',$repoRoot,'-GlobalRoot',$gC,'-ProjectRegistry',$projRegC,'-ModulesRegistry',$modRegC,'-Project',$projC)
    Assert 'C1 factory-core update refused while active work exists' ($ru.ExitCode -ne 0) "exit=$($ru.ExitCode)"
    Assert 'C2 refusal mentions safe boundary' ($ru.Output -match 'Safe boundary' -or $ru.Output -match 'active work')
    $coreWritten = Test-Path -LiteralPath (Join-Path $gC 'orchestration\harness\harness.ps1')
    Assert 'C3 no factory-core files written on refusal' (-not $coreWritten)

    # paused board should not block
    New-Board -ProjectPath $projC -TaskStatus 'InProgress' -Paused $true
    $ru2 = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-core','-From',$repoRoot,'-GlobalRoot',$gC,'-ProjectRegistry',$projRegC,'-ModulesRegistry',$modRegC,'-Project',$projC)
    Assert 'C4 paused task does not block factory-core update' ($ru2.ExitCode -eq 0) "exit=$($ru2.ExitCode) out=$($ru2.Output)"
    Assert 'C5 factory-core harness installed' (Test-Path -LiteralPath (Join-Path $gC 'orchestration\harness\harness.ps1'))

    # ========================================================================
    Write-Host 'D. non-state module updates freely (no safe-boundary gate)'
    $gD = Join-Path $work 'global-D'
    New-Item -ItemType Directory -Force -Path $gD | Out-Null
    $modRegD = Join-Path $work 'modules-D.json'
    $projRegD = Join-Path $work 'projects-D.json'
    $projD = New-TestProject 'proj-D'
    New-Board -ProjectPath $projD -TaskStatus 'InProgress' -Paused $false
    $regD = [ordered]@{ version = 1; projects = @([ordered]@{ path = $projD; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($regD | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegD -Encoding UTF8
    $rd = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gD,'-ProjectRegistry',$projRegD,'-ModulesRegistry',$modRegD,'-Project',$projD)
    Assert 'D1 non-state module update succeeds despite active board' ($rd.ExitCode -eq 0) "exit=$($rd.ExitCode) out=$($rd.Output)"

    # ========================================================================
    Write-Host 'E. rollback on injected swap failure restores originals'
    $gE = Join-Path $work 'global-E'
    New-Item -ItemType Directory -Force -Path $gE | Out-Null
    $modRegE = Join-Path $work 'modules-E.json'
    $projRegE = Join-Path $work 'projects-E.json'
    # Seed a prior install of factory-skills so there are originals to restore.
    $rSeed = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gE,'-ProjectRegistry',$projRegE,'-ModulesRegistry',$modRegE)
    Assert 'E1 seed install exits 0' ($rSeed.ExitCode -eq 0) "exit=$($rSeed.ExitCode) out=$($rSeed.Output)"
    $beforeMap = Get-FileMap $gE
    # Build a tampered source: copy repo modules to temp, corrupt one skills file after staging by making source unreadable? Easier: make target dest read-only to force swap failure mid-way.
    # We'll make the second file's destination directory read-only by using a file collision? Simpler: create a directory where a file should go.
    $skillsManifest2 = Read-Json (Join-Path $modulesRoot 'factory-skills\manifest.json')
    $files = @($skillsManifest2.files)
    if ($files.Count -ge 2) {
        $targetSecond = Join-Path $gE (([string]$files[1].dest) -replace '/','\')
        # Lock the target file so swap cannot move it.
        $lock = [System.IO.File]::Open($targetSecond, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try {
            $rFail = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gE,'-ProjectRegistry',$projRegE,'-ModulesRegistry',$modRegE)
        } finally {
            $lock.Dispose()
        }
        Assert 'E2 injected failure causes non-zero exit' ($rFail.ExitCode -ne 0) "exit=$($rFail.ExitCode) out=$($rFail.Output)"
        # The first file may have been swapped then rolled back. Originals should be restored.
        $firstDest = Join-Path $gE (([string]$files[0].dest) -replace '/','\')
        $firstOk = (Test-Path -LiteralPath $firstDest) -and ((Hash-File $firstDest) -eq ([string]$files[0].sha256).ToUpperInvariant())
        Assert 'E3 first swapped file rolled back to original' $firstOk
        # Staging dir must be cleaned up even on failure (T070 repair).
        $stagingLeak = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter 'factory-update-factory-skills-*' -ErrorAction SilentlyContinue)
        Assert 'E4 no staging dir leaked after failed swap' ($stagingLeak.Count -eq 0) "leaked=$($stagingLeak.Count)"
    } else {
        Assert 'E2 injected failure causes non-zero exit' $true 'skipped (not enough files)'
        Assert 'E3 first swapped file rolled back to original' $true 'skipped'
    }

    # ========================================================================
    Write-Host 'F. uninstall refuses when another installed module requires it (unless -Force -Reason)'
    $gF = Join-Path $work 'global-F'
    New-Item -ItemType Directory -Force -Path $gF | Out-Null
    $modRegF = Join-Path $work 'modules-F.json'
    $projRegF = Join-Path $work 'projects-F.json'
    # install factory-commands (pulls factory-tools dependency closure)
    $rf = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-commands','-From',$repoRoot,'-GlobalRoot',$gF,'-ProjectRegistry',$projRegF,'-ModulesRegistry',$modRegF)
    Assert 'F1 setup install exits 0' ($rf.ExitCode -eq 0) "exit=$($rf.ExitCode) out=$($rf.Output)"
    # try uninstall factory-tools while factory-commands depends on it
    $rf2 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-tools','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gF,'-ProjectRegistry',$projRegF,'-ModulesRegistry',$modRegF)
    Assert 'F2 uninstall refused due to dependent' ($rf2.ExitCode -ne 0) "exit=$($rf2.ExitCode)"
    Assert 'F3 refusal mentions dependent/requires' ($rf2.Output -match 'required by' -or $rf2.Output -match 'factory-commands')
    $toolsStill = Test-Path -LiteralPath (Join-Path $gF 'tools\factory.ps1')
    Assert 'F4 factory-tools files still present after refusal' $toolsStill

    # force without reason should also refuse
    $rf3 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-tools','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gF,'-ProjectRegistry',$projRegF,'-ModulesRegistry',$modRegF,'-Force')
    Assert 'F5 -Force without -Reason refused' ($rf3.ExitCode -ne 0) "exit=$($rf3.ExitCode)"
    Assert 'F6 refusal mentions Reason' ($rf3.Output -match 'Reason')

    # force with reason succeeds
    $rf4 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-tools','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gF,'-ProjectRegistry',$projRegF,'-ModulesRegistry',$modRegF,'-Force','-Reason','test override')
    Assert 'F7 -Force -Reason allows uninstall' ($rf4.ExitCode -eq 0) "exit=$($rf4.ExitCode) out=$($rf4.Output)"
    $toolsGone = Test-Path -LiteralPath (Join-Path $gF 'tools\factory.ps1')
    Assert 'F8 factory-tools files removed' (-not $toolsGone)
    $toolsRecAfter = Get-InstalledModuleRecord -RegistryPath $modRegF -ScopeKey 'global' -ModuleName 'factory-tools'
    Assert 'F9 factory-tools registry entry removed' ($null -eq $toolsRecAfter)
    # commands still present (we only uninstalled tools)
    $cmdStill = Test-Path -LiteralPath (Join-Path $gF 'commands\pause.md')
    Assert 'F10 factory-commands files untouched' $cmdStill

    # ========================================================================
    Write-Host 'G. user-modified file refusal and never deleting foreign files'
    $gG = Join-Path $work 'global-G'
    New-Item -ItemType Directory -Force -Path $gG | Out-Null
    $modRegG = Join-Path $work 'modules-G.json'
    $projRegG = Join-Path $work 'projects-G.json'
    $rg = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gG,'-ProjectRegistry',$projRegG,'-ModulesRegistry',$modRegG)
    Assert 'G1 setup install exits 0' ($rg.ExitCode -eq 0) "exit=$($rg.ExitCode)"
    # modify an installed file
    $skillsManifestG = Read-Json (Join-Path $modulesRoot 'factory-skills\manifest.json')
    $firstSkill = Join-Path $gG (([string]$skillsManifestG.files[0].dest) -replace '/','\')
    Set-Content -LiteralPath $firstSkill -Value 'user modified' -Encoding UTF8
    # add a foreign file in the same dir
    $foreign = Join-Path (Split-Path -Parent $firstSkill) 'user-note.txt'
    Set-Content -LiteralPath $foreign -Value 'do not delete' -Encoding UTF8
    $rg2 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-skills','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gG,'-ProjectRegistry',$projRegG,'-ModulesRegistry',$modRegG)
    Assert 'G2 uninstall refused on modified file' ($rg2.ExitCode -ne 0) "exit=$($rg2.ExitCode)"
    Assert 'G3 refusal mentions hash mismatch/modified' ($rg2.Output -match 'modified' -or $rg2.Output -match 'hash mismatch')
    Assert 'G4 modified file preserved' ((Get-Content -LiteralPath $firstSkill -Raw).Trim() -eq 'user modified')
    Assert 'G5 foreign file preserved' (Test-Path -LiteralPath $foreign)

    # force with reason removes tracked files but keeps foreign
    $rg3 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-skills','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gG,'-ProjectRegistry',$projRegG,'-ModulesRegistry',$modRegG,'-Force','-Reason','intentional')
    Assert 'G6 force uninstall with reason exits 0' ($rg3.ExitCode -eq 0) "exit=$($rg3.ExitCode) out=$($rg3.Output)"
    Assert 'G7 foreign file still preserved after force uninstall' (Test-Path -LiteralPath $foreign)

    # ========================================================================
    Write-Host 'H. registry corrupt refusal and preservation of unrelated entries'
    $gH = Join-Path $work 'global-H'
    New-Item -ItemType Directory -Force -Path $gH | Out-Null
    $modRegH = Join-Path $work 'modules-H.json'
    $projRegH = Join-Path $work 'projects-H.json'
    # seed two modules
    $rh1 = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gH,'-ProjectRegistry',$projRegH,'-ModulesRegistry',$modRegH)
    Assert 'H1 seed skills exits 0' ($rh1.ExitCode -eq 0) "exit=$($rh1.ExitCode)"
    $rh2 = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-agents','-From',$repoRoot,'-GlobalRoot',$gH,'-ProjectRegistry',$projRegH,'-ModulesRegistry',$modRegH)
    Assert 'H2 seed agents exits 0' ($rh2.ExitCode -eq 0) "exit=$($rh2.ExitCode)"
    # corrupt registry
    Set-Content -LiteralPath $modRegH -Value '{broken' -Encoding UTF8
    $rh3 = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-commands','-From',$repoRoot,'-GlobalRoot',$gH,'-ProjectRegistry',$projRegH,'-ModulesRegistry',$modRegH)
    Assert 'H3 corrupt registry refused (fail closed)' ($rh3.ExitCode -ne 0) "exit=$($rh3.ExitCode)"
    Assert 'H4 error mentions corrupted registry' ($rh3.Output -match 'corrupted')

    # restore registry and verify unrelated entries preserved after another update
    # (rebuild a valid registry with both entries by re-seeding cleanly)
    Remove-Item -LiteralPath $modRegH -Force
    $gH2 = Join-Path $work 'global-H2'
    New-Item -ItemType Directory -Force -Path $gH2 | Out-Null
    $modRegH2 = Join-Path $work 'modules-H2.json'
    $projRegH2 = Join-Path $work 'projects-H2.json'
    $null = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gH2,'-ProjectRegistry',$projRegH2,'-ModulesRegistry',$modRegH2)
    $null = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-agents','-From',$repoRoot,'-GlobalRoot',$gH2,'-ProjectRegistry',$projRegH2,'-ModulesRegistry',$modRegH2)
    $beforeReg = Get-Content -LiteralPath $modRegH2 -Raw
    $null = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-commands','-From',$repoRoot,'-GlobalRoot',$gH2,'-ProjectRegistry',$projRegH2,'-ModulesRegistry',$modRegH2)
    $skillsRec = Get-InstalledModuleRecord -RegistryPath $modRegH2 -ScopeKey 'global' -ModuleName 'factory-skills'
    $agentsRec = Get-InstalledModuleRecord -RegistryPath $modRegH2 -ScopeKey 'global' -ModuleName 'factory-agents'
    $cmdRec = Get-InstalledModuleRecord -RegistryPath $modRegH2 -ScopeKey 'global' -ModuleName 'factory-commands'
    Assert 'H5 skills entry preserved after commands update' ($null -ne $skillsRec)
    Assert 'H6 agents entry preserved after commands update' ($null -ne $agentsRec)
    Assert 'H7 commands entry added' ($null -ne $cmdRec)

    # ========================================================================
    Write-Host 'I. harness.ps1 update alias forwards to factory update (parity)'
    $gI = Join-Path $work 'global-I'
    # Build a fake "live" engine target and a fake source repo engine dir
    $srcI = Join-Path $work 'src-I'
    $tgtI = Join-Path $work 'tgt-I\orchestration\harness'
    New-Item -ItemType Directory -Force -Path $srcI | Out-Null
    New-Item -ItemType Directory -Force -Path $tgtI | Out-Null
    # Copy real harness engine as both source and target base
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $tgtI -Recurse -Force
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $srcI -Recurse -Force
    # Make source differ
    Set-Content -LiteralPath (Join-Path $srcI 'README.md') -Value "updated readme`n" -Encoding UTF8
    $projI = New-TestProject 'proj-I'
    New-Board -ProjectPath $projI -TaskStatus 'Pending' -Paused $false
    $projRegI = Join-Path $work 'projects-I.json'
    $regI = [ordered]@{ version = 1; projects = @([ordered]@{ path = $projI; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($regI | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegI -Encoding UTF8
    $modRegI = Join-Path $work 'modules-I.json'

    # Run via harness alias
    $ri = Invoke-ScriptFile $harnessModule @('update','-Project',$projI,'-Source',$srcI,'-TargetDir',$tgtI,'-Registry',$projRegI)
    Assert 'I1 harness alias update exits 0' ($ri.ExitCode -eq 0) "exit=$($ri.ExitCode) out=$($ri.Output)"
    Assert 'I2 harness alias output indicates engine updated' ($ri.Output -match 'Engine updated')
    $readmeAfter = Get-Content -LiteralPath (Join-Path $tgtI 'README.md') -Raw
    Assert 'I3 file updated by alias' ($readmeAfter -match 'updated readme')
    $prevExists = Test-Path -LiteralPath (Join-Path $tgtI 'README.md.prev')
    Assert 'I4 .prev backup created by alias' $prevExists

    # Check mode parity via harness
    Set-Content -LiteralPath (Join-Path $srcI 'README.md') -Value "updated readme v2`n" -Encoding UTF8
    $ri2 = Invoke-ScriptFile $harnessModule @('update','-Project',$projI,'-Source',$srcI,'-TargetDir',$tgtI,'-Registry',$projRegI,'-Check')
    Assert 'I5 harness alias -Check exits 0' ($ri2.ExitCode -eq 0) "exit=$($ri2.ExitCode) out=$($ri2.Output)"
    Assert 'I6 harness alias -Check reports delta' ($ri2.Output -match 'differs' -and $ri2.Output -match 'no changes made')
    $readmeStill = Get-Content -LiteralPath (Join-Path $tgtI 'README.md') -Raw
    Assert 'I7 -Check did not change file' ($readmeStill -match 'updated readme' -and $readmeStill -notmatch 'v2')

    # ========================================================================
    Write-Host 'J. idempotent uninstall of missing entry'
    $gJ = Join-Path $work 'global-J'
    New-Item -ItemType Directory -Force -Path $gJ | Out-Null
    $modRegJ = Join-Path $work 'modules-J.json'
    $projRegJ = Join-Path $work 'projects-J.json'
    $rj = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-skills','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gJ,'-ProjectRegistry',$projRegJ,'-ModulesRegistry',$modRegJ)
    Assert 'J1 uninstall missing module is clean no-op (exit 0)' ($rj.ExitCode -eq 0) "exit=$($rj.ExitCode) out=$($rj.Output)"
    Assert 'J2 output indicates nothing to uninstall' ($rj.Output -match 'nothing to uninstall')

    # ========================================================================
    Write-Host 'K. DryRun for update and uninstall writes nothing'
    $gK = Join-Path $work 'global-K'
    New-Item -ItemType Directory -Force -Path $gK | Out-Null
    $modRegK = Join-Path $work 'modules-K.json'
    $projRegK = Join-Path $work 'projects-K.json'
    $rk = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gK,'-ProjectRegistry',$projRegK,'-ModulesRegistry',$modRegK,'-DryRun')
    Assert 'K1 update -DryRun exits 0' ($rk.ExitCode -eq 0) "exit=$($rk.ExitCode)"
    Assert 'K2 update -DryRun wrote no files' (@(Get-ChildItem -LiteralPath $gK -Recurse -Force -ErrorAction SilentlyContinue).Count -eq 0)
    Assert 'K3 update -DryRun did not create registry' (-not (Test-Path -LiteralPath $modRegK))
    # seed then dryrun uninstall
    $null = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gK,'-ProjectRegistry',$projRegK,'-ModulesRegistry',$modRegK)
    $beforeK = Get-FileMap $gK
    $rk2 = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-skills','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gK,'-ProjectRegistry',$projRegK,'-ModulesRegistry',$modRegK,'-DryRun')
    $afterK = Get-FileMap $gK
    Assert 'K4 uninstall -DryRun exits 0' ($rk2.ExitCode -eq 0) "exit=$($rk2.ExitCode)"
    $sameK = $true
    foreach ($k in $beforeK.Keys) { if (-not $afterK.ContainsKey($k) -or $afterK[$k] -ne $beforeK[$k]) { $sameK = $false } }
    foreach ($k in $afterK.Keys) { if (-not $beforeK.ContainsKey($k)) { $sameK = $false } }
    Assert 'K5 uninstall -DryRun changed nothing' $sameK

    # ========================================================================
    Write-Host 'L. projects registry untouched by module operations'
    $gL = Join-Path $work 'global-L'
    New-Item -ItemType Directory -Force -Path $gL | Out-Null
    $modRegL = Join-Path $work 'modules-L.json'
    $projRegL = Join-Path $work 'projects-L.json'
    $projRegContent = [ordered]@{ version = 1; projects = @([ordered]@{ path = 'C:\keep\me'; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($projRegContent | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegL -Encoding UTF8
    $beforeProj = Get-Content -LiteralPath $projRegL -Raw
    $null = Invoke-ScriptFile $factoryTool @('update','-Scope','global','-Module','factory-skills','-From',$repoRoot,'-GlobalRoot',$gL,'-ProjectRegistry',$projRegL,'-ModulesRegistry',$modRegL)
    $null = Invoke-ScriptFile $factoryTool @('uninstall','-Module','factory-skills','-Scope','global','-From',$repoRoot,'-GlobalRoot',$gL,'-ProjectRegistry',$projRegL,'-ModulesRegistry',$modRegL)
    $afterProj = Get-Content -LiteralPath $projRegL -Raw
    Assert 'L1 projects.json byte-identical after module ops' ($beforeProj -eq $afterProj)

    # ========================================================================
    Write-Host 'M. compat engine dry-run is plan-only (P10 regression, T070 repair)'
    $gM = Join-Path $work 'global-M'
    New-Item -ItemType Directory -Force -Path $gM | Out-Null
    $srcM = Join-Path $work 'src-M-engine'
    $tgtM = Join-Path $work 'tgt-M-engine'
    New-Item -ItemType Directory -Force -Path $srcM | Out-Null
    New-Item -ItemType Directory -Force -Path $tgtM | Out-Null
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $tgtM -Recurse -Force
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $srcM -Recurse -Force
    # make source differ so there is something to update
    Set-Content -LiteralPath (Join-Path $srcM 'README.md') -Value "DRYRUN changed readme`n" -Encoding UTF8
    $projM = New-TestProject 'proj-M'
    New-Board -ProjectPath $projM -TaskStatus 'Pending' -Paused $false
    $projRegM = Join-Path $work 'projects-M.json'
    $modRegM = Join-Path $work 'modules-M.json'
    $regM = [ordered]@{ version = 1; projects = @([ordered]@{ path = $projM; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($regM | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegM -Encoding UTF8
    $beforeM = Get-FileMap $tgtM
    $boardBeforeM = Get-Content -LiteralPath (Join-Path $projM '.harness\tasks.json') -Raw
    $journalBeforeM = Get-Content -LiteralPath (Join-Path $projM '.harness\journal.jsonl') -Raw
    $rM = Invoke-ScriptFile $factoryTool @('update','-Module','factory-core','-Scope','global','-From',$srcM,'-TargetDir',$tgtM,'-Project',$projM,'-ProjectRegistry',$projRegM,'-ModulesRegistry',$modRegM,'-DryRun')
    $afterM = Get-FileMap $tgtM
    Assert 'M1 compat dry-run exits 0' ($rM.ExitCode -eq 0) "exit=$($rM.ExitCode) out=$($rM.Output)"
    Assert 'M2 dry-run output indicates DRYRUN/plan' ($rM.Output -match 'DRYRUN' -and ($rM.Output -match 'no changes made' -or $rM.Output -match 'differs'))
    $sameM = $true
    foreach ($k in $beforeM.Keys) { if (-not $afterM.ContainsKey($k) -or $afterM[$k] -ne $beforeM[$k]) { $sameM = $false } }
    foreach ($k in $afterM.Keys) { if (-not $beforeM.ContainsKey($k)) { $sameM = $false } }
    Assert 'M3 target tree byte-identical before/after dry-run' $sameM
    $prevsM = @(Get-ChildItem -LiteralPath $tgtM -Recurse -Force -Filter '*.prev' -ErrorAction SilentlyContinue)
    Assert 'M4 no .prev files created by dry-run' ($prevsM.Count -eq 0) "prevs=$($prevsM.Count)"
    $stagingM = Test-Path -LiteralPath (Join-Path $tgtM 'update-staging')
    Assert 'M5 no staging dir left by dry-run' (-not $stagingM)
    Assert 'M6 modules registry not created by dry-run' (-not (Test-Path -LiteralPath $modRegM))
    $boardAfterM = Get-Content -LiteralPath (Join-Path $projM '.harness\tasks.json') -Raw
    $journalAfterM = Get-Content -LiteralPath (Join-Path $projM '.harness\journal.jsonl') -Raw
    Assert 'M7 board unchanged by dry-run' ($boardBeforeM -eq $boardAfterM)
    Assert 'M8 journal unchanged by dry-run' ($journalBeforeM -eq $journalAfterM)
    $readmeM = Get-Content -LiteralPath (Join-Path $tgtM 'README.md') -Raw
    Assert 'M9 target file content actually unchanged (README not rewritten)' ($readmeM -notmatch 'DRYRUN changed readme')

    # Also verify -Check still read-only on compat path (regression guard)
    $rM2 = Invoke-ScriptFile $factoryTool @('update','-Module','factory-core','-Scope','global','-From',$srcM,'-TargetDir',$tgtM,'-Project',$projM,'-ProjectRegistry',$projRegM,'-ModulesRegistry',$modRegM,'-Check')
    $afterM2 = Get-FileMap $tgtM
    $sameM2 = $true
    foreach ($k in $beforeM.Keys) { if (-not $afterM2.ContainsKey($k) -or $afterM2[$k] -ne $beforeM[$k]) { $sameM2 = $false } }
    Assert 'M10 compat -Check exits 0' ($rM2.ExitCode -eq 0) "exit=$($rM2.ExitCode)"
    Assert 'M11 compat -Check leaves target unchanged' $sameM2
    Assert 'M12 compat -Check did not create modules registry' (-not (Test-Path -LiteralPath $modRegM))

    # ========================================================================
    Write-Host 'N. update refusal exits 1 (not 2) on safe-boundary refusal (T070 repair)'
    $gN = Join-Path $work 'global-N'
    New-Item -ItemType Directory -Force -Path $gN | Out-Null
    $srcN = Join-Path $work 'src-N-engine'
    $tgtN = Join-Path $work 'tgt-N-engine'
    New-Item -ItemType Directory -Force -Path $srcN | Out-Null
    New-Item -ItemType Directory -Force -Path $tgtN | Out-Null
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $tgtN -Recurse -Force
    Copy-Item -Path (Join-Path $repoRoot 'modules\factory-core\engine\*') -Destination $srcN -Recurse -Force
    Set-Content -LiteralPath (Join-Path $srcN 'README.md') -Value "changed`n" -Encoding UTF8
    $projN = New-TestProject 'proj-N'
    New-Board -ProjectPath $projN -TaskStatus 'InProgress' -Paused $false
    $projRegN = Join-Path $work 'projects-N.json'
    $modRegN = Join-Path $work 'modules-N.json'
    $regN = [ordered]@{ version = 1; projects = @([ordered]@{ path = $projN; registeredAt = '2026-01-01T00:00:00Z' }) }
    ($regN | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $projRegN -Encoding UTF8
    $rN = Invoke-ScriptFile $factoryTool @('update','-Module','factory-core','-Scope','global','-From',$srcN,'-TargetDir',$tgtN,'-Project',$projN,'-ProjectRegistry',$projRegN,'-ModulesRegistry',$modRegN)
    Assert 'N1 safe-boundary refusal exits 1' ($rN.ExitCode -eq 1) "exit=$($rN.ExitCode) out=$($rN.Output)"
    Assert 'N2 refusal message present' ($rN.Output -match 'Safe boundary')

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
