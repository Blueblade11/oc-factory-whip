#Requires -Version 5.1
<#
.SYNOPSIS
    Fast local pre-push gate reusing tools/select-ci-scope.ps1 (T1007 / issue #978).

.DESCRIPTION
    Computes the changed-path scope for the commits about to be pushed, then
    runs only the scoped checks locally before `git push` (parity with the CI
    `changes` + `preflight` + `selftest` jobs, minutes-scale feedback -> local):

      drift            tools/root-module-drift-guard.ps1   ALWAYS (manifest + drift)
      syntax           tools/syntax-guard.ps1              changed .ps1
      docs_lint        tools/docs-linter.ps1               any changed .md
      harness_tests    orchestration/harness/harness-tests.ps1   scope.harness
      module_layout    tools/module-layout-tests.ps1       scope.module_layout
      targeted_tools   tools/check.ps1 -ChangedFiles ...   scope.targeted_tools
      companions       optional sibling lints, run when the tool is present:
                       tools/anti-cheat-lint.ps1      (#979, diff row 2)
                       tools/min-tests-floor.ps1      (#980, diff row 4)
                       tools/push-pii-scrub-scan.ps1  (#953, PII/secret scan)

    Fail-closed:
      * An unknown .ps1 path makes select-ci-scope set full_fallback, which
        selects every step (drift + syntax + docs_lint + harness + module_layout
        + targeted_tools + companions).
      * If the git base cannot be resolved, or the selector cannot be loaded,
        the gate forces the same full fallback (never silently passes).
      * A selected step whose script is missing is an error (exit 2).
      * A present companion that exits non-zero fails the gate.

    Git hook contract (NOT wired here; .githooks/pre-push is owned by #953):
      the future .githooks/pre-push should call
        pwsh -NoProfile -File tools/prepush.ps1
      and propagate its exit code (0 = allow push, non-zero = block push).
      The tool reads no stdin; it derives the range from -BaseRef, else the
      branch upstream (@{u}), else origin/main. When the base cannot be
      resolved it runs the full fallback.

    Usage:
      pwsh -NoProfile -File tools/prepush.ps1
      pwsh -NoProfile -File tools/prepush.ps1 -BaseRef origin/main
      pwsh -NoProfile -File tools/prepush.ps1 -Paths tools/foo.ps1,docs/x.md -Plan -Json
      pwsh -NoProfile -File tools/prepush.ps1 -PathFile changed.txt -Plan

    Exit codes: 0 = all selected checks passed; 1 = a check failed;
                2 = usage/IO error (bad root, missing selector/required script).

    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Deterministic,
    read-only (never commits, pushes, or rewrites files).
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$BaseRef = '',
    [string[]]$Paths = @(),
    [string]$PathFile = '',
    [string]$SelectorPath = '',
    [switch]$Plan,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:PrepushedScriptDir = $PSScriptRoot
$script:PrepushedInvokedDirectly = ($MyInvocation.InvocationName -ne '.')

# Optional sibling lints (owned by other tasks). Present -> run; absent -> skip.
$script:PrepushedCompanions = @(
    [ordered]@{ Step = 'companion_anti_cheat'; RelPath = 'tools\anti-cheat-lint.ps1'; Owner = '#979' },
    [ordered]@{ Step = 'companion_min_tests'; RelPath = 'tools\min-tests-floor.ps1'; Owner = '#980' },
    [ordered]@{ Step = 'companion_secret_scan'; RelPath = 'tools\push-pii-scrub-scan.ps1'; Owner = '#953' }
)

# ---------------------------------------------------------------- helpers

function Resolve-PrepushRepoRoot {
    param(
        [string]$Root = '',
        [string]$ScriptDir = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($Root)) { return [System.IO.Path]::GetFullPath($Root) }
    if ([string]::IsNullOrWhiteSpace($ScriptDir)) { $ScriptDir = $script:PrepushedScriptDir }
    if ([string]::IsNullOrWhiteSpace($ScriptDir)) { $ScriptDir = $PSScriptRoot }
    # module tree: <repo>/modules/factory-tools/tools -> <repo>
    # live install: <root>/tools -> <root>
    $root = Split-Path -Parent $ScriptDir
    if (-not (Test-Path -LiteralPath (Join-Path $root 'modules'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'modules')) { $root = $candidate }
    }
    return [System.IO.Path]::GetFullPath($root)
}

function Get-PrepushScopeFlag {
    param($Scope, [string]$Name)
    if ($null -eq $Scope) { return $false }
    if ($Scope -is [System.Collections.IDictionary]) {
        if ($Scope.Contains($Name)) { return [bool]$Scope[$Name] }
        return $false
    }
    $prop = $Scope.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $false }
    return [bool]$prop.Value
}

function Get-PrepushPlan {
    <#
    .SYNOPSIS
        Pure selection function: scope + changed paths -> ordered step plan.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowNull()][object]$Scope,
        [string[]]$ChangedPaths = @(),
        [switch]$ForceFullFallback,
        [string]$FullFallbackReason = ''
    )
    $norm = @()
    foreach ($p in @($ChangedPaths)) {
        if ($null -eq $p) { continue }
        $t = ([string]$p).Trim()
        if ($t) { $norm += $t }
    }
    $scopeFallback = Get-PrepushScopeFlag $Scope 'full_fallback'
    $full = [bool]$ForceFullFallback -or $scopeFallback
    $reasonText = ''
    if ($ForceFullFallback) { $reasonText = $FullFallbackReason }
    elseif ($scopeFallback) { $reasonText = 'unknown .ps1 path -> full fallback' }

    $harness = $full -or (Get-PrepushScopeFlag $Scope 'harness')
    $moduleLayout = $full -or (Get-PrepushScopeFlag $Scope 'module_layout')
    $targeted = $full -or (Get-PrepushScopeFlag $Scope 'targeted_tools')

    $ps1 = @($norm | Where-Object { $_.ToLowerInvariant().EndsWith('.ps1') })
    $md = @($norm | Where-Object { $_.ToLowerInvariant().EndsWith('.md') })

    $steps = @()
    $steps += [ordered]@{
        name = 'drift'; selected = $true; optional = $false
        reason = 'always: module manifest + root-module drift'
    }

    $syntaxSelected = ($ps1.Count -gt 0) -or $full
    if ($syntaxSelected) {
        if ($ps1.Count -gt 0) { $syntaxReason = ('changed .ps1 ({0})' -f $ps1.Count) }
        else { $syntaxReason = 'full fallback: whole-tree syntax scan' }
    }
    else { $syntaxReason = 'no changed .ps1' }
    $steps += [ordered]@{ name = 'syntax'; selected = $syntaxSelected; optional = $false; reason = $syntaxReason }

    $docsSelected = ($md.Count -gt 0) -or $full
    if ($docsSelected) {
        if ($md.Count -gt 0) { $docsReason = ('changed .md ({0})' -f $md.Count) }
        else { $docsReason = 'full fallback' }
    }
    else { $docsReason = 'no changed .md' }
    $steps += [ordered]@{ name = 'docs_lint'; selected = $docsSelected; optional = $false; reason = $docsReason }

    $steps += [ordered]@{
        name = 'harness_tests'; selected = $harness; optional = $false
        reason = $(if ($harness) { if ($full) { 'full fallback' } else { 'scope.harness' } } else { 'scope.harness false' })
    }
    $steps += [ordered]@{
        name = 'module_layout_tests'; selected = $moduleLayout; optional = $false
        reason = $(if ($moduleLayout) { if ($full) { 'full fallback' } else { 'scope.module_layout' } } else { 'scope.module_layout false' })
    }
    $steps += [ordered]@{
        name = 'targeted_tools'; selected = $targeted; optional = $false
        reason = $(if ($targeted) { if ($full) { 'full fallback' } else { 'scope.targeted_tools' } } else { 'scope.targeted_tools false' })
    }
    foreach ($c in $script:PrepushedCompanions) {
        $steps += [ordered]@{
            name = $c.Step; selected = $true; optional = $true
            reason = ('companion lint {0} ({1}); skipped when not present' -f $c.RelPath.Replace('\', '/'), $c.Owner)
        }
    }

    return [ordered]@{
        full_fallback = [bool]$full
        fallback_reason = $reasonText
        steps = $steps
    }
}

function Invoke-PrepushGit {
    param([string]$RepoRoot, [string[]]$Arguments = @())
    try {
        $out = & git -C $RepoRoot @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 1 }
        return [pscustomobject]@{ ExitCode = [int]$code; Output = $out }
    }
    catch {
        return [pscustomobject]@{ ExitCode = 127; Output = $_.Exception.Message }
    }
}

function Get-PrepushChangedPaths {
    param(
        [string]$RepoRoot,
        [string]$BaseRef = ''
    )
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($BaseRef)) { $candidates = @($BaseRef) }
    else { $candidates = @('@{u}', 'origin/main') }
    foreach ($ref in $candidates) {
        $verify = Invoke-PrepushGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', ($ref + '^{commit}'))
        if ($verify.ExitCode -ne 0) { continue }
        $diff = Invoke-PrepushGit -RepoRoot $RepoRoot -Arguments @('diff', '--name-only', ($ref + '...HEAD'))
        if ($diff.ExitCode -ne 0) { continue }
        $list = @($diff.Output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
        return [pscustomobject]@{ Ok = $true; Paths = $list; BaseRef = $ref; Error = '' }
    }
    return [pscustomobject]@{
        Ok = $false; Paths = @(); BaseRef = ''
        Error = ('no usable git base ref (tried: {0})' -f ($candidates -join ', '))
    }
}

function Invoke-PrepushProcess {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments = @()
    )
    $hostExe = (Get-Process -Id $PID).Path
    $out = ''
    $code = 1
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $out = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @Arguments 2>&1 | Out-String)
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 1 }
    }
    catch {
        $out = ($out + [Environment]::NewLine + $_.Exception.Message)
        $code = 1
    }
    $sw.Stop()
    return [pscustomobject]@{ ExitCode = [int]$code; Output = [string]$out; DurationMs = [int]$sw.ElapsedMilliseconds }
}

