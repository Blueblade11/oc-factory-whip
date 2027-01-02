#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the deterministic one-off project issue/board leak
    guard (#530 / T430): tools/project-scope-policy.ps1, tools/issue-target-guard.ps1
    and the harness.ps1 Add-Task/Claim-Task/Start-Task engine guard.

.DESCRIPTION
    P1-P6  project-scope-policy decide/mark/audit (ALLOW factory, DENY one-off,
           unregistered fail-closed, mark backup + canonical JSON, audit report,
           corrupt registry fail-closed).
    P7-P9  harness engine guard: add refusal on a oneOff-marked project with
           zero state/journal mutation; claim/start refusal; corrupt central
           registry fails closed for engine mutations.
    P10-P14 issue-target-guard: factory ALLOW, one-off DENY, unregistered DENY,
           missing/corrupt registry DENY, worktree-prefix ALLOW (dry-run only;
           gh is never invoked by these tests).
    P15-P16 mark requires explicit -RegistryPath (zero mutation, verifier T430
           blocker regression); decide/audit fall back to the canonical registry.
    P17-P20 T448 (#553) caller-context board isolation: cross-board add refusal
           with zero mutation, caller-override allow, engine self-root refusal
           (registry-independent), audit factory-remote push-leak flag.

    Every fixture lives under a fresh TEMP directory and is removed afterwards.
    Run with either edition:
      pwsh -NoProfile -File tools/project-scope-policy-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/project-scope-policy-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$policy = Join-Path $scriptDir 'project-scope-policy.ps1'
$issueGuard = Join-Path $scriptDir 'issue-target-guard.ps1'
$harness = Join-Path $scriptDir '..\modules\factory-core\engine\harness.ps1'
$passed = 0; $failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}
# Canonicalize TEMP: bare CI runners expose an 8.3 short path
# (C:\Users\RUNNER~1\AppData\Local\Temp) while .NET/Get-Item resolve it to the
# long form, so fixture paths must be canonical before they are compared with
# refusal messages and registry entries produced by child processes.
$work = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP ('oneoff-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$reg = Join-Path $work 'projects.json'
$factory = Join-Path $work 'factory'
$oneOff = Join-Path $work 'oneoff-project'
$unreg = Join-Path $work 'unregistered-project'
New-Item -ItemType Directory -Path $factory, $oneOff, $unreg -Force | Out-Null
$exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
try {
    $regJson = @{ version = 1; projects = @(
        @{ path = $factory; registeredAt = '2026-12-23T00:00:00Z'; oneOff = $false; issueTarget = 'Blueblade11/oc-factory-whip' },
        @{ path = $oneOff; registeredAt = '2026-12-23T00:00:00Z'; oneOff = $true; issueTarget = $null }
    ) } | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($reg, $regJson, (New-Object System.Text.UTF8Encoding($false)))

    function Invoke-Policy([hashtable]$p) {
        $all = @{}
        $all['RegistryPath'] = $reg; $all['FactoryRoot'] = $factory
        foreach ($k in $p.Keys) { $all[$k] = $p[$k] }
        return (& $policy @all 2>&1 | Out-String)
    }
    function Invoke-IssueGuard([hashtable]$p) {
        $all = @{ RegistryPath = $reg }
        foreach ($k in $p.Keys) { $all[$k] = $p[$k] }
        $out = (& $issueGuard @all 2>&1 | Out-String)
        return [pscustomobject]@{ Out = $out; Code = $LASTEXITCODE }
    }

    # --- P1-P6: project-scope-policy ---
    $d1 = Invoke-Policy @{ Action = 'decide'; Project = $factory; Intent = 'create-issue' }
    $d1b = Invoke-Policy @{ Action = 'decide'; Project = $factory; Intent = 'add-board-task' }
    Assert 'P1 factory ALLOW create-issue + add-board-task' ($d1 -match '\[ALLOW\]' -and $d1b -match '\[ALLOW\]') "$d1 | $d1b"

    $d2 = Invoke-Policy @{ Action = 'decide'; Project = $oneOff; Intent = 'create-issue' }
    $d2b = Invoke-Policy @{ Action = 'decide'; Project = $oneOff; Intent = 'add-board-task' }
    Assert 'P2 oneOff DENY create-issue + add-board-task' ($d2 -match '\[DENY\]' -and $d2 -match 'oneOff' -and $d2b -match '\[DENY\]') "$d2 | $d2b"

    $d3 = Invoke-Policy @{ Action = 'decide'; Project = $unreg; Intent = 'create-issue' }
    Assert 'P3 unregistered project fails closed' ($d3 -match '\[DENY\]' -and $d3 -match 'registered=') $d3

    $out4 = Invoke-Policy @{ Action = 'mark'; Project = $unreg; OneOff = $true }
    $j4 = Get-Content $reg -Raw | ConvertFrom-Json
    $e4 = @($j4.projects | Where-Object { $_.path -eq $unreg })[0]
    Assert 'P4 mark sets oneOff=true + issueTarget=null + backup' (
        $out4 -match 'marked oneOff=true' -and $e4.oneOff -eq $true -and $null -eq $e4.issueTarget -and
        @(Get-ChildItem -Path $work -Filter 'projects.json.bak-*').Count -ge 1) $out4
    $raw = [System.IO.File]::ReadAllText($reg)
    Assert 'P4b canonical LF/no BOM' (-not $raw.Contains("`r") -and [System.Text.Encoding]::UTF8.GetBytes($raw)[0] -ne 0xEF)

    $a5 = Invoke-Policy @{ Action = 'audit'; Json = $true }
    $j5 = $a5 | ConvertFrom-Json
    Assert 'P5 audit total=3 oneOffCount=2' ($j5.total -eq 3 -and $j5.oneOffCount -eq 2) $a5

    [System.IO.File]::WriteAllText($reg, '{not json', (New-Object System.Text.UTF8Encoding($false)))
    $d6 = ''
    try { $d6 = Invoke-Policy @{ Action = 'decide'; Project = $factory; Intent = 'create-issue' } } catch { $d6 = $_.Exception.Message }
    Assert 'P6 corrupt registry fails closed (policy tool)' ($d6 -match 'Corrupt project registry') $d6
    [System.IO.File]::WriteAllText($reg, $regJson, (New-Object System.Text.UTF8Encoding($false)))

    # --- P7-P9: harness engine guard ---
    $env:OPENCODE_FACTORY_PROJECT_REGISTRY = $reg
    try {
        # P7: add on the oneOff-marked project (same dir the registry marks) is refused
        & $exe -NoProfile -ExecutionPolicy Bypass -File $harness init -Project $oneOff | Out-Null
        $beforeTasks = [System.IO.File]::ReadAllText((Join-Path $oneOff '.harness\tasks.json'))
        $beforeJournal = [System.IO.File]::ReadAllText((Join-Path $oneOff '.harness\journal.jsonl'))
        $o7 = ''
        try { $o7 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness add -Project $oneOff -Title 'leaked one-off task' 2>&1 | Out-String }
        catch { $o7 = $_.Exception.Message }
        # PowerShell host formatting can wrap long thrown messages mid-path;
        # collapse whitespace before matching the canonical fixture path.
        $o7Flat = ($o7 -replace '(?m)^\s*\|\s*', '') -replace '\s+', ' '
        Assert 'P7 harness add refuses one-off project' ($o7 -match 'ONE-OFF PROJECT REFUSAL' -and $o7Flat -match [regex]::Escape($oneOff)) $o7
        Assert 'P7b zero state/journal mutation' (
            ([System.IO.File]::ReadAllText((Join-Path $oneOff '.harness\tasks.json')) -eq $beforeTasks) -and
            ([System.IO.File]::ReadAllText((Join-Path $oneOff '.harness\journal.jsonl')) -eq $beforeJournal))

        # P8: claim and start on the oneOff-marked project are refused (guard is first statement)
        $o8 = ''
        try { $o8 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness claim -Project $oneOff -Id T001 2>&1 | Out-String }
        catch { $o8 = $_.Exception.Message }
        $o8b = ''
        try { $o8b = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness start -Project $oneOff -Id T001 2>&1 | Out-String }
        catch { $o8b = $_.Exception.Message }
        Assert 'P8 harness claim+start refuse one-off project' (
            $o8 -match 'ONE-OFF PROJECT REFUSAL' -and $o8b -match 'ONE-OFF PROJECT REFUSAL') "$o8 | $o8b"

        # P9: corrupt central registry fails closed for engine mutations (even unregistered projects)
        & $exe -NoProfile -ExecutionPolicy Bypass -File $harness init -Project $unreg | Out-Null
        [System.IO.File]::WriteAllText($reg, '{not json', (New-Object System.Text.UTF8Encoding($false)))
        $o9 = ''
        try { $o9 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness add -Project $unreg -Title 'x' 2>&1 | Out-String }
        catch { $o9 = $_.Exception.Message }
        Assert 'P9 engine fails closed on corrupt registry' ($o9 -match 'ONE-OFF PROJECT GUARD' -and $o9 -match 'corrupt') $o9
        [System.IO.File]::WriteAllText($reg, $regJson, (New-Object System.Text.UTF8Encoding($false)))
    }
    finally { Remove-Item Env:\OPENCODE_FACTORY_PROJECT_REGISTRY -ErrorAction SilentlyContinue }

    # --- P10-P14: issue-target-guard (dry-run only; gh never invoked) ---
    $g10 = Invoke-IssueGuard @{ Project = $factory; Title = 't'; DryRun = $true }
    Assert 'P10 issue-target-guard ALLOW factory (dry-run)' ($g10.Code -eq 0 -and $g10.Out -match '\[ALLOW\]') "$($g10.Out) code=$($g10.Code)"

    $g11 = Invoke-IssueGuard @{ Project = $oneOff; Title = 't'; DryRun = $true }
    Assert 'P11 issue-target-guard DENY one-off' ($g11.Code -eq 2 -and $g11.Out -match '\[DENY\]' -and $g11.Out -match 'oneOff=true') "$($g11.Out) code=$($g11.Code)"

    $fresh = Join-Path $work 'fresh-unregistered'
    $g12 = Invoke-IssueGuard @{ Project = $fresh; Title = 't'; DryRun = $true }
    Assert 'P12 issue-target-guard DENY unregistered (fail closed)' ($g12.Code -eq 2 -and $g12.Out -match 'not registered') "$($g12.Out) code=$($g12.Code)"

    $g13a = Invoke-IssueGuard @{ Project = $factory; Title = 't'; DryRun = $true; RegistryPath = (Join-Path $work 'missing.json') }
    [System.IO.File]::WriteAllText($reg, '{not json', (New-Object System.Text.UTF8Encoding($false)))
    $g13b = Invoke-IssueGuard @{ Project = $factory; Title = 't'; DryRun = $true }
    Assert 'P13 issue-target-guard DENY missing + corrupt registry' ($g13a.Code -eq 2 -and $g13a.Out -match 'registry missing' -and $g13b.Code -eq 2 -and $g13b.Out -match 'corrupt') "$($g13a.Out) | $($g13b.Out)"
    [System.IO.File]::WriteAllText($reg, $regJson, (New-Object System.Text.UTF8Encoding($false)))

    $toolRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
    $g14 = Invoke-IssueGuard @{ Project = ($toolRoot + '.worktrees\feat-1'); Title = 't'; DryRun = $true }
    Assert 'P14 issue-target-guard ALLOW worktree prefix (unregistered)' ($g14.Code -eq 0 -and $g14.Out -match '\[ALLOW\]') "$($g14.Out) code=$($g14.Code)"

    # --- P15-P16: mark requires explicit -RegistryPath; decide/audit default to canonical ---
    $regHashBefore = (Get-FileHash -LiteralPath $reg -Algorithm SHA256).Hash
    $bakBefore = @(Get-ChildItem -LiteralPath $work -Filter 'projects.json.bak-*' -ErrorAction SilentlyContinue).Count
    $m15 = ''; $m15Out = ''
    try { $m15Out = (& $policy -Action mark -Project $oneOff -OneOff -FactoryRoot $factory 2>&1 | Out-String) } catch { $m15 = "$_" }
    $regHashAfter = (Get-FileHash -LiteralPath $reg -Algorithm SHA256).Hash
    $bakAfter = @(Get-ChildItem -LiteralPath $work -Filter 'projects.json.bak-*' -ErrorAction SilentlyContinue).Count
    Assert 'P15 mark without -RegistryPath throws + zero registry mutation' (
        ($m15 -match 'mark requires explicit -RegistryPath' -or $m15Out -match 'mark requires explicit -RegistryPath') -and
        $regHashBefore -eq $regHashAfter -and $bakBefore -eq $bakAfter
    ) "$m15 | $m15Out hashBefore=$regHashBefore hashAfter=$regHashAfter baks=$bakBefore->$bakAfter"

    $canonDir = Join-Path $work 'canon\.config\opencode\orchestration\state'
    New-Item -ItemType Directory -Path $canonDir -Force | Out-Null
    $canonReg = Join-Path $canonDir 'projects.json'
    $canonJson = @{ version = 1; projects = @(
        @{ path = $factory; registeredAt = '2026-12-23T00:00:00Z'; oneOff = $true; issueTarget = $null }
    ) } | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($canonReg, $canonJson, (New-Object System.Text.UTF8Encoding($false)))
    $oldProfile = $env:USERPROFILE
    try {
        $env:USERPROFILE = Join-Path $work 'canon'
        $a16 = (& $policy -Action audit -Json -FactoryRoot $factory 2>&1 | Out-String)
        $d16 = (& $policy -Action decide -Project $factory -Intent create-issue -FactoryRoot $factory 2>&1 | Out-String)
    } finally { $env:USERPROFILE = $oldProfile }
    $j16 = $null
    try { $j16 = $a16 | ConvertFrom-Json } catch { }
    Assert 'P16 decide/audit default to canonical registry (USERPROFILE redirect)' (
        $null -ne $j16 -and $j16.total -eq 1 -and $j16.oneOffCount -eq 1 -and $d16 -match '\[DENY\]'
    ) "$a16 | $d16"

    # --- P17-P20: T448 (#553) caller-context board isolation + push-leak audit ---
    $env:OPENCODE_FACTORY_PROJECT_REGISTRY = $reg
    try {
        $regTarget = Join-Path $work 'registered-target'
        New-Item -ItemType Directory -Path $regTarget -Force | Out-Null
        $regObj = Get-Content $reg -Raw | ConvertFrom-Json
        $regObj.projects += [pscustomobject]@{ path = $regTarget; registeredAt = '2026-12-23T00:00:00Z'; oneOff = $false }
        [System.IO.File]::WriteAllText($reg, ($regObj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        & $exe -NoProfile -ExecutionPolicy Bypass -File $harness init -Project $regTarget | Out-Null
        $beforeTasks17 = [System.IO.File]::ReadAllText((Join-Path $regTarget '.harness\tasks.json'))
        $o17 = ''
        try { $o17 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness add -Project $regTarget -Title 'cross-board leak' 2>&1 | Out-String }
        catch { $o17 = $_.Exception.Message }
        Assert 'P17 engine refuses cross-board add (caller != registered target)' (
            ($o17 -match 'BOARD ISOLATION REFUSAL') -and
            ([System.IO.File]::ReadAllText((Join-Path $regTarget '.harness\tasks.json')) -eq $beforeTasks17)) $o17

        # P18: explicit caller override (hermetic dispatch/tests only) allows same-project add
        $env:OPENCODE_FACTORY_CALLER = $regTarget
        $prevOpenCodeSessionId18 = $env:OPENCODE_SESSION_ID
        $env:OPENCODE_SESSION_ID = 'project-scope-policy-tests-suite'
        try {
            $o18 = ''
            try { $o18 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness add -Project $regTarget -Title 'local task' 2>&1 | Out-String }
            catch { $o18 = $_.Exception.Message }
        } finally { Remove-Item Env:\OPENCODE_FACTORY_CALLER -ErrorAction SilentlyContinue; $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId18 }
        Assert 'P18 caller override allows same-project add (hermetic)' (
            (-not $o18.Contains('REFUSAL')) -and ($o18 -match 'T001')) $o18

        # P19: engine self-root - the engine repo board refuses a non-factory caller
        # registry-independently (caller override points at a TEMP dir). Hermetic
        # (T1171): board state is isolated to a TEMP -StateRoot (never the repo's
        # .harness mirror) and -AllowLinkedWorktree lets the probe run from a
        # linked worktree; the board-isolation refusal still fires before any
        # write. The assertion flattens the error formatter wrapping so it is
        # independent of console width (T1160).
        $toolRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
        $p19State = Join-Path $work 'engine-state'
        if (-not (Test-Path -LiteralPath (Join-Path $p19State 'tasks.json'))) {
            & $exe -NoProfile -ExecutionPolicy Bypass -File $harness init -Project $toolRoot -StateRoot $p19State -AllowLinkedWorktree | Out-Null
        }
        $beforeTasks19 = [System.IO.File]::ReadAllText((Join-Path $p19State 'tasks.json'))
        $env:OPENCODE_FACTORY_CALLER = $unreg
        try {
            $o19 = ''
            try { $o19 = & $exe -NoProfile -ExecutionPolicy Bypass -File $harness add -Project $toolRoot -StateRoot $p19State -AllowLinkedWorktree -Title 'self-root probe' 2>&1 | Out-String }
            catch { $o19 = $_.Exception.Message }
        } finally { Remove-Item Env:\OPENCODE_FACTORY_CALLER -ErrorAction SilentlyContinue }
        # T1160 (#665): PowerShell's exception formatter wraps long messages
        # mid-phrase and prefixes each continuation line with '|', so on long
        # (e.g. worktree) paths the refusal text can split 'engine repo board'
        # across lines and break a raw -match. The refusal behaviour itself is
        # unchanged; strip the formatting prefixes, flatten whitespace, match.
        $o19Flat = (($o19 -split '\r?\n' | ForEach-Object { $_ -replace '^\s*\|?\s?', '' }) -join ' ') -replace '\s+', ' '
        Assert 'P19 engine self-root refuses non-factory caller (registry-independent)' (
            ($o19Flat -match 'BOARD ISOLATION REFUSAL') -and ($o19Flat -match 'engine repo board') -and
            ([System.IO.File]::ReadAllText((Join-Path $p19State 'tasks.json')) -eq $beforeTasks19)) $o19

        # P20: audit flags a registered non-factory workspace whose git origin points
        # at the factory repo (push-leak); the factory itself is never flagged
        $leaky = Join-Path $work 'leaky-workspace'
        New-Item -ItemType Directory -Path $leaky -Force | Out-Null
        & git -C $leaky init 2>&1 | Out-Null
        & git -C $leaky remote add origin 'https://github.com/Blueblade11/oc-factory-whip.git' 2>&1 | Out-Null
        $regObj2 = Get-Content $reg -Raw | ConvertFrom-Json
        $regObj2.projects += [pscustomobject]@{ path = $leaky; registeredAt = '2026-12-23T00:00:00Z'; oneOff = $false }
        [System.IO.File]::WriteAllText($reg, ($regObj2 | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        $a20 = Invoke-Policy @{ Action = 'audit'; Json = $true }
        $j20 = $a20 | ConvertFrom-Json
        $leakRow = @($j20.projects | Where-Object { $_.path -eq $leaky })[0]
        $factoryRow = @($j20.projects | Where-Object { $_.path -eq $factory })[0]
        Assert 'P20 audit flags factory-remote leak on non-factory workspace; factory not flagged' (
            ($null -ne $leakRow -and $leakRow.factoryRemoteLeak -eq $true) -and
            ($null -ne $factoryRow -and $factoryRow.factoryRemoteLeak -eq $false) -and
            ($j20.factoryRemoteLeakCount -eq 1)) $a20
    }
    finally { Remove-Item Env:\OPENCODE_FACTORY_PROJECT_REGISTRY -ErrorAction SilentlyContinue }
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