function Get-PrepushOutputTail {
    param([string]$Text, [int]$Lines = 25)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $all = @($Text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($all.Count -le $Lines) { return ($all -join [Environment]::NewLine) }
    return (($all | Select-Object -Last $Lines) -join [Environment]::NewLine)
}

function Invoke-PrepushGate {
    param(
        [string]$RepoRoot = '',
        [string]$BaseRef = '',
        [string[]]$Paths = @(),
        [string]$PathFile = '',
        [string]$SelectorPath = '',
        [switch]$Plan,
        [switch]$Json
    )
    $root = Resolve-PrepushRepoRoot -Root $RepoRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return [ordered]@{
            ok = $false; exit_code = 2; plan = [bool]$Plan; repo_root = $root
            error = ('repo root not found: {0}' -f $root)
        }
    }
    if (-not $SelectorPath) { $SelectorPath = Join-Path $root 'tools\select-ci-scope.ps1' }
    if (-not (Test-Path -LiteralPath $SelectorPath -PathType Leaf)) {
        return [ordered]@{
            ok = $false; exit_code = 2; plan = [bool]$Plan; repo_root = $root
            selector = $SelectorPath
            error = ('select-ci-scope not found: {0} (fail closed)' -f $SelectorPath)
        }
    }

    # --- changed paths -------------------------------------------------------
    $changed = @()
    $baseUsed = ''
    $forceFull = $false
    $forceReason = ''
    if ($PathFile) {
        if (-not (Test-Path -LiteralPath $PathFile -PathType Leaf)) {
            return [ordered]@{
                ok = $false; exit_code = 2; plan = [bool]$Plan; repo_root = $root
                error = ('path file not found: {0}' -f $PathFile)
            }
        }
        $changed = @(Get-Content -LiteralPath $PathFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ([string]$_).Trim() })
        $baseUsed = '(pathfile)'
    }
    elseif (@($Paths).Count -gt 0) {
        $changed = @($Paths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ([string]$_).Trim() })
        $baseUsed = '(paths)'
    }
    else {
        $gitInfo = Get-PrepushChangedPaths -RepoRoot $root -BaseRef $BaseRef
        if ($gitInfo.Ok) {
            $changed = @($gitInfo.Paths)
            $baseUsed = $gitInfo.BaseRef
        }
        else {
            $forceFull = $true
            $forceReason = ('git base unresolved -> full fallback ({0})' -f $gitInfo.Error)
            $baseUsed = '(unresolved)'
        }
    }

    # --- scope via tools/select-ci-scope.ps1 (the CI classifier) -----------
    $scope = $null
    try {
        . $SelectorPath
        $getScope = Get-Command -Name 'Get-CiScope' -ErrorAction SilentlyContinue
        if ($null -eq $getScope) { throw 'Get-CiScope not exported by selector' }
        $scope = Get-CiScope -InputPaths $changed
    }
    catch {
        $scope = $null
        if (-not $forceFull) {
            $forceFull = $true
            $forceReason = ('selector failed -> full fallback ({0})' -f $_.Exception.Message)
        }
    }

    $planResult = Get-PrepushPlan -Scope $scope -ChangedPaths $changed -ForceFullFallback:$forceFull -FullFallbackReason $forceReason
    $full = [bool]$planResult.full_fallback

    $result = [ordered]@{
        ok = $true
        exit_code = 0
        plan = [bool]$Plan
        repo_root = $root
        base_ref = $baseUsed
        full_fallback = $full
        fallback_reason = $planResult.fallback_reason
        scope = [ordered]@{
            harness = [bool](Get-PrepushScopeFlag $scope 'harness')
            module_layout = [bool](Get-PrepushScopeFlag $scope 'module_layout')
            targeted_tools = [bool](Get-PrepushScopeFlag $scope 'targeted_tools')
            dispatch = [bool](Get-PrepushScopeFlag $scope 'dispatch')
            docs_only = [bool](Get-PrepushScopeFlag $scope 'docs_only')
            full_fallback = [bool](Get-PrepushScopeFlag $scope 'full_fallback')
        }
        changed_paths = @($changed)
        steps = @()
        error = ''
    }

    $ps1Changed = @($changed | Where-Object { $_.ToLowerInvariant().EndsWith('.ps1') })
    $stepResults = @()

    if ($Plan) {
        foreach ($s in @($planResult.steps)) {
            $status = 'skipped'
            if ($s.selected) { $status = 'planned' }
            $stepResults += [ordered]@{
                name = $s.name; status = $status; selected = [bool]$s.selected
                optional = [bool]$s.optional; exit_code = $null; duration_ms = 0; detail = $s.reason
            }
        }
        $result.steps = $stepResults
        return $result
    }

    # --- execution ------------------------------------------------------------
    $failed = $false
    $sawError = $false
    foreach ($s in @($planResult.steps)) {
        if (-not $s.selected) {
            $stepResults += [ordered]@{
                name = $s.name; status = 'skipped'; selected = $false; optional = [bool]$s.optional
                exit_code = $null; duration_ms = 0; detail = $s.reason
            }
            continue
        }
        if ($failed) {
            $stepResults += [ordered]@{
                name = $s.name; status = 'skipped'; selected = $true; optional = [bool]$s.optional
                exit_code = $null; duration_ms = 0; detail = 'not run: earlier step failed'
            }
            continue
        }

        $entry = $null
        switch ($s.name) {
            'drift' {
                $scriptPath = Join-Path $root 'tools\root-module-drift-guard.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                else {
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @()
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            'syntax' {
                $scriptPath = Join-Path $root 'tools\syntax-guard.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                elseif ($ps1Changed.Count -gt 0) {
                    $totalMs = 0
                    $aggCode = 0
                    $aggOut = ''
                    $checked = 0
                    foreach ($rel in $ps1Changed) {
                        $fullPath = Join-Path $root ($rel -replace '/', '\')
                        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }
                        $checked++
                        $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @('-File', $fullPath)
                        $totalMs += $r.DurationMs
                        $aggOut = ($aggOut + $r.Output + [Environment]::NewLine)
                        if ($r.ExitCode -ne 0) { $aggCode = $r.ExitCode; break }
                    }
                    $entry = [ordered]@{ name = $s.name; status = $(if ($aggCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $aggCode; duration_ms = $totalMs; detail = $(if ($aggCode -eq 0) { ('{0} file(s) checked' -f $checked) } else { Get-PrepushOutputTail $aggOut }) }
                }
                else {
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @('-Root', $root, '-Recurse')
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            'docs_lint' {
                $scriptPath = Join-Path $root 'tools\docs-linter.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                else {
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @('-Root', $root)
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            'harness_tests' {
                $scriptPath = Join-Path $root 'orchestration\harness\harness-tests.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                else {
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @()
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            'module_layout_tests' {
                $scriptPath = Join-Path $root 'tools\module-layout-tests.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                else {
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @()
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            'targeted_tools' {
                $scriptPath = Join-Path $root 'tools\check.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $false; exit_code = 2; duration_ms = 0; detail = ('required script missing: {0}' -f $scriptPath) }
                    $sawError = $true; $failed = $true
                }
                else {
                    $checkArgs = @('-Quiet')
                    if ($changed.Count -gt 0) { $checkArgs = @('-ChangedFiles', ($changed -join ','), '-Quiet') }
                    $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments $checkArgs
                    $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $false; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                }
            }
            default {
                # companion lint: present -> run fail-closed; absent -> skip.
                $comp = @($script:PrepushedCompanions | Where-Object { $_.Step -eq $s.name }) | Select-Object -First 1
                if ($null -eq $comp) {
                    $entry = [ordered]@{ name = $s.name; status = 'error'; selected = $true; optional = $true; exit_code = 2; duration_ms = 0; detail = 'unknown step' }
                    $sawError = $true; $failed = $true
                }
                else {
                    $scriptPath = Join-Path $root $comp.RelPath
                    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
                        $entry = [ordered]@{ name = $s.name; status = 'skipped'; selected = $true; optional = $true; exit_code = $null; duration_ms = 0; detail = ('companion not present ({0}); skipped' -f $comp.RelPath.Replace('\', '/')) }
                    }
                    else {
                        $r = Invoke-PrepushProcess -ScriptPath $scriptPath -Arguments @()
                        $entry = [ordered]@{ name = $s.name; status = $(if ($r.ExitCode -eq 0) { 'passed' } else { 'failed' }); selected = $true; optional = $true; exit_code = $r.ExitCode; duration_ms = $r.DurationMs; detail = (Get-PrepushOutputTail $r.Output) }
                    }
                }
            }
        }
        if ($entry.status -eq 'failed' -or $entry.status -eq 'error') { $failed = $true }
        $stepResults += $entry
    }

    $result.steps = $stepResults
    if ($failed) {
        $result.ok = $false
        if ($sawError) { $result.exit_code = 2 }
        else { $result.exit_code = 1 }
    }
    return $result
}

function Write-PrepushText {
    param($Result)
    if ($Result.Contains('error') -and $Result.error) {
        Write-Output ('[prepush] ERROR: ' + $Result.error)
        return
    }
    Write-Output ('[prepush] base: {0}  changed: {1} path(s)' -f $Result.base_ref, @($Result.changed_paths).Count)
    $sc = $Result.scope
    Write-Output ('[prepush] scope: harness={0} module_layout={1} targeted_tools={2} docs_only={3} full_fallback={4}' -f `
        $sc.harness, $sc.module_layout, $sc.targeted_tools, $sc.docs_only, $sc.full_fallback)
    if ($Result.full_fallback) {
        Write-Output ('[prepush] FULL FALLBACK: ' + $Result.fallback_reason)
    }
    foreach ($st in @($Result.steps)) {
        $tag = 'SKIP'
        switch ($st.status) {
            'passed' { $tag = 'OK  ' }
            'planned' { $tag = 'PLAN' }
            'failed' { $tag = 'FAIL' }
            'error' { $tag = 'ERR ' }
        }
        $line = ('[prepush] {0} {1,-22} {2}ms  {3}' -f $tag, $st.name, $st.duration_ms, $st.detail)
        Write-Output $line
    }
    if ($Result.plan) {
        Write-Output ('prepush: PLAN ok (exit {0})' -f $Result.exit_code)
    }
    elseif ($Result.ok) {
        Write-Output 'prepush: PASS'
    }
    else {
        Write-Output ('prepush: FAIL (exit {0})' -f $Result.exit_code)
    }
}

# Dot-sourced: expose functions only.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

# CLI entry point.
$gateResult = Invoke-PrepushGate -RepoRoot $RepoRoot -BaseRef $BaseRef -Paths $Paths -PathFile $PathFile -SelectorPath $SelectorPath -Plan:$Plan -Json:$Json
if ($Json) {
    Write-Output ($gateResult | ConvertTo-Json -Depth 8)
}
else {
    Write-PrepushText -Result $gateResult
}
exit ([int]$gateResult.exit_code)
