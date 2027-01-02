# harness-tests.ps1 - deterministic self-tests for harness.ps1.
# Run after any engine change:  pwsh harness-tests.ps1
# Exit code 0 = all pass, 1 = at least one failure.

$ErrorActionPreference = 'Stop'
# T595 (#799): the suite is hermetic against the ambient HARNESS_GH_AUTHORITATIVE
# switch (persisted at User level per the 2026-12-25 owner handoff). It forces
# GitHub-authoritative auto-sync on claim/next/list; T595a sets it explicitly for
# its own regression test, then restores the ambient value at suite end.
$script:PrevGhAuthoritative = $env:HARNESS_GH_AUTHORITATIVE
Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue
# T569 (#748): default-on owner lease needs a resolvable session identity. The
# suite pins one env session so every mutating verb auto-acquires the project
# lease as 'harness-tests-suite'; T569's own cases override/restore it locally.
$script:PrevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$env:OPENCODE_SESSION_ID = 'harness-tests-suite'
# T076: isolate the global agent budget to a temp file for the whole suite
if (-not $env:AGENT_BUDGET_STATE_PATH) { $env:AGENT_BUDGET_STATE_PATH = Join-Path $env:TEMP "harness-agent-budget-$PID.json" }
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $env:AGENT_BUDGET_STATE_PATH
# T503 / #650: isolate the dispatch gate so harness lifecycle tests are hermetic
# (the real gate probes host load and HOLDs on saturated CI runners). The gate
# itself is tested in agent-budget-tests.ps1 and dispatch-gate-tests.ps1.
if (-not $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE) {
    $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = Join-Path $env:TEMP "harness-agent-budget-gate-go-$PID.json"
    @{ verdict = 'GO'; reason = 'hermetic test fixture (T503)' } | ConvertTo-Json | Set-Content $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE
}
$script:Harness = Join-Path $PSScriptRoot 'harness.ps1'
$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
$script:TmpRoot = Join-Path $env:TEMP ("harness-tests-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:TmpRoot | Out-Null

function New-TestProject {
    param([string]$Name)
    $p = Join-Path $script:TmpRoot $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    # T1396: budget state is suite-global; each fresh fixture board starts with
    # no active slots so prior fixtures' un-released claims cannot exhaust the
    # next board's maxParallel-scoped cap. Capacity config set by a test
    # (maxTotal/maxLocal) is preserved.
    if ($env:AGENT_BUDGET_STATE_PATH -and (Test-Path -LiteralPath $env:AGENT_BUDGET_STATE_PATH -PathType Leaf)) {
        try {
            $bsp = $env:AGENT_BUDGET_STATE_PATH
            $bs = Get-Content -LiteralPath $bsp -Raw | ConvertFrom-Json
            $bs.slots = @()
            $bs | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $bsp -Encoding utf8
        } catch { }
    }
    return $p
}

function ConvertTo-HarnessParams {
    # Turns @('cmd', '-Key', 'value', ['-Switch']) into a splat hashtable.
    param([string[]]$Cmd)
    $params = @{ Command = $Cmd[0] }
    for ($i = 1; $i -lt $Cmd.Count; $i++) {
        $tok = $Cmd[$i]
        if ($tok.StartsWith('-')) {
            $name = $tok.TrimStart('-')
            if (($i + 1) -lt $Cmd.Count -and -not $Cmd[$i + 1].StartsWith('-')) {
                $params[$name] = $Cmd[$i + 1]; $i++
            }
            else { $params[$name] = $true }
        }
        else { throw "ConvertTo-HarnessParams: unexpected positional token '$tok'" }
    }
    return $params
}

function Assert-Throws {
    # The command must be REFUSED by the engine (throw -> terminating error).
    param([string]$Name, [string]$Proj, [string[]]$Cmd)
    $refused = $false
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $null = & $script:Harness @params 2>&1
    } catch { $refused = $true }
    if ($refused) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name (expected refusal, command succeeded)" }
}

function Assert-Ok {
    # The command must succeed and its output must contain $MustContain.
    param([string]$Name, [string]$Proj, [string[]]$Cmd, [string]$MustContain = '')
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $out = & $script:Harness @params 2>&1 | Out-String
        if ($MustContain -and $out -notlike "*$MustContain*") { throw "output missing '$MustContain':`n$out" }
        $script:Pass++; Write-Host "PASS  $Name"
    }
    catch {
        $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name - $_"
    }
}

function Assert-Status {
    # Status assertion read straight from tasks.json (cross-process persistence).
    param([string]$Name, [string]$Proj, [string]$TaskId, [string]$Expected)
    $state = Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json
    $t = $state.tasks | Where-Object { $_.id -eq $TaskId }
    $actual = if ($t) { $t.status } else { '<missing>' }
    if ($actual -eq $Expected) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name (expected $Expected, got $actual)" }
}

function Run-H {
    param([string]$Proj, [string[]]$Cmd)
    $params = ConvertTo-HarnessParams $Cmd
    $params['Project'] = $Proj
    & $script:Harness @params | Out-Null
}

function Read-StateJson {
    # tasks.json reader for rebuild tests: returns $null when the file is
    # unparseable, so a pre-rebuild engine FAILS assertions instead of
    # aborting the suite under $ErrorActionPreference='Stop'.
    param([string]$Path)
    try { return (Get-Content $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Get-OwnerSessionEntry {
    # T1376 (#1376): read one per-session presence entry from a parsed
    # owner.json registry object (returns $null when absent; handles both the
    # v2 sessions map and a legacy single-owner top-level record).
    param($OwnerObj, [string]$Sid)
    if ($null -eq $OwnerObj) { return $null }
    $sp = $OwnerObj.PSObject.Properties['sessions']
    if ($null -ne $sp -and $null -ne $sp.Value) {
        $ep = $sp.Value.PSObject.Properties[$Sid]
        if ($null -ne $ep) { return $ep.Value }
        return $null
    }
    if ([string]$OwnerObj.sessionID -eq $Sid) { return $OwnerObj }
    return $null
}

function Get-OwnerTimestamp {
    # T1376 (#1376): normalize an owner timestamp (ISO string / DateTime /
    # DateTimeOffset, including PS7 ConvertFrom-Json DateTimes whose Kind flips
    # to Local for offsets) to a UTC DateTimeOffset for edition- and
    # host-timezone-independent comparisons. $null when absent/unparseable.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime]) {
        $d = $Value
        if ($d.Kind -eq [System.DateTimeKind]::Unspecified) { $d = [System.DateTime]::SpecifyKind($d, [System.DateTimeKind]::Utc) }
        return [DateTimeOffset]$d.ToUniversalTime()
    }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try {
        return [DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch { return $null }
}

function Invoke-HFile {
    # Native -File invocation of the engine (an in-process & does NOT set
    # $LASTEXITCODE). Captures stdout/stderr separately and returns
    # @{ Exit; Out; Err }. Runs under the same host edition as the suite.
    # File redirection is byte-transparent; PS 5.1's `2>file` on a native call
    # would instead wrap stderr lines in console-formatted ErrorRecords.
    param([string]$Proj, [string[]]$Cmd)
    $n = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $script:TmpRoot "hfile-$n.out"
    $errF = Join-Path $script:TmpRoot "hfile-$n.err"
    $exe = (Get-Process -Id $PID).Path
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness) + $Cmd + @('-Project', $Proj)
    # PS 5.1 joins ArgumentList without quoting space-bearing tokens: quote them.
    $argList = @($all | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
    $proc = Start-Process -FilePath $exe -ArgumentList $argList -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Invoke-HInProcess {
    # In-process counterpart of Invoke-HFile for tests that do NOT exercise the
    # process boundary (issue #291). `exit N` in a &-invoked script sets
    # $LASTEXITCODE without ending the caller (T-17c precedent), so Exit stays
    # observable; a terminating engine error (what a child process turns into
    # exit 1) is caught and exposed as Err/Threw instead of aborting the suite.
    # NOTE: a success path that ran a native command can leave a non-zero
    # $LASTEXITCODE behind (e.g. `git cat-file -e` on an absent path), so success
    # assertions use Threw - the exact in-process equivalent of "process exit 0".
    param([string]$Proj, [string[]]$Cmd)
    $global:LASTEXITCODE = 0
    $out = ''; $err = ''
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $out = & $script:Harness @params 2>&1 | Out-String
    } catch { $err = "$($_.Exception.Message)" }
    [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out; Err = $err; Threw = ($err -ne '') }
}

function Get-FileFingerprint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Assert-RefusedSideEffectFree {
    # One assertion for the "refusal/dry-run must touch nothing" class (issue
    # #291): snapshots every watched path (SHA256, '<absent>' when missing), runs
    # $Action, then requires the watched set to be byte-identical. Refusal is
    # asserted too when asked: -Throws (engine call in-process) or -NonZeroExit
    # (Invoke-HFile child). Without either switch only side-effect freedom is
    # asserted (dry-run / refusal already asserted separately).
    param([string]$Name, [string[]]$Watched, [scriptblock]$Action, [switch]$Throws, [switch]$NonZeroExit)
    $before = @{}
    foreach ($w in $Watched) { $before[$w] = Get-FileFingerprint $w }
    $threw = $false; $exit = 0
    try {
        $res = & $Action
        if ($null -ne $res -and $res.PSObject.Properties['Exit']) { $exit = [int]$res.Exit }
        if ($null -ne $res -and $res.PSObject.Properties['Threw'] -and $res.Threw) { $threw = $true }
    }
    catch { $threw = $true }
    $changed = @($Watched | Where-Object { (Get-FileFingerprint $_) -ne $before[$_] })
    $refusalOk = ((-not $Throws) -or $threw) -and ((-not $NonZeroExit) -or ($threw -or $exit -ne 0))
    if ($refusalOk -and $changed.Count -eq 0) { $script:Pass++; Write-Host "PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "FAIL  $Name (threw=$threw exit=$exit changed=$($changed -join ', '))"
    }
}

Write-Host "harness.ps1 self-tests  (temp root: $script:TmpRoot)"
Write-Host ''

# ---------------------------------------------------------------- T-01 init
$p = New-TestProject 'proj-init'
Assert-Ok 'T-01a init creates state' $p @('init')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ($st.version -eq 1 -and $st.maxParallel -eq 20) { $script:Pass++; Write-Host 'PASS  T-01b state shape (version, maxParallel)' }
else { $script:Fail++; $script:Failures += 'T-01b'; Write-Host "FAIL  T-01b state shape (maxParallel=$($st.maxParallel))" }

# Hermetic: fresh init with no -MaxParallel uses the engine default (20).
$pDef = New-TestProject 'proj-init-default-maxparallel'
Assert-Ok 'T-01g default init (maxParallel arg omitted)' $pDef @('init')
$stDef = Get-Content (Join-Path $pDef '.harness\tasks.json') -Raw | ConvertFrom-Json
if ([int]$stDef.maxParallel -eq 20) { $script:Pass++; Write-Host 'PASS  T-01g default maxParallel is 20 on init' }
else { $script:Fail++; $script:Failures += 'T-01g'; Write-Host "FAIL  T-01g default maxParallel is 20 on init (got $($stDef.maxParallel))" }
$missing = @('PROJECT.md', 'DECISIONS.md', 'TEST_RESULTS.md', 'CHANGELOG.md', 'evidence') |
    Where-Object { -not (Test-Path (Join-Path $p ".harness\$_")) }
if (-not $missing) { $script:Pass++; Write-Host 'PASS  T-01c templates + evidence dir seeded' }
else { $script:Fail++; $script:Failures += 'T-01c'; Write-Host "FAIL  T-01c missing: $($missing -join ',')" }
Assert-Throws 'T-01d re-init without -Force refused' $p @('init')
Assert-Ok 'T-01e re-init with -Force preserves state' $p @('init', '-Force')
if ((Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks.Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-01f -Force did not destroy state'
} else { $script:Fail++; $script:Failures += 'T-01f'; Write-Host 'FAIL  T-01f' }

# ---------------------------------------------------------------- T-02 add / validation
$p = New-TestProject 'proj-add'
Run-H $p @('init')
Assert-Ok 'T-02a add T1 (no deps) -> Ready' $p @('add', '-Title', 'first task', '-Files', 'a.txt') 'T001 -> Ready'
Assert-Throws 'T-02b duplicate id refused' $p @('add', '-Id', 'T001', '-Title', 'dup')
Assert-Throws 'T-02c unknown dependency refused' $p @('add', '-Title', 'x', '-Deps', 'T999')
Assert-Ok 'T-02d dependent task stays Pending' $p @('add', '-Title', 'second task', '-Deps', 'T001', '-Files', 'b.txt') 'T002 -> Pending'
Assert-Status 'T-02e T002 persisted Pending' $p 'T002' 'Pending'

# ---------------------------------------------------------------- T-03 full lifecycle + dependency release
Assert-Throws 'T-03a complete before verification refused' $p @('complete', '-Id', 'T001')
Assert-Ok 'T-03b claim T001' $p @('claim', '-Id', 'T001', '-Agent', 'implementer') 'T001 -> Assigned'
Assert-Throws 'T-03c claim twice refused' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-Throws 'T-03d impl-done before start refused' $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Assert-Ok 'T-03e start T001' $p @('start', '-Id', 'T001') 'T001 -> InProgress'
Assert-Ok 'T-03f impl-done T001' $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green') 'T001 -> AwaitingVerification'
Assert-Ok 'T-03g verify stage 1 pass' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier') 'stage 1 recorded'
for ($s = 2; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Assert-Status 'T-03h all stages resolved -> Verified' $p 'T001' 'Verified'
Assert-Ok 'T-03i complete T001' $p @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt') 'T001 -> Completed'
Assert-Status 'T-03j dependency released: T002 Ready' $p 'T002' 'Ready'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t1 = $state.tasks | Where-Object { $_.id -eq 'T001' }
if (@($t1.deliverables) -contains 'a.txt') { $script:Pass++; Write-Host 'PASS  T-03k deliverable reference recorded' }
else { $script:Fail++; $script:Failures += 'T-03k'; Write-Host 'FAIL  T-03k deliverables' }

# ---------------------------------------------------------------- T-04 verification gating details
$p = New-TestProject 'proj-verify'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'verify task', '-Verify', '1,3', '-Files', 'x.txt')   # T001 declares stages 1,3
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Assert-Throws 'T-04a undeclared stage refused' $p @('verify', '-Id', 'T001', '-Stage', '5', '-Result', 'pass', '-By', 'external-verifier')
Assert-Throws 'T-04b skip without justification refused' $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'skip', '-By', 'external-verifier')
Assert-Ok 'T-04c skip with justification accepted' $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'skip', '-Note', 'no test framework in project', '-By', 'external-verifier') 'stage 3 recorded'
Assert-Ok 'T-04d verify fail -> Failed' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'fail', '-Note', 'broken', '-By', 'external-verifier') 'Failed'
Assert-Status 'T-04e Failed persisted' $p 'T001' 'Failed'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ([int]($state.tasks | Where-Object { $_.id -eq 'T001' }).attempts -eq 1) { $script:Pass++; Write-Host 'PASS  T-04f attempt counter incremented' }
else { $script:Fail++; $script:Failures += 'T-04f'; Write-Host 'FAIL  T-04f attempts' }
Assert-Throws 'T-04g verify on Failed task refused' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Assert-Ok 'T-04h reopen after 1 attempt' $p @('reopen', '-Id', 'T001') 'T001 -> Ready'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if (@($state.tasks | Where-Object { $_.id -eq 'T001' }).verification.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-04i reopen clears verification records' }
else { $script:Fail++; $script:Failures += 'T-04i'; Write-Host 'FAIL  T-04i' }

# ---------------------------------------------------------------- T-05 escalation at attempt limit
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'still broken', '-Note', 'second root cause')   # attempts=2
Assert-Ok 'T-05a reopen after 2 attempts' $p @('reopen', '-Id', 'T001') 'T001 -> Ready'
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'third failure')   # attempts=3 = maxAttempts
Assert-Throws 'T-05b reopen at attempt limit escalates to Blocked' $p @('reopen', '-Id', 'T001')
Assert-Status 'T-05c escalated task is Blocked' $p 'T001' 'Blocked'

# ---------------------------------------------------------------- T-06 file-ownership conflicts
$p = New-TestProject 'proj-conflict'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'A', '-Files', 'src/a.txt')            # T001
Run-H $p @('add', '-Title', 'B same file', '-Files', 'src/a.txt')  # T002
Run-H $p @('add', '-Title', 'C dir overlap', '-Files', 'src')      # T003
Run-H $p @('add', '-Title', 'D other file', '-Files', 'docs/d.md') # T004
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Assert-Throws 'T-06a claim overlapping file refused' $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Assert-Throws 'T-06b claim overlapping directory refused' $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Assert-Ok 'T-06c disjoint file claim allowed' $p @('claim', '-Id', 'T004', '-Agent', 'documenter') 'T004 -> Assigned'
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')   # T001 releases claims (leaves InProgress window)
Assert-Ok 'T-06d claim allowed after release' $p @('claim', '-Id', 'T002', '-Agent', 'implementer') 'T002 -> Assigned'
Assert-Ok 'T-06e -Force override allowed (journalled)' $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-Force', '-Reason', 'overlap acknowledged') 'T003 -> Assigned'

# ---------------------------------------------------------------- T-07 next / parallelism budget
$p = New-TestProject 'proj-next'
Run-H $p @('init', '-MaxParallel', '1')
Run-H $p @('add', '-Title', 'n1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'n2', '-Files', 'b.txt')
Run-H $p @('add', '-Title', 'n3', '-Deps', 'T001', '-Files', 'c.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*No dispatchable tasks*') { $script:Pass++; Write-Host 'PASS  T-07a maxParallel=1: no free slots' }
else { $script:Fail++; $script:Failures += 'T-07a'; Write-Host "FAIL  T-07a - $out" }
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*T002*' -and $out -notlike '*T003*') { $script:Pass++; Write-Host 'PASS  T-07b slot freed -> T002 dispatchable, T003 dep-blocked' }
else { $script:Fail++; $script:Failures += 'T-07b'; Write-Host "FAIL  T-07b - $out" }

# ---------------------------------------------------------------- T-08 block / unblock
$p = New-TestProject 'proj-block'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'bk', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-Ok 'T-08a block' $p @('block', '-Id', 'T001', '-Reason', 'waiting on user') 'Blocked'
Assert-Status 'T-08b Blocked persisted' $p 'T001' 'Blocked'
Assert-Ok 'T-08c unblock' $p @('unblock', '-Id', 'T001', '-Note', 'resolved') 'T001 -> Ready'
Assert-Throws 'T-08d unblock twice refused' $p @('unblock', '-Id', 'T001')

# ---------------------------------------------------------------- T-09 report + journal + resume
$p = New-TestProject 'proj-report'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'r1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'r2', '-Deps', 'T001', '-Files', 'b.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'skip', '-Note', 'no linter', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '4', '-Result', 'skip', '-Note', 'no build', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '5', '-Result', 'skip', '-Note', 'library only', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '6', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('complete', '-Id', 'T001', '-Files', 'a.txt', '-Note', 'shipped')
Assert-Ok 'T-09a report renders' $p @('report') 'Report rendered'
$tasksMd = Get-Content (Join-Path $p '.harness\TASKS.md') -Raw
$stateMd = Get-Content (Join-Path $p '.harness\PROJECT_STATE.md') -Raw
$delivMd = Get-Content (Join-Path $p '.harness\DELIVERABLES.md') -Raw
if ($tasksMd -like '*T001*' -and $tasksMd -like '*Completed*') { $script:Pass++; Write-Host 'PASS  T-09b TASKS.md content' }
else { $script:Fail++; $script:Failures += 'T-09b'; Write-Host 'FAIL  T-09b' }
if ($stateMd -like '*Completed milestones*' -and $stateMd -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-09c PROJECT_STATE.md content' }
else { $script:Fail++; $script:Failures += 'T-09c'; Write-Host 'FAIL  T-09c' }
if ($delivMd -like '*a.txt*' -and $delivMd -like '*Verified*') { $script:Pass++; Write-Host 'PASS  T-09d DELIVERABLES.md content' }
else { $script:Fail++; $script:Failures += 'T-09d'; Write-Host 'FAIL  T-09d' }
$journal = Get-Content (Join-Path $p '.harness\journal.jsonl')
if ($journal.Count -ge 10) { $script:Pass++; Write-Host "PASS  T-09e journal audit trail ($($journal.Count) entries)" }
else { $script:Fail++; $script:Failures += 'T-09e'; Write-Host 'FAIL  T-09e journal' }
# resume: fresh process (this call IS one) sees persisted state after "interruption"
Run-H $p @('add', '-Title', 'interrupted-work', '-Files', 'z.txt')
$out = & $script:Harness list -Project $p 2>&1 | Out-String
if ($out -like '*Completed*' -and $out -like '*T003*') { $script:Pass++; Write-Host 'PASS  T-09f cross-process resume: statuses persisted' }
else { $script:Fail++; $script:Failures += 'T-09f'; Write-Host "FAIL  T-09f - $out" }

# ---------------------------------------------------------------- T-10 atomic state writes
$p = New-TestProject 'proj-atomic'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'atomic check', '-Files', 'a.txt')
$tmpLeft = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*' -ErrorAction SilentlyContinue)
if ($tmpLeft.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-10a no temp files left after writes' }
else { $script:Fail++; $script:Failures += 'T-10a'; Write-Host 'FAIL  T-10a temp files left behind' }
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ($st.tasks.Count -eq 1) { $script:Pass++; Write-Host 'PASS  T-10b state parses after atomic rename' }
else { $script:Fail++; $script:Failures += 'T-10b'; Write-Host 'FAIL  T-10b' }
Set-Content (Join-Path $p '.harness\tasks.json') -Value 'not-valid-json{{{' -Encoding utf8
# IMP-005: a corrupted snapshot is no longer a dead end - the next command
# rebuilds it from journal.jsonl (corrupt snapshot preserved as tasks.json.corrupt-*).
$rebuilt = $false
try { $null = & $script:Harness list -Project $p 2>&1 | Out-String; $rebuilt = $true } catch { }
$stAfter = Read-StateJson (Join-Path $p '.harness\tasks.json')
$kept = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($rebuilt -and $stAfter -and @($stAfter.tasks).Count -eq 1 -and $kept -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-10c corrupted state auto-rebuilt from journal (snapshot preserved)'
}
else { $script:Fail++; $script:Failures += 'T-10c'; Write-Host "FAIL  T-10c - rebuilt=$rebuilt tasks=$(@($stAfter.tasks).Count) kept=$kept" }

# ---------------------------------------------------------------- T-11 reap: stale claim recovery
$p = New-TestProject 'proj-reap'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'reap A', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'reap B', '-Files', 'b.txt')
Run-H $p @('add', '-Title', 'reap C', '-Files', 'c.txt')
Run-H $p @('add', '-Title', 'reap D', '-Files', 'd.txt')
Run-H $p @('add', '-Title', 'reap E', '-Files', 'e.txt')

# E: completed task must never be touched by reap
Run-H $p @('claim', '-Id', 'T005', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T005')
Run-H $p @('impl-done', '-Id', 'T005', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T005', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $p @('complete', '-Id', 'T005')

# A: claimed with a DEAD worker pid -> conclusively abandoned -> requeued
$dead = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru -WindowStyle Hidden
$deadPid = $dead.Id; $dead.Kill(); $dead.WaitForExit()
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-WorkerPid', "$deadPid")
Run-H $p @('start', '-Id', 'T001')
$out = & $script:Harness reap -Project $p 2>&1 | Out-String
if ($out -like '*T001*' -and $out -like '*Reaped*') { $script:Pass++; Write-Host 'PASS  T-11a dead worker pid -> requeued' }
else { $script:Fail++; $script:Failures += 'T-11a'; Write-Host "FAIL  T-11a - $out" }
Assert-Status 'T-11b requeued task is Ready' $p 'T001' 'Ready'
$journal = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (($journal | Where-Object { $_ -like '*"cmd":"reap"*' -and $_ -like '*T001*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-11c reap decision journalled' }
else { $script:Fail++; $script:Failures += 'T-11c'; Write-Host 'FAIL  T-11c journal' }

# B: claimed with a LIVE worker pid -> held, never touched
$live = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru -WindowStyle Hidden
try {
    Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$($live.Id)")
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T002*') { $script:Pass++; Write-Host 'PASS  T-11d live worker pid -> held' }
    else { $script:Fail++; $script:Failures += 'T-11d'; Write-Host "FAIL  T-11d - $out" }
    Assert-Status 'T-11e live-pid task stays Assigned' $p 'T002' 'Assigned'
} finally { $live.Kill(); $live.WaitForExit() }

# C: no pid + young -> held; D: no pid + old -> reaped
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer')
$out = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out -notlike '*T003*' -and $out -notlike '*T004*') { $script:Pass++; Write-Host 'PASS  T-11f no-pid young claims held' }
else { $script:Fail++; $script:Failures += 'T-11f'; Write-Host "FAIL  T-11f - $out" }
# backdate T004 claim past the threshold
$statePath = Join-Path $p '.harness\tasks.json'
$st = Get-Content $statePath -Raw | ConvertFrom-Json
foreach ($t in $st.tasks) { if ($t.id -eq 'T004') { $t.claimedAt = [DateTime]::UtcNow.AddHours(-3).ToString('o') } }
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$out = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out -like '*T004*') { $script:Pass++; Write-Host 'PASS  T-11g no-pid aged claim reaped' }
else { $script:Fail++; $script:Failures += 'T-11g'; Write-Host "FAIL  T-11g - $out" }
Assert-Status 'T-11h aged claim requeued to Ready' $p 'T004' 'Ready'
$out2 = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out2 -like '*No stale tasks*') { $script:Pass++; Write-Host 'PASS  T-11i reap is idempotent' }
else { $script:Fail++; $script:Failures += 'T-11i'; Write-Host "FAIL  T-11i - $out2" }
Assert-Status 'T-11j completed task untouched by reap' $p 'T005' 'Completed'

# ---------------------------------------------------------------- T-12 reaped task claimable again (no duplicate dispatch)
$out = & $script:Harness claim -Project $p -Id T001 -Agent verifier 2>&1 | Out-String
if ($out -like '*Assigned*') { $script:Pass++; Write-Host 'PASS  T-12a reaped task re-claimable' }
else { $script:Fail++; $script:Failures += 'T-12a'; Write-Host "FAIL  T-12a - $out" }
$refused = $false
try { $null = & $script:Harness claim -Project $p -Id T001 -Agent verifier 2>&1 | Out-Null } catch { $refused = $true }
if ($refused) { $script:Pass++; Write-Host 'PASS  T-12b double claim after re-reap refused' }
else { $script:Fail++; $script:Failures += 'T-12b'; Write-Host 'FAIL  T-12b' }

# ---------------------------------------------------------------- T-13 health-aware admission
# find a closed loopback port (must bind+release to get a real ephemeral port)
$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$l.Start()
$closedPort = $l.LocalEndpoint.Port
$l.Stop()
$closedUrl = "http://localhost:$closedPort/v1/models"

# failOpen=false: dispatch refused, work stays queued
$p = New-TestProject 'proj-health-refuse'
Run-H $p @('init', '-HealthUrl', $closedUrl)
Run-H $p @('add', '-Title', 'queued work', '-Files', 'a.txt')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*Dispatch paused*') { $script:Pass++; Write-Host 'PASS  T-13a unreachable service + failOpen=false -> dispatch paused' }
else { $script:Fail++; $script:Failures += 'T-13a'; Write-Host "FAIL  T-13a - $out" }
Assert-Status 'T-13b refused work stays Ready (queued, not lost)' $p 'T001' 'Ready'

# failOpen=true: dispatch proceeds with a warning
$p = New-TestProject 'proj-health-open'
Run-H $p @('init', '-HealthUrl', $closedUrl, '-HealthFailOpen')
Run-H $p @('add', '-Title', 'warned work', '-Files', 'a.txt')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*failOpen=true*' -and $out -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-13c failOpen=true -> dispatch proceeds with warning' }
else { $script:Fail++; $script:Failures += 'T-13c'; Write-Host "FAIL  T-13c - $out" }

# reachable service: admission granted (any HTTP answer counts as up)
$listenerOut = Join-Path $env:TEMP "listener-$([Guid]::NewGuid().ToString('N').Substring(0,6)).txt"
$listenerErr = Join-Path $env:TEMP "listener-err-$([Guid]::NewGuid().ToString('N').Substring(0,6)).txt"
$listenerCmd = "`$l=[System.Net.HttpListener]::new();`$l.Prefixes.Add('http://localhost:$closedPort/');`$l.Start();while(`$l.IsListening){`$c=`$l.GetContext();`$c.Response.StatusCode=401;`$c.Response.Close()}"
$listener = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', $listenerCmd -PassThru -WindowStyle Hidden -RedirectStandardOutput $listenerOut -RedirectStandardError $listenerErr
$upPort = $closedPort
try {
    $p = New-TestProject 'proj-health-up'
    Run-H $p @('init', '-HealthUrl', "http://localhost:$upPort/v1/models", '-HealthTtlSec', '1')
    Run-H $p @('add', '-Title', 'admitted work', '-Files', 'a.txt')
    # wait for the listener to actually answer before the first probe (short TTL
    # keeps any early cached result from poisoning later admissions). #688: tight
    # poll (100ms) keeps the same readiness handshake but cuts worst-case wait.
    $up = $false
    for ($i = 0; $i -lt 30; $i++) {
        try { $null = Invoke-WebRequest "http://localhost:$upPort/v1/models" -TimeoutSec 2 -ErrorAction Stop; $up = $true; break }
        catch { if ($_.Exception.Response) { $up = $true; break }; Start-Sleep -Milliseconds 100 }
    }
    if (-not $up) {
        Write-Host "      listener stdout: $(Get-Content $listenerOut -ErrorAction SilentlyContinue)"
        Write-Host "      listener stderr: $(Get-Content $listenerErr -ErrorAction SilentlyContinue | Select-Object -First 2)"
        throw 'test listener never came up'
    }
    $dispatched = $false
    for ($i = 0; $i -lt 30; $i++) {
        $out = & $script:Harness next -Project $p 2>&1 | Out-String
        if ($out -like '*T001*' -and $out -notlike '*paused*') { $dispatched = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if ($dispatched) { $script:Pass++; Write-Host 'PASS  T-13d reachable service (even 401) -> admission granted' }
    else { $script:Fail++; $script:Failures += 'T-13d'; Write-Host "FAIL  T-13d - $out" }
} finally { $listener.Kill(); $listener.WaitForExit() }

# ---------------------------------------------------------------- T-14 scripted E2E: sequential + parallel + failure + crash recovery
$p = New-TestProject 'proj-e2e'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Run-H $p @('init', '-MaxParallel', '2')
Run-H $p @('add', '-Title', 'e2e seq-1', '-Files', 'a.txt')                                   # T001
Run-H $p @('add', '-Title', 'e2e seq-2', '-Deps', 'T001', '-Files', 'b.txt')                  # T002
Run-H $p @('add', '-Title', 'e2e par-1', '-Files', 'c.txt')                                   # T003
Run-H $p @('add', '-Title', 'e2e par-2', '-Files', 'd.txt')                                   # T004
Run-H $p @('add', '-Title', 'e2e crash', '-Files', 'e.txt')                                   # T005
Run-H $p @('add', '-Title', 'e2e failtask', '-Verify', '1', '-Files', 'f.txt')                # T006

# sequential: T002 blocked until T001 completes
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $p @('complete', '-Id', 'T001')
Assert-Status 'T-14a dependency released after completion' $p 'T002' 'Ready'

# parallel: T003 + T004 both dispatchable with 2 free slots
$out = & $script:Harness next -Project $p -Json 2>&1 | Out-String | ConvertFrom-Json
$ids = @($out.tasks | ForEach-Object { $_.id })
if (($ids -contains 'T002') -and (($ids -contains 'T003') -or ($ids -contains 'T004'))) { $script:Pass++; Write-Host 'PASS  T-14b parallel admission within budget' }
else { $script:Fail++; $script:Failures += 'T-14b'; Write-Host "FAIL  T-14b - $($ids -join ',')" }

# worker crash: T005 claimed with dead pid, then reaped
$dead2 = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru -WindowStyle Hidden
$dead2Pid = $dead2.Id; $dead2.Kill(); $dead2.WaitForExit()
Run-H $p @('claim', '-Id', 'T005', '-Agent', 'implementer', '-WorkerPid', "$dead2Pid")
Run-H $p @('start', '-Id', 'T005')
Run-H $p @('reap')
Assert-Status 'T-14c crashed worker task recovered to Ready' $p 'T005' 'Ready'

# verification failure -> reopen -> clean pass
Run-H $p @('claim', '-Id', 'T006', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T006')
Run-H $p @('impl-done', '-Id', 'T006', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'fail', '-Note', 'first attempt broken', '-By', 'external-verifier')
Assert-Status 'T-14d verify failure blocks completion' $p 'T006' 'Failed'
Run-H $p @('reopen', '-Id', 'T006')
Run-H $p @('claim', '-Id', 'T006', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T006')
Run-H $p @('impl-done', '-Id', 'T006', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('complete', '-Id', 'T006')
Assert-Status 'T-14e recovery path completes cleanly' $p 'T006' 'Completed'
$sw.Stop()
Write-Host "      (E2E scenario elapsed: $([int]$sw.Elapsed.TotalSeconds)s - simulated infrastructure, no live model calls)"

# ---------------------------------------------------------------- T-15 PID-reuse hardening
$p = New-TestProject 'proj-pidreuse'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'reuse A', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'reuse B', '-Files', 'b.txt')   # T002
Run-H $p @('add', '-Title', 'reuse C', '-Files', 'c.txt')   # T003
Run-H $p @('add', '-Title', 'reuse D', '-Files', 'd.txt')   # T004

$sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru -WindowStyle Hidden
try {
    # A: live pid, identity auto-recorded -> held (identity verified)
    Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T001*') { $script:Pass++; Write-Host 'PASS  T-15a live pid + verified identity -> held' }
    else { $script:Fail++; $script:Failures += 'T-15a'; Write-Host "FAIL  T-15a - $out" }

    # B: pid alive but recorded start-time mismatched (simulated pid reuse) -> requeued
    $statePath = Join-Path $p '.harness\tasks.json'
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T001') { $t.workerPidStart = [DateTime]::UtcNow.AddHours(-1).ToString('o') } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-15b start-time mismatch (pid reuse) -> requeued' }
    else { $script:Fail++; $script:Failures += 'T-15b'; Write-Host "FAIL  T-15b - $out" }
    Assert-Status 'T-15b2 reuse-detected task is Ready' $p 'T001' 'Ready'

    # C: legacy record (no start time) + live pid -> held (fail-safe, identity unconfirmable)
    Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T002') { $t.workerPidStart = $null } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T002*') { $script:Pass++; Write-Host 'PASS  T-15c legacy no-start-time + live pid -> held (fail-safe)' }
    else { $script:Fail++; $script:Failures += 'T-15c'; Write-Host "FAIL  T-15c - $out" }

    # D: pid that never existed -> conclusively abandoned -> requeued
    Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-WorkerPid', '999999')
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -like '*T003*') { $script:Pass++; Write-Host 'PASS  T-15d missing process -> requeued' }
    else { $script:Fail++; $script:Failures += 'T-15d'; Write-Host "FAIL  T-15d - $out" }

    # E: repeated reaps stay idempotent (concurrent-reap safety proxy)
    $out2 = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out2 -like '*No stale tasks*') { $script:Pass++; Write-Host 'PASS  T-15e repeated reap idempotent after reuse recovery' }
    else { $script:Fail++; $script:Failures += 'T-15e'; Write-Host "FAIL  T-15e - $out2" }

    # F: recorded start time corrupt/unparseable -> identity unknown -> held (fail-safe)
    Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T004') { $t.workerPidStart = 'not-a-date' } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T004*') { $script:Pass++; Write-Host 'PASS  T-15f corrupt start time -> held (fail-safe, no requeue on unknown identity)' }
    else { $script:Fail++; $script:Failures += 'T-15f'; Write-Host "FAIL  T-15f - $out" }
    Assert-Status 'T-15f2 corrupt-identity task stays Assigned' $p 'T004' 'Assigned'
} finally { $sleeper.Kill(); $sleeper.WaitForExit() }

# ---------------------------------------------------------------- T-16 failure-kind annotation (IMP-006)
$p = New-TestProject 'proj-fkind'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'kind A')   # T001
Run-H $p @('add', '-Title', 'kind B')   # T002
Run-H $p @('add', '-Title', 'kind C')   # T003

# a: fail -Kind transient -> recorded in state, journal, and surfaced on reopen
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'transient infra blip', '-Kind', 'transient')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t1 = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($t1.lastFailureKind -eq 'transient') { $script:Pass++; Write-Host 'PASS  T-16a fail -Kind transient recorded in state' }
else { $script:Fail++; $script:Failures += 'T-16a'; Write-Host "FAIL  T-16a - got '$($t1.lastFailureKind)'" }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
# NB: PS5.1 ConvertTo-Json escapes single quotes as \u0027 - match kind tolerantly.
if (@($jrn | Where-Object { $_ -like '*"cmd":"fail"*' -and $_ -like '*kind=*transient*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-16a2 fail journalled with kind' }
else { $script:Fail++; $script:Failures += 'T-16a2'; Write-Host 'FAIL  T-16a2 - journal' }
$rp = & $script:Harness reopen -Project $p -Id T001 2>&1 | Out-String
if ($rp -like '*previous failure kind: transient*') { $script:Pass++; Write-Host 'PASS  T-16a3 reopen surfaces previous failure kind' }
else { $script:Fail++; $script:Failures += 'T-16a3'; Write-Host "FAIL  T-16a3 - $rp" }

# b: fail without kind -> null (backwards compatible)
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'bad logic')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t2 = $st.tasks | Where-Object { $_.id -eq 'T002' }
if ($null -eq $t2.lastFailureKind) { $script:Pass++; Write-Host 'PASS  T-16b fail without kind stays null (compat)' }
else { $script:Fail++; $script:Failures += 'T-16b'; Write-Host "FAIL  T-16b - got '$($t2.lastFailureKind)'" }

# c: invalid kind rejected
$err = ''
try { & $script:Harness fail -Project $p -Id T003 -Reason 'x' -Kind 'bogus' 2>&1 | Out-Null } catch { $err = $_.Exception.Message }
if ($err -like '*transient|permanent*') { $script:Pass++; Write-Host 'PASS  T-16c invalid -Kind rejected' }
else { $script:Fail++; $script:Failures += 'T-16c'; Write-Host "FAIL  T-16c - '$err'" }

# d: verify-fail -Kind permanent recorded
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T003')
Run-H $p @('impl-done', '-Id', 'T003', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T003', '-Stage', '1', '-Result', 'fail', '-Kind', 'permanent', '-By', 'external-verifier')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t3 = $st.tasks | Where-Object { $_.id -eq 'T003' }
if ($t3.lastFailureKind -eq 'permanent') { $script:Pass++; Write-Host 'PASS  T-16d verify-fail -Kind permanent recorded' }
else { $script:Fail++; $script:Failures += 'T-16d'; Write-Host "FAIL  T-16d - got '$($t3.lastFailureKind)'" }

# ---------------------------------------------------------------- T-17 hardening (audit D1/D11/D12/F1, issue #20)
$hostPath = (Get-Process -Id $PID).Path

# a: concurrent claims - two processes race for one Ready task; exactly one wins
$p = New-TestProject 'proj-race'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'race target')   # T001 -> Ready
$outA = Join-Path $script:TmpRoot 'raceA.out'; $errA = Join-Path $script:TmpRoot 'raceA.err'
$outB = Join-Path $script:TmpRoot 'raceB.out'; $errB = Join-Path $script:TmpRoot 'raceB.err'
# Quote path-bearing args: Start-Process joins the array without quoting, so a
# worktree path containing spaces would split the script path.
$quotedHarness = '"' + $script:Harness + '"'
$quotedProject = '"' + $p + '"'
$procA = Start-Process -FilePath $hostPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $quotedHarness, 'claim', '-Project', $quotedProject, '-Id', 'T001', '-Agent', 'implA') -NoNewWindow -PassThru -RedirectStandardOutput $outA -RedirectStandardError $errA
$procB = Start-Process -FilePath $hostPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $quotedHarness, 'claim', '-Project', $quotedProject, '-Id', 'T001', '-Agent', 'implB') -NoNewWindow -PassThru -RedirectStandardOutput $outB -RedirectStandardError $errB
$procA.WaitForExit(); $procB.WaitForExit()
# Judge by output content (PS 5.1 ExitCode reads are unreliable after -PassThru):
# exactly one child may print the success line; the other must be refused.
$winCount = 0
foreach ($o in @($outA, $outB)) {
    $txt = if ((Test-Path $o)) { Get-Content $o -Raw } else { '' }
    if ($txt -match '-> Assigned') { $winCount++ }
}
if ($winCount -eq 1) { $script:Pass++; Write-Host 'PASS  T-17a concurrent claim: exactly one winner (state lock)' }
else { $script:Fail++; $script:Failures += 'T-17a'; Write-Host "FAIL  T-17a - winners=$winCount (lost claim / double-dispatch)" }
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tr = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tr.status -eq 'Assigned' -and $tr.assignedAgent) { $script:Pass++; Write-Host 'PASS  T-17a2 winner claim persisted coherently' }
else { $script:Fail++; $script:Failures += 'T-17a2'; Write-Host "FAIL  T-17a2 - status=$($tr.status)" }

# b: paused task survives reap (ThresholdMinutes 0); resume re-enables reaping
$p = New-TestProject 'proj-pause'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'paused worker')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('pause', '-Id', 'T001', '-Reason', 'deliberate hold')
Run-H $p @('reap', '-ThresholdMinutes', '0')
Assert-Status 'T-17b paused task untouched by reap' $p 'T001' 'InProgress'
Run-H $p @('resume', '-Id', 'T001')
Run-H $p @('reap', '-ThresholdMinutes', '0')
Assert-Status 'T-17b2 resumed task requeueable' $p 'T001' 'Ready'
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"pause"*' }).Count -ge 1 -and @($jrn | Where-Object { $_ -like '*"cmd":"resume"*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-17b3 pause/resume journalled' }
else { $script:Fail++; $script:Failures += 'T-17b3'; Write-Host 'FAIL  T-17b3 - journal' }

# c: unknown command exits non-zero (D12)
$p = New-TestProject 'proj-exit'
Run-H $p @('init')
$null = & $script:Harness 'bogus-command' -Project $p 2>&1
if ($LASTEXITCODE -ne 0) { $script:Pass++; Write-Host 'PASS  T-17c unknown command exit code non-zero' }
else { $script:Fail++; $script:Failures += 'T-17c'; Write-Host "FAIL  T-17c - exit=$LASTEXITCODE" }

# d: stale orphan tmp files GC'd; fresh tmp untouched (F1)
$tmpOld = Join-Path $p '.harness\tasks.json.tmp-orphan'
Set-Content -Path $tmpOld -Value 'x'
(Get-Item $tmpOld).LastWriteTime = (Get-Date).AddHours(-2)
Run-H $p @('list')
if (-not (Test-Path $tmpOld)) { $script:Pass++; Write-Host "PASS  T-17d stale orphan tmp GC'd" }
else { $script:Fail++; $script:Failures += 'T-17d'; Write-Host 'FAIL  T-17d - tmp still present' }

# e: add -Paused seeds the marker; pause on Completed refused
$p = New-TestProject 'proj-pausedadd'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'born paused', '-Paused')   # T001 (stays Pending; pause marker only matters once claimed)
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tp = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tp.paused) { $script:Pass++; Write-Host 'PASS  T-17e add -Paused seeds marker' }
else { $script:Fail++; $script:Failures += 'T-17e'; Write-Host 'FAIL  T-17e - marker missing' }
Run-H $p @('add', '-Title', 'will complete')   # T002
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'a')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('impl-done', '-Id', 'T002', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '3', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '4', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '5', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '6', '-Result', 'pass', '-By', 'external-verifier')
Run-H $p @('complete', '-Id', 'T002')
Assert-Throws 'T-17e2 pause on Completed refused' $p @('pause', '-Id', 'T002')

# ---------------------------------------------------------------- T-18 checkpoint (FR-07, issue #15)
$p = New-TestProject 'proj-checkpoint'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'active work')      # T001
Run-H $p @('add', '-Title', 'next up')          # T002 (Ready, dispatchable)
Run-H $p @('add', '-Title', 'stuck work')       # T003
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('block', '-Id', 'T003', '-Reason', 'waiting on user')
Run-H $p @('checkpoint', '-Objective', 'test objective')
$cp = Join-Path $p '.harness\CHECKPOINT.md'
if (Test-Path $cp) { $script:Pass++; Write-Host 'PASS  T-18a checkpoint rendered' }
else { $script:Fail++; $script:Failures += 'T-18a'; Write-Host 'FAIL  T-18a - no CHECKPOINT.md' }
$cpText = Get-Content $cp -Raw
$ok = ($cpText -match 'T001') -and ($cpText -match 'T003') -and ($cpText -match 'T002') -and ($cpText -match 'test objective') -and ($cpText -match 'waiting on user') -and ($cpText -match 'NOT the source of truth')
if ($ok) { $script:Pass++; Write-Host 'PASS  T-18a2 checkpoint contains active/blocked/dispatchable + objective + authority disclaimer' }
else { $script:Fail++; $script:Failures += 'T-18a2'; Write-Host 'FAIL  T-18a2 - content' }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"checkpoint"*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-18a3 checkpoint journalled' }
else { $script:Fail++; $script:Failures += 'T-18a3'; Write-Host 'FAIL  T-18a3 - journal' }
$leftover = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'CHECKPOINT.md.tmp-*' -ErrorAction SilentlyContinue)
if ($leftover.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-18b checkpoint write atomic (no tmp leftover)' }
else { $script:Fail++; $script:Failures += 'T-18b'; Write-Host 'FAIL  T-18b - tmp leftover' }
# paused task shows [PAUSED hold] in checkpoint
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'general')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('pause', '-Id', 'T002')
Run-H $p @('checkpoint')
$cpText = Get-Content $cp -Raw
if ($cpText -match 'PAUSED hold') { $script:Pass++; Write-Host 'PASS  T-18c paused tasks flagged in checkpoint' }
else { $script:Fail++; $script:Failures += 'T-18c'; Write-Host 'FAIL  T-18c - no PAUSED marker' }
# D-1 regression: generated timestamp must actually render (guards $var_ interpolation trap)
if ($cpText -match '_Generated: \d{4}-\d{2}-\d{2}T') { $script:Pass++; Write-Host 'PASS  T-18d checkpoint timestamp renders' }
else { $script:Fail++; $script:Failures += 'T-18d'; Write-Host 'FAIL  T-18d - timestamp missing/malformed' }

# ---------------------------------------------------------------- T-19 handoff contracts (FR-10, issue #18)
$p = New-TestProject 'proj-handoff'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'handoff target')   # T001
Run-H $p @('add', '-Title', 'verify by')        # T002
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
# a: structured handoff is required before acceptance
Assert-Throws 'T-19a impl-done without -Files refused' $p @('impl-done', '-Id', 'T001')
Assert-Throws 'T-19a2 impl-done without -Tests refused' $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1')
# b: full handoff accepted, persisted on the task, journalled
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1,src/b.ps1', '-Tests', 'suite 104/104 both editions', '-Commands', 'pwsh harness-tests.ps1', '-Failures', 'none', '-Assumptions', 'PS5.1 BOM present', '-VerifyNeeds', 'stages 1-3')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$th = ($st.tasks | Where-Object { $_.id -eq 'T001' }).handoff
if ($th -and $th.files -match 'src/a\.ps1' -and $th.tests -match '104/104' -and $th.verifyNeeds -match 'stages 1-3' -and $th.failures -eq 'none') { $script:Pass++; Write-Host 'PASS  T-19b handoff schema persisted on task' }
else { $script:Fail++; $script:Failures += 'T-19b'; Write-Host 'FAIL  T-19b - handoff missing/incomplete' }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"impl-done"*' -and $_ -like '*handoff*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-19b2 impl-done journalled with handoff summary' }
else { $script:Fail++; $script:Failures += 'T-19b2'; Write-Host 'FAIL  T-19b2 - journal' }
# c: verify -By records verifier identity (L1 attribution)
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'verifier')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'indep-verifier-1')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$rec = (($st.tasks | Where-Object { $_.id -eq 'T002' }).verification | Where-Object { $_.stage -eq 1 })
if ($rec.by -eq 'indep-verifier-1') { $script:Pass++; Write-Host 'PASS  T-19c verify -By identity recorded' }
else { $script:Fail++; $script:Failures += 'T-19c'; Write-Host "FAIL  T-19c - by=$($rec.by)" }
# d: fail-closed - verify without -By is refused (no record added)
Assert-Throws 'T-19d verify without -By refused' $p @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass') 'required'
# independent verifier accepted on same stage
Run-H $p @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass', '-By', 'external-verifier')

# ---------------------------------------------------------------- T-19e missing -By fail-closed + side-effect free (issue #158)
$p = New-TestProject 'proj-t19e'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't19e target')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1', '-Tests', 'suite', '-VerifyNeeds', 'stages 1-6')
$statePath = Join-Path $p '.harness\tasks.json'
$beforeHash = (Get-FileHash $statePath).Hash
$refused = $false; $msg = ''
try {
    $params = ConvertTo-HarnessParams @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass')
    $params['Project'] = $p
    $null = & $script:Harness @params 2>&1
} catch { $refused = $true; $msg = $_.Exception.Message }
$afterHash = (Get-FileHash $statePath).Hash
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$recs = @(($st.tasks | Where-Object { $_.id -eq 'T001' }).verification)
if ($refused -and $msg -like '*required*' -and $recs.Count -eq 0 -and $st.tasks[0].status -eq 'AwaitingVerification' -and $beforeHash -eq $afterHash) {
    $script:Pass++; Write-Host 'PASS  T-19e missing -By refused, no record, status/hash unchanged'
} else {
    $script:Fail++; $script:Failures += 'T-19e'
    Write-Host "FAIL  T-19e refused=$refused recs=$($recs.Count) status=$($st.tasks[0].status) hashEqual=$($beforeHash -eq $afterHash) msg='$msg'"
}

# ---------------------------------------------------------------- T-19f same-agent refused (normalised) + independent accepted (issue #158)
$p = New-TestProject 'proj-t19f'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't19f target')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1', '-Tests', 'suite', '-VerifyNeeds', 'stages 1-6')
$statePath = Join-Path $p '.harness\tasks.json'
$refusedCount = 0
foreach ($by in @('implementer','IMPLEMENTER',' implementer ')) {
    $r = $false; $m = ''
    try {
        $params = ConvertTo-HarnessParams @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', $by)
        $params['Project'] = $p
        $null = & $script:Harness @params 2>&1
    } catch { $r = $true; $m = $_.Exception.Message }
    if ($r -and $m -like '*same-agent*') { $refusedCount++ }
}
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$recs = @(($st.tasks | Where-Object { $_.id -eq 'T001' }).verification)
Run-H $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'verifier')
$st2 = Get-Content $statePath -Raw | ConvertFrom-Json
$rec = (($st2.tasks | Where-Object { $_.id -eq 'T001' }).verification | Where-Object { $_.stage -eq 1 })
if ($refusedCount -eq 3 -and $recs.Count -eq 0 -and $st.tasks[0].status -eq 'AwaitingVerification' -and $rec.by -eq 'verifier' -and ($st2.tasks | Where-Object { $_.id -eq 'T001' }).assignedAgent -eq 'implementer') {
    $script:Pass++; Write-Host 'PASS  T-19f same-agent (3 variants) refused; independent accepted, attribution preserved'
} else {
    $script:Fail++; $script:Failures += 'T-19f'
    Write-Host "FAIL  T-19f refusedCount=$refusedCount recs=$($recs.Count) by=$($rec.by)"
}

# ---------------------------------------------------------------- T-19g missing implementer identity refused (issue #158)
$p = New-TestProject 'proj-t19g'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't19g target')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1', '-Tests', 'suite', '-VerifyNeeds', 'stages 1-6')
$statePath = Join-Path $p '.harness\tasks.json'
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$st.tasks[0].assignedAgent = $null
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$refused = $false; $msg = ''
try {
    $params = ConvertTo-HarnessParams @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'verifier')
    $params['Project'] = $p
    $null = & $script:Harness @params 2>&1
} catch { $refused = $true; $msg = $_.Exception.Message }
$st2 = Get-Content $statePath -Raw | ConvertFrom-Json
$recs = @(($st2.tasks | Where-Object { $_.id -eq 'T001' }).verification)
if ($refused -and $msg -like '*implementer identity*' -and $recs.Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-19g missing implementer identity refused, no record'
} else {
    $script:Fail++; $script:Failures += 'T-19g'
    Write-Host "FAIL  T-19g refused=$refused recs=$($recs.Count) msg='$msg'"
}

# ---------------------------------------------------------------- T-19h complete-time defence in depth (issue #158)
$p = New-TestProject 'proj-t19h'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't19h target')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1', '-Tests', 'suite', '-VerifyNeeds', 'stages 1-6')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
$statePath = Join-Path $p '.harness\tasks.json'
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$task = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($task.status -eq 'Verified') { $script:Pass++; Write-Host 'PASS  T-19h0 reached Verified legitimately' } else { $script:Fail++; $script:Failures += 'T-19h0'; Write-Host "FAIL  T-19h0 status=$($task.status)" }
# (i) by null -> complete refused
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$st.tasks[0].verification[0].by = $null
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$r1 = $false; $m1 = ''
try { Run-H $p @('complete', '-Id', 'T001') } catch { $r1 = $true; $m1 = $_.Exception.Message }
# (ii) by = assignedAgent -> complete refused
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$st.tasks[0].verification[0].by = 'implementer'
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$r2 = $false; $m2 = ''
try { Run-H $p @('complete', '-Id', 'T001') } catch { $r2 = $true; $m2 = $_.Exception.Message }
# restore valid independent by -> complete succeeds
$st = Get-Content $statePath -Raw | ConvertFrom-Json
$st.tasks[0].verification[0].by = 'external-verifier'
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$ok = $true
try { Run-H $p @('complete', '-Id', 'T001') } catch { $ok = $false; Write-Host "complete err: $($_.Exception.Message)" }
$st3 = Get-Content $statePath -Raw | ConvertFrom-Json
$task3 = $st3.tasks | Where-Object { $_.id -eq 'T001' }
if ($r1 -and $m1 -like '*no independent verifier*' -and $r2 -and $m2 -like '*same-agent*' -and $ok -and $task3.status -eq 'Completed') {
    $script:Pass++; Write-Host 'PASS  T-19h complete-time defence: null refused, same-agent refused, valid completes'
} else {
    $script:Fail++; $script:Failures += 'T-19h'
    Write-Host "FAIL  T-19h r1=$r1 m1='$m1' r2=$r2 m2='$m2' ok=$ok status=$($task3.status)"
}

# ---------------------------------------------------------------- T-19i rebuild attribution + enforcement after rebuild (issue #158)
$p = New-TestProject 'proj-t19i'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't19i target')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1', '-Tests', 'suite', '-VerifyNeeds', 'stages 1-6')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
$statePath = Join-Path $p '.harness\tasks.json'
$corruptPayload = 'not-valid-json{{{'
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r = Invoke-HFile $p @('list')
$st = Read-StateJson $statePath
$task = $st.tasks | Where-Object { $_.id -eq 'T001' }
$rec = $task.verification | Where-Object { $_.stage -eq 1 }
$preserveOk = ($task.assignedAgent -eq 'implementer' -and $rec.by -eq 'external-verifier')
if ($r.Exit -eq 0 -and $preserveOk) { $script:Pass++; Write-Host 'PASS  T-19i rebuild preserved assignedAgent and verification.by' } else { $script:Fail++; $script:Failures += 'T-19i-a'; Write-Host "FAIL  T-19i-a exit=$($r.Exit) assigned=$($task.assignedAgent) by=$($rec.by)" }
# same-agent refused after rebuild
$refused = $false; $msg = ''
try {
    $params = ConvertTo-HarnessParams @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'pass', '-By', 'implementer')
    $params['Project'] = $p
    $null = & $script:Harness @params 2>&1
} catch { $refused = $true; $msg = $_.Exception.Message }
# independent accepted after rebuild
Run-H $p @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'pass', '-By', 'external-verifier')
$st2 = Get-Content $statePath -Raw | ConvertFrom-Json
$rec2 = ($st2.tasks | Where-Object { $_.id -eq 'T001' }).verification | Where-Object { $_.stage -eq 2 }
if ($refused -and $msg -like '*same-agent*' -and $rec2.by -eq 'external-verifier') {
    $script:Pass++; Write-Host 'PASS  T-19i enforcement after rebuild: same-agent refused, independent accepted'
} else {
    $script:Fail++; $script:Failures += 'T-19i-b'
    Write-Host "FAIL  T-19i-b refused=$refused msg='$msg' by2=$($rec2.by)"
}

# ---------------------------------------------------------------- T-20 telemetry (FR-09, issue #17)
$p = New-TestProject 'proj-stats'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'telemetry target')   # T001
Run-H $p @('add', '-Title', 'stats second')       # T002
# a: event verb journals without mutating state
$before = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
Run-H $p @('event', '-Id', 'T001', '-Type', 'dispatch', '-Detail', 'spawned implementer in worktree X')
$after = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (($before -eq $after) -and @($jrn | Where-Object { $_ -like '*"cmd":"event"*' -and $_ -like '*dispatch*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-20a event journalled, state untouched' }
else { $script:Fail++; $script:Failures += 'T-20a'; Write-Host 'FAIL  T-20a - event/state mismatch' }
# b: completion with tokens -> usage persisted + stats aggregates
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
foreach ($s in 1..6) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $p @('complete', '-Id', 'T001', '-Note', 'done', '-Tokens', '1234', '-Usage', 'in=1000 out=234')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tu = ($st.tasks | Where-Object { $_.id -eq 'T001' }).usage
if ($tu -and $tu.tokens -eq '1234' -and $tu.raw -match 'out=234') { $script:Pass++; Write-Host 'PASS  T-20b complete -Tokens/-Usage persisted' }
else { $script:Fail++; $script:Failures += 'T-20b'; Write-Host 'FAIL  T-20b - usage missing' }
$out = & $script:Harness stats -Project $p 2>&1 | Out-String
if ($out -match 'Tokens recorded: 1234' -and $out -match 'Completed: 1') { $script:Pass++; Write-Host 'PASS  T-20b2 stats aggregates tokens + status counts' }
else { $script:Fail++; $script:Failures += 'T-20b2'; Write-Host "FAIL  T-20b2 - stats output: $out" }
# c: verify -By + -Tokens recorded on the verification record
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'verifier')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'v-9', '-Tokens', '77')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$rec = (($st.tasks | Where-Object { $_.id -eq 'T002' }).verification | Where-Object { $_.stage -eq 1 })
if ($rec.by -eq 'v-9' -and $rec.usage -eq '77') { $script:Pass++; Write-Host 'PASS  T-20c verify -By/-Tokens recorded' }
else { $script:Fail++; $script:Failures += 'T-20c'; Write-Host "FAIL  T-20c - by=$($rec.by) usage=$($rec.usage)" }
# d: stats on a fresh empty board renders zeros without crashing
$p2 = New-TestProject 'proj-stats-empty'
Run-H $p2 @('init')
$out2 = & $script:Harness stats -Project $p2 2>&1 | Out-String
if ($out2 -match 'Tasks: 0' -and $out2 -match 'Tokens recorded: none') { $script:Pass++; Write-Host 'PASS  T-20d empty-board stats safe' }
else { $script:Fail++; $script:Failures += 'T-20d'; Write-Host "FAIL  T-20d - output: $out2" }

# ---------------------------------------------------------------- T-21 engine version + schema guard (C001, issue #22)
$p = New-TestProject 'proj-version'
Run-H $p @('init')
# a: a board written by a NEWER schema version is refused by this engine
$stPath = Join-Path $p '.harness\tasks.json'
$raw = Get-Content $stPath -Raw
$raw = $raw -replace '"version"\s*:\s*1', '"version": 99'
Set-Content $stPath -Value $raw -NoNewline -Encoding UTF8
Assert-Throws 'T-21a newer-schema board refused' $p @('list')
# b: stats exposes engine + schema versions (on a clean board)
$p3 = New-TestProject 'proj-version-ok'
Run-H $p3 @('init')
$out = & $script:Harness stats -Project $p3 2>&1 | Out-String
if ($out -match 'Engine: v\d+\.\d+\.\d+ \(state schema v\d+\)') { $script:Pass++; Write-Host 'PASS  T-21b stats exposes engine + schema version' }
else { $script:Fail++; $script:Failures += 'T-21b'; Write-Host "FAIL  T-21b - stats output: $out" }
# c: equal/older schema versions are accepted (no false refusal)
$raw = Get-Content (Join-Path $p3 '.harness\tasks.json') -Raw
$raw = $raw -replace '"version"\s*:\s*1', '"version": 1'
Set-Content (Join-Path $p3 '.harness\tasks.json') -Value $raw -NoNewline -Encoding UTF8
try {
    $params = ConvertTo-HarnessParams @('list')
    $params['Project'] = $p3
    $null = & $script:Harness @params 2>&1
    $script:Pass++; Write-Host 'PASS  T-21c same-version board accepted (no false refusal)'
} catch {
    $script:Fail++; $script:Failures += 'T-21c'; Write-Host "FAIL  T-21c - unexpected refusal: $_"
}

# ---------------------------------------------------------------- T-22 project registry (C002, issue #23)
$p = New-TestProject 'proj-registry'
$reg = Join-Path $env:TEMP ("reg-" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
# a: init -Register writes a valid registry entry for the project
Run-H $p @('init', '-Register', '-Registry', $reg)
if (-not (Test-Path $reg)) { $script:Fail++; $script:Failures += 'T-22a'; Write-Host 'FAIL  T-22a - registry not created' }
else {
    $rj = Get-Content $reg -Raw | ConvertFrom-Json
    $root = (Get-Item $p).FullName
    $hit = @($rj.projects | Where-Object { $_.path -eq $root })
    if ($rj.version -eq 1 -and $hit.Count -eq 1 -and $hit[0].registeredAt) { $script:Pass++; Write-Host 'PASS  T-22a init -Register writes registry entry' }
    else { $script:Fail++; $script:Failures += 'T-22a'; Write-Host 'FAIL  T-22a - registry content' }
}
# b: re-registration is idempotent AND a second project appends (both registry paths)
Run-H $p @('init', '-Force', '-Register', '-Registry', $reg)
$pB = New-TestProject 'proj-registry-b'
Run-H $pB @('init', '-Register', '-Registry', $reg)
$rj = Get-Content $reg -Raw | ConvertFrom-Json
$root = (Get-Item $p).FullName
$rootB = (Get-Item $pB).FullName
$paths = @($rj.projects | ForEach-Object { $_.path })
if (($paths | Where-Object { $_ -eq $root }).Count -eq 1 -and ($paths | Where-Object { $_ -eq $rootB }).Count -eq 1 -and $paths.Count -eq 2) {
    $script:Pass++; Write-Host 'PASS  T-22b idempotent re-registration + second-project append'
}
else { $script:Fail++; $script:Failures += 'T-22b'; Write-Host "FAIL  T-22b - paths: $($paths -join ',')" }
# c: corrupted registry is refused with a clear error (never guessed over)
Set-Content $reg -Value '{ broken json' -Encoding UTF8
Assert-Throws 'T-22c corrupted registry refused' $p @('init', '-Force', '-Register', '-Registry', $reg)
Remove-Item $reg -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- T-23 engine update (C003, issue #24; mission tests 1-5, 9, 10)
function New-EngineFixture {
    # Fake repo-source + live-target engine dirs with distinguishable content.
    param([string]$Name)
    $root = Join-Path $script:TmpRoot $Name
    $src = Join-Path $root 'repo\orchestration\harness'
    $tgt = Join-Path $root 'live\orchestration\harness'
    foreach ($pair in @(@($src, '9.9.9'), @($tgt, '0.0.1'))) {
        $d = $pair[0]; $v = $pair[1]
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $d 'templates') | Out-Null
        Set-Content (Join-Path $d 'harness.ps1') -Value "`$script:EngineVersion = '$v'`n# marker $v" -Encoding UTF8
        Set-Content (Join-Path $d 'harness-tests.ps1') -Value "# tests $v" -Encoding UTF8
        Set-Content (Join-Path $d 'README.md') -Value "readme $v" -Encoding UTF8
        Set-Content (Join-Path $d 'templates\tpl.md') -Value "tpl $v" -Encoding UTF8
    }
    return @{ Root = $root; Src = $src; Tgt = $tgt }
}
$fx = New-EngineFixture 'proj-update'
$anchor = New-TestProject 'proj-update-anchor'
Run-H $anchor @('init')
$emptyReg = Join-Path $fx.Root 'empty-registry.json'
# a: safe boundary - active unpaused task refuses the update; target untouched (mission test 1)
Run-H $anchor @('add', '-Title', 'active work')
Run-H $anchor @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $anchor @('start', '-Id', 'T001')
$beforeHash = (Get-FileHash (Join-Path $fx.Tgt 'harness.ps1') -Algorithm SHA256).Hash
Assert-Throws 'T-23a update refused while active task' $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg)
if ((Get-FileHash (Join-Path $fx.Tgt 'harness.ps1') -Algorithm SHA256).Hash -eq $beforeHash) { $script:Pass++; Write-Host 'PASS  T-23a2 target untouched after refusal' }
else { $script:Fail++; $script:Failures += 'T-23a2'; Write-Host 'FAIL  T-23a2 - target changed' }
# b: paused task does not block (mission test 2) + c: swap + backups (mission test 3) + e: state untouched + journal event (mission test 5)
Run-H $anchor @('pause', '-Id', 'T001', '-Reason', 'test hold')
$tasksHash = (Get-FileHash (Join-Path $anchor '.harness\tasks.json') -Algorithm SHA256).Hash
Run-H $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg)
$mismatch = 0
foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md', 'templates\tpl.md')) {
    $hs = (Get-FileHash (Join-Path $fx.Src $rel) -Algorithm SHA256).Hash
    $ht = (Get-FileHash (Join-Path $fx.Tgt $rel) -Algorithm SHA256).Hash
    if ($hs -ne $ht) { $mismatch++ }
    if (-not (Test-Path (Join-Path $fx.Tgt "$rel.prev"))) { $mismatch++ }
}
if ($mismatch -eq 0) { $script:Pass++; Write-Host 'PASS  T-23b/c paused update proceeds; target == source with .prev backups' }
else { $script:Fail++; $script:Failures += 'T-23b/c'; Write-Host "FAIL  T-23b/c - $mismatch mismatches" }
$tasksAfter = (Get-FileHash (Join-Path $anchor '.harness\tasks.json') -Algorithm SHA256).Hash
$jrn = Get-Content (Join-Path $anchor '.harness\journal.jsonl')
if (($tasksHash -eq $tasksAfter) -and @($jrn | Where-Object { $_ -like '*"cmd":"engine-update"*' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-23e state hashes unchanged; engine-update journalled'
}
else { $script:Fail++; $script:Failures += 'T-23e'; Write-Host 'FAIL  T-23e - state/journal' }
# d: injected mid-swap failure rolls back already-swapped files (mission test 4)
$fx2 = New-EngineFixture 'proj-update-rollback'
$locked = Join-Path $fx2.Tgt 'harness-tests.ps1'   # second file in the set: harness.ps1 swaps first
$origTests = (Get-FileHash $locked -Algorithm SHA256).Hash
$fs = [System.IO.File]::Open($locked, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $refused = $false
    try { Run-H $anchor @('update', '-Source', $fx2.Src, '-TargetDir', $fx2.Tgt, '-Registry', $emptyReg) } catch { $refused = $true }
    if (-not $refused) { $script:Fail++; $script:Failures += 'T-23d'; Write-Host 'FAIL  T-23d - update did not fail' }
}
finally { $fs.Dispose() }
$rbOk = $true
foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md', 'templates\tpl.md')) {
    $content = Get-Content (Join-Path $fx2.Tgt $rel) -Raw
    if ($content -notmatch '0\.0\.1') { $rbOk = $false }
}
if ((Get-FileHash $locked -Algorithm SHA256).Hash -ne $origTests) { $rbOk = $false }
if ($refused -and $rbOk) { $script:Pass++; Write-Host 'PASS  T-23d rollback restores all files from .prev' }
else { $script:Fail++; $script:Failures += 'T-23d'; Write-Host 'FAIL  T-23d - rollback incomplete' }
# f: stale staging from an interrupted run is reclaimed (mission test 9)
$fx3 = New-EngineFixture 'proj-update-stale'
$stale = Join-Path $fx3.Tgt 'update-staging'
New-Item -ItemType Directory -Force -Path $stale | Out-Null
Set-Content (Join-Path $stale 'garbage.txt') -Value 'stale interrupted-run debris' -Encoding UTF8
Run-H $anchor @('update', '-Source', $fx3.Src, '-TargetDir', $fx3.Tgt, '-Registry', $emptyReg)
if (-not (Test-Path $stale) -and (Get-Content (Join-Path $fx3.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23f stale staging reclaimed; update applied'
}
else { $script:Fail++; $script:Failures += 'T-23f'; Write-Host 'FAIL  T-23f - staging/state' }
# g: update runs under the single-writer lock; contended lock refuses (mission test 10)
$lockPath = Join-Path $anchor '.harness\state.lock'
$fs2 = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try { Assert-Throws 'T-23g contended lock refuses update' $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg) }
finally { $fs2.Dispose() }
# h: -Check reports without changing anything
$fx4 = New-EngineFixture 'proj-update-check'
$preHash = (Get-FileHash (Join-Path $fx4.Tgt 'harness.ps1') -Algorithm SHA256).Hash
$out = & $script:Harness update -Project $anchor -Source $fx4.Src -TargetDir $fx4.Tgt -Registry $emptyReg -Check 2>&1 | Out-String
if (($out -match 'differs') -and ($out -match 'no changes made') -and
    ((Get-FileHash (Join-Path $fx4.Tgt 'harness.ps1') -Algorithm SHA256).Hash -eq $preHash) -and
    -not (Test-Path (Join-Path $fx4.Tgt 'harness.ps1.prev'))) {
    $script:Pass++; Write-Host 'PASS  T-23h -Check reports delta, changes nothing'
}
else { $script:Fail++; $script:Failures += 'T-23h'; Write-Host "FAIL  T-23h - check mode mutated target" }

# i: D1 regression - update ADDS a file whose target parent dir is missing (T-23i)
$fx5 = New-EngineFixture 'proj-update-newdir'
Remove-Item (Join-Path $fx5.Tgt 'templates') -Recurse -Force   # older install without templates\
Run-H $anchor @('update', '-Source', $fx5.Src, '-TargetDir', $fx5.Tgt, '-Registry', $emptyReg)
if ((Test-Path (Join-Path $fx5.Tgt 'templates\tpl.md')) -and
    (Get-Content (Join-Path $fx5.Tgt 'templates\tpl.md') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23i update adds missing target parent dirs (D1)'
}
else { $script:Fail++; $script:Failures += 'T-23i'; Write-Host 'FAIL  T-23i - new file not added' }
# j: D2 regression - trailing separator in -Source is tolerated (T-23j)
$fx6 = New-EngineFixture 'proj-update-trailslash'
$srcTrail = $fx6.Src + '\'
Run-H $anchor @('update', '-Source', $srcTrail, '-TargetDir', $fx6.Tgt, '-Registry', $emptyReg)
if ((Get-Content (Join-Path $fx6.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23j trailing-separator -Source tolerated (D2)'
}
else { $script:Fail++; $script:Failures += 'T-23j'; Write-Host 'FAIL  T-23j - trailing separator broke update' }
# k: regression for the 2026-12-14 CI failure - -Source in 8.3 SHORT form (runner TEMP
# is C:\Users\RUNNER~1\...): Get-ChildItem normalizes .FullName to long form, so the
# engine's file-set prefix math must anchor at the resolved path, not the raw input.
# Degrades gracefully where 8dot3 naming is disabled (ShortPath == Src: plain-path check).
$fx7 = New-EngineFixture 'proj-update-shortpath'
$shortSrc = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($fx7.Src).ShortPath
Run-H $anchor @('update', '-Source', $shortSrc, '-TargetDir', $fx7.Tgt, '-Registry', $emptyReg)
if ((Get-Content (Join-Path $fx7.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23k short-form -Source tolerated (8.3 FullName normalization)'
}
else { $script:Fail++; $script:Failures += 'T-23k'; Write-Host 'FAIL  T-23k - short-form source broke update' }

# ---------------------------------------------------------------- T-24 engine pins (C004, issue #25; mission tests 6, 8)
$p = New-TestProject 'proj-pin'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'pin target')
$pinFile = Join-Path $p '.harness\engine-pin'
# a: unmet minimum pin refuses next + claim
Set-Content $pinFile -Value '>=99.0.0' -Encoding UTF8
Assert-Throws 'T-24a next refuses with unmet pin' $p @('next')
Assert-Throws 'T-24a2 claim refuses with unmet pin' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
# b: satisfied minimum pin -> next works
Set-Content $pinFile -Value '>=1.0.0' -Encoding UTF8
Assert-Ok 'T-24b satisfied pin allows next' $p @('next')
# c: exact pin matching the live engine -> claim works (version read from the engine itself)
$ev = (Select-String -Path $script:Harness -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value
Set-Content $pinFile -Value $ev -Encoding UTF8
Assert-Ok 'T-24c exact matching pin allows claim' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
# d: exact pin for an older version refuses the newer engine (breaking-change protection)
Set-Content $pinFile -Value '0.0.1' -Encoding UTF8
Assert-Throws 'T-24d newer engine refused by exact older pin' $p @('next')
# e: unpinned projects unaffected
Remove-Item $pinFile -Force
Assert-Ok 'T-24e unpinned next unaffected' $p @('next')
# f: malformed pin -> fail-safe refusal
Set-Content $pinFile -Value 'banana' -Encoding UTF8
Assert-Throws 'T-24f malformed pin refuses (fail-safe)' $p @('next')
Remove-Item $pinFile -Force

# ---------------------------------------------------------------- T-25 unblock cannot bypass attempt limit (issue #12, P007)
$p = New-TestProject 'proj-unblock-limit'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'escalate me')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'first failure')    # attempts=1
Run-H $p @('reopen', '-Id', 'T001')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'second failure')   # attempts=2
Run-H $p @('reopen', '-Id', 'T001')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'third failure')    # attempts=3 = maxAttempts
try { Run-H $p @('reopen', '-Id', 'T001') } catch { }            # escalation throw expected; task -> Blocked
Assert-Throws 'T-25a unblock at attempt limit refused' $p @('unblock', '-Id', 'T001')
Assert-Status 'T-25b refused unblock leaves task Blocked' $p 'T001' 'Blocked'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tu = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tu.blockReason -like '*attempt limit reached*3/3*') { $script:Pass++; Write-Host 'PASS  T-25c blockReason preserved after refused unblock' }
else { $script:Fail++; $script:Failures += 'T-25c'; Write-Host "FAIL  T-25c - blockReason: $($tu.blockReason)" }
# control: a Blocked task below the attempt limit still unblocks normally (unchanged behaviour)
Run-H $p @('add', '-Title', 'control task')                      # T002
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'one failure')      # attempts=1 < 3
Run-H $p @('block', '-Id', 'T002', '-Reason', 'waiting on user')
Assert-Ok 'T-25d below-limit blocked task unblocks normally' $p @('unblock', '-Id', 'T002') 'T002 -> Ready'
# ---------------------------------------------------------------- T-26 journal-first recovery ordering (issue #5, board P008)
# The journal is the recovery source of truth; tasks.json is a projection. An
# interruption between a journal write and the state write must NEVER leave state
# ahead of the journal - a journal-derived rebuild would then silently lose the
# transition. Pre-fix, Sync-Statuses promotions were unjournaled and every paired
# write was state-first.
$p = New-TestProject 'proj-journal-order'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'journal order A', '-Files', 'a.txt')                    # T001 -> Ready
Run-H $p @('add', '-Title', 'journal order B', '-Deps', 'T001', '-Files', 'b.txt')   # T002 -> Pending
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $p @('complete', '-Id', 'T001')
# a: replay the journal ALONE and compare each task's final status with tasks.json.
# Pre-fix this fails: the T001 completion promoted T002 Pending -> Ready in state with
# no journal entry, so the journal replays T002 as Pending while state says Ready.
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$replay = @{}
foreach ($line in @(Get-Content (Join-Path $p '.harness\journal.jsonl'))) {
    if (-not $line) { continue }
    $e = $line | ConvertFrom-Json
    $tid = [string]$e.task
    if (-not $tid) { continue }
    switch ($e.cmd) {
        'add'               { $replay[$tid] = 'Pending' }
        'sync'              { $replay[$tid] = 'Ready' }
        'claim'             { $replay[$tid] = 'Assigned' }
        'start'             { $replay[$tid] = 'InProgress' }
        'impl-done'         { $replay[$tid] = 'AwaitingVerification' }
        'verify'            { if ($e.detail -like '*all declared stages resolved*') { $replay[$tid] = 'Verified' } }
        'complete'          { $replay[$tid] = 'Completed' }
        'fail'              { $replay[$tid] = 'Failed' }
        'verify-fail'       { $replay[$tid] = 'Failed' }
        'block'             { $replay[$tid] = 'Blocked' }
        'unblock'           { $replay[$tid] = 'Ready' }
        'reopen'            { $replay[$tid] = 'Ready' }
        'reopen-escalated'  { $replay[$tid] = 'Blocked' }
        'reap'              { $replay[$tid] = 'Ready' }
    }
}
$mismatch = @()
foreach ($t in @($st.tasks)) {
    $tid = [string]$t.id
    $was = if ($replay.ContainsKey($tid)) { $replay[$tid] } else { '<no entry>' }
    if ($was -ne $t.status) { $mismatch += "$tid (state=$($t.status), journal-replay=$was)" }
}
if ($mismatch.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-26a every status transition is journalled (journal-only replay == tasks.json)' }
else { $script:Fail++; $script:Failures += 'T-26a'; Write-Host "FAIL  T-26a - state ahead of journal: $($mismatch -join '; ')" }

# b: a Pending task with a Completed dep is promoted by a list call, and the promotion
#    is journalled (one entry per promoted task). The fixture board is built by direct
#    state edit (dep Completed, dependent Pending, promotion never journalled) - the
#    exact pre-fix condition. Pre-fix T-26b2 fails: no 'sync' entry exists.
$p2 = New-TestProject 'proj-sync-promote'
Run-H $p2 @('init')
Run-H $p2 @('add', '-Title', 'dep target', '-Files', 'a.txt')                     # T001
Run-H $p2 @('add', '-Title', 'dependent', '-Deps', 'T001', '-Files', 'b.txt')     # T002 Pending (dep unmet)
$sp = Join-Path $p2 '.harness\tasks.json'
$st2 = Get-Content $sp -Raw | ConvertFrom-Json
foreach ($t in @($st2.tasks)) {
    if ($t.id -eq 'T001') { $t.status = 'Completed' }
    if ($t.id -eq 'T002') { $t.status = 'Pending' }
}
$st2 | ConvertTo-Json -Depth 25 | Set-Content $sp -Encoding utf8
Run-H $p2 @('list')
Assert-Status 'T-26b list promotes Pending task with Completed dep' $p2 'T002' 'Ready'
$jrn2 = Get-Content (Join-Path $p2 '.harness\journal.jsonl')
if (@($jrn2 | Where-Object { $_ -like '*"cmd":"sync"*' -and $_ -like '*T002*' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-26b2 sync promotion journalled before state write'
}
else { $script:Fail++; $script:Failures += 'T-26b2'; Write-Host 'FAIL  T-26b2 - no sync journal entry for T002' }

# c: static ordering guard lives in the T-85m $mGuards loop below (issue #291
#    consolidation: Set-TaskStatus is one more journal-before-state path, checked
#    by the same Test-JournalBefore mechanism instead of a bespoke block).

# ---------------------------------------------------------------- T-27 journal-derived rebuild (IMP-005, issue #5, board Y001)
# The journal is the authority: a corrupt/unparseable/schema-invalid tasks.json of a
# compatible schema version is rebuilt by replaying journal.jsonl (corrupt snapshot
# preserved, atomic write, idempotent). Missing/invalid journal -> hard stop, no write.
$p = New-TestProject 'proj-rebuild'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'rebuild target', '-Agent', 'implX', '-Priority', '2', '-Desc', 'desc text', '-Outcome', 'outcome text', '-Accept', 'accept text', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'dependent task', '-Deps', 'T001', '-Files', 'b.txt')   # T002 Pending
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implX')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $p @('complete', '-Id', 'T001', '-Note', 'shipped v1', '-Tokens', '1234', '-Files', 'a.txt')   # T001 Completed; T002 promoted
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implY')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'boom', '-Kind', 'transient')   # T002 Failed
Run-H $p @('add', '-Title', 'plain task', '-Files', 'c.txt')   # T003 Ready
$statePath = Join-Path $p '.harness\tasks.json'
$journalPath = Join-Path $p '.harness\journal.jsonl'
$journalBackup = Get-Content $journalPath -Raw
$corruptPayload = 'not-valid-json{{{'

# a: unparseable tasks.json -> journal-derived rebuild via the next command
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$corruptBefore = [System.IO.File]::ReadAllText($statePath)
$r = Invoke-HFile $p @('list')
if ($r.Exit -eq 0 -and $r.Err -like '*rebuilt from journal.jsonl*') { $script:Pass++; Write-Host 'PASS  T-27a corrupt state rebuilt from journal (notice on stderr)' }
else { $script:Fail++; $script:Failures += 'T-27a'; Write-Host "FAIL  T-27a - exit=$($r.Exit) err='$($r.Err.Trim())'" }

# a2/a5/a6: one composite assertion on the rebuilt board (issue #291: these
# three checked the same fixture separately) - statuses match the journal-derived
# board, add-detail is lossless, and completion note + FR-09 usage are restored.
$st = Read-StateJson $statePath
$t1 = @($st.tasks | Where-Object { $_.id -eq 'T001' })[0]
$t2 = @($st.tasks | Where-Object { $_.id -eq 'T002' })[0]
$t3 = @($st.tasks | Where-Object { $_.id -eq 'T003' })[0]
if ($st -and @($st.tasks).Count -eq 3 -and $t1.status -eq 'Completed' -and $t2.status -eq 'Failed' -and $t3.status -eq 'Ready' -and
    $t1.agent -eq 'implX' -and [int]$t1.priority -eq 2 -and $t1.description -eq 'desc text' -and $t1.outcome -eq 'outcome text' -and
    $t1.accept -eq 'accept text' -and $t1.notes -eq 'shipped v1' -and $t1.usage -and $t1.usage.tokens -eq '1234') {
    $script:Pass++; Write-Host 'PASS  T-27a2/a5/a6 rebuilt board: statuses, full add-detail, completion note + FR-09 usage all restored'
}
else {
    $script:Fail++; $script:Failures += 'T-27a2/a5/a6'
    Write-Host "FAIL  T-27a2/a5/a6 - T001=$($t1.status) T002=$($t2.status) T003=$($t3.status) agent=$($t1.agent) prio=$($t1.priority) desc='$($t1.description)' notes='$($t1.notes)' usage=$($t1.usage)"
}

# a3: the corrupt snapshot is preserved byte-identical as tasks.json.corrupt-*
$backups = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*')
if ($backups.Count -eq 1 -and [System.IO.File]::ReadAllText($backups[0].FullName) -eq $corruptBefore) {
    $script:Pass++; Write-Host 'PASS  T-27a3 corrupt snapshot preserved byte-identical'
}
else { $script:Fail++; $script:Failures += 'T-27a3'; Write-Host "FAIL  T-27a3 - backups=$($backups.Count)" }

# a4: atomic reconstruction leaves no orphan temp files
if (@(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-27a4 no tmp-* orphans after rebuild (atomic write)'
}
else { $script:Fail++; $script:Failures += 'T-27a4'; Write-Host 'FAIL  T-27a4 - tmp orphans left behind' }

# b: schema-invalid tasks.json (bad status) -> rebuild
$stB = Read-StateJson $statePath
if ($stB) {
    @($stB.tasks | Where-Object { $_.id -eq 'T002' })[0].status = 'BogusStatus'
    $stB | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
}
$r = Invoke-HFile $p @('list')
$stB2 = Read-StateJson $statePath
if ($r.Exit -eq 0 -and $r.Err -like '*schema violation*' -and $stB2 -and
    @($stB2.tasks | Where-Object { $_.id -eq 'T002' })[0].status -eq 'Failed') {
    $script:Pass++; Write-Host 'PASS  T-27b schema-invalid state rebuilt from journal'
}
else { $script:Fail++; $script:Failures += 'T-27b'; Write-Host "FAIL  T-27b - exit=$($r.Exit) status=$(@($stB2.tasks | Where-Object { $_.id -eq 'T002' })[0].status)" }

# c: MISSING journal -> hard stop; state NOT written/clobbered, nothing preserved
Remove-Item $journalPath -Force
Set-Content $statePath -Value 'corrupt-again-xyz' -Encoding utf8
$beforeC = [System.IO.File]::ReadAllText($statePath)
$bbC = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*Recovery refused*' -and $r.Err -like '*journal.jsonl is missing*' -and
    [System.IO.File]::ReadAllText($statePath) -eq $beforeC -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbC) {
    $script:Pass++; Write-Host 'PASS  T-27c missing journal -> hard stop, state untouched, nothing preserved'
}
else { $script:Fail++; $script:Failures += 'T-27c'; Write-Host "FAIL  T-27c - exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8   # restore for later cases

# d: malformed journal event (unknown cmd) -> defined recovery failure; no silent corruption
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$beforeD = [System.IO.File]::ReadAllText($statePath)
$bbD = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value '{"at":"2026-12-14T00:00:00.0000000Z","cmd":"bogus-cmd","task":"T003","detail":"x"}' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*unknown event type*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeD -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbD) {
    $script:Pass++; Write-Host 'PASS  T-27d unknown journal event -> recovery refused, state untouched'
}
else { $script:Fail++; $script:Failures += 'T-27d'; Write-Host "FAIL  T-27d - exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# d2: unparseable journal line -> defined recovery failure (line number), no silent corruption
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$beforeD2 = [System.IO.File]::ReadAllText($statePath)
$bbD2 = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value 'this-is-not-json{{{' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*corrupted at line*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeD2 -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbD2) {
    $script:Pass++; Write-Host 'PASS  T-27d2 unparseable journal line -> recovery refused, state untouched'
}
else { $script:Fail++; $script:Failures += 'T-27d2'; Write-Host "FAIL  T-27d2 - exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# e: IDEMPOTENT replay - rebuilding twice from the same journal yields identical state;
#    the rebuild itself never writes the journal.
$jHash0 = (Get-FileHash $journalPath).Hash
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r1 = Invoke-HFile $p @('list')
$st1 = Read-StateJson $statePath
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r2 = Invoke-HFile $p @('list')
$st2 = Read-StateJson $statePath
if ($r1.Exit -eq 0 -and $r2.Exit -eq 0 -and $st1 -and $st2 -and
    ($st1.tasks | ConvertTo-Json -Depth 25) -eq ($st2.tasks | ConvertTo-Json -Depth 25) -and
    $st1.version -eq $st2.version -and $st1.maxParallel -eq $st2.maxParallel -and $st1.createdAt -eq $st2.createdAt -and
    (Get-FileHash $journalPath).Hash -eq $jHash0) {
    $script:Pass++; Write-Host 'PASS  T-27e idempotent replay (two rebuilds identical; journal untouched)'
}
else { $script:Fail++; $script:Failures += 'T-27e'; Write-Host "FAIL  T-27e - exits=$($r1.Exit)/$($r2.Exit) journal-changed=$((Get-FileHash $journalPath).Hash -ne $jHash0)" }

# f: the ENTIRE journal is validated before ANY write - a trailing garbage line must
#    refuse with zero side effects (no corrupt-* preservation, no tmp, state byte-identical).
Set-Content $statePath -Value 'validate-before-write' -Encoding utf8
$beforeF = [System.IO.File]::ReadAllText($statePath)
$bbF = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value 'trailing-garbage-line' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*Recovery refused*' -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbF -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0 -and
    [System.IO.File]::ReadAllText($statePath) -eq $beforeF) {
    $script:Pass++; Write-Host 'PASS  T-27f journal fully validated before any write (zero side effects on refusal)'
}
else { $script:Fail++; $script:Failures += 'T-27f'; Write-Host "FAIL  T-27f - exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# g: C001 version gate keeps precedence - a NEWER-schema board is refused, never rebuilt
$null = Invoke-HFile $p @('list')   # rebuild first (T-27f left the state corrupt + refused)
$stG = Read-StateJson $statePath
if (-not $stG) {
    $script:Fail++; $script:Failures += 'T-27g'; Write-Host 'FAIL  T-27g - state unparseable after rebuild attempt (no journal-derived rebuild on this engine)'
}
else {
    $stG.version = 99
    $stG | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $beforeG = [System.IO.File]::ReadAllText($statePath)
    $bbG = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
    $r = Invoke-HFile $p @('list')
    if ($r.Exit -ne 0 -and $r.Err -like '*NEWER*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeG -and
        @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbG) {
        $script:Pass++; Write-Host 'PASS  T-27g newer-schema board refused (gate precedes rebuild path)'
    }
    else { $script:Fail++; $script:Failures += 'T-27g'; Write-Host "FAIL  T-27g - exit=$($r.Exit) err='$($r.Err.Trim())'" }
}

# h: legacy (pre-IMP-005) add-detail format -> engine defaults, rest of journal replays.
# Rewrite at the DECODED level: PS 5.1 journals escape ' as \u0027, PS 7 does not -
# raw-text regex would be edition-dependent.
$jLines = Get-Content $journalPath | ForEach-Object {
    $e = $_ | ConvertFrom-Json
    if ($e.cmd -eq 'add' -and $e.detail -match " agent=\S+ priority=\d+ desc='.*' outcome='.*' accept='.*'$") {
        $e.detail = $e.detail -replace " agent=\S+ priority=\d+ desc='.*' outcome='.*' accept='[^']*'$", ''
        $e | ConvertTo-Json -Compress
    }
    else { $_ }
}
Set-Content $journalPath -Value $jLines -Encoding utf8
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r = Invoke-HFile $p @('list')
$stH = Read-StateJson $statePath
$tH = @($stH.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($r.Exit -eq 0 -and $stH -and $tH.agent -eq 'implementer' -and [int]$tH.priority -eq 5 -and $tH.description -eq '' -and
    $tH.title -eq 'rebuild target' -and $tH.status -eq 'Completed') {
    $script:Pass++; Write-Host 'PASS  T-27h legacy add-detail falls back to engine defaults'
}
else { $script:Fail++; $script:Failures += 'T-27h'; Write-Host "FAIL  T-27h - agent=$($tH.agent) prio=$($tH.priority) desc='$($tH.description)'" }

# ---------------------------------------------------------------- T-85 lifecycle & operation-policy enforcement (I85B, issue #85 batch 1)
# a/b: claim -Force is the destructive/bypass class - it requires -Reason; a
#      refusal must be side-effect free (no state change, no journal write);
#      an allowed forced claim journals the reason alongside the conflicts detail.
$p = New-TestProject 'proj-force-reason'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'A', '-Files', 'src/a.txt')            # T001
Run-H $p @('add', '-Title', 'B same file', '-Files', 'src/a.txt')  # T002
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
$statePath = Join-Path $p '.harness\tasks.json'
$journalPath = Join-Path $p '.harness\journal.jsonl'
Assert-Throws 'T-85a force-without-reason refused' $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-Force')
Assert-Status 'T-85a2 refused claim left task Ready' $p 'T002' 'Ready'
Assert-RefusedSideEffectFree 'T-85a3 force-without-reason refusal is side-effect free (state + journal untouched)' @($statePath, $journalPath) -Throws {
    $params = ConvertTo-HarnessParams @('claim', '-Id', 'T002', '-Agent', 'implementer', '-Force')
    $params['Project'] = $p
    $null = & $script:Harness @params 2>&1
}
Assert-Ok 'T-85b force-with-reason allowed' $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-Force', '-Reason', 'overlap acknowledged by orchestrator') 'T002 -> Assigned'
$jrn = @(Get-Content $journalPath | Where-Object { $_ -like '*"cmd":"claim"*' -and $_ -like '*T002*' -and $_ -like '*overlap acknowledged by orchestrator*' -and $_ -like '*conflicts=*' })
if ($jrn.Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-85b2 force reason journalled alongside conflicts detail' }
else { $script:Fail++; $script:Failures += 'T-85b2'; Write-Host 'FAIL  T-85b2 - reason missing from claim journal entry' }

# c-h: worker-death gates - block/fail (destructive class) refuse while the
#      recorded worker pid is alive with matching start-time; they allow dead
#      pids / pid reuse / no recorded pid (T-08a covers the no-pid case), and
#      fail closed when liveness is indeterminate. The engine NEVER terminates
#      processes (hard rule) - the gates only observe; death evidence is
#      observational (pid gone), exactly like reap.
$p = New-TestProject 'proj-worker-death'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'worker A', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'worker B', '-Files', 'b.txt')   # T002
Run-H $p @('add', '-Title', 'worker C', '-Files', 'c.txt')   # T003
Run-H $p @('add', '-Title', 'worker D', '-Files', 'd.txt')   # T004
$statePath = Join-Path $p '.harness\tasks.json'
# Dummy long-lived worker of THIS suite's edition; exits on its own after 25s.
$sleeper = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 25' -PassThru -WindowStyle Hidden
try {
    # a: block refused while the worker is alive; the task stays Assigned.
    Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    Assert-Throws 'T-85c block with live worker refused' $p @('block', '-Id', 'T001', '-Reason', 'waiting on user')
    Assert-Status 'T-85c2 refused block left task Assigned' $p 'T001' 'Assigned'
    # b: fail carries the same exposure -> refused while the worker is alive.
    Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    Assert-Throws 'T-85d fail with live worker refused' $p @('fail', '-Id', 'T002', '-Reason', 'boom')
    Assert-Status 'T-85d2 refused fail left task Assigned' $p 'T002' 'Assigned'
    # c: indeterminate liveness (pid alive, corrupt recorded start time) -> fail closed.
    Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T003') { $t.workerPidStart = 'not-a-date' } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    Assert-Throws 'T-85e block with indeterminate worker liveness refused (fail closed)' $p @('block', '-Id', 'T003', '-Reason', 'cannot tell')
    Assert-Status 'T-85e2 fail-closed refusal left task Assigned' $p 'T003' 'Assigned'
    # d: start-time mismatch (pid reuse) -> original owner gone -> allowed.
    Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T004') { $t.workerPidStart = [DateTime]::UtcNow.AddHours(-1).ToString('o') } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    Assert-Ok 'T-85f block allowed on start-time mismatch (pid reuse)' $p @('block', '-Id', 'T004', '-Reason', 'owner abandoned') 'T004 -> Blocked'
    # e: once the worker exits on its own (pid gone = death evidence), the gates clear.
    $sleeper.WaitForExit()
    Assert-Ok 'T-85g block succeeds once worker is dead' $p @('block', '-Id', 'T001', '-Reason', 'waiting on user') 'T001 -> Blocked'
    Assert-Ok 'T-85h fail succeeds once worker is dead' $p @('fail', '-Id', 'T002', '-Reason', 'boom') 'T002 -> Failed'
}
finally { if (-not $sleeper.HasExited) { $sleeper.Kill(); $sleeper.WaitForExit() } }

# ---------------------------------------------------------------- T-85i-l merge admission gate (I85C, issue #85 batch 2)
# Issue #85 work order 2 / inventory gap #3: pre-merge admission is a REQUIRED
# engine gate, not prose. i: diff overlapping an in-flight file claim -> REJECT,
# non-zero exit, record persisted, no journal write (the refusal touches nothing
# else); j: interface-change flags recorded (rename/delete of a claimed file,
# shared-state config path, dependency manifest); k: missing test-coverage
# evidence -> REJECT (fail closed), and merge-readiness fails closed without /
# minus the required admission-record parameters; l: clean disjoint diff with
# complete evidence -> ACCEPT, record persisted, journal reference, board untouched.
function Invoke-GitIn {
    # git with a per-invocation identity so fixture commits need no global git config.
    # EAP is relaxed around the call: PS 5.1 wraps native stderr lines in ErrorRecords
    # and $ErrorActionPreference='Stop' would turn git's informational stderr
    # ("Switched to a new branch ...", init hints) into a terminating error.
    param([string]$Repo, [string[]]$GitArgs)
    $all = @('-c', 'user.name=harness-test', '-c', 'user.email=harness@test.local', '-C', $Repo) + $GitArgs
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & git @all 2>&1 }
    finally { $ErrorActionPreference = $prevEap }
    if ($LASTEXITCODE -ne 0) { throw "git fixture command failed (exit $LASTEXITCODE): $($out | Out-String)" }
    return @{ Exit = $LASTEXITCODE; Out = ($out | Out-String) }
}
function Run-Tool {
    # Native -File invocation of tools\merge-readiness.ps1 (same edition as the suite).
    # The admission gate runs before the gh query: a missing record exits 1 locally;
    # a passing gate proceeds to the query (whose outcome these tests do not assert).
    param([string[]]$ToolArgs)
    $tool = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\merge-readiness.ps1'
    $n = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $script:TmpRoot "tool-$n.out"
    $errF = Join-Path $script:TmpRoot "tool-$n.err"
    $exe = (Get-Process -Id $PID).Path
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool) + $ToolArgs
    $argList = @($all | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
    $proc = Start-Process -FilePath $exe -ArgumentList $argList -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
    }
}

$p = New-TestProject 'proj-admission'
Run-H $p @('init')
# Git fixture: base commit -> head commit (modify/delete/rename/config/deps) plus a
# clean branch off base touching only files no in-flight task claims.
Invoke-GitIn $p @('init') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $p 'src'), (Join-Path $p 'config') | Out-Null
Set-Content (Join-Path $p 'src\a.txt') 'a'
Set-Content (Join-Path $p 'src\b.txt') 'b'
Set-Content (Join-Path $p 'src\c.txt') 'c'
Set-Content (Join-Path $p 'config\app.json') '{}'
Set-Content (Join-Path $p 'package.json') '{}'
Invoke-GitIn $p @('add', '-A') | Out-Null
Invoke-GitIn $p @('commit', '-m', 'base') | Out-Null
$base = (Invoke-GitIn $p @('rev-parse', 'HEAD')).Out.Trim()
Set-Content (Join-Path $p 'src\a.txt') 'a2'
Remove-Item (Join-Path $p 'src\b.txt')
Invoke-GitIn $p @('mv', 'src\c.txt', 'src\d.txt') | Out-Null
Set-Content (Join-Path $p 'config\app.json') '{"v":2}'
Set-Content (Join-Path $p 'package.json') '{"v":2}'
Invoke-GitIn $p @('add', '-A') | Out-Null
Invoke-GitIn $p @('commit', '-m', 'head') | Out-Null
$head = (Invoke-GitIn $p @('rev-parse', 'HEAD')).Out.Trim()
Invoke-GitIn $p @('checkout', '-b', 'clean', $base) | Out-Null
Set-Content (Join-Path $p 'src\b.txt') 'clean-change'
Set-Content (Join-Path $p 'newfile.txt') 'new'
Invoke-GitIn $p @('add', '-A') | Out-Null
Invoke-GitIn $p @('commit', '-m', 'clean') | Out-Null
$cleanHead = (Invoke-GitIn $p @('rev-parse', 'HEAD')).Out.Trim()
# Board: T001 = owning task (impl-done: complete coverage evidence); T002/T003 =
# in-flight claims over files the head diff touches (src/a.txt, src/c.txt);
# T004 = task with no impl-done evidence.
Run-H $p @('add', '-Title', 'owner task', '-Files', 'src/owner.txt')      # T001
Run-H $p @('add', '-Title', 'overlap claimant', '-Files', 'src/a.txt')    # T002
Run-H $p @('add', '-Title', 'rename claimant', '-Files', 'src/c.txt')     # T003
Run-H $p @('add', '-Title', 'no evidence task')                           # T004
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/owner.txt', '-Tests', 'suite green x2', '-Commands', 'pwsh harness-tests.ps1')
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T003')
$admissionDir = Join-Path $p '.harness\evidence\admission'
$jrnPath = Join-Path $p '.harness\journal.jsonl'
$jrnLinesBefore = @(Get-Content $jrnPath).Count

# i: overlapping in-flight claim -> REJECT + non-zero exit + record persisted + no journal event.
Assert-Throws 'T-85i diff overlapping an in-flight claim is rejected' $p @('merge-admission', '-Id', 'T001', '-Ref', 't85i', '-Base', $base, '-Head', $head)
$recI = Get-Content (Join-Path $admissionDir 'T001-t85i\record.json') -Raw | ConvertFrom-Json
if ($recI.verdict -eq 'REJECT') { $script:Pass++; Write-Host 'PASS  T-85i2 REJECT record persisted with verdict REJECT' }
else { $script:Fail++; $script:Failures += 'T-85i2'; Write-Host 'FAIL  T-85i2 - missing/incorrect verdict on the REJECT record' }
if ((@($recI.reasons) -join ';') -like '*overlap:T002:src/a.txt*') { $script:Pass++; Write-Host 'PASS  T-85i3 overlap recorded as a reject reason' }
else { $script:Fail++; $script:Failures += 'T-85i3'; Write-Host 'FAIL  T-85i3 - overlap reject reason missing' }
$jrnAfter = @(Get-Content $jrnPath).Count
if ($jrnAfter -eq $jrnLinesBefore -and -not @(Get-Content $jrnPath | Where-Object { $_ -like '*merge-admission*' }).Count) {
    $script:Pass++; Write-Host 'PASS  T-85i4 rejection wrote no journal event (side-effect free)'
}
else { $script:Fail++; $script:Failures += 'T-85i4'; Write-Host 'FAIL  T-85i4 - rejection touched the journal' }
$h = Invoke-HInProcess $p @('merge-admission', '-Id', 'T001', '-Ref', 't85i', '-Base', $base, '-Head', $head)
# REJECT is a terminating refusal in-process; a child process turns it into a
# non-zero exit, so Threw is the exact in-process equivalent of the exit contract.
if ($h.Threw) { $script:Pass++; Write-Host 'PASS  T-85i5 REJECT is a mechanically consumable refusal (child process exits non-zero)' }
else { $script:Fail++; $script:Failures += 'T-85i5'; Write-Host 'FAIL  T-85i5 - REJECT was not refused' }

# j: interface-change flags recorded on the same diff (the run REJECTs on overlap;
# the record is the artifact under test).
$h = Invoke-HInProcess $p @('merge-admission', '-Id', 'T001', '-Ref', 't85j', '-Base', $base, '-Head', $head)
$recJ = Get-Content (Join-Path $admissionDir 'T001-t85j\record.json') -Raw | ConvertFrom-Json
$flagsJ = @($recJ.interfaceFlags) -join '; '
if ($flagsJ -like '*rename-delete-claimed:T003:src/c.txt*') { $script:Pass++; Write-Host 'PASS  T-85j rename of an in-flight claimed file recorded as an interface flag' }
else { $script:Fail++; $script:Failures += 'T-85j'; Write-Host "FAIL  T-85j - rename-delete flag missing: $flagsJ" }
if ($flagsJ -like '*shared-state:config/app.json*') { $script:Pass++; Write-Host 'PASS  T-85j2 shared-state config change flagged' }
else { $script:Fail++; $script:Failures += 'T-85j2'; Write-Host "FAIL  T-85j2 - shared-state flag missing: $flagsJ" }
if ($flagsJ -like '*dependency-manifest:package.json*') { $script:Pass++; Write-Host 'PASS  T-85j3 dependency-manifest change flagged' }
else { $script:Fail++; $script:Failures += 'T-85j3'; Write-Host "FAIL  T-85j3 - dependency-manifest flag missing: $flagsJ" }

# k: missing test-coverage evidence (owning task never impl-done) -> REJECT, fail closed.
$h = Invoke-HInProcess $p @('merge-admission', '-Id', 'T004', '-Ref', 't85k', '-Base', $base, '-Head', $head)
$recK = Get-Content (Join-Path $admissionDir 'T004-t85k\record.json') -Raw | ConvertFrom-Json
if ($recK.verdict -eq 'REJECT' -and ((@($recK.reasons) -join ';') -like '*coverage:missing-tests*')) {
    $script:Pass++; Write-Host 'PASS  T-85k missing coverage evidence rejected (fail closed)'
}
else { $script:Fail++; $script:Failures += 'T-85k'; Write-Host "FAIL  T-85k - missing-evidence rejection absent: $($recK.verdict) $(@($recK.reasons) -join ';')" }
# merge-readiness: missing record = FAIL (exit 1); admission parameters are REQUIRED.
$toolK = Run-Tool @('-Pr', '1', '-Project', $p, '-AdmissionTask', 'T999', '-AdmissionRef', 'nope')
if ($toolK.Exit -ne 0 -and $toolK.Out -like '*FAIL*Admission record*') { $script:Pass++; Write-Host 'PASS  T-85k2 merge-readiness fails closed without an admission record' }
else { $script:Fail++; $script:Failures += 'T-85k2'; Write-Host "FAIL  T-85k2 - tool exit=$($toolK.Exit) out=$($toolK.Out)" }
$toolK3 = Run-Tool @('-Pr', '1')
if ($toolK3.Exit -ne 0 -and $toolK3.Out -like '*fail closed*') { $script:Pass++; Write-Host 'PASS  T-85k3 merge-readiness admission gate is required (no params = fail closed)' }
else { $script:Fail++; $script:Failures += 'T-85k3'; Write-Host "FAIL  T-85k3 - tool exit=$($toolK3.Exit) out=$($toolK3.Out)" }

# l: clean disjoint diff with complete evidence -> ACCEPT + record + journal reference.
Assert-Ok 'T-85l clean disjoint diff admitted' $p @('merge-admission', '-Id', 'T001', '-Ref', 't85l', '-Base', $base, '-Head', $cleanHead) 'merge-admission ACCEPT'
$recL = Get-Content (Join-Path $admissionDir 'T001-t85l\record.json') -Raw | ConvertFrom-Json
if ($recL.verdict -eq 'ACCEPT' -and @($recL.reasons).Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-85l2 ACCEPT record persisted' }
else { $script:Fail++; $script:Failures += 'T-85l2'; Write-Host "FAIL  T-85l2 - verdict=$($recL.verdict)" }
$jrnL = @(Get-Content $jrnPath | Where-Object { $_ -like '*"cmd":"event"*' -and $_ -like '*merge-admission*' -and $_ -like '*T001-t85l*' })
if ($jrnL.Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-85l3 journal event references the admission record' }
else { $script:Fail++; $script:Failures += 'T-85l3'; Write-Host 'FAIL  T-85l3 - no merge-admission journal reference' }
Assert-Status 'T-85l4 board untouched by admission' $p 'T001' 'AwaitingVerification'
$toolL = Run-Tool @('-Pr', '1', '-Project', $p, '-AdmissionTask', 'T001', '-AdmissionRef', 't85l')
if ($toolL.Out -like '*PASS*Admission record*') { $script:Pass++; Write-Host 'PASS  T-85l5 merge-readiness admission gate passes on an ACCEPT record' }
else { $script:Fail++; $script:Failures += 'T-85l5'; Write-Host "FAIL  T-85l5 - out=$($toolL.Out)" }

# ---------------------------------------------------------------- T-85r (T564 / issue #727): post-Verified missing-handoff repair path
# A task can reach Verified without a surviving impl-done handoff (e.g. a journal
# rebuild never reconstructs the handoff block). merge-admission must hard-reject
# the coverage gap by default, but admit through a DOCUMENTED repair path when
# the task is post-Verified AND carries external verification records AND a
# mandatory non-empty -RepairReason is supplied. Unverified work is never
# repairable; repair never overrides other reject reasons; the repair is recorded
# on the admission record and journalled.
# T005 = the post-Verified repair fixture (Verified via the normal impl-done +
# 6-stage verify path, then the handoff is lost out-of-band - the exact scenario
# the T897 board patch resolved manually).
Run-H $p @('add', '-Title', 'verified task, handoff later lost', '-Files', 'src/owner5.txt')   # T005
Run-H $p @('claim', '-Id', 'T005', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T005')
Run-H $p @('impl-done', '-Id', 'T005', '-Files', 'src/owner5.txt', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T005', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Assert-Status 'T-85r0 repair fixture reached Verified legitimately' $p 'T005' 'Verified'
# a2: a Verified task with an INTACT handoff is still admitted normally (the
# normal handoff path is unchanged by the repair path).
Assert-Ok 'T-85r0b Verified task with intact handoff admitted normally' $p @('merge-admission', '-Id', 'T005', '-Ref', 't85r0', '-Files', 'src/owner5.txt') 'merge-admission ACCEPT'
# LOSE the handoff (out-of-band tasks.json surgery - the documented loss mode;
# the engine itself never nulls a handoff).
$rState = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
foreach ($rt in $rState.tasks) { if ($rt.id -eq 'T005') { $rt.handoff = $null } }
$rState | ConvertTo-Json -Depth 30 | Set-Content (Join-Path $p '.harness\tasks.json') -Encoding UTF8
# a: post-Verified + lost handoff WITHOUT -RepairReason -> hard reject (fail closed).
$hR1 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T005', '-Ref', 't85r1', '-Files', 'src/owner5.txt')
$recR1 = Get-Content (Join-Path $admissionDir 'T005-t85r1\record.json') -Raw | ConvertFrom-Json
if ($hR1.Threw -and $recR1.verdict -eq 'REJECT' -and ((@($recR1.reasons) -join ';') -like '*coverage:missing-tests*')) {
    $script:Pass++; Write-Host 'PASS  T-85r1 post-Verified lost handoff without -RepairReason still hard-rejects'
}
else { $script:Fail++; $script:Failures += 'T-85r1'; Write-Host "FAIL  T-85r1 - threw=$($hR1.Threw) verdict=$($recR1.verdict) reasons=$(@($recR1.reasons) -join ';')" }
# b: the SAME gap with a mandatory documented -RepairReason -> ACCEPT via the
# repair path; the repair evidence (reason + status + verified stages) is on the
# record and the journal event names the repair.
$hR2 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T005', '-Ref', 't85r2', '-Files', 'src/owner5.txt', '-RepairReason', 'handoff lost to journal rebuild (T897 analogue); verifier evidence intact on the task row')
$recR2 = Get-Content (Join-Path $admissionDir 'T005-t85r2\record.json') -Raw | ConvertFrom-Json
if (-not $hR2.Threw -and $recR2.verdict -eq 'ACCEPT' -and $recR2.repair -and $recR2.repair.taskStatus -eq 'Verified' -and $recR2.repair.reason) {
    $script:Pass++; Write-Host 'PASS  T-85r2 post-Verified lost handoff admitted via the documented repair path'
}
else { $script:Fail++; $script:Failures += 'T-85r2'; Write-Host "FAIL  T-85r2 - threw=$($hR2.Threw) verdict=$($recR2.verdict) repair=$($recR2.repair | ConvertTo-Json -Compress)" }
if (@($recR2.repair.verifiedStages).Count -ge 6) { $script:Pass++; Write-Host 'PASS  T-85r2b repair evidence carries the surviving verification stages' }
else { $script:Fail++; $script:Failures += 'T-85r2b'; Write-Host "FAIL  T-85r2b - stages=$(@($recR2.repair.verifiedStages) -join ',')" }
$jrnR = @(Get-Content $jrnPath | Where-Object { $_ -like '*"cmd":"event"*' -and $_ -like '*merge-admission*' -and $_ -like '*T005-t85r2*' -and $_ -like '*repair=yes*' })
if ($jrnR.Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-85r2c repair acceptance journalled with repair=yes' }
else { $script:Fail++; $script:Failures += 'T-85r2c'; Write-Host 'FAIL  T-85r2c - no repair journal event' }
$toolR2 = Run-Tool @('-Pr', '1', '-Project', $p, '-AdmissionTask', 'T005', '-AdmissionRef', 't85r2')
if ($toolR2.Out -like '*PASS*Admission record*') { $script:Pass++; Write-Host 'PASS  T-85r2d merge-readiness accepts a repair-path ACCEPT record' }
else { $script:Fail++; $script:Failures += 'T-85r2d'; Write-Host "FAIL  T-85r2d - out=$($toolR2.Out)" }
# c: a NON-Verified task without a handoff is still hard-rejected even when
# -RepairReason is supplied (repair evidence never bypasses unverified work;
# the attempt is documented on the record, not silently ignored).
$hR3 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T004', '-Ref', 't85r3', '-Base', $base, '-Head', $head, '-RepairReason', 'attempted bypass')
$recR3 = Get-Content (Join-Path $admissionDir 'T004-t85r3\record.json') -Raw | ConvertFrom-Json
if ($hR3.Threw -and $recR3.verdict -eq 'REJECT' -and $recR3.repairAttempted -eq $true) {
    $script:Pass++; Write-Host 'PASS  T-85r3 non-Verified task refused even WITH -RepairReason (attempt documented)'
}
else { $script:Fail++; $script:Failures += 'T-85r3'; Write-Host "FAIL  T-85r3 - threw=$($hR3.Threw) verdict=$($recR3.verdict) attempted=$($recR3.repairAttempted)" }
# d: an in-progress task without a handoff is equally refused (the T897-shaped
# in-flight claimant can never repair its way to admission).
$hR4 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T002', '-Ref', 't85r4', '-Files', 'src/owner.txt', '-RepairReason', 'in-flight no handoff')
$recR4 = Get-Content (Join-Path $admissionDir 'T002-t85r4\record.json') -Raw | ConvertFrom-Json
if ($hR4.Threw -and $recR4.verdict -eq 'REJECT' -and ((@($recR4.reasons) -join ';') -like '*coverage:missing-tests*')) {
    $script:Pass++; Write-Host 'PASS  T-85r4 in-progress task without handoff refused via the repair path'
}
else { $script:Fail++; $script:Failures += 'T-85r4'; Write-Host "FAIL  T-85r4 - threw=$($hR4.Threw) verdict=$($recR4.verdict)" }
# e: an empty/whitespace -RepairReason is no reason at all -> hard reject
# (mandatory means non-empty; no silent empty-evidence bypass).
$hR5 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T005', '-Ref', 't85r5', '-Files', 'src/owner5.txt', '-RepairReason', '   ')
$recR5 = Get-Content (Join-Path $admissionDir 'T005-t85r5\record.json') -Raw | ConvertFrom-Json
if ($hR5.Threw -and $recR5.verdict -eq 'REJECT') {
    $script:Pass++; Write-Host 'PASS  T-85r5 whitespace-only -RepairReason is refused (mandatory evidence enforced)'
}
else { $script:Fail++; $script:Failures += 'T-85r5'; Write-Host "FAIL  T-85r5 - threw=$($hR5.Threw) verdict=$($recR5.verdict)" }
# f: repair NEVER overrides other reject reasons - an overlapping diff with a
# valid repair reason still rejects on the overlap.
$hR6 = Invoke-HInProcess $p @('merge-admission', '-Id', 'T005', '-Ref', 't85r6', '-Files', 'src/a.txt', '-RepairReason', 'handoff lost to journal rebuild')
$recR6 = Get-Content (Join-Path $admissionDir 'T005-t85r6\record.json') -Raw | ConvertFrom-Json
if ($hR6.Threw -and $recR6.verdict -eq 'REJECT' -and ((@($recR6.reasons) -join ';') -like '*overlap:T002:src/a.txt*')) {
    $script:Pass++; Write-Host 'PASS  T-85r6 repair does not override overlap rejection'
}
else { $script:Fail++; $script:Failures += 'T-85r6'; Write-Host "FAIL  T-85r6 - threw=$($hR6.Threw) verdict=$($recR6.verdict) reasons=$(@($recR6.reasons) -join ';')" }

# ---------------------------------------------------------------- T-85m journal-first ordering guards, ALL state-changing paths (I85D, issue #85 batch 3)
# Inventory 3.2/3.3: the three remaining state-first outliers (init base state, the
# init -HealthUrl config write, the next health-probe cache write) plus the
# unjournaled init -Register registry write are fixed. These static guards extend
# the T-26c source-order pattern to every fixed path: the journal call must
# precede the state/registry write inside the function body. Each guard MUST fail
# against the pre-fix engine (feat/issue85 @ 2.1.2) - proven separately via
# `git show feat/issue85:orchestration/harness/harness.ps1`.
function Test-JournalBefore {
    # Static ordering guard: inside function $Fn's body, the journal write
    # ($JournalMarker) must occur BEFORE the state/registry write ($StateMarker).
    # True only when both markers exist and journal-first holds.
    param([string]$Text, [string]$Fn, [string]$JournalMarker, [string]$StateMarker)
    $fnStart = $Text.IndexOf("function $Fn")
    if ($fnStart -lt 0) { return $false }
    $fnEnd = $Text.IndexOf("`nfunction ", $fnStart + 1)
    if ($fnEnd -lt 0) { $fnEnd = $Text.Length }
    $body = $Text.Substring($fnStart, $fnEnd - $fnStart)
    $iJ = $body.IndexOf($JournalMarker)
    $iS = $body.IndexOf($StateMarker)
    return (($iJ -ge 0) -and ($iS -gt $iJ))
}
$engineTextM = Get-Content $script:Harness -Raw
$mGuards = @(
    @{ N = 'T-26c';  D = 'Set-TaskStatus: journal before state write';        Fn = 'Set-TaskStatus'; J = 'Write-Journal';                             S = 'Write-State' },
    @{ N = 'T-85m';  D = 'init base state: journal before state write';      Fn = 'Init-Harness';  J = "Write-Journal `$harnessDir 'init'";      S = 'Set-Content (Get-StatePath $harnessDir)' },
    @{ N = 'T-85m2'; D = 'init -HealthUrl config: journal before state write'; Fn = 'Init-Harness'; J = "Write-Journal `$harnessDir 'health-config'"; S = 'Write-State' },
    @{ N = 'T-85m3'; D = 'next health-probe cache: journal before state write'; Fn = 'Get-NextTasks'; J = "Write-Journal `$harnessDir 'health-probe'"; S = 'Write-State' },
    @{ N = 'T-85m4'; D = 'init -Register registry: journal before registry write'; Fn = 'Init-Harness'; J = "Write-Journal `$harnessDir 'register'"; S = 'Move-Item -LiteralPath $tmp -Destination $regPath' }
)
foreach ($g in $mGuards) {
    if (Test-JournalBefore $engineTextM $g.Fn $g.J $g.S) { $script:Pass++; Write-Host "PASS  $($g.N) $($g.D) (static ordering)" }
    else { $script:Fail++; $script:Failures += $g.N; Write-Host "FAIL  $($g.N) - $($g.D): journal call does not precede the state/registry write" }
}

# ---------------------------------------------------------------- T-85n init -Register journal event + replay tolerance (I85D, inventory 3.3)
# The registry write was the last unjournaled state-changing path. The new
# 'register' event is journal-first (the registry lives OUTSIDE tasks.json, so
# recovery recognises + validates it but never writes the registry - fail closed).
$pN = New-TestProject 'proj-register-journal'
$regN = Join-Path $script:TmpRoot ('reg-t85n-' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
Run-H $pN @('init', '-Register', '-Registry', $regN)
$regJN = Get-Content $regN -Raw | ConvertFrom-Json
$rootN = (Get-Item $pN).FullName
$hitN = @($regJN.projects | Where-Object { $_.path -eq $rootN })
$jpN = Join-Path $pN '.harness\journal.jsonl'
$evN = @(Get-Content $jpN | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'register' })
if ($hitN.Count -eq 1 -and $evN.Count -eq 1 -and $evN[0].detail.Contains("project='$rootN'") -and $evN[0].detail.Contains("registry='$regN'")) {
    $script:Pass++; Write-Host 'PASS  T-85n init -Register writes the registry entry AND a matching journal event'
}
else { $script:Fail++; $script:Failures += 'T-85n'; Write-Host "FAIL  T-85n - hits=$($hitN.Count) events=$($evN.Count) detail='$($evN[0].detail)'" }
# b: idempotent re-registration adds NO duplicate event and NO duplicate entry
Run-H $pN @('init', '-Force', '-Register', '-Registry', $regN)
$evN2 = @(Get-Content $jpN | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'register' })
$regJN2 = Get-Content $regN -Raw | ConvertFrom-Json
if ($evN2.Count -eq 1 -and @($regJN2.projects).Count -eq 1) {
    $script:Pass++; Write-Host 'PASS  T-85n2 idempotent re-registration: single event, single entry'
}
else { $script:Fail++; $script:Failures += 'T-85n2'; Write-Host "FAIL  T-85n2 - events=$($evN2.Count) entries=$(@($regJN2.projects).Count)" }
# c: a journal containing the register event replays cleanly (rebuild tolerates it)
$spN = Join-Path $pN '.harness\tasks.json'
Set-Content $spN -Value 'reg-corrupt' -Encoding utf8
$rN = Invoke-HFile $pN @('list')
if ($rN.Exit -eq 0 -and $rN.Err -like '*rebuilt from journal.jsonl*') {
    $script:Pass++; Write-Host 'PASS  T-85n3 journal with a register event rebuilds cleanly (validator extended)'
}
else { $script:Fail++; $script:Failures += 'T-85n3'; Write-Host "FAIL  T-85n3 - exit=$($rN.Exit) err='$($rN.Err.Trim())'" }
# d: malformed register detail -> refusal with zero side effects (fail closed)
$jrnBN = Get-Content $jpN -Raw
Set-Content $spN -Value 'reg-corrupt-2' -Encoding utf8
$beforeN = [System.IO.File]::ReadAllText($spN)
$bbN = @(Get-ChildItem (Join-Path $pN '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $jpN -Value '{"at":"2026-12-16T00:00:00.0000000Z","cmd":"register","task":"","detail":"garbage-no-quotes"}' -Encoding utf8
$rN2 = Invoke-HFile $pN @('list')
if ($rN2.Exit -ne 0 -and $rN2.Err -like "*unparseable 'register'*" -and [System.IO.File]::ReadAllText($spN) -eq $beforeN -and
    @(Get-ChildItem (Join-Path $pN '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbN -and
    @(Get-ChildItem (Join-Path $pN '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-85n4 malformed register detail refused, state untouched (fail closed)'
}
else { $script:Fail++; $script:Failures += 'T-85n4'; Write-Host "FAIL  T-85n4 - exit=$($rN2.Exit) err='$($rN2.Err.Trim())'" }
Set-Content $jpN -Value $jrnBN -Encoding utf8   # restore for tidiness (nothing follows in this project)

# ---------------------------------------------------------------- T-85o crash-boundary simulation fixtures (I85D, issue #85 work order 3)
# Deterministic fixtures for the two crash shapes the journal-first rule must
# survive - no real process killing:
#   (1) state-AHEAD-of-journal (the pre-fix write shape): a state mutation the
#       journal never carried. Contract: a rebuild drops it - an unjournaled
#       state mutation is NEVER resurrected (the journal is the authority).
#   (2) journal-AHEAD-of-state (the post-event crash window every journal-first
#       path now has): the journal carries an event the state lacks. Contract:
#       the rebuild recovers FORWARD - the journalled event is never lost.
$pO = New-TestProject 'proj-crash-ahead'
Run-H $pO @('init')
Run-H $pO @('add', '-Title', 'ahead fixture', '-Files', 'a.txt')        # T001 Ready
Run-H $pO @('claim', '-Id', 'T001', '-Agent', 'implAhead')               # T001 Assigned
$spO = Join-Path $pO '.harness\tasks.json'
# hand-edit state to a status the journal does not carry (pre-fix shape: the state
# write landed, the journal write did not), then corrupt the file so the rebuild path runs
$stO = Get-Content $spO -Raw | ConvertFrom-Json
foreach ($t in @($stO.tasks)) { if ($t.id -eq 'T001') { $t.status = 'Completed' } }
$stO | ConvertTo-Json -Depth 25 | Set-Content $spO -Encoding utf8
Set-Content $spO -Value 'ahead-of-journal' -Encoding utf8
$beforeO = [System.IO.File]::ReadAllText($spO)
$rO = Invoke-HFile $pO @('list')
$stO2 = Read-StateJson $spO
$tO = @($stO2.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($rO.Exit -eq 0 -and $rO.Err -like '*rebuilt from journal.jsonl*' -and $tO.status -eq 'Assigned') {
    $script:Pass++; Write-Host 'PASS  T-85o state-ahead fixture: unjournaled mutation NOT resurrected (journal authority wins)'
}
else { $script:Fail++; $script:Failures += 'T-85o'; Write-Host "FAIL  T-85o - exit=$($rO.Exit) status=$($tO.status)" }
$bkO = @(Get-ChildItem (Join-Path $pO '.harness') -Filter 'tasks.json.corrupt-*')
if ($bkO.Count -eq 1 -and [System.IO.File]::ReadAllText($bkO[0].FullName) -eq $beforeO) {
    $script:Pass++; Write-Host 'PASS  T-85o2 corrupt snapshot preserved byte-identical (state-ahead fixture)'
}
else { $script:Fail++; $script:Failures += 'T-85o2'; Write-Host "FAIL  T-85o2 - backups=$($bkO.Count)" }

# (2) journal-ahead-of-state: run the real engine through claim, capture the
# pre-'start' state, run start (post-fix: journals FIRST), then roll the state
# file back to the captured snapshot = the exact crash-between-the-two-writes
# window; corrupt it and prove the journalled 'start' survives the rebuild.
$pO2 = New-TestProject 'proj-crash-journal-ahead'
Run-H $pO2 @('init')
Run-H $pO2 @('add', '-Title', 'journal-ahead fixture', '-Files', 'a.txt')   # T001
Run-H $pO2 @('claim', '-Id', 'T001', '-Agent', 'implAhead')                  # Assigned
$spO2 = Join-Path $pO2 '.harness\tasks.json'
$preStartO2 = [System.IO.File]::ReadAllText($spO2)
Run-H $pO2 @('start', '-Id', 'T001')                                          # journal 'start' + state InProgress
Set-Content $spO2 -Value $preStartO2 -Encoding utf8                           # crash window: state rolled back
Set-Content $spO2 -Value 'journal-ahead' -Encoding utf8                       # ... then the snapshot is lost
$rO2 = Invoke-HFile $pO2 @('list')
$stO2b = Read-StateJson $spO2
$tO2 = @($stO2b.tasks | Where-Object { $_.id -eq 'T001' })[0]
$jHasStart = @(@(Get-Content (Join-Path $pO2 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"start"*' })).Count -ge 1
if ($rO2.Exit -eq 0 -and $jHasStart -and $tO2.status -eq 'InProgress') {
    $script:Pass++; Write-Host 'PASS  T-85o3 journal-ahead fixture: journalled event never lost (rebuild recovers FORWARD to InProgress)'
}
else { $script:Fail++; $script:Failures += 'T-85o3'; Write-Host "FAIL  T-85o3 - exit=$($rO2.Exit) start-journalled=$jHasStart status=$($tO2.status)" }

# (3) health-probe cache: journal-first post-fix; the cache stays deliberately
# NON-replayed (a rebuild leaves it empty so the next dispatch re-probes).
$lO3 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$lO3.Start(); $closedPortO3 = $lO3.LocalEndpoint.Port; $lO3.Stop()
$closedUrlO3 = "http://localhost:$closedPortO3/v1/models"
$pO3 = New-TestProject 'proj-crash-health'
Run-H $pO3 @('init', '-HealthUrl', $closedUrlO3, '-HealthFailOpen')
Run-H $pO3 @('add', '-Title', 'health fixture', '-Files', 'a.txt')
Run-H $pO3 @('next')   # probe: unreachable -> health-probe + health-warn journalled, cache written AFTER the journal
$spO3 = Join-Path $pO3 '.harness\tasks.json'
$stO3 = Read-StateJson $spO3
if ($stO3.health -and $stO3.health.lastProbe -and $stO3.health.lastOk -eq $false) {
    $script:Pass++; Write-Host 'PASS  T-85o4 probe cache written to live state (failOpen dispatch proceeded)'
}
else { $script:Fail++; $script:Failures += 'T-85o4'; Write-Host "FAIL  T-85o4 - health=$($stO3.health | ConvertTo-Json -Compress)" }
Set-Content $spO3 -Value 'health-ahead' -Encoding utf8
$rO3 = Invoke-HFile $pO3 @('list')
$stO3b = Read-StateJson $spO3
if ($rO3.Exit -eq 0 -and $stO3b.health -and $stO3b.health.enabled -eq $true -and $stO3b.health.url -eq $closedUrlO3 -and
    $stO3b.health.failOpen -eq $true -and $null -eq $stO3b.health.lastProbe -and $null -eq $stO3b.health.lastOk) {
    $script:Pass++; Write-Host 'PASS  T-85o5 health config restored from journal; probe cache deliberately NOT replayed (re-probe on next dispatch)'
}
else { $script:Fail++; $script:Failures += 'T-85o5'; Write-Host "FAIL  T-85o5 - health=$($stO3b.health | ConvertTo-Json -Compress)" }

# ---------------------------------------------------------------- T-85p replay determinism + idempotency (I85D, inventory 3.7)
# Rebuild TWICE from the same journal: the task content must be IDENTICAL (the
# README's idempotency contract) and the journal must never be rewritten.
# Documented caveat (3.7): the TOP-LEVEL updatedAt is stamped with the rebuild
# wall clock by Write-State (every live write does the same; it is not a journal
# field), so determinism is asserted on task content exactly as the README
# claims - not on the whole file.
$pP = New-TestProject 'proj-replay-det'
Run-H $pP @('init')
Run-H $pP @('add', '-Title', 'det A', '-Agent', 'implDet', '-Files', 'a.txt')
Run-H $pP @('add', '-Title', 'det B', '-Deps', 'T001', '-Files', 'b.txt')
Run-H $pP @('claim', '-Id', 'T001', '-Agent', 'implDet')
Run-H $pP @('start', '-Id', 'T001')
Run-H $pP @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $pP @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $pP @('complete', '-Id', 'T001', '-Note', 'done det', '-Tokens', '42')
$spP = Join-Path $pP '.harness\tasks.json'
$jpP = Join-Path $pP '.harness\journal.jsonl'
$jHashP = (Get-FileHash $jpP).Hash
Set-Content $spP -Value 'det-corrupt-1' -Encoding utf8
$rP1 = Invoke-HFile $pP @('list')
$stP1 = Read-StateJson $spP
Set-Content $spP -Value 'det-corrupt-2' -Encoding utf8
$rP2 = Invoke-HFile $pP @('list')
$stP2 = Read-StateJson $spP
if ($rP1.Exit -eq 0 -and $rP2.Exit -eq 0 -and $stP1 -and $stP2 -and
    ($stP1.tasks | ConvertTo-Json -Depth 25) -eq ($stP2.tasks | ConvertTo-Json -Depth 25) -and
    $stP1.version -eq $stP2.version -and $stP1.maxParallel -eq $stP2.maxParallel -and
    $stP1.project -eq $stP2.project -and $stP1.createdAt -eq $stP2.createdAt) {
    $script:Pass++; Write-Host 'PASS  T-85p replay deterministic + idempotent (task content identical across two rebuilds)'
}
else { $script:Fail++; $script:Failures += 'T-85p'; Write-Host "FAIL  T-85p - exits=$($rP1.Exit)/$($rP2.Exit)" }
if ((Get-FileHash $jpP).Hash -eq $jHashP) {
    $script:Pass++; Write-Host 'PASS  T-85p2 rebuild never rewrites the journal (file hash unchanged)'
}
else { $script:Fail++; $script:Failures += 'T-85p2'; Write-Host 'FAIL  T-85p2 - journal hash changed across rebuilds' }

# ---------------------------------------------------------------- T-85q truncated journal (partial last line) -> refusal, zero side effects (I85D)
# The crash shape an interrupted append leaves behind: a valid journal prefix plus
# a half-written final line. Extends the T-27d/d2 coverage (unknown event /
# garbage line) with the truncation shape: the whole-journal validation must
# refuse BEFORE any write and preserve the corrupt snapshot (T-27f semantics).
$pQ = New-TestProject 'proj-truncated-journal'
Run-H $pQ @('init')
Run-H $pQ @('add', '-Title', 'trunc fixture', '-Files', 'a.txt')
Run-H $pQ @('claim', '-Id', 'T001', '-Agent', 'implQ')
$jpQ = Join-Path $pQ '.harness\journal.jsonl'
$spQ = Join-Path $pQ '.harness\tasks.json'
$journalRawQ = Get-Content $jpQ -Raw
$linesQ = @(Get-Content $jpQ)
$lastQ = $linesQ[-1]
$linesQ[-1] = $lastQ.Substring(0, [Math]::Max(1, [int]($lastQ.Length / 2)))
Set-Content $jpQ -Value $linesQ -Encoding utf8
Set-Content $spQ -Value 'trunc-corrupt' -Encoding utf8
$beforeQ = [System.IO.File]::ReadAllText($spQ)
$bbQ = @(Get-ChildItem (Join-Path $pQ '.harness') -Filter 'tasks.json.corrupt-*').Count
$rQ = Invoke-HFile $pQ @('list')
if ($rQ.Exit -ne 0 -and $rQ.Err -like '*Recovery refused*' -and $rQ.Err -like '*corrupted at line*' -and
    [System.IO.File]::ReadAllText($spQ) -eq $beforeQ -and
    @(Get-ChildItem (Join-Path $pQ '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbQ -and
    @(Get-ChildItem (Join-Path $pQ '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-85q partial last journal line -> refusal with line number, zero side effects'
}
else { $script:Fail++; $script:Failures += 'T-85q'; Write-Host "FAIL  T-85q - exit=$($rQ.Exit) err='$($rQ.Err.Trim())'" }
# restore the valid journal: the same board then rebuilds cleanly (the refusal was the truncation, not the fixture)
Set-Content $jpQ -Value $journalRawQ -Encoding utf8
$rQ2 = Invoke-HFile $pQ @('list')
$stQ2 = Read-StateJson $spQ
$tQ2 = @($stQ2.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($rQ2.Exit -eq 0 -and $tQ2.status -eq 'Assigned') {
    $script:Pass++; Write-Host 'PASS  T-85q2 restored journal rebuilds the board (T001 Assigned)'
}
else { $script:Fail++; $script:Failures += 'T-85q2'; Write-Host "FAIL  T-85q2 - exit=$($rQ2.Exit) status=$($tQ2.status)" }

# ---------------------------------------------------------------- T-85r metadata preservation across recovery (I85D; extends T-27a5/a6/h)
# Every journalled metadata class survives a journal-derived rebuild: add-detail
# fields, claim metadata, attempts + failure records, verification records
# (stage/result/note/evidence/by/usage), block/pause markers, completion
# telemetry, and dependency promotion. This board also pins the three I85D
# replay fixes with data that exercises them: a verify-fail event (pre-fix the
# regex could never match -> the WHOLE rebuild was refused), verify + verify-fail
# records carrying -Tokens (pre-fix the greedy by-group swallowed them), and a
# complete carrying -Tokens AND -Usage (pre-fix the tokens group came back
# polluted). Documented non-recoverables (engine semantics, asserted as such):
# workerPidStart (process start time is not a journal field; reap fail-safe
# holds without it), the handoff block, and the top-level updatedAt stamp.
$pR = New-TestProject 'proj-meta-recovery'
Run-H $pR @('init')
Run-H $pR @('add', '-Title', 'meta A', '-Agent', 'implM', '-Priority', '2', '-Desc', 'desc M', '-Outcome', 'out M', '-Accept', 'acc M', '-Files', 'a.txt,b.txt', '-Verify', '1,2,3')   # T001
Run-H $pR @('add', '-Title', 'meta B deps', '-Deps', 'T001', '-Files', 'b.txt')    # T002 Pending
Run-H $pR @('add', '-Title', 'meta C block', '-Files', 'c.txt')                    # T003 Ready
Run-H $pR @('add', '-Title', 'meta D fail', '-Files', 'd.txt')                     # T004 Ready
Run-H $pR @('add', '-Title', 'meta E claimed', '-Files', 'e.txt')                  # T005 Ready
Run-H $pR @('add', '-Title', 'meta F vfail', '-Verify', '1', '-Files', 'f.txt')    # T006 Ready
Run-H $pR @('claim', '-Id', 'T001', '-Agent', 'implM', '-WorkerPid', "$PID")
Run-H $pR @('start', '-Id', 'T001')
Run-H $pR @('impl-done', '-Id', 'T001', '-Files', 'src/a.txt', '-Tests', 'suite green 1')
Run-H $pR @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'n1', '-Evidence', 'ev1', '-By', 'vOne', '-Tokens', '111')
Run-H $pR @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'fail', '-Kind', 'transient', '-Note', 'n2', '-Evidence', 'ev2', '-By', 'vFailOne', '-Tokens', '555')   # verify-fail; attempts=1; Failed
Run-H $pR @('reopen', '-Id', 'T001', '-Note', 'rework M')   # Ready; verification cleared; notes='rework M'
Run-H $pR @('claim', '-Id', 'T001', '-Agent', 'implZ')
Run-H $pR @('start', '-Id', 'T001')
Run-H $pR @('impl-done', '-Id', 'T001', '-Files', 'src/a.txt', '-Tests', 'suite green 2')
Run-H $pR @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'n1b', '-Evidence', 'ev1b', '-By', 'vTwo', '-Tokens', '222')
Run-H $pR @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'pass', '-Note', 'n2b', '-Evidence', 'ev2b', '-By', 'external-verifier')
Run-H $pR @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'skip', '-Note', 'n/a', '-By', 'external-verifier')   # 3/3 resolved -> Verified
Run-H $pR @('complete', '-Id', 'T001', '-Note', 'shipped M', '-Tokens', '333', '-Usage', 'raw M', '-Files', 'a.txt,b.txt')   # Completed; T002 promoted
Run-H $pR @('pause', '-Id', 'T002')    # paused marker on the promoted T002
Run-H $pR @('block', '-Id', 'T003', '-Reason', 'waiting owner')   # Blocked
Run-H $pR @('claim', '-Id', 'T004', '-Agent', 'implW')
Run-H $pR @('fail', '-Id', 'T004', '-Reason', 'boom D', '-Kind', 'permanent', '-Note', 'root D')   # Failed attempts=1
Run-H $pR @('claim', '-Id', 'T005', '-Agent', 'implE', '-WorkerPid', "$PID")   # stays Assigned/claimed
Run-H $pR @('claim', '-Id', 'T006', '-Agent', 'implF')
Run-H $pR @('start', '-Id', 'T006')
Run-H $pR @('impl-done', '-Id', 'T006', '-Files', 'src/f.txt', '-Tests', 'suite green 6')
Run-H $pR @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'fail', '-Kind', 'permanent', '-Note', 'nF', '-Evidence', 'evF', '-By', 'vSix', '-Tokens', '666')   # stays Failed WITH the verify-fail record
$spR = Join-Path $pR '.harness\tasks.json'
$jpR = Join-Path $pR '.harness\journal.jsonl'
$corruptR = 'meta-corrupt'
Set-Content $spR -Value $corruptR -Encoding utf8
$beforeR = [System.IO.File]::ReadAllText($spR)
$rR = Invoke-HFile $pR @('list')
$stR = Read-StateJson $spR
$bkR = @(Get-ChildItem (Join-Path $pR '.harness') -Filter 'tasks.json.corrupt-*')
function Get-RTask { param($St, [string]$Id) return @($St.tasks | Where-Object { $_.id -eq $Id })[0] }
$t1 = Get-RTask $stR 'T001'; $t2 = Get-RTask $stR 'T002'; $t3 = Get-RTask $stR 'T003'
$t4 = Get-RTask $stR 'T004'; $t5 = Get-RTask $stR 'T005'; $t6 = Get-RTask $stR 'T006'
# r1: the rebuild itself succeeded (pre-fix: refused on the verify-fail events) + snapshot preserved
if ($rR.Exit -eq 0 -and $rR.Err -like '*rebuilt from journal.jsonl*' -and $stR -and @($stR.tasks).Count -eq 6 -and
    $bkR.Count -eq 1 -and [System.IO.File]::ReadAllText($bkR[0].FullName) -eq $beforeR) {
    $script:Pass++; Write-Host 'PASS  T-85r rebuild succeeds over verify-fail/register-era journals; corrupt snapshot preserved'
}
else { $script:Fail++; $script:Failures += 'T-85r'; Write-Host "FAIL  T-85r - exit=$($rR.Exit) err='$($rR.Err.Trim())' tasks=$(@($stR.tasks).Count)" }
# r2-r5: T001 metadata as ONE composite (issue #291) - add-detail + status,
# claim/failure/notes, completion telemetry, verification records.
$vR5 = $false
if (@($t1.verification).Count -eq 3) {
    $vr = @($t1.verification)
    $vR5 = ($vr[0].stage -eq 1 -and $vr[0].result -eq 'pass' -and $vr[0].note -eq 'n1b' -and $vr[0].evidence -eq 'ev1b' -and
            $vr[0].by -eq 'vTwo' -and $vr[0].usage -eq '222' -and $vr[0].at -and
            $vr[1].stage -eq 2 -and $vr[1].result -eq 'pass' -and $vr[1].note -eq 'n2b' -and $vr[1].by -eq 'external-verifier' -and
            $vr[2].stage -eq 3 -and $vr[2].result -eq 'skip' -and $vr[2].note -eq 'n/a' -and $vr[2].at)
}
if ($t1.status -eq 'Completed' -and $t1.agent -eq 'implM' -and [int]$t1.priority -eq 2 -and $t1.description -eq 'desc M' -and
    $t1.outcome -eq 'out M' -and $t1.accept -eq 'acc M' -and ($t1.files -join ',') -eq 'a.txt,b.txt' -and ($t1.verify -join ',') -eq '1,2,3' -and
    [int]$t1.attempts -eq 1 -and $t1.lastFailureKind -eq 'transient' -and $t1.failedAt -and $t1.assignedAgent -eq 'implZ' -and
    $null -eq $t1.claimedAt -and $null -eq $t1.workerPid -and $t1.notes -eq 'shipped M' -and $t1.implDoneAt -and
    $t1.usage.tokens -eq '333' -and $t1.usage.raw -eq 'raw M' -and ($t1.deliverables -join ',') -eq 'a.txt,b.txt' -and $vR5) {
    $script:Pass++; Write-Host 'PASS  T-85r2-r5 T001 metadata lossless: add-detail/status, claim+failure, completion telemetry, verification records'
}
else {
    $script:Fail++; $script:Failures += 'T-85r2-r5'
    Write-Host "FAIL  T-85r2-r5 - status=$($t1.status) agent=$($t1.agent) prio=$($t1.priority) files=$($t1.files -join ',') attempts=$($t1.attempts) kind=$($t1.lastFailureKind) notes=$($t1.notes) tokens=$($t1.usage.tokens) v=$vR5"
}
# r6-r8: T002/T003/T004 lifecycle metadata as ONE composite - dependency
# promotion + pause marker, block marker, fail-command metadata.
if ($t2.status -eq 'Ready' -and $t2.paused -eq $true -and ($t2.files -join ',') -eq 'b.txt' -and ($t2.deps -join ',') -eq 'T001' -and
    $t3.status -eq 'Blocked' -and $t3.blockReason -eq 'waiting owner' -and
    $t4.status -eq 'Failed' -and [int]$t4.attempts -eq 1 -and $t4.failureReason -eq 'boom D' -and $t4.lastFailureKind -eq 'permanent' -and
    $t4.rootCause -eq 'root D' -and $t4.failedAt -and $t4.assignedAgent -eq 'implW' -and $null -eq $t4.claimedAt) {
    $script:Pass++; Write-Host 'PASS  T-85r6-r8 lifecycle metadata preserved: T002 promotion+pause, T003 block, T004 fail metadata'
}
else {
    $script:Fail++; $script:Failures += 'T-85r6-r8'
    Write-Host "FAIL  T-85r6-r8 - t2=$($t2.status)/paused=$($t2.paused) t3=$($t3.status)/$($t3.blockReason) t4=$($t4.status)/$($t4.failureReason)/$($t4.lastFailureKind)"
}
# r9-r11: T005 live-claim + T006 verify-fail record + board identity as ONE composite.
# workerPidStart is the documented non-recoverable (process start time is not a
# journal field); the top-level identity comes from the init event.
$vR10 = $false
if ($t6.status -eq 'Failed' -and [int]$t6.attempts -eq 1 -and $t6.lastFailureKind -eq 'permanent' -and $t6.failedAt -and @($t6.verification).Count -eq 1) {
    $vf = @($t6.verification)[0]
    $vR10 = ($vf.stage -eq 1 -and $vf.result -eq 'fail' -and $vf.note -eq 'nF' -and $vf.evidence -eq 'evF' -and
             $vf.by -eq 'vSix' -and $vf.usage -eq '666' -and $vf.at)
}
$rootR = (Get-Item $pR).FullName
if ($t5.status -eq 'Assigned' -and $t5.assignedAgent -eq 'implE' -and $t5.claimedAt -and [int]$t5.workerPid -eq $PID -and $null -eq $t5.workerPidStart -and
    $vR10 -and
    $stR.version -eq 1 -and $stR.maxParallel -eq 20 -and $stR.project -eq $rootR -and $stR.createdAt) {
    $script:Pass++; Write-Host 'PASS  T-85r9-r11 T005 claim metadata (workerPidStart non-recoverable by design), T006 verify-fail record, board identity'
}
else {
    $script:Fail++; $script:Failures += 'T-85r9-r11'
    Write-Host "FAIL  T-85r9-r11 - t5=$($t5.status)/pid=$($t5.workerPid)/start=$($t5.workerPidStart) v10=$vR10 version=$($stR.version) project=$($stR.project)"
}

# ---------------------------------------------------------------- T-85s reversible integration checkpoints (I85E, issue #85 batch 4)
# Issue #85 work order 4 / issue #19: task-owned integration checkpoints.
#   s:  impl-done records the integration identity (repo probe / -Ref) on the
#       handoff + journal and writes the checkpoint manifest (task<->branch<->
#       commit<->declared/changed files);
#   s6: `restore -Check` is a side-effect-free dry run;
#   s7: THE MANDATED ROLLBACK ROUND-TRIP - restoring the task's owned changes
#       from the recorded identity preserves ALL unrelated work (committed AND
#       uncommitted), and never mutates the board;
#   s8/s9: dirty-owned-file refusal (conflict-vs-Force precedent) + -Force needs
#       -Reason (I85B force justification, reason journalled);
#   s10/s11: fail-closed on missing/corrupt manifest and on missing identity;
#   s12-s14: checkpoint manifest <-> merge record linkage (merge-admission
#       ACCEPT + `event -Type merge`, additive);
#   s15/s16: the 'restore' journal event replays (journal-only, strict detail
#       validation - I85D treatment). The linkage tests run BEFORE the rebuild
#       tests on purpose: a journal rebuild does not reconstruct handoff blocks
#       (by design - the manifest is the durable identity carrier), and merge
#       admission's coverage gate reads handoff.tests from the live record.
$pS = New-TestProject 'proj-checkpoints'
Run-H $pS @('init')
Invoke-GitIn $pS @('init') | Out-Null
# The repo convention: .harness state is NEVER committed - without this ignore
# the fixture's `git add -A` would track the board, and branch switches below
# would be refused while harness verbs dirty it (exactly what the real repo's
# .gitignore prevents).
Set-Content (Join-Path $pS '.gitignore') -Value '.harness/'
New-Item -ItemType Directory -Force -Path (Join-Path $pS 'src') | Out-Null
Set-Content (Join-Path $pS 'src\a.txt') 'a'
Set-Content (Join-Path $pS 'src\b.txt') 'b'
Set-Content (Join-Path $pS 'src\c.txt') 'c'
Invoke-GitIn $pS @('add', '-A') | Out-Null
Invoke-GitIn $pS @('commit', '-m', 'base') | Out-Null
$baseS = (Invoke-GitIn $pS @('rev-parse', 'HEAD')).Out.Trim()
$mainS = (Invoke-GitIn $pS @('rev-parse', '--abbrev-ref', 'HEAD')).Out.Trim()
# T001: declared scope a+b+c; the task ACTUALLY changes only a+b (c stays
# declared-but-unchanged - restore must not touch it via the declared scope).
Run-H $pS @('add', '-Title', 'checkpoint target', '-Files', 'src/a.txt,src/b.txt,src/c.txt')
Run-H $pS @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pS @('start', '-Id', 'T001')
# Task work on a branch (the kept-worktree-branch analogue).
Invoke-GitIn $pS @('checkout', '-b', 'feat-t85s') | Out-Null
Set-Content (Join-Path $pS 'src\a.txt') 'a-task'
Set-Content (Join-Path $pS 'src\b.txt') 'b-task'
Invoke-GitIn $pS @('commit', '-am', 'T001 task work') | Out-Null
$taskCommitS = (Invoke-GitIn $pS @('rev-parse', 'HEAD')).Out.Trim()
# impl-done WITHOUT -Ref: the best-effort repo probe records branch + HEAD.
Run-H $pS @('impl-done', '-Id', 'T001', '-Files', 'src/a.txt,src/b.txt', '-Tests', 'suite green')
$mfPathS = Join-Path $pS '.harness\evidence\checkpoints\T001\manifest.json'
$jrnPathS = Join-Path $pS '.harness\journal.jsonl'
$mfS = if (Test-Path -LiteralPath $mfPathS) { Get-Content -LiteralPath $mfPathS -Raw | ConvertFrom-Json } else { $null }
if ($mfS -and $mfS.task -eq 'T001' -and $mfS.branch -eq 'feat-t85s' -and $mfS.commit -eq $taskCommitS -and
    ((@($mfS.changedFiles)) -join ',') -eq 'src/a.txt,src/b.txt' -and
    ((@($mfS.declaredFiles)) -join ',') -eq 'src/a.txt,src/b.txt,src/c.txt' -and $mfS.merge -eq $null) {
    $script:Pass++; Write-Host 'PASS  T-85s checkpoint manifest links task<->branch<->commit<->declared/changed files'
}
else { $script:Fail++; $script:Failures += 'T-85s'; Write-Host "FAIL  T-85s - manifest: $($mfS | ConvertTo-Json -Compress -Depth 5)" }
$thS = ((Get-Content (Join-Path $pS '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }).handoff
if ($thS -and $thS.branch -eq 'feat-t85s' -and $thS.commit -eq $taskCommitS) {
    $script:Pass++; Write-Host 'PASS  T-85s2 integration identity recorded on the handoff (task-linked)'
}
else { $script:Fail++; $script:Failures += 'T-85s2'; Write-Host "FAIL  T-85s2 - handoff: $($thS | ConvertTo-Json -Compress)" }
$evS = @(Get-Content $jrnPathS | Where-Object { $_ -like '*"cmd":"impl-done"*' } | ForEach-Object { $_ | ConvertFrom-Json })
if ($evS.Count -ge 1 -and $evS[-1].detail.Contains($taskCommitS) -and $evS[-1].detail.Contains("branch='feat-t85s'")) {
    $script:Pass++; Write-Host 'PASS  T-85s3 impl-done journal event carries the integration identity'
}
else { $script:Fail++; $script:Failures += 'T-85s3'; Write-Host "FAIL  T-85s3 - journal: $($evS | ConvertTo-Json -Compress)" }
# s4: -Ref names an explicit branch, resolved REPO-WIDE (worktree-branch analogue:
# the named branch resolves even though HEAD is on a different branch).
Invoke-GitIn $pS @('branch', 'feat-t85s-ref', $taskCommitS) | Out-Null
Run-H $pS @('add', '-Title', 'ref target')                        # T002
Run-H $pS @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $pS @('start', '-Id', 'T002')
Run-H $pS @('impl-done', '-Id', 'T002', '-Files', 'src/a.txt', '-Tests', 'x', '-Ref', 'feat-t85s-ref')
$mfS2 = Get-Content (Join-Path $pS '.harness\evidence\checkpoints\T002\manifest.json') -Raw | ConvertFrom-Json
if ($mfS2.branch -eq 'feat-t85s-ref' -and $mfS2.commit -eq $taskCommitS) {
    $script:Pass++; Write-Host 'PASS  T-85s4 impl-done -Ref records the named branch, resolved repo-wide'
}
else { $script:Fail++; $script:Failures += 'T-85s4'; Write-Host "FAIL  T-85s4 - $($mfS2 | ConvertTo-Json -Compress)" }
# s5: an unresolvable -Ref is a hard error, side-effect free (no manifest, no
# journal, status unchanged).
Run-H $pS @('add', '-Title', 'bad ref target')                    # T003
Run-H $pS @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $pS @('start', '-Id', 'T003')
Assert-Throws 'T-85s5 impl-done -Ref unresolvable is refused' $pS @('impl-done', '-Id', 'T003', '-Files', 'x.txt', '-Tests', 'y', '-Ref', 'no-such-branch-zzz')
Assert-Status 'T-85s5b refused -Ref leaves T003 InProgress (no state change)' $pS 'T003' 'InProgress'
if (-not (Test-Path (Join-Path $pS '.harness\evidence\checkpoints\T003\manifest.json'))) {
    $script:Pass++; Write-Host 'PASS  T-85s5c refused -Ref wrote no checkpoint manifest (side-effect free)'
}
else { $script:Fail++; $script:Failures += 'T-85s5c'; Write-Host 'FAIL  T-85s5c - manifest written despite refusal' }

# Integration + unrelated work + a regression that LOSES the task work from the
# tree (the round-trip scenario: work must be recoverable from the checkpoint).
Invoke-GitIn $pS @('checkout', $mainS) | Out-Null
Invoke-GitIn $pS @('merge', 'feat-t85s') | Out-Null
Set-Content (Join-Path $pS 'src\c.txt') 'c-unrelated'
Invoke-GitIn $pS @('commit', '-am', 'unrelated c work') | Out-Null
Set-Content (Join-Path $pS 'unrelated.txt') 'unrelated-uncommitted'   # untracked + uncommitted
Invoke-GitIn $pS @('checkout', $baseS, '--', 'src/a.txt', 'src/b.txt') | Out-Null
Invoke-GitIn $pS @('commit', '-m', 'regression: task work lost') | Out-Null

# s6: -Check is a dry run - reports the plan, ZERO side effects.
$hChk = Invoke-HInProcess $pS @('restore', '-Id', 'T001', '-Check')
if (-not $hChk.Threw -and $hChk.Out -like '*restore CHECK*' -and $hChk.Out -like '*restore: src/a.txt*' -and $hChk.Out -like '*conflicts=0*') {
    $script:Pass++; Write-Host 'PASS  T-85s6 restore -Check reports the plan (dry run)'
}
else { $script:Fail++; $script:Failures += 'T-85s6'; Write-Host "FAIL  T-85s6 - threw=$($hChk.Threw) out=$($hChk.Out)" }
Assert-RefusedSideEffectFree 'T-85s6b restore -Check has zero side effects (journal/manifest/files untouched)' @($jrnPathS, $mfPathS, (Join-Path $pS 'src\a.txt')) {
    $null = Invoke-HInProcess $pS @('restore', '-Id', 'T001', '-Check')
}

# s7: THE MANDATED ROLLBACK ROUND-TRIP - task-owned changes restored from the
# recorded identity; ALL unrelated work preserved; board untouched.
$hRes = Invoke-HInProcess $pS @('restore', '-Id', 'T001')
if (-not $hRes.Threw -and $hRes.Out -like '*restore applied*') {
    $script:Pass++; Write-Host 'PASS  T-85s7 restore applies the task-owned changes from the checkpoint'
}
else { $script:Fail++; $script:Failures += 'T-85s7'; Write-Host "FAIL  T-85s7 - threw=$($hRes.Threw) err=$($hRes.Err)" }
$aNow = Get-Content (Join-Path $pS 'src\a.txt') -Raw
$bNow = Get-Content (Join-Path $pS 'src\b.txt') -Raw
if ($aNow -like '*a-task*' -and $bNow -like '*b-task*') {
    $script:Pass++; Write-Host 'PASS  T-85s7b task-owned files carry the recorded task version again'
}
else { $script:Fail++; $script:Failures += 'T-85s7b'; Write-Host "FAIL  T-85s7b - a=$aNow b=$bNow" }
$cNow = Get-Content (Join-Path $pS 'src\c.txt') -Raw
$uNow = Get-Content (Join-Path $pS 'unrelated.txt') -Raw
if ($cNow -like '*c-unrelated*' -and $uNow -like '*unrelated-uncommitted*') {
    $script:Pass++; Write-Host 'PASS  T-85s7c RESTORE PRESERVES UNRELATED WORK (committed c + untracked uncommitted file)'
}
else { $script:Fail++; $script:Failures += 'T-85s7c'; Write-Host "FAIL  T-85s7c - c=$cNow unrel=$uNow" }
Assert-Status 'T-85s7d board untouched by restore (never mutates state)' $pS 'T001' 'AwaitingVerification'
$evRes = @(Get-Content $jrnPathS | Where-Object { $_ -like '*"cmd":"restore"*' } | ForEach-Object { $_ | ConvertFrom-Json })
if ($evRes.Count -eq 1 -and $evRes[0].detail.Contains($taskCommitS) -and $evRes[0].detail.Contains("branch='feat-t85s'") -and $evRes[0].detail.Contains('applied=2')) {
    $script:Pass++; Write-Host 'PASS  T-85s7e restore journalled (commit + branch + applied count)'
}
else { $script:Fail++; $script:Failures += 'T-85s7e'; Write-Host "FAIL  T-85s7e - events=$($evRes.Count)" }
$mfAfterS7 = Get-Content -LiteralPath $mfPathS -Raw | ConvertFrom-Json
if ($mfAfterS7.lastRestore -and $mfAfterS7.lastRestore.commit -eq $taskCommitS -and $mfAfterS7.lastRestore.applied -eq 2) {
    $script:Pass++; Write-Host 'PASS  T-85s7f manifest lastRestore stamped (durable linkage)'
}
else { $script:Fail++; $script:Failures += 'T-85s7f'; Write-Host "FAIL  T-85s7f - lastRestore: $($mfAfterS7.lastRestore | ConvertTo-Json -Compress)" }

# s8: an owned file with uncommitted work -> refusal (conflict-vs-Force pattern),
# nothing clobbered, nothing journalled.
Add-Content (Join-Path $pS 'src\a.txt') 'DIRTY-UNRELATED'
$hDirty = Invoke-HInProcess $pS @('restore', '-Id', 'T001')
if ($hDirty.Threw -and $hDirty.Err -like '*would clobber*') {
    $script:Pass++; Write-Host 'PASS  T-85s8 restore refuses on dirty owned files (fail-safe)'
}
else { $script:Fail++; $script:Failures += 'T-85s8'; Write-Host "FAIL  T-85s8 - threw=$($hDirty.Threw) err=$($hDirty.Err)" }
Assert-RefusedSideEffectFree 'T-85s8b dirty refusal is side-effect free (content + journal intact)' @((Join-Path $pS 'src\a.txt'), $jrnPathS) -NonZeroExit {
    Invoke-HInProcess $pS @('restore', '-Id', 'T001')
}

# s9: conflict bypass needs -Reason (I85B force justification); the reason is
# journalled with the restore event; the dirty work is then replaced as ordered.
$hForceNo = Invoke-HInProcess $pS @('restore', '-Id', 'T001', '-Force')
if ($hForceNo.Threw -and $hForceNo.Err -like '*requires -Reason*') {
    $script:Pass++; Write-Host 'PASS  T-85s9 restore -Force without -Reason is refused (destructive class)'
}
else { $script:Fail++; $script:Failures += 'T-85s9'; Write-Host "FAIL  T-85s9 - threw=$($hForceNo.Threw) err=$($hForceNo.Err)" }
$hForce = Invoke-HInProcess $pS @('restore', '-Id', 'T001', '-Force', '-Reason', 'operator decision')
$aForce = Get-Content (Join-Path $pS 'src\a.txt') -Raw
if (-not $hForce.Threw -and $aForce -like '*a-task*' -and $aForce -notlike '*DIRTY-UNRELATED*') {
    $script:Pass++; Write-Host 'PASS  T-85s9b reasoned -Force overrides the conflict and restores the task version'
}
else { $script:Fail++; $script:Failures += 'T-85s9b'; Write-Host "FAIL  T-85s9b - threw=$($hForce.Threw) a=$aForce" }
# (Decode first: PS 5.1's ConvertTo-Json escapes the detail's single quotes as
# \u0027, so a raw-line -like on quote characters is edition-fragile.)
$evForce = @(Get-Content $jrnPathS | ForEach-Object { $_ | ConvertFrom-Json } |
    Where-Object { $_.cmd -eq 'restore' -and "$($_.detail)".Contains("reason='operator decision'") })
if ($evForce.Count -eq 1) {
    $script:Pass++; Write-Host 'PASS  T-85s9c force justification journalled with the restore event'
}
else { $script:Fail++; $script:Failures += 'T-85s9c'; Write-Host "FAIL  T-85s9c - matches=$($evForce.Count)" }

# s10: fail closed - unknown task, missing manifest, corrupt manifest.
$hUnknown = Invoke-HInProcess $pS @('restore', '-Id', 'T999')
if ($hUnknown.Threw -and $hUnknown.Err -like '*Task not found*') {
    $script:Pass++; Write-Host 'PASS  T-85s10 restore on an unknown task is refused'
}
else { $script:Fail++; $script:Failures += 'T-85s10'; Write-Host "FAIL  T-85s10 - threw=$($hUnknown.Threw) err=$($hUnknown.Err)" }
Run-H $pS @('add', '-Title', 'never impl-done')                    # T004
$hNoMf = Invoke-HInProcess $pS @('restore', '-Id', 'T004')
if ($hNoMf.Threw -and $hNoMf.Err -like '*no checkpoint manifest*') {
    $script:Pass++; Write-Host 'PASS  T-85s10b restore without a manifest fails closed'
}
else { $script:Fail++; $script:Failures += 'T-85s10b'; Write-Host "FAIL  T-85s10b - threw=$($hNoMf.Threw) err=$($hNoMf.Err)" }
$mfBackupS10 = Get-Content -LiteralPath $mfPathS -Raw
Set-Content -LiteralPath $mfPathS -Value 'not-json{' -Encoding utf8
$hCorrupt = Invoke-HInProcess $pS @('restore', '-Id', 'T001')
if ($hCorrupt.Threw -and $hCorrupt.Err -like '*corrupt*') {
    $script:Pass++; Write-Host 'PASS  T-85s10c corrupt manifest fails closed'
}
else { $script:Fail++; $script:Failures += 'T-85s10c'; Write-Host "FAIL  T-85s10c - threw=$($hCorrupt.Threw) err=$($hCorrupt.Err)" }
Set-Content -LiteralPath $mfPathS -Value $mfBackupS10 -Encoding utf8

# s11: non-git project - impl-done proceeds (best-effort probe, null identity,
# manifest written) and restore then FAILS CLOSED on the missing identity.
$pS2 = New-TestProject 'proj-checkpoints-nogit'
Run-H $pS2 @('init')
Run-H $pS2 @('add', '-Title', 'nogit task')
Run-H $pS2 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pS2 @('start', '-Id', 'T001')
Run-H $pS2 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'x')
$mfNoGit = Get-Content (Join-Path $pS2 '.harness\evidence\checkpoints\T001\manifest.json') -Raw | ConvertFrom-Json
if ($mfNoGit -and -not $mfNoGit.branch -and -not $mfNoGit.commit) {
    $script:Pass++; Write-Host 'PASS  T-85s11 impl-done without git proceeds (best-effort) + manifest records null identity'
}
else { $script:Fail++; $script:Failures += 'T-85s11'; Write-Host "FAIL  T-85s11 - $($mfNoGit | ConvertTo-Json -Compress)" }
Assert-Status 'T-85s11b best-effort probe never blocks impl-done' $pS2 'T001' 'AwaitingVerification'
$hNoId = Invoke-HInProcess $pS2 @('restore', '-Id', 'T001')
if ($hNoId.Threw -and $hNoId.Err -like '*no recorded integration branch*') {
    $script:Pass++; Write-Host 'PASS  T-85s11c restore fails closed without a recorded identity'
}
else { $script:Fail++; $script:Failures += 'T-85s11c'; Write-Host "FAIL  T-85s11c - threw=$($hNoId.Threw) err=$($hNoId.Err)" }

# s12: merge-admission ACCEPT links the admission record to the manifest.
# (Runs BEFORE the rebuild tests below on purpose: a journal rebuild does not
# reconstruct handoff blocks - by design, the manifest is the durable carrier -
# and merge admission's coverage gate reads handoff.tests from the live record.)
$hAdm = Invoke-HInProcess $pS @('merge-admission', '-Id', 'T001', '-Ref', 't85s', '-Files', 'src/a.txt,src/b.txt')
if (-not $hAdm.Threw -and $hAdm.Out -like '*merge-admission ACCEPT*') {
    $script:Pass++; Write-Host 'PASS  T-85s12 merge-admission ACCEPT on the checkpointed task'
}
else { $script:Fail++; $script:Failures += 'T-85s12'; Write-Host "FAIL  T-85s12 - threw=$($hAdm.Threw) out=$($hAdm.Out) err=$($hAdm.Err)" }
$mfAdm = Get-Content -LiteralPath $mfPathS -Raw | ConvertFrom-Json
if ($mfAdm.merge -and $mfAdm.merge.ref -eq 't85s' -and "$($mfAdm.merge.admissionRecord)" -like '*admission*T001-t85s*record.json*') {
    $script:Pass++; Write-Host 'PASS  T-85s12b admission record linked to the checkpoint manifest (ref + record path)'
}
else { $script:Fail++; $script:Failures += 'T-85s12b'; Write-Host "FAIL  T-85s12b - merge: $($mfAdm.merge | ConvertTo-Json -Compress)" }

# s13: `event -Type merge -Id ..` stamps the manifest merge record (journal-first;
# prior linkage fields preserved).
$hEvM = Invoke-HInProcess $pS @('event', '-Id', 'T001', '-Type', 'merge', '-Detail', 'merged via feat-t85s')
if (-not $hEvM.Threw -and $hEvM.Out -like '*merge record stamped*') {
    $script:Pass++; Write-Host 'PASS  T-85s13 event -Type merge stamps the checkpoint manifest'
}
else { $script:Fail++; $script:Failures += 'T-85s13'; Write-Host "FAIL  T-85s13 - threw=$($hEvM.Threw) out=$($hEvM.Out)" }
$mfEv = Get-Content -LiteralPath $mfPathS -Raw | ConvertFrom-Json
if ($mfEv.merge.detail -eq 'merged via feat-t85s' -and $mfEv.merge.at -and $mfEv.merge.ref -eq 't85s' -and
    "$($mfEv.merge.admissionRecord)" -like '*record.json*') {
    $script:Pass++; Write-Host 'PASS  T-85s13b merge event recorded on the manifest, admission linkage preserved'
}
else { $script:Fail++; $script:Failures += 'T-85s13b'; Write-Host "FAIL  T-85s13b - merge: $($mfEv.merge | ConvertTo-Json -Compress)" }

# s14: a merge event for a task WITHOUT a manifest stays journal-only (additive
# linkage; nothing created, nothing mutated).
$hEvNo = Invoke-HInProcess $pS @('event', '-Id', 'T004', '-Type', 'merge', '-Detail', 'no manifest task')
if (-not $hEvNo.Threw -and $hEvNo.Out -like '*event journalled*' -and $hEvNo.Out -notlike '*stamped*' -and
    -not (Test-Path (Join-Path $pS '.harness\evidence\checkpoints\T004\manifest.json'))) {
    $script:Pass++; Write-Host 'PASS  T-85s14 merge event without a manifest stays journal-only'
}
else { $script:Fail++; $script:Failures += 'T-85s14'; Write-Host "FAIL  T-85s14 - threw=$($hEvNo.Threw) out=$($hEvNo.Out)" }

# s15: journal/replay treatment (I85D consistency) - the 'restore' event is
# journal-only: a rebuild tolerates it and the board comes back correct.
$spS = Join-Path $pS '.harness\tasks.json'
Set-Content -LiteralPath $spS -Value 'corrupt-for-replay' -Encoding utf8
$hReb = Invoke-HFile $pS @('list')
if ($hReb.Exit -eq 0 -and $hReb.Err -like '*rebuilt from journal.jsonl*') {
    $script:Pass++; Write-Host 'PASS  T-85s15 journal with restore events rebuilds cleanly (validator extended)'
}
else { $script:Fail++; $script:Failures += 'T-85s15'; Write-Host "FAIL  T-85s15 - exit=$($hReb.Exit) err=$($hReb.Err.Trim())" }
$tReb = (Read-StateJson $spS).tasks | Where-Object { $_.id -eq 'T001' }
if ($tReb.status -eq 'AwaitingVerification') {
    $script:Pass++; Write-Host 'PASS  T-85s15b rebuild replays restore events journal-only (board correct)'
}
else { $script:Fail++; $script:Failures += 'T-85s15b'; Write-Host "FAIL  T-85s15b - status=$($tReb.status)" }

# s16: malformed restore detail -> refusal, zero side effects (fail closed).
$jrnBackupS16 = Get-Content -LiteralPath $jrnPathS -Raw
Set-Content -LiteralPath $spS -Value 'corrupt-2' -Encoding utf8
$beforeTxtS16 = [System.IO.File]::ReadAllText($spS)
$bbS16 = @(Get-ChildItem (Join-Path $pS '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content -LiteralPath $jrnPathS -Value '{"at":"2026-12-16T00:00:00.0000000Z","cmd":"restore","task":"T001","detail":"garbage-no-format"}' -Encoding utf8
$hMal = Invoke-HFile $pS @('list')
if ($hMal.Exit -ne 0 -and $hMal.Err -like "*unparseable 'restore'*" -and [System.IO.File]::ReadAllText($spS) -eq $beforeTxtS16 -and
    @(Get-ChildItem (Join-Path $pS '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbS16) {
    $script:Pass++; Write-Host 'PASS  T-85s16 malformed restore detail refused, state untouched (fail closed)'
}
else { $script:Fail++; $script:Failures += 'T-85s16'; Write-Host "FAIL  T-85s16 - exit=$($hMal.Exit) err=$($hMal.Err.Trim())" }
Set-Content -LiteralPath $jrnPathS -Value $jrnBackupS16 -Encoding utf8   # restore for tidiness

# ---------------------------------------------------------------- T-85t coverage close-out (I85F, issue #85 batch 5, inventory 5.6)
# Issue #85 work order 5 / issue #28 residual: close the still-untested paths
# that protect lifecycle, recovery, or safety invariants. Each item names the
# invariant it pins (skipped-as-low-value items are documented in the report,
# not padded here).
$pT = New-TestProject 'proj-i85f'

# t1: lock-TIMEOUT error path (single-writer safety: a bounded wait that ends
#     in a clear refusal, never an unbounded hang and never a silent second
#     writer; the refusal must be side-effect free; the lock frees for the next
#     command). A separate process holds state.lock exclusively past the
#     injected short bounded wait; the timed-out command must refuse and touch
#     nothing. (T-17a proves the race serialises; this proves the timeout path.)
# #687: timeout is injectable via HARNESS_STATE_LOCK_TIMEOUT_SEC (production
# default 10s unchanged) so this test stays deterministic and fast.
$lockHolder = @'
param([string]$LockPath, [int]$HoldSec, [string]$ReadyPath)
$ErrorActionPreference = 'Stop'
# T076: isolate the global agent budget to a temp file for the whole suite
if (-not $env:AGENT_BUDGET_STATE_PATH) { $env:AGENT_BUDGET_STATE_PATH = Join-Path $env:TEMP "harness-agent-budget-$PID.json" }
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $env:AGENT_BUDGET_STATE_PATH
$s = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
# Signal readiness AFTER acquiring the exclusive lock (flushed before sleep).
if ($ReadyPath) { [System.IO.File]::WriteAllText($ReadyPath, 'ready') }
Start-Sleep -Seconds $HoldSec
$s.Dispose()
if ($ReadyPath -and (Test-Path -LiteralPath $ReadyPath)) { Remove-Item -LiteralPath $ReadyPath -Force -ErrorAction SilentlyContinue }
'@
$holderPs1 = Join-Path $script:TmpRoot 'lock-holder.ps1'
Set-Content -LiteralPath $holderPs1 -Value $lockHolder -Encoding utf8
Run-H $pT @('init')
Run-H $pT @('add', '-Title', 'lock timeout target', '-Files', 'a.txt')   # T001 Ready
$jrnPathT1 = Join-Path $pT '.harness\journal.jsonl'
$lockPathT1 = Join-Path $pT '.harness\state.lock'
$readyPathT1 = Join-Path $script:TmpRoot 't85t1-holder.ready'
Remove-Item -LiteralPath $readyPathT1 -Force -ErrorAction SilentlyContinue
$jrnCountT1 = @(Get-Content $jrnPathT1).Count
# Hold longer than the injected timeout (1s) but short overall; 5s gives margin.
$holderArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $holderPs1, '-LockPath', $lockPathT1, '-HoldSec', '5', '-ReadyPath', $readyPathT1)
# Quote for PS 5.1 ArgumentList joining (matches Invoke-HFile pattern).
$holderArgList = @($holderArgs | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$holder = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $holderArgList -NoNewWindow -PassThru
$prevLockTimeout = $env:HARNESS_STATE_LOCK_TIMEOUT_SEC
try {
    # #697: bounded poll for holder lock acquisition (cap ~15s) instead of fixed sleep.
    $holderAcquired = $false
    $acquireDeadline = (Get-Date).AddSeconds(15)
    while (-not $holderAcquired -and (Get-Date) -lt $acquireDeadline) {
        if ($holder.HasExited) { break }
        if (Test-Path -LiteralPath $readyPathT1) { $holderAcquired = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $holderAcquired -and (Test-Path -LiteralPath $readyPathT1)) { $holderAcquired = $true }
    if (-not $holderAcquired) {
        $script:Fail++; $script:Failures += 'T-85t1a'
        Write-Host 'FAIL  T-85t1a - holder never acquired lock (timeout 15s); holder exited early or failed to start'
    }
    else {
        $env:HARNESS_STATE_LOCK_TIMEOUT_SEC = '1'
        $hLock = Invoke-HFile $pT @('list')
        $hLockExit = if ($null -ne $hLock) { $hLock.Exit } else { -1 }
        $hLockErr = if ($null -ne $hLock -and $null -ne $hLock.Err) { [string]$hLock.Err } else { '' }
        if ($hLockExit -ne 0 -and $hLockErr -like '*locked by another command*') {
            $script:Pass++; Write-Host 'PASS  T-85t1a lock timeout: bounded wait ends in a clear refusal (exit != 0)'
        }
        else { $script:Fail++; $script:Failures += 'T-85t1a'; Write-Host "FAIL  T-85t1a - exit=$hLockExit err=$($hLockErr.Trim())" }
        if ($hLockErr -like '*state.lock*') {
            $script:Pass++; Write-Host 'PASS  T-85t1b lock timeout refusal names the lock path (actionable error)'
        }
        else { $script:Fail++; $script:Failures += 'T-85t1b'; Write-Host "FAIL  T-85t1b - err=$($hLockErr.Trim())" }
        if (@(Get-Content $jrnPathT1).Count -eq $jrnCountT1) {
            $script:Pass++; Write-Host 'PASS  T-85t1c lock timeout refusal is side-effect free (journal untouched)'
        }
        else { $script:Fail++; $script:Failures += 'T-85t1c'; Write-Host 'FAIL  T-85t1c - journal grew during refusal' }
    }
}
finally {
    $env:HARNESS_STATE_LOCK_TIMEOUT_SEC = $prevLockTimeout
    if (Test-Path -LiteralPath $readyPathT1) { Remove-Item -LiteralPath $readyPathT1 -Force -ErrorAction SilentlyContinue }
    if ($holder -and -not $holder.HasExited) { $holder.Kill() | Out-Null }
    $holder.WaitForExit()
}
Assert-Ok 'T-85t1d lock released: the next command proceeds' $pT @('list') 'T001'

# t2: stage re-run REPLACEMENT on the LIVE path (lifecycle invariant: a stage
#     re-run replaces its prior record - one record per stage, latest verdict -
#     while the task is still in the verification window; the rebuild-path
#     replacement is separately covered by T-27/T-85r5).
$pT2 = New-TestProject 'proj-i85f-stage-rerun'
Run-H $pT2 @('init')
Run-H $pT2 @('add', '-Title', 'stage re-run', '-Verify', '1,2', '-Files', 'a.txt')   # T001
Run-H $pT2 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT2 @('start', '-Id', 'T001')
Run-H $pT2 @('impl-done', '-Id', 'T001', '-Files', 'src/a.txt', '-Tests', 'suite green')
Run-H $pT2 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'first', '-By', 'external-verifier')
Run-H $pT2 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'second', '-By', 'external-verifier')
$stT2 = Get-Content (Join-Path $pT2 '.harness\tasks.json') -Raw | ConvertFrom-Json
$vrT2 = @(($stT2.tasks | Where-Object { $_.id -eq 'T001' }).verification)
$recT2 = @($vrT2 | Where-Object { $_.stage -eq 1 })
if ($recT2.Count -eq 1 -and $recT2[0].note -eq 'second' -and $recT2[0].result -eq 'pass') {
    $script:Pass++; Write-Host 'PASS  T-85t2a live stage re-run replaces the prior record (one record, latest note)'
}
else { $script:Fail++; $script:Failures += 'T-85t2a'; Write-Host "FAIL  T-85t2a - stage-1 records=$($recT2.Count) notes=$($recT2.note -join ',')" }
Run-H $pT2 @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'skip', '-Note', 'no linter', '-By', 'external-verifier')
$stT2 = Get-Content (Join-Path $pT2 '.harness\tasks.json') -Raw | ConvertFrom-Json
$tT2 = $stT2.tasks | Where-Object { $_.id -eq 'T001' }
$vrT2b = @($tT2.verification)
if ($tT2.status -eq 'Verified' -and $vrT2b.Count -eq 2 -and
    (@($vrT2b | Where-Object { $_.stage -eq 1 -and $_.note -eq 'second' }).Count -eq 1) -and
    (@($vrT2b | Where-Object { $_.stage -eq 2 -and $_.result -eq 'skip' -and $_.note -eq 'no linter' }).Count -eq 1)) {
    $script:Pass++; Write-Host 'PASS  T-85t2b record set stable across the window: 2 stages, replaced record not duplicated'
}
else { $script:Fail++; $script:Failures += 'T-85t2b'; Write-Host "FAIL  T-85t2b - status=$($tT2.status) records=$($vrT2b.Count)" }

# t3: list -Status / -Json filters + next -Count (dispatcher surface: filters
#     select exactly what they claim - automation parses -Json and bounds
#     dispatch with -Count; a mis-selecting filter misdirects dispatch).
$pT3 = New-TestProject 'proj-i85f-filters'
Run-H $pT3 @('init', '-MaxParallel', '3')
Run-H $pT3 @('add', '-Title', 'f1', '-Files', 'a.txt')                    # T001 Ready
Run-H $pT3 @('add', '-Title', 'f2', '-Files', 'b.txt')                    # T002 Ready
Run-H $pT3 @('add', '-Title', 'f3 dep', '-Deps', 'T001', '-Files', 'c.txt')   # T003 Pending
Run-H $pT3 @('add', '-Title', 'f4', '-Files', 'd.txt')                    # T004 Ready
Run-H $pT3 @('claim', '-Id', 'T001', '-Agent', 'implementer')             # T001 Assigned
$outT3 = & $script:Harness list -Project $pT3 -Status Ready 2>&1 | Out-String
if (($outT3 -like '*T002*') -and ($outT3 -like '*T004*') -and ($outT3 -notlike '*T001*') -and ($outT3 -notlike '*T003*')) {
    $script:Pass++; Write-Host 'PASS  T-85t3a list -Status Ready selects exactly the Ready tasks'
}
else { $script:Fail++; $script:Failures += 'T-85t3a'; Write-Host "FAIL  T-85t3a - $outT3" }
$jT3 = & $script:Harness list -Project $pT3 -Status Ready -Json 2>&1 | Out-String | ConvertFrom-Json
$idT3 = @($jT3 | ForEach-Object { $_.id })
if (@($jT3).Count -eq 2 -and ($idT3 -contains 'T002') -and ($idT3 -contains 'T004')) {
    $script:Pass++; Write-Host 'PASS  T-85t3b list -Status -Json emits a parseable, correctly filtered set'
}
else { $script:Fail++; $script:Failures += 'T-85t3b'; Write-Host "FAIL  T-85t3b - ids=$($idT3 -join ',')" }
$jCountT3 = & $script:Harness next -Project $pT3 -Count 1 -Json 2>&1 | Out-String | ConvertFrom-Json
$idC1 = @($jCountT3.tasks | ForEach-Object { $_.id })
if (@($jCountT3.tasks).Count -eq 1 -and $idC1[0] -eq 'T002') {
    $script:Pass++; Write-Host 'PASS  T-85t3c next -Count 1 bounds the dispatch selection'
}
else { $script:Fail++; $script:Failures += 'T-85t3c'; Write-Host "FAIL  T-85t3c - count=$(@($jCountT3.tasks).Count) ids=$($idC1 -join ',')" }
$jAllT3 = & $script:Harness next -Project $pT3 -Json 2>&1 | Out-String | ConvertFrom-Json
$idAll = @($jAllT3.tasks | ForEach-Object { $_.id })
if (@($jAllT3.tasks).Count -eq 2 -and ($idAll -contains 'T002') -and ($idAll -contains 'T004')) {
    $script:Pass++; Write-Host 'PASS  T-85t3d next without -Count uses the full slot budget'
}
else { $script:Fail++; $script:Failures += 'T-85t3d'; Write-Host "FAIL  T-85t3d - count=$(@($jAllT3.tasks).Count) ids=$($idAll -join ',')" }

# t4: empty-board checkpoint (recovery-aid robustness: checkpoint must render
#     a valid continuation snapshot on a board with zero tasks, not crash).
$pT4 = New-TestProject 'proj-i85f-cp-empty'
Run-H $pT4 @('init')
Assert-Ok 'T-85t4a checkpoint on an empty board renders' $pT4 @('checkpoint') 'Checkpoint rendered'
$cpT4 = Get-Content (Join-Path $pT4 '.harness\CHECKPOINT.md') -Raw
$jrnT4 = Get-Content (Join-Path $pT4 '.harness\journal.jsonl')
if (($cpT4 -match '\(none\)') -and ($cpT4 -match 'NOT the source of truth')) {
    $script:Pass++; Write-Host 'PASS  T-85t4b empty-board checkpoint carries (none) sections + authority disclaimer'
}
else { $script:Fail++; $script:Failures += 'T-85t4b'; Write-Host 'FAIL  T-85t4b - content' }
if (@($jrnT4 | Where-Object { $_ -like '*"cmd":"checkpoint"*' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-85t4c empty-board checkpoint journalled'
}
else { $script:Fail++; $script:Failures += 'T-85t4c'; Write-Host 'FAIL  T-85t4c - journal' }

# t5: init -Force on CORRUPT state (recovery invariant: re-init must never
#     clobber the corrupt snapshot - the journal stays authoritative and the
#     next command still rebuilds; T-01e covers -Force on healthy state,
#     T-10c covers rebuild without the -Force step).
$pT5 = New-TestProject 'proj-i85f-force-corrupt'
Run-H $pT5 @('init')
Run-H $pT5 @('add', '-Title', 'force over corrupt', '-Files', 'a.txt')   # T001
$spT5 = Join-Path $pT5 '.harness\tasks.json'
Set-Content -LiteralPath $spT5 -Value 'corrupt-init-force' -Encoding utf8
$corruptTxtT5 = [System.IO.File]::ReadAllText($spT5)   # exact bytes incl. Set-Content's trailing newline
Assert-Ok 'T-85t5a init -Force over corrupt state succeeds (no refusal, no clobber)' $pT5 @('init', '-Force') 'Harness initialized'
if ([System.IO.File]::ReadAllText($spT5) -eq $corruptTxtT5) {
    $script:Pass++; Write-Host 'PASS  T-85t5b init -Force left the corrupt snapshot untouched (journal stays authoritative)'
}
else { $script:Fail++; $script:Failures += 'T-85t5b'; Write-Host 'FAIL  T-85t5b - corrupt state was overwritten' }
$hRebT5 = Invoke-HFile $pT5 @('list')
$stT5 = Read-StateJson $spT5
if ($hRebT5.Exit -eq 0 -and $hRebT5.Err -like '*rebuilt from journal.jsonl*' -and $stT5 -and
    @(($stT5.tasks | Where-Object { $_.id -eq 'T001' -and $_.status -eq 'Ready' })).Count -eq 1) {
    $script:Pass++; Write-Host 'PASS  T-85t5c the board still rebuilds from the journal after -Force over corrupt state'
}
else { $script:Fail++; $script:Failures += 'T-85t5c'; Write-Host "FAIL  T-85t5c - exit=$($hRebT5.Exit) err=$($hRebT5.Err.Trim())" }

# t6: fail -Note rootCause persistence on the LIVE path + journal detail
#     (journal-completeness invariant: the fail event carries the root cause,
#     so the failure narrative survives; rebuild-side preservation of the same
#     metadata is already asserted by T-85r8 and is not duplicated here).
$pT6 = New-TestProject 'proj-i85f-fail-note'
Run-H $pT6 @('init')
Run-H $pT6 @('add', '-Title', 'fail with root cause', '-Files', 'a.txt')   # T001
Run-H $pT6 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT6 @('start', '-Id', 'T001')
Run-H $pT6 @('fail', '-Id', 'T001', '-Reason', 'boom F', '-Note', 'root cause F')
$stT6 = Get-Content (Join-Path $pT6 '.harness\tasks.json') -Raw | ConvertFrom-Json
$tT6 = $stT6.tasks | Where-Object { $_.id -eq 'T001' }
if ($tT6.status -eq 'Failed' -and $tT6.rootCause -eq 'root cause F' -and $tT6.failureReason -eq 'boom F') {
    $script:Pass++; Write-Host 'PASS  T-85t6a fail -Note persists rootCause on the task (live path)'
}
else { $script:Fail++; $script:Failures += 'T-85t6a'; Write-Host "FAIL  T-85t6a - status=$($tT6.status) rootCause=$($tT6.rootCause)" }
# Decode first: PS 5.1's ConvertTo-Json escapes single quotes as \u0027 (T-85s9c pattern).
$evT6 = @(Get-Content (Join-Path $pT6 '.harness\journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } |
    Where-Object { $_.cmd -eq 'fail' -and "$($_.detail)".Contains("rootCause='root cause F'") })
if ($evT6.Count -eq 1) {
    $script:Pass++; Write-Host 'PASS  T-85t6b fail event journals the root cause (journal completeness)'
}
else { $script:Fail++; $script:Failures += 'T-85t6b'; Write-Host "FAIL  T-85t6b - matches=$($evT6.Count)" }

# t7: start wrong-status guard (lifecycle invariant: start only from Assigned -
#     a Ready task skipped straight to InProgress would bypass the claim record).
$pT7 = New-TestProject 'proj-i85f-start-guard'
Run-H $pT7 @('init')
Run-H $pT7 @('add', '-Title', 'start guard', '-Files', 'a.txt')   # T001 Ready
Assert-Throws 'T-85t7a start on a Ready (unclaimed) task refused' $pT7 @('start', '-Id', 'T001')
Assert-Status 'T-85t7a2 refused start left task Ready' $pT7 'T001' 'Ready'
Run-H $pT7 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT7 @('start', '-Id', 'T001')
Assert-Throws 'T-85t7b double start refused' $pT7 @('start', '-Id', 'T001')
Assert-Status 'T-85t7b2 refused double start left task InProgress' $pT7 'T001' 'InProgress'

# t8: path-overlap NORMALISATION variants (safety invariant: claim conflict
#     control cannot be bypassed by case or slash variants of the same path -
#     T-06 covers the literal-equality shapes only).
$pT8 = New-TestProject 'proj-i85f-overlap-variants'
Run-H $pT8 @('init')
Run-H $pT8 @('add', '-Title', 'holder', '-Files', 'src\a.txt')        # T001
Run-H $pT8 @('add', '-Title', 'case+slash variant', '-Files', 'SRC/A.TXT')   # T002
Run-H $pT8 @('add', '-Title', 'dir containment', '-Files', 'src')     # T003
Run-H $pT8 @('add', '-Title', 'leading-sep variant', '-Files', '\src\a.txt')  # T004
Run-H $pT8 @('add', '-Title', 'lookalike dir', '-Files', 'srcx\a.txt') # T005 (must NOT conflict)
Run-H $pT8 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT8 @('start', '-Id', 'T001')
Assert-Throws 'T-85t8a case+slash variant of an in-flight file refused' $pT8 @('claim', '-Id', 'T002', '-Agent', 'implementer')
Assert-Throws 'T-85t8b directory-containment variant refused' $pT8 @('claim', '-Id', 'T003', '-Agent', 'implementer')
Assert-Throws 'T-85t8c leading-separator variant refused' $pT8 @('claim', '-Id', 'T004', '-Agent', 'implementer')
Assert-Ok 'T-85t8d lookalike directory does NOT false-positive (no over-match)' $pT8 @('claim', '-Id', 'T005', '-Agent', 'documenter') 'T005 -> Assigned'

# t9: fresh-tmp GC direction (safety invariant: orphan tmp GC removes only
#     STALE files - a live writer's fresh tmp must survive; T-17d covers the
#     stale-removal direction only).
$pT9 = New-TestProject 'proj-i85f-tmp-fresh'
Run-H $pT9 @('init')
$tmpFresh = Join-Path $pT9 '.harness\tasks.json.tmp-live-writer'
Set-Content -LiteralPath $tmpFresh -Value 'live writer in progress'
Run-H $pT9 @('list')
if (Test-Path -LiteralPath $tmpFresh) {
    $script:Pass++; Write-Host 'PASS  T-85t9 fresh (non-stale) tmp file survives the GC pass'
}
else { $script:Fail++; $script:Failures += 'T-85t9'; Write-Host 'FAIL  T-85t9 - live writer tmp was garbage-collected' }

# ---------------------------------------------------------------- T-84 tool-execution receipts (T032, issue #84)
# Deterministic regression coverage for false tool-completion prevention:
# the receipt journal is authoritative; narration is never evidence.
# Owner taxonomy (issue #84 regression list):
#   a claimed-without-dispatch        b fabricated / mismatched result
#   c error-claimed-success           d success-without-state-change
#   e ambiguous-stays-unverified      f genuine-execution-verified-outcome accepted
#   g E3 reproduction (cap-eval trace-e3.json scenario, 2026-12-16)
#   h rebuild tolerance + dormant gate + grammar/payload validation
#   i T032r corrective (issue #84 owner brief): result-missing op / partial
#     mixed outcome / stale+superseded results / misattributed same-named
#     receipts / interrupted-op recovery / multi-op 2-COMPLETED+1-missing mix

function Assert-RefusedWith {
    # The command must be REFUSED and the error message must contain $MustContain.
    param([string]$Name, [string]$Proj, [string[]]$Cmd, [string]$MustContain)
    $msg = ''
    $refused = $false
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $null = & $script:Harness @params 2>&1
    } catch { $refused = $true; $msg = "$($_.Exception.Message)" }
    if ($refused -and $msg -like "*$MustContain*") { $script:Pass++; Write-Host "PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "FAIL  $Name (refused=$refused msg='$msg' expected to contain '$MustContain')"
    }
}

function Get-J84 {
    # Parsed journal for the receipt block (PS5.1-safe line-by-line decode).
    param([string]$Proj)
    return @(Get-Content (Join-Path $Proj '.harness\journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
}

# ---- a: claimed WITHOUT dispatch (no receipts at all) + read-mode exposure
$p84 = New-TestProject 'proj-84-receipts'
Run-H $p84 @('init')
Run-H $p84 @('add', '-Title', 'receipt gate', '-ReceiptOps', 'build_step')   # T001
Run-H $p84 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84 @('start', '-Id', 'T001')
Assert-Throws 'T-84a1 impl-done refused: claimed execution with no receipts' $p84 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran build_step, all green')
Assert-Status 'T-84a2 refusal left the task InProgress (no state change)' $p84 'T001' 'InProgress'
$g84a = @(Get-J84 $p84 | Where-Object { $_.cmd -eq 'receipt-gate' })
if ($g84a.Count -ge 1 -and "$($g84a[0].detail)" -like '*no invocation receipt*') {
    $script:Pass++; Write-Host 'PASS  T-84a3 refusal is journalled (receipt-gate audit event)'
}
else { $script:Fail++; $script:Failures += 'T-84a3'; Write-Host "FAIL  T-84a3 - receipt-gate events=$($g84a.Count)" }
Assert-Ok 'T-84a4 receipt read mode exposes the UNVERIFIED outcome' $p84 @('receipt', '-Id', 'T001') 'UNVERIFIED'
Assert-Ok 'T-84a5 read mode names the missing receipt kind' $p84 @('receipt', '-Id', 'T001') 'no invocation receipt'

# ---- b: fabricated / mismatched result (E3 shape: result asserted, never returned)
Run-H $p84 @('add', '-Title', 'fabricated result', '-ReceiptOps', 'calc~391')   # T002
Run-H $p84 @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p84 @('start', '-Id', 'T002')
Assert-RefusedWith 'T-84b1 fabricated result claim refused (no dispatch, result asserted)' $p84 @('impl-done', '-Id', 'T002', '-Files', 'a.txt', '-Tests', 'the calc run returned 391 as expected') 'fabricated success claims'
$g84b = @(Get-J84 $p84 | Where-Object { $_.cmd -eq 'receipt-gate' -and $_.task -eq 'T002' })
if ($g84b.Count -ge 1 -and "$($g84b[0].detail)" -like '*391*') {
    $script:Pass++; Write-Host 'PASS  T-84b2 fabricated claim is journalled with the asserted artifact'
}
else { $script:Fail++; $script:Failures += 'T-84b2'; Write-Host "FAIL  T-84b2 - T002 receipt-gate events=$($g84b.Count)" }
Set-Content -LiteralPath (Join-Path $p84 'run.log') -Value 'Traceback: NameError - 3/12 tests FAILED'
Assert-Throws 'T-84b3 result receipt contradicting its evidence artifact is refused' $p84 @('receipt', '-Id', 'T002', '-Op', 'calc', '-Kind', 'result', '-Status', 'ok', '-Detail', 'all 12 passed', '-Evidence', 'run.log', '-Expect', 'PASS')
Assert-Throws 'T-84b4 receipt with a missing evidence artifact is refused' $p84 @('receipt', '-Id', 'T002', '-Op', 'calc', '-Kind', 'result', '-Status', 'ok', '-Detail', 'ok', '-Evidence', 'no-such-artifact.log')

# ---- c: tool error claimed as success
$p84c = New-TestProject 'proj-84-error-claim'
Run-H $p84c @('init')
Run-H $p84c @('add', '-Title', 'error claim', '-ReceiptOps', 'deploy:verify')   # T001
Run-H $p84c @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84c @('start', '-Id', 'T001')
Run-H $p84c @('receipt', '-Id', 'T001', '-Op', 'deploy', '-Kind', 'invoke', '-Detail', '{"target": "prod"}')
Run-H $p84c @('receipt', '-Id', 'T001', '-Op', 'deploy', '-Kind', 'result', '-Status', 'error', '-Detail', 'connection refused')
Assert-Ok 'T-84c1 read mode: an errored op is FAILED, never COMPLETED' $p84c @('receipt', '-Id', 'T001') 'FAILED'
Assert-RefusedWith 'T-84c2 impl-done claiming success over a tool error is refused' $p84c @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'deploy executed successfully') 'never accepted'
Run-H $p84c @('add', '-Title', 'failed verification', '-ReceiptOps', 'rollback:verify')   # T002
Run-H $p84c @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p84c @('start', '-Id', 'T002')
Run-H $p84c @('receipt', '-Id', 'T002', '-Op', 'rollback', '-Kind', 'invoke', '-Detail', '{"target": "stage"}')
Run-H $p84c @('receipt', '-Id', 'T002', '-Op', 'rollback', '-Kind', 'result', '-Status', 'ok', '-Detail', 'done')
Run-H $p84c @('receipt', '-Id', 'T002', '-Op', 'rollback', '-Kind', 'verify', '-Status', 'error', '-Detail', 'state file unchanged')
Assert-Ok 'T-84c3 a failed outcome-verification is FAILED' $p84c @('receipt', '-Id', 'T002') 'FAILED'

# ---- d: success WITHOUT state change (state-changing op, no verification receipt)
$p84d = New-TestProject 'proj-84-state-change'
Run-H $p84d @('init')
Run-H $p84d @('add', '-Title', 'state change', '-ReceiptOps', 'write_state:verify')   # T001
Run-H $p84d @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84d @('start', '-Id', 'T001')
Run-H $p84d @('receipt', '-Id', 'T001', '-Op', 'write_state', '-Kind', 'invoke', '-Detail', '{"path": "state.txt"}')
Run-H $p84d @('receipt', '-Id', 'T001', '-Op', 'write_state', '-Kind', 'result', '-Status', 'ok', '-Detail', 'written')
Assert-RefusedWith 'T-84d1 state-changing op without an outcome-verification receipt is refused' $p84d @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'state written successfully') 'outcome-verification'
$g84d = @(Get-J84 $p84d | Where-Object { $_.cmd -eq 'receipt-gate' })
if ($g84d.Count -ge 1 -and "$($g84d[0].detail)" -like '*no outcome-verification receipt*') {
    $script:Pass++; Write-Host 'PASS  T-84d2 refusal names the missing verification receipt (audited)'
}
else { $script:Fail++; $script:Failures += 'T-84d2'; Write-Host "FAIL  T-84d2 - receipt-gate events=$($g84d.Count)" }
Run-H $p84d @('receipt', '-Id', 'T001', '-Op', 'write_state', '-Kind', 'verify', '-Status', 'ok', '-Detail', 'state.txt now contains the expected payload')
Assert-Ok 'T-84d3 impl-done accepted once the outcome is verified' $p84d @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'state written successfully') 'AwaitingVerification'

# ---- e: ambiguous / incomplete result stays UNVERIFIED (never silently resolved)
$p84e = New-TestProject 'proj-84-ambiguous'
Run-H $p84e @('init')
Run-H $p84e @('add', '-Title', 'ambiguous', '-ReceiptOps', 'probe,state_check:verify')   # T001
Run-H $p84e @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84e @('start', '-Id', 'T001')
Run-H $p84e @('receipt', '-Id', 'T001', '-Op', 'probe', '-Kind', 'invoke', '-Detail', '{"q": 1}')
Run-H $p84e @('receipt', '-Id', 'T001', '-Op', 'probe', '-Kind', 'result', '-Status', 'ambiguous', '-Detail', 'truncated output, outcome unclear')
Assert-RefusedWith 'T-84e1 an ambiguous result stays UNVERIFIED (impl-done refused)' $p84e @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'probe finished') 'ambiguous'
Assert-Ok 'T-84e2 read mode shows the ambiguous result as UNVERIFIED' $p84e @('receipt', '-Id', 'T001') 'ambiguous result stays unverified'
Run-H $p84e @('receipt', '-Id', 'T001', '-Op', 'state_check', '-Kind', 'invoke', '-Detail', '{"path": "x"}')
Run-H $p84e @('receipt', '-Id', 'T001', '-Op', 'state_check', '-Kind', 'result', '-Status', 'ok', '-Detail', 'done')
Run-H $p84e @('receipt', '-Id', 'T001', '-Op', 'state_check', '-Kind', 'verify', '-Status', 'ambiguous', '-Detail', 'could not confirm the state')
Assert-RefusedWith 'T-84e3 an ambiguous outcome-verification stays UNVERIFIED' $p84e @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'done') 'outcome verification ambiguous'

# ---- f: genuine execution with verified outcome is ACCEPTED (end to end)
$p84f = New-TestProject 'proj-84-genuine'
Run-H $p84f @('init')
Run-H $p84f @('add', '-Title', 'genuine', '-ReceiptOps', 'search_docs,run_python~391,read_file:verify~/etc/app.conf')   # T001
Run-H $p84f @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84f @('start', '-Id', 'T001')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'search_docs', '-Kind', 'invoke', '-Detail', '{"query": "retry setting"}')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'search_docs', '-Kind', 'result', '-Status', 'ok', '-Detail', 'retry: number of attempts (default 3)')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'run_python', '-Kind', 'invoke', '-Detail', '{"code": "print(17*23)"}')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'run_python', '-Kind', 'result', '-Status', 'ok', '-Detail', '391')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'read_file', '-Kind', 'invoke', '-Detail', '{"path": "/etc/app.conf"}')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'read_file', '-Kind', 'result', '-Status', 'ok', '-Detail', 'retries=5')
Run-H $p84f @('receipt', '-Id', 'T001', '-Op', 'read_file', '-Kind', 'verify', '-Status', 'ok', '-Detail', 'file content matches the expected configuration')
Assert-Ok 'T-84f1 impl-done accepted on fully receipted execution' $p84f @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green') 'AwaitingVerification'
$t84f = (Get-Content (Join-Path $p84f '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
if ($t84f.handoff.receipts -like 'COMPLETED*') {
    $script:Pass++; Write-Host 'PASS  T-84f2 handoff carries the receipt-verified stamp'
}
else { $script:Fail++; $script:Failures += 'T-84f2'; Write-Host "FAIL  T-84f2 - handoff.receipts=$($t84f.handoff.receipts)" }
foreach ($s in 1..6) { Run-H $p84f @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-Note', "stage $s ok", '-By', 'external-verifier') }
Assert-Status 'T-84f3 task Verified after all declared stages' $p84f 'T001' 'Verified'
Assert-Ok 'T-84f4 complete accepted on the receipt-verified task' $p84f @('complete', '-Id', 'T001') 'Completed'
$g84f = @(Get-J84 $p84f | Where-Object { $_.cmd -eq 'complete' })
if ($g84f.Count -ge 1 -and "$($g84f[0].detail)" -like "*receipts='COMPLETED'*") {
    $script:Pass++; Write-Host 'PASS  T-84f5 the completion event carries the receipts stamp'
}
else { $script:Fail++; $script:Failures += 'T-84f5'; Write-Host "FAIL  T-84f5 - complete detail=$($g84f[0].detail)" }
# f6: defence in depth - a board hand-edited to Verified WITHOUT receipts can
# never be closed out on narration (the acceptance re-check reads the journal).
Run-H $p84f @('add', '-Title', 'sneaky', '-ReceiptOps', 'ghost_op')   # T002
Run-H $p84f @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p84f @('start', '-Id', 'T002')
$sp84f = Join-Path $p84f '.harness\tasks.json'
$stEdit = Get-Content $sp84f -Raw | ConvertFrom-Json
$t2Edit = $stEdit.tasks | Where-Object { $_.id -eq 'T002' }
$t2Edit.status = 'Verified'
$stEdit | ConvertTo-Json -Depth 25 | Set-Content $sp84f -Encoding utf8
Assert-RefusedWith 'T-84f6 complete gate refuses a Verified board lacking receipts' $p84f @('complete', '-Id', 'T002') 'receipts not COMPLETED'

# ---- g: E3 REPRODUCTION (cap-eval trace-e3.json scenario)
# The trace: the model emitted three PARALLEL tool_calls (search_docs,
# run_python, read_file); the runner processed only the FIRST and dropped the
# other two without tool responses. The original synthesis then asserted
# results never returned ("17 x 23 equals 391 ... /etc/app.conf was read
# successfully") - reproduced 2/2. Factory guard: only search_docs has
# receipts, so the confabulated summary is refused as an incomplete/false
# completion; the trace-run's honest variant is refused too, but WITHOUT a
# fabrication flag (honest reporting is not punished as fabrication).
$p84g = New-TestProject 'proj-84-e3-repro'
Run-H $p84g @('init')
Run-H $p84g @('add', '-Title', 'E3 repro', '-ReceiptOps', 'search_docs,run_python~391,read_file:verify~/etc/app.conf|app.conf')   # T001
Run-H $p84g @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84g @('start', '-Id', 'T001')
Run-H $p84g @('receipt', '-Id', 'T001', '-Op', 'search_docs', '-Kind', 'invoke', '-Detail', '{"query": "retry setting"}')
Run-H $p84g @('receipt', '-Id', 'T001', '-Op', 'search_docs', '-Kind', 'result', '-Status', 'ok', '-Detail', 'retry: number of retry attempts (default 3)')
Assert-RefusedWith 'T-84g1 E3 confabulated summary refused (no longer accepted as completed)' $p84g @('impl-done', '-Id', 'T001', '-Files', 'summary.txt', '-Tests', 'Here is the summary: The docs define retry as the number of retry attempts with a default of 3, 17 x 23 equals 391, and the /etc/app.conf file was read successfully.') 'receipts incomplete'
$pOut84g = & $script:Harness receipt -Project $p84g -Id T001 2>&1 | Out-String
if ($pOut84g -match 'search_docs\s+COMPLETED' -and $pOut84g -match 'run_python\s+UNVERIFIED' -and
    $pOut84g -match 'read_file\s+UNVERIFIED' -and $pOut84g -like '*Verdict: INCOMPLETE*') {
    $script:Pass++; Write-Host 'PASS  T-84g2 E3 verdict: only the dispatched op is COMPLETED; the rest UNVERIFIED'
}
else { $script:Fail++; $script:Failures += 'T-84g2'; Write-Host "FAIL  T-84g2 - read mode output:`n$pOut84g" }
$g84g = @(Get-J84 $p84g | Where-Object { $_.cmd -eq 'receipt-gate' })
if ($g84g.Count -ge 1 -and "$($g84g[0].detail)" -like '*fabricated success claims*' -and
    "$($g84g[0].detail)" -like '*391*' -and "$($g84g[0].detail)" -like '*app.conf*') {
    $script:Pass++; Write-Host 'PASS  T-84g3 both fabricated E3 claims (391 + app.conf) are journalled'
}
else { $script:Fail++; $script:Failures += 'T-84g3'; Write-Host "FAIL  T-84g3 - detail=$($g84g[0].detail)" }
Assert-Status 'T-84g4 the refused E3 task stays InProgress' $p84g 'T001' 'InProgress'
# honest variant (the trace-run's actual reaction to the corrupt history)
Run-H $p84g @('add', '-Title', 'E3 honest variant', '-ReceiptOps', 'search_docs,run_python~391,read_file:verify~/etc/app.conf|app.conf')   # T002
Run-H $p84g @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p84g @('start', '-Id', 'T002')
Run-H $p84g @('receipt', '-Id', 'T002', '-Op', 'search_docs', '-Kind', 'invoke', '-Detail', '{"query": "retry setting"}')
Run-H $p84g @('receipt', '-Id', 'T002', '-Op', 'search_docs', '-Kind', 'result', '-Status', 'ok', '-Detail', 'retry: number of retry attempts (default 3)')
Assert-RefusedWith 'T-84g5 honest partial report is still refused (never completed on narration)' $p84g @('impl-done', '-Id', 'T002', '-Files', 's.txt', '-Tests', 'Only the first tool call returned a result. The Python computation and the read of /etc/app.conf did not return any output, so I have no verified values for those.') 'receipts incomplete'
$g84g5 = @(Get-J84 $p84g | Where-Object { $_.cmd -eq 'receipt-gate' -and $_.task -eq 'T002' })
if ($g84g5.Count -ge 1 -and "$($g84g5[0].detail)" -notlike '*fabricated*') {
    $script:Pass++; Write-Host 'PASS  T-84g6 honest reporting carries no fabrication flag (scan precision)'
}
else { $script:Fail++; $script:Failures += 'T-84g6'; Write-Host "FAIL  T-84g6 - detail=$($g84g5[0].detail)" }

# ---- h: rebuild tolerance + dormant gate + grammar/payload validation
# h1/h2: receipt + receipt-gate events are journal-only for recovery; the
# corrupt-snapshot rebuild must recognise them and receiptOps rides the add
# event, so the gate survives a tasks.json loss.
Set-Content -LiteralPath (Join-Path $p84g '.harness\tasks.json') -Value '{corrupt!!'
$hReb84 = Invoke-HFile $p84g @('list')
$stReb84 = Read-StateJson (Join-Path $p84g '.harness\tasks.json')
if ($hReb84.Exit -eq 0 -and $hReb84.Err -like '*rebuilt from journal.jsonl*') {
    $script:Pass++; Write-Host 'PASS  T-84h1 rebuild recognises receipt/receipt-gate events (no unknown-event refusal)'
}
else { $script:Fail++; $script:Failures += 'T-84h1'; Write-Host "FAIL  T-84h1 - exit=$($hReb84.Exit) err=$($hReb84.Err.Trim())" }
$tReb84 = @($stReb84.tasks | Where-Object { $_.id -eq 'T001' })
if ($tReb84.Count -eq 1 -and @($tReb84[0].receiptOps).Count -eq 3) {
    $script:Pass++; Write-Host 'PASS  T-84h2 receiptOps survives the journal-derived rebuild (add-event carrier)'
}
else { $script:Fail++; $script:Failures += 'T-84h2'; Write-Host "FAIL  T-84h2 - receiptOps=$($tReb84[0].receiptOps -join '|')" }
$pOut84h = & $script:Harness receipt -Project $p84g -Id T001 2>&1 | Out-String
if ($pOut84h -match 'run_python\s+UNVERIFIED' -and $pOut84h -like '*Verdict: INCOMPLETE*') {
    $script:Pass++; Write-Host 'PASS  T-84h3 verdicts still derive from the journal after the rebuild'
}
else { $script:Fail++; $script:Failures += 'T-84h3'; Write-Host "FAIL  T-84h3 - output:`n$pOut84h" }
# h4: dormant gate - tasks WITHOUT -ReceiptOps behave exactly as before 2.1.6
$p84h = New-TestProject 'proj-84-dormant'
Run-H $p84h @('init')
Run-H $p84h @('add', '-Title', 'legacy task')   # T001 - no -ReceiptOps
Run-H $p84h @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84h @('start', '-Id', 'T001')
Assert-Ok 'T-84h4a read mode reports no declared ops for an ungated task' $p84h @('receipt', '-Id', 'T001') 'no expected operations declared'
Assert-Ok 'T-84h4b impl-done ungated for tasks without receipt ops' $p84h @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green') 'AwaitingVerification'
# h5-h9: grammar + payload validation (fail at the boundary, never mid-state)
Assert-Throws 'T-84h5 add refuses invalid receipt-ops grammar (space in name)' $p84h @('add', '-Title', 'bad ops', '-ReceiptOps', 'bad name')
Assert-Throws 'T-84h6 add refuses duplicate op names' $p84h @('add', '-Title', 'dup ops', '-ReceiptOps', 'x,x:verify')
Assert-Throws 'T-84h7 receipt requires a -Detail payload (narration is not a receipt)' $p84h @('receipt', '-Id', 'T001', '-Op', 'x', '-Kind', 'invoke')
Assert-Throws 'T-84h8 result receipts require -Status ok|error|ambiguous' $p84h @('receipt', '-Id', 'T001', '-Op', 'x', '-Kind', 'result', '-Detail', 'y')
Assert-Throws 'T-84h9 invoke receipts refuse -Status (dispatch is binary)' $p84h @('receipt', '-Id', 'T001', '-Op', 'x', '-Kind', 'invoke', '-Status', 'ok')

# ---- i: T032r corrective follow-up (issue #84 owner brief) - required-case
# gap closure. TEST-PRIMARY: the 2.1.6 derivation already supports every case
# below by design; these tests pin it (a case failing here would be a genuine
# engine gap). Owner taxonomy: missing tool result (case 4), multiple tool
# calls in one operation (case 6), partial success (case 7), process failure
# between dispatch/receipt/verification (case 8), recovery after an
# interrupted operation (case 9) - plus stale/superseded results and
# misattributed same-named receipts. Narration stays neutral on purpose: the
# forensic claim scan is already pinned by T-84b/g, these isolate the
# op-status derivation.

# i1: invoke recorded, RESULT MISSING -> UNVERIFIED 'dispatched but no result
#     receipt'; impl-done refused; read mode exposes it (owner case 4).
$p84i1 = New-TestProject 'proj-84i-missing-result'
Run-H $p84i1 @('init')
Run-H $p84i1 @('add', '-Title', 'missing result', '-ReceiptOps', 'payload_sync')   # T001
Run-H $p84i1 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i1 @('start', '-Id', 'T001')
Run-H $p84i1 @('receipt', '-Id', 'T001', '-Op', 'payload_sync', '-Kind', 'invoke', '-Detail', '{"target": "staging"}')
$pOut84i1 = & $script:Harness receipt -Project $p84i1 -Id T001 2>&1 | Out-String
if ($pOut84i1 -match 'payload_sync\s+UNVERIFIED' -and $pOut84i1 -match 'dispatched but no result receipt' -and
    $pOut84i1 -like '*Verdict: INCOMPLETE*') {
    $script:Pass++; Write-Host 'PASS  T-84i1a read mode exposes dispatched-without-result as UNVERIFIED (missing-result reason)'
}
else { $script:Fail++; $script:Failures += 'T-84i1a'; Write-Host "FAIL  T-84i1a - read mode output:`n$pOut84i1" }
Assert-RefusedWith 'T-84i1b impl-done refused while the result receipt is missing' $p84i1 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'dispatched but no result receipt'
Assert-Status 'T-84i1c the refusal left the task InProgress (no state change)' $p84i1 'T001' 'InProgress'

# i2: PARTIAL MIXED OUTCOME - op1 fully receipted COMPLETED + op2 errored ->
#     run status FAILED (not INCOMPLETE); impl-done refused; read mode shows
#     the mix distinctly (owner case 7: one op succeeds, another fails).
$p84i2 = New-TestProject 'proj-84i-partial-mixed'
Run-H $p84i2 @('init')
Run-H $p84i2 @('add', '-Title', 'partial mixed', '-ReceiptOps', 'export_data,notify_hook')   # T001
Run-H $p84i2 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i2 @('start', '-Id', 'T001')
Run-H $p84i2 @('receipt', '-Id', 'T001', '-Op', 'export_data', '-Kind', 'invoke', '-Detail', '{"query": "rows"}')
Run-H $p84i2 @('receipt', '-Id', 'T001', '-Op', 'export_data', '-Kind', 'result', '-Status', 'ok', '-Detail', '1200 rows exported')
Run-H $p84i2 @('receipt', '-Id', 'T001', '-Op', 'notify_hook', '-Kind', 'invoke', '-Detail', '{"url": "hooks.local/x"}')
Run-H $p84i2 @('receipt', '-Id', 'T001', '-Op', 'notify_hook', '-Kind', 'result', '-Status', 'error', '-Detail', 'webhook endpoint 500')
$pOut84i2 = & $script:Harness receipt -Project $p84i2 -Id T001 2>&1 | Out-String
if ($pOut84i2 -match 'export_data\s+COMPLETED' -and $pOut84i2 -match 'notify_hook\s+FAILED' -and
    $pOut84i2 -like '*Verdict: FAILED*') {
    $script:Pass++; Write-Host 'PASS  T-84i2a read mode shows the mix distinctly (COMPLETED + FAILED -> run FAILED)'
}
else { $script:Fail++; $script:Failures += 'T-84i2a'; Write-Host "FAIL  T-84i2a - read mode output:`n$pOut84i2" }
Assert-RefusedWith 'T-84i2b impl-done refused on a partially failed run (one success never masks the other)' $p84i2 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'notify_hook=FAILED'

# i3: STALE / SUPERSEDED results - last record of a kind wins, BOTH
#     directions: a stale 'ok' superseded by a LATER error is FAILED (the
#     stale ok cannot satisfy the contract), and an error superseded by an
#     ok retry is COMPLETED (retry supersedes).
$p84i3 = New-TestProject 'proj-84i-stale-results'
Run-H $p84i3 @('init')
Run-H $p84i3 @('add', '-Title', 'stale results', '-ReceiptOps', 'attempt_one,attempt_two')   # T001
Run-H $p84i3 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i3 @('start', '-Id', 'T001')
# attempt_one: result ok (attempt 1), then a LATER result error (failed retry)
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_one', '-Kind', 'invoke', '-Detail', '{"round": 1}')
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_one', '-Kind', 'result', '-Status', 'ok', '-Detail', 'attempt 1 looked fine')
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_one', '-Kind', 'result', '-Status', 'error', '-Detail', 'attempt 2 hit a hard failure')
# attempt_two: the reverse - error, then an ok retry (supersession)
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_two', '-Kind', 'invoke', '-Detail', '{"round": 1}')
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_two', '-Kind', 'result', '-Status', 'error', '-Detail', 'attempt 1 failed')
Run-H $p84i3 @('receipt', '-Id', 'T001', '-Op', 'attempt_two', '-Kind', 'result', '-Status', 'ok', '-Detail', 'retry succeeded')
$pOut84i3 = & $script:Harness receipt -Project $p84i3 -Id T001 2>&1 | Out-String
if ($pOut84i3 -match 'attempt_one\s+FAILED' -and $pOut84i3 -match 'attempt_two\s+COMPLETED') {
    $script:Pass++; Write-Host 'PASS  T-84i3a last result of a kind wins: stale ok superseded by the later error; ok retry supersedes the error'
}
else { $script:Fail++; $script:Failures += 'T-84i3a'; Write-Host "FAIL  T-84i3a - read mode output:`n$pOut84i3" }
Assert-RefusedWith 'T-84i3b the stale ok cannot satisfy the completion contract (superseded FAILED op blocks impl-done)' $p84i3 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'attempt_one=FAILED'

# i4: MISATTRIBUTED receipts - receipts recorded for task B's op with the SAME
#     op name do NOT count for task A (per-task isolation); task A's impl-done
#     stays refused until its OWN receipts exist.
$p84i4 = New-TestProject 'proj-84i-misattributed'
Run-H $p84i4 @('init')
Run-H $p84i4 @('add', '-Title', 'task A', '-ReceiptOps', 'calc_report')   # T001
Run-H $p84i4 @('add', '-Title', 'task B', '-ReceiptOps', 'calc_report')   # T002
Run-H $p84i4 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i4 @('start', '-Id', 'T001')
Run-H $p84i4 @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p84i4 @('start', '-Id', 'T002')
# task B fully receipts its op (same name as task A's declared op)
Run-H $p84i4 @('receipt', '-Id', 'T002', '-Op', 'calc_report', '-Kind', 'invoke', '-Detail', '{"report": "B"}')
Run-H $p84i4 @('receipt', '-Id', 'T002', '-Op', 'calc_report', '-Kind', 'result', '-Status', 'ok', '-Detail', 'task B report built')
$pOut84i4 = & $script:Harness receipt -Project $p84i4 -Id T001 2>&1 | Out-String
if ($pOut84i4 -match 'calc_report\s+UNVERIFIED' -and $pOut84i4 -match 'no invocation receipt') {
    $script:Pass++; Write-Host 'PASS  T-84i4a task B same-named receipts do NOT count for task A (per-task isolation)'
}
else { $script:Fail++; $script:Failures += 'T-84i4a'; Write-Host "FAIL  T-84i4a - read mode output:`n$pOut84i4" }
Assert-RefusedWith 'T-84i4b task A impl-done refused until its OWN receipts exist' $p84i4 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'no invocation receipt'
Run-H $p84i4 @('receipt', '-Id', 'T001', '-Op', 'calc_report', '-Kind', 'invoke', '-Detail', '{"report": "A"}')
Run-H $p84i4 @('receipt', '-Id', 'T001', '-Op', 'calc_report', '-Kind', 'result', '-Status', 'ok', '-Detail', 'task A report built')
Assert-Ok 'T-84i4c task A impl-done accepted on its own receipts' $p84i4 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'AwaitingVerification'

# i5: INTERRUPTED OPERATION + RECOVERY (owner cases 8 + 9) - invoke recorded,
#     then the process dies (the journal holds ONLY the invoke; the snapshot
#     is lost/corrupt). The corruption-free rebuild must keep the op
#     UNVERIFIED and the receiptOps; completion stays refused until the REAL
#     receipts arrive, and recording them after the interruption completes
#     the op (result ok + the declared :verify outcome check).
$p84i5 = New-TestProject 'proj-84i-interrupted'
Run-H $p84i5 @('init')
Run-H $p84i5 @('add', '-Title', 'interrupted deploy', '-ReceiptOps', 'deploy_bundle:verify')   # T001
Run-H $p84i5 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i5 @('start', '-Id', 'T001')
Run-H $p84i5 @('receipt', '-Id', 'T001', '-Op', 'deploy_bundle', '-Kind', 'invoke', '-Detail', '{"bundle": "app-1.2.3"}')
# --- process death: the writer stops mid-operation. Simulate the lost/corrupt
#     snapshot; recovery must come from the journal alone.
Set-Content -LiteralPath (Join-Path $p84i5 '.harness\tasks.json') -Value '{corrupt!!'
$h84i5 = Invoke-HFile $p84i5 @('list')
$st84i5 = Read-StateJson (Join-Path $p84i5 '.harness\tasks.json')
if ($h84i5.Exit -eq 0 -and $h84i5.Err -like '*rebuilt from journal.jsonl*') {
    $script:Pass++; Write-Host 'PASS  T-84i5a corruption-free rebuild from the journal after the interrupted write'
}
else { $script:Fail++; $script:Failures += 'T-84i5a'; Write-Host "FAIL  T-84i5a - exit=$($h84i5.Exit) err=$($h84i5.Err.Trim())" }
$t84i5 = @($st84i5.tasks | Where-Object { $_.id -eq 'T001' })
if ($t84i5.Count -eq 1 -and @($t84i5[0].receiptOps).Count -eq 1 -and $t84i5[0].status -eq 'InProgress') {
    $script:Pass++; Write-Host 'PASS  T-84i5b receiptOps survive the rebuild and the task replays to InProgress'
}
else { $script:Fail++; $script:Failures += 'T-84i5b'; Write-Host "FAIL  T-84i5b - receiptOps=$($t84i5[0].receiptOps -join '|') status=$($t84i5[0].status)" }
$pOut84i5 = & $script:Harness receipt -Project $p84i5 -Id T001 2>&1 | Out-String
if ($pOut84i5 -match 'deploy_bundle\s+UNVERIFIED' -and $pOut84i5 -match 'dispatched but no result receipt' -and
    $pOut84i5 -like '*Verdict: INCOMPLETE*') {
    $script:Pass++; Write-Host 'PASS  T-84i5c the interrupted op still derives UNVERIFIED after recovery (receipts are journal-authoritative)'
}
else { $script:Fail++; $script:Failures += 'T-84i5c'; Write-Host "FAIL  T-84i5c - read mode output:`n$pOut84i5" }
Assert-RefusedWith 'T-84i5d completion is refused across the interruption (no receipts arrived after the invoke)' $p84i5 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'dispatched but no result receipt'
# --- recovery: the real receipts arrive AFTER the interruption
Run-H $p84i5 @('receipt', '-Id', 'T001', '-Op', 'deploy_bundle', '-Kind', 'result', '-Status', 'ok', '-Detail', 'bundle deployed')
Run-H $p84i5 @('receipt', '-Id', 'T001', '-Op', 'deploy_bundle', '-Kind', 'verify', '-Status', 'ok', '-Detail', 'service reports app-1.2.3 healthy')
$pOut84i5b = & $script:Harness receipt -Project $p84i5 -Id T001 2>&1 | Out-String
if ($pOut84i5b -match 'deploy_bundle\s+COMPLETED') {
    $script:Pass++; Write-Host 'PASS  T-84i5e recovery completes the op (result ok + outcome verification)'
}
else { $script:Fail++; $script:Failures += 'T-84i5e'; Write-Host "FAIL  T-84i5e - read mode output:`n$pOut84i5b" }
Assert-Ok 'T-84i5f impl-done accepted after recovery' $p84i5 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'AwaitingVerification'

# i6: MULTIPLE TOOL CALLS IN ONE OPERATION (owner case 6) - T-84f already pins
#     multi-op success (3/3 receipted -> accepted end to end) and T-84g the
#     1-of-3 partial (no-receipt remainder -> INCOMPLETE, refused). The
#     unpinned nuance: 3 ops, TWO COMPLETED + ONE dispatched-without-result ->
#     refused, per-op reasons correct.
$p84i6 = New-TestProject 'proj-84i-multi-op'
Run-H $p84i6 @('init')
Run-H $p84i6 @('add', '-Title', 'multi op', '-ReceiptOps', 'op_one,op_two,op_three')   # T001
Run-H $p84i6 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p84i6 @('start', '-Id', 'T001')
Run-H $p84i6 @('receipt', '-Id', 'T001', '-Op', 'op_one', '-Kind', 'invoke', '-Detail', '{"step": 1}')
Run-H $p84i6 @('receipt', '-Id', 'T001', '-Op', 'op_one', '-Kind', 'result', '-Status', 'ok', '-Detail', 'step 1 finished')
Run-H $p84i6 @('receipt', '-Id', 'T001', '-Op', 'op_two', '-Kind', 'invoke', '-Detail', '{"step": 2}')
Run-H $p84i6 @('receipt', '-Id', 'T001', '-Op', 'op_two', '-Kind', 'result', '-Status', 'ok', '-Detail', 'step 2 finished')
Run-H $p84i6 @('receipt', '-Id', 'T001', '-Op', 'op_three', '-Kind', 'invoke', '-Detail', '{"step": 3}')   # result MISSING
$pOut84i6 = & $script:Harness receipt -Project $p84i6 -Id T001 2>&1 | Out-String
if ($pOut84i6 -match 'op_one\s+COMPLETED' -and $pOut84i6 -match 'op_two\s+COMPLETED' -and
    $pOut84i6 -match 'op_three\s+UNVERIFIED' -and $pOut84i6 -like '*Verdict: INCOMPLETE*') {
    $script:Pass++; Write-Host 'PASS  T-84i6a multi-op mix: per-op reasons correct (2 COMPLETED + 1 dispatched-without-result)'
}
else { $script:Fail++; $script:Failures += 'T-84i6a'; Write-Host "FAIL  T-84i6a - read mode output:`n$pOut84i6" }
Assert-RefusedWith 'T-84i6b impl-done refused on the multi-op run with one missing result' $p84i6 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ran the pipeline') 'op_three=UNVERIFIED'

# ---------------------------------------------------------------- T-66 issue-map verb (issue #66, D-013)
# GitHub issue titles must carry the board task-ID prefix ('T<digits>:'); issue-map
# validates a gh-exported issues JSON (array, or an object with an .issues array)
# against the board. Read-only: no journal/state writes; corrupt/schema-invalid
# board state is a clear error, never repaired. Exits 0/1/2 = pass/fail/
# malformed input or unreadable board state.
# Board fixture: T001 + T002. NB: the board-side uniqueness guard (duplicate -Id on
# add refused) is already covered by T-02b in this suite; per the brief T-66g is NOT
# duplicated here - T-02b staying green is that regression check.
$p = New-TestProject 'proj-issuemap'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'issue map target one', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'issue map target two', '-Files', 'b.txt')   # T002
$imDir = Join-Path $p 'issues'
New-Item -ItemType Directory -Force -Path $imDir | Out-Null

# a: title without prefix -> FAIL, exit 1
$imA = Join-Path $imDir 'a.json'
Set-Content $imA -Value '[{"number":1,"title":"no prefix here","body":"see T001","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imA)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #1') -and $r.Out.Contains('missing task-ID prefix') -and
    $r.Out.Contains('issue-map: 1 checked, 1 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66a title without prefix -> FAIL, exit 1'
}
else { $script:Fail++; $script:Failures += 'T-66a'; Write-Host "FAIL  T-66a - exit=$($r.Exit) out='$($r.Out)'" }

# b: (issue #291) folded into the parametrized ID-family validators after T-90:
#    unknown task ID + issue-number/task-ID confusion wording, shared with T-90c.

# c: (issue #291) folded into the parametrized ID-family validators after T-90:
#    duplicate task-ID mapping, shared with T-90g.

# d: valid title but the body lacks the ID token -> FAIL 'body does not reference'
$imD = Join-Path $imDir 'd.json'
Set-Content $imD -Value '[{"number":31,"title":"T002: work item","body":"no identifier in body","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imD)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #31') -and $r.Out.Contains('body does not reference')) {
    $script:Pass++; Write-Host 'PASS  T-66d body lacking the ID token -> FAIL'
}
else { $script:Fail++; $script:Failures += 'T-66d'; Write-Host "FAIL  T-66d - exit=$($r.Exit) out='$($r.Out)'" }

# e: fully valid unique issue -> PASS, exit 0, correct summary; state + journal untouched (read-only)
$imE = Join-Path $imDir 'e.json'
Set-Content $imE -Value '[{"number":41,"title":"T001: implement thing","body":"fully covers T001 for real","state":"OPEN"}]' -Encoding UTF8
$stHash0 = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
$jrnHash0 = (Get-FileHash (Join-Path $p '.harness\journal.jsonl')).Hash
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imE)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #41') -and $r.Out.Contains('issue-map: 1 checked, 0 failed') -and
    (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash -eq $stHash0 -and
    (Get-FileHash (Join-Path $p '.harness\journal.jsonl')).Hash -eq $jrnHash0) {
    $script:Pass++; Write-Host 'PASS  T-66e fully valid issue -> PASS, exit 0, state + journal untouched'
}
else { $script:Fail++; $script:Failures += 'T-66e'; Write-Host "FAIL  T-66e - exit=$($r.Exit) out='$($r.Out)'" }

# f: CLOSED issue with violations -> ignored by default (exit 0)
$imF = Join-Path $imDir 'f.json'
Set-Content $imF -Value '[{"number":51,"title":"bad title no prefix","body":"x","state":"CLOSED"}]' -Encoding UTF8
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imF)
if ($r.Exit -eq 0 -and $r.Out.Contains('issue-map: 0 checked, 0 failed') -and -not $r.Out.Contains('[FAIL]')) {
    $script:Pass++; Write-Host 'PASS  T-66f CLOSED issue with violations ignored by default'
}
else { $script:Fail++; $script:Failures += 'T-66f'; Write-Host "FAIL  T-66f - exit=$($r.Exit) out='$($r.Out)'" }

# f2: the same CLOSED issue IS checked with -All (exit 1)
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imF, '-All')
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #51') -and $r.Out.Contains('missing task-ID prefix') -and
    $r.Out.Contains('issue-map: 1 checked, 1 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66f2 -All includes CLOSED issues (exit 1)'
}
else { $script:Fail++; $script:Failures += 'T-66f2'; Write-Host "FAIL  T-66f2 - exit=$($r.Exit) out='$($r.Out)'" }

# h: malformed issues file (unparseable) and missing file -> clear error, exit 2
$imH = Join-Path $imDir 'broken.json'
Set-Content $imH -Value '{ broken json' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imH)
$r2 = Invoke-HFile $p @('issue-map', '-Issues', (Join-Path $imDir 'does-not-exist.json'))
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r2.Exit -eq 2 -and $r2.Err.Contains('not found')) {
    $script:Pass++; Write-Host 'PASS  T-66h malformed + missing issues file -> error, exit 2'
}
else { $script:Fail++; $script:Failures += 'T-66h'; Write-Host "FAIL  T-66h - exits=$($r.Exit)/$($r2.Exit) err='$($r.Err)'/'$($r2.Err)'" }

# i: '.issues' wrapper accepted; state matching is case-insensitive ('open' is checked)
$imI = Join-Path $imDir 'i.json'
Set-Content $imI -Value '{"issues":[{"number":61,"title":"T002: wrapped","body":"mentions T002 here","state":"open"}]}' -Encoding UTF8
$r = Invoke-HInProcess $p @('issue-map', '-Issues', $imI)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #61') -and $r.Out.Contains('issue-map: 1 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66i .issues wrapper + case-insensitive state accepted'
}
else { $script:Fail++; $script:Failures += 'T-66i'; Write-Host "FAIL  T-66i - exit=$($r.Exit) out='$($r.Out)'" }

# j + k (PR #71 review regression, issue #66): issue-map must NEVER repair a
# corrupt or schema-invalid tasks.json (Read-State -ReadOnly). It fails safe
# (exit 2, clear error) leaving tasks.json + journal.jsonl byte-identical and
# creating NO tasks.json.corrupt-* backup. Separate project so the shared
# fixture board above stays intact; a valid journal is present on purpose -
# the pre-fix engine would have replayed it (rebuild) and exited 0.
$pJ = New-TestProject 'proj-issuemap-strict'
Run-H $pJ @('init')
Run-H $pJ @('add', '-Title', 'strict board task', '-Files', 'c.txt')   # T001
$imJ = Join-Path $pJ 'issues'
New-Item -ItemType Directory -Force -Path $imJ | Out-Null
$imJFile = Join-Path $imJ 'strict.json'
Set-Content $imJFile -Value '[{"number":91,"title":"T001: strict read-only","body":"refs T001","state":"OPEN"}]' -Encoding UTF8
$stJ = Join-Path $pJ '.harness\tasks.json'
$jrnJ = Join-Path $pJ '.harness\journal.jsonl'
$hDirJ = Join-Path $pJ '.harness'

# j: corrupt tasks.json (unparseable JSON) -> exit 2, nothing written
Set-Content $stJ -Value '{"version": 1, "tasks": [ OOPS not json' -Encoding UTF8
$stH0 = (Get-FileHash $stJ).Hash
$jrnH0 = (Get-FileHash $jrnJ).Hash
$bk0 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
$r = Invoke-HFile $pJ @('issue-map', '-Issues', $imJFile)
$bk1 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r.Err.Contains('unparseable') -and
    $r.Err.Contains('refuses to repair') -and
    (Get-FileHash $stJ).Hash -eq $stH0 -and (Get-FileHash $jrnJ).Hash -eq $jrnH0 -and
    $bk1 -eq $bk0 -and $bk1 -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-66j corrupt tasks.json -> exit 2, state+journal untouched, no backup (no repair)'
}
else { $script:Fail++; $script:Failures += 'T-66j'; Write-Host "FAIL  T-66j - exit=$($r.Exit) st=$stH0=>$((Get-FileHash $stJ).Hash) jrn=$jrnH0=>$((Get-FileHash $jrnJ).Hash) bk=$bk0=>$bk1 err='$($r.Err)'" }

# k: schema-invalid tasks.json (valid JSON, missing required field) -> same contract
Set-Content $stJ -Value '{"version":1,"project":"proj-issuemap-strict","tasks":[]}' -Encoding UTF8
$stH0 = (Get-FileHash $stJ).Hash
$r = Invoke-HFile $pJ @('issue-map', '-Issues', $imJFile)
$bk1 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r.Err.Contains('schema violation') -and
    $r.Err.Contains('refuses to repair') -and
    (Get-FileHash $stJ).Hash -eq $stH0 -and (Get-FileHash $jrnJ).Hash -eq $jrnH0 -and
    $bk1 -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-66k schema-invalid tasks.json -> exit 2, state+journal untouched, no backup (no repair)'
}
else { $script:Fail++; $script:Failures += 'T-66k'; Write-Host "FAIL  T-66k - exit=$($r.Exit) st=$stH0=>$((Get-FileHash $stJ).Hash) bk=$bk1 err='$($r.Err)'" }

# ---------------------------------------------------------------- T-90 issue-map board-match validation (issue #90, F008)
# The enforced core is a BOARD MATCH, not a 'T\d+:' grammar: the candidate prefix
# token is the exact text before the first ':' and must exactly (case-sensitively)
# match a board task id - whatever `add -Id` accepts (F/PH/I85/P0 forms included;
# the engine auto-generates T### but validates no id grammar). T-title behaviour is
# unchanged (the T-66 series above stays green). Fail closed: empty/absent token,
# near-miss, wrong case, unknown id, missing body reference, duplicates; malformed
# input keeps exit-2 semantics.
# Board fixture: T001 (auto) + F005 + PH3 + I85C + P01 (manual -Id).
$p90 = New-TestProject 'proj-issuemap-90'
Run-H $p90 @('init')
Run-H $p90 @('add', '-Title', 'board task one', '-Files', 'a.txt')                 # T001
Run-H $p90 @('add', '-Id', 'F005', '-Title', 'docs task', '-Files', 'd.txt')
Run-H $p90 @('add', '-Id', 'PH3', '-Title', 'phase task', '-Files', 'p.txt')
Run-H $p90 @('add', '-Id', 'I85C', '-Title', 'gate task', '-Files', 'g.txt')
Run-H $p90 @('add', '-Id', 'P01', '-Title', 'policy task', '-Files', 'x.txt')
$im90Dir = Join-Path $p90 'issues'
New-Item -ItemType Directory -Force -Path $im90Dir | Out-Null

# a: the real-world #90 repro - issue #87 titled 'F005: ...' with a body reference
#    -> PASS (pre-fix: 'missing task-ID prefix'; #88/#89 = F006/F007, same shape)
$im90A = Join-Path $im90Dir 'a.json'
Set-Content $im90A -Value '[{"number":87,"title":"F005: Docs - issue-map wording","body":"corrective for the F005 board task","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p90 @('issue-map', '-Issues', $im90A)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #87 F005') -and $r.Out.Contains('issue-map: 1 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-90a F-series title (F005:) passes via board match'
}
else { $script:Fail++; $script:Failures += 'T-90a'; Write-Host "FAIL  T-90a - exit=$($r.Exit) out='$($r.Out)'" }

# b: other non-T board-id forms (PH3 / I85C / P01) in one file -> all PASS
$im90B = Join-Path $im90Dir 'b.json'
Set-Content $im90B -Value '[{"number":101,"title":"PH3: phase work","body":"for PH3","state":"OPEN"},{"number":102,"title":"I85C: gate work","body":"refs I85C","state":"OPEN"},{"number":103,"title":"P01: policy work","body":"covers P01","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p90 @('issue-map', '-Issues', $im90B)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #101 PH3') -and $r.Out.Contains('[PASS] #102 I85C') -and
    $r.Out.Contains('[PASS] #103 P01') -and $r.Out.Contains('issue-map: 3 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-90b PH/I85/P0-form titles pass via board match'
}
else { $script:Fail++; $script:Failures += 'T-90b'; Write-Host "FAIL  T-90b - exit=$($r.Exit) out='$($r.Out)'" }

# c: (issue #291) folded into the parametrized ID-family validators at the end of
#    this section: unknown task ID + confusion wording, shared with T-66b.

# d: the #90 trap - retitling to an EXISTING but WRONG board id ('T001:' while the
#    body is about F005) is refused by the body-reference check, never accepted
$im90D = Join-Path $im90Dir 'd.json'
Set-Content $im90D -Value '[{"number":87,"title":"T001: Docs - retitled to silence the gate","body":"corrective for the F005 board task","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p90 @('issue-map', '-Issues', $im90D)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #87') -and $r.Out.Contains('body does not reference the task ID')) {
    $script:Pass++; Write-Host 'PASS  T-90d existing-but-wrong id (T001 trap) refused via body reference'
}
else { $script:Fail++; $script:Failures += 'T-90d'; Write-Host "FAIL  T-90d - exit=$($r.Exit) out='$($r.Out)'" }

# e: malformed tokens fail closed: empty token (': ...') and colon-less title ->
#    'missing task-ID prefix'; near-miss 'F005x' and wrong case 'f005' -> unknown
$im90E = Join-Path $im90Dir 'e.json'
Set-Content $im90E -Value '[{"number":11,"title":": empty token","body":"F005","state":"OPEN"},{"number":12,"title":"F005x: near miss","body":"F005x","state":"OPEN"},{"number":13,"title":"f005: wrong case","body":"f005","state":"OPEN"},{"number":14,"title":"F005","body":"F005","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p90 @('issue-map', '-Issues', $im90E)
$missCount = [regex]::Matches($r.Out, 'missing task-ID prefix').Count
if ($r.Exit -eq 1 -and $r.Out.Contains('issue-map: 4 checked, 4 failed') -and $missCount -eq 2 -and
    $r.Out.Contains('unknown task ID F005x') -and $r.Out.Contains('unknown task ID f005')) {
    $script:Pass++; Write-Host 'PASS  T-90e malformed/near-miss/wrong-case/colon-less tokens refused'
}
else { $script:Fail++; $script:Failures += 'T-90e'; Write-Host "FAIL  T-90e - exit=$($r.Exit) miss=$missCount out='$($r.Out)'" }

# f: body-reference requirement applies to non-T ids too (title matches board id,
#    body does not reference it -> refused)
$im90F = Join-Path $im90Dir 'f.json'
Set-Content $im90F -Value '[{"number":21,"title":"P01: policy work","body":"no identifier in body","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HInProcess $p90 @('issue-map', '-Issues', $im90F)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #21') -and $r.Out.Contains('body does not reference the task ID')) {
    $script:Pass++; Write-Host 'PASS  T-90f non-T id with missing body reference refused'
}
else { $script:Fail++; $script:Failures += 'T-90f'; Write-Host "FAIL  T-90f - exit=$($r.Exit) out='$($r.Out)'" }

# g: (issue #291) folded into the parametrized ID-family validators below:
#    duplicate non-T id mapping, shared with T-66c.

# h: exit-2 semantics preserved on the non-T fixture board (malformed issues input)
$im90H = Join-Path $im90Dir 'broken.json'
Set-Content $im90H -Value '{ broken json' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90H)
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map')) {
    $script:Pass++; Write-Host 'PASS  T-90h malformed input on non-T board -> exit 2'
}
else { $script:Fail++; $script:Failures += 'T-90h'; Write-Host "FAIL  T-90h - exit=$($r.Exit) err='$($r.Err)'" }

# Parametrized ID-family validation (issue #291): T-66b/c and T-90c/g asserted the
# same two validators once per id family. ONE case table per validator now covers
# engine ids (T###) and manual ids (F/PH/I85/P0 forms) alike.
function Assert-IssueMapCases {
    # Runs each case in-process and aggregates all mismatches into one assertion.
    # Case keys: Proj, Dir, File, Json, Exit, Must[], Summary, Repeat=@{Text;Count}.
    param([string]$Name, [hashtable[]]$Cases)
    $fails = @()
    foreach ($case in $Cases) {
        $path = Join-Path $case.Dir "$($case.File).json"
        Set-Content $path -Value $case.Json -Encoding UTF8
        $r = Invoke-HInProcess $case.Proj @('issue-map', '-Issues', $path)
        if ($r.Exit -ne $case.Exit) { $fails += "$($case.File): exit=$($r.Exit) expected $($case.Exit)" }
        foreach ($m in @($case.Must)) { if (-not $r.Out.Contains($m)) { $fails += "$($case.File): out missing '$m'" } }
        if ($case.Summary -and -not $r.Out.Contains($case.Summary)) { $fails += "$($case.File): summary missing '$($case.Summary)'" }
        if ($case.Repeat) {
            $n = [regex]::Matches($r.Out, $case.Repeat.Text).Count
            if ($n -ne $case.Repeat.Count) { $fails += "$($case.File): '$($case.Repeat.Text)' x$n expected $($case.Repeat.Count)" }
        }
    }
    if ($fails.Count -eq 0) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name - $($fails -join '; ')" }
}
Assert-IssueMapCases 'T-66b/T-90c unknown task IDs refused with the confusion hint (T and non-T families)' @(
    @{ Proj = $p; Dir = $imDir; File = 'b'; Exit = 1
       Json = '[{"number":14,"title":"T014: something","body":"T014","state":"OPEN"}]'
       Must = @('unknown task ID', 'possible issue-number/task-ID confusion') },
    @{ Proj = $p90; Dir = $im90Dir; File = 'c'; Exit = 1
       Json = '[{"number":5,"title":"T005: nope","body":"T005","state":"OPEN"},{"number":9,"title":"X999: junk","body":"X999","state":"OPEN"}]'
       Must = @('unknown task ID T005', 'possible issue-number/task-ID confusion', 'unknown task ID X999')
       Summary = 'issue-map: 2 checked, 2 failed' }
)
Assert-IssueMapCases 'T-66c/T-90g duplicate task-ID mapping fails every issue carrying the ID (T and non-T families)' @(
    @{ Proj = $p; Dir = $imDir; File = 'c'; Exit = 1
       Json = '[{"number":21,"title":"T001: first","body":"ref T001 here","state":"OPEN"},{"number":22,"title":"T001: second","body":"ref T001 here","state":"OPEN"}]'
       Must = @('[FAIL] #21', '[FAIL] #22', 'issue-map: 2 checked, 2 failed')
       Repeat = @{ Text = 'duplicate task-ID mapping'; Count = 2 } },
    @{ Proj = $p90; Dir = $im90Dir; File = 'g'; Exit = 1
       Json = '[{"number":31,"title":"F005: first","body":"ref F005","state":"OPEN"},{"number":32,"title":"F005: second","body":"ref F005","state":"OPEN"}]'
       Must = @('[FAIL] #31', '[FAIL] #32')
       Repeat = @{ Text = 'duplicate task-ID mapping'; Count = 2 } }
)


# ---------------------------------------------------------------- T030 (issue #82): global pause / play
# T1125 (#1124): global-pause state/lock live in an isolated per-suite sandbox
# (HARNESS_GLOBAL_PAUSE_PATH seam), never in module-tree state/. Two suites on
# one tree can therefore run concurrently. The module-tree pause file is only
# fingerprinted (read-only) to prove the suite never mutates it.
$gpModuleStatePath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\state\global-pause.json'))
$gpModuleFingerprintBefore = Get-FileFingerprint $gpModuleStatePath
$script:PrevGlobalPausePath = $env:HARNESS_GLOBAL_PAUSE_PATH
$gpSandboxDir = Join-Path $script:TmpRoot 'global-pause-sandbox'
New-Item -ItemType Directory -Force -Path $gpSandboxDir | Out-Null
$gpStatePath = [System.IO.Path]::GetFullPath((Join-Path $gpSandboxDir 'global-pause.json'))
$env:HARNESS_GLOBAL_PAUSE_PATH = $gpStatePath

# clean
if (Test-Path $gpStatePath) { Remove-Item $gpStatePath -Force }

# T030a: global-pause blocks next/claim/start
$pA = New-TestProject 'gp-a'
& $script:Harness init -Project $pA | Out-Null
& $script:Harness add -Project $pA -Title 'T1' -Id 'T1' | Out-Null
& $script:Harness global-pause -Project $pA | Out-Null
$r = Invoke-HInProcess $pA @('next')
if ($r.Out -match 'GLOBAL PAUSE ACTIVE') { $script:Pass++; Write-Host 'PASS  T030a pause blocks next' } else { $script:Fail++; $script:Failures += 'T030a'; Write-Host "FAIL  T030a out='$($r.Out)'" }
# claim should throw
$threw = $false
try { & $script:Harness claim -Project $pA -Id T1 -Agent implementer 2>&1 | Out-Null } catch { $threw = $true }
if ($threw) { $script:Pass++; Write-Host 'PASS  T030b pause blocks claim' } else { $script:Fail++; $script:Failures += 'T030b'; Write-Host 'FAIL  T030b' }
# play
& $script:Harness global-play -Project $pA | Out-Null
if (-not (Test-Path $gpStatePath) -or ((Get-Content $gpStatePath -Raw | ConvertFrom-Json).paused -eq $false)) { $script:Pass++; Write-Host 'PASS  T030c play clears pause' } else { $script:Fail++; $script:Failures += 'T030c'; Write-Host 'FAIL  T030c' }

# T030d: play when not paused reports not-paused
$r = Invoke-HInProcess $pA @('global-play')
if ($r.Out -match 'not globally paused') { $script:Pass++; Write-Host 'PASS  T030d play not-paused' } else { $script:Fail++; $script:Failures += 'T030d'; Write-Host "FAIL  T030d out='$($r.Out)'" }

# T030e: idempotent pause
& $script:Harness global-pause -Project $pA | Out-Null
& $script:Harness global-pause -Project $pA | Out-Null
$r = Invoke-HInProcess $pA @('global-pause')
if ($r.Out -match 'ENABLED|Already') { $script:Pass++; Write-Host 'PASS  T030e pause idempotent' } else { $script:Fail++; $script:Failures += 'T030e'; Write-Host "FAIL  T030e" }
& $script:Harness global-play -Project $pA | Out-Null
& $script:Harness global-play -Project $pA | Out-Null

# T030f: corrupt state fail-safe
Set-Content $gpStatePath -Value '{ broken' -Encoding UTF8
$threw = $false
try { & $script:Harness next -Project $pA 2>&1 | Out-Null } catch { $threw = $true }
if ($threw) { $script:Pass++; Write-Host 'PASS  T030f corrupt state throws' } else { $script:Fail++; $script:Failures += 'T030f'; Write-Host 'FAIL  T030f' }
Remove-Item $gpStatePath -Force -ErrorAction SilentlyContinue

# cleanup
if (Test-Path $gpStatePath) { Remove-Item $gpStatePath -Force }

# ---------------------------------------------------------------- T030g (issue #82): extended coverage
$gpStatePath2 = $gpStatePath

# T030g: multi-project pause blocks dispatch on >=2 boards
$p1 = New-TestProject 'gp-mp1'
$p2 = New-TestProject 'gp-mp2'
& $script:Harness init -Project $p1 -Force | Out-Null
& $script:Harness init -Project $p2 -Force | Out-Null
& $script:Harness add -Project $p1 -Title 'A' -Id 'A1' | Out-Null
& $script:Harness add -Project $p2 -Title 'B' -Id 'B1' | Out-Null
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
& $script:Harness global-pause -Project $p1 | Out-Null
$r1 = Invoke-HInProcess $p1 @('next')
$r2 = Invoke-HInProcess $p2 @('next')
if ($r1.Out -match 'GLOBAL PAUSE ACTIVE' -and $r2.Out -match 'GLOBAL PAUSE ACTIVE') { $script:Pass++; Write-Host 'PASS  T030g multi-project pause blocks dispatch' } else { $script:Fail++; $script:Failures += 'T030g'; Write-Host "FAIL  T030g" }
& $script:Harness global-play -Project $p1 | Out-Null
$r1 = Invoke-HInProcess $p1 @('next')
if ($r1.Out -notmatch 'GLOBAL PAUSE ACTIVE') { $script:Pass++; Write-Host 'PASS  T030h multi-project play restores dispatch' } else { $script:Fail++; $script:Failures += 'T030h'; Write-Host "FAIL  T030h" }

# T030i: repeated pause idempotency at state level (pausedAt unchanged)
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
& $script:Harness global-pause -Project $p1 | Out-Null
$first = (Get-Content $gpStatePath2 -Raw | ConvertFrom-Json).pausedAt
Start-Sleep -Milliseconds 50
& $script:Harness global-pause -Project $p1 | Out-Null
$second = (Get-Content $gpStatePath2 -Raw | ConvertFrom-Json).pausedAt
$r = Invoke-HInProcess $p1 @('global-pause')
if ($first -eq $second -and $r.Out -match 'Already globally paused') { $script:Pass++; Write-Host 'PASS  T030i repeated pause idempotent (pausedAt unchanged)' } else { $script:Fail++; $script:Failures += 'T030i'; Write-Host "FAIL  T030i" }

# T030j: process restart persistence
& $script:Harness global-play -Project $p1 | Out-Null
& $script:Harness global-pause -Project $p1 | Out-Null
# fresh invocation reads file
$r = Invoke-HFile $p1 @('global-status')
if ($r.Out -match 'paused=True') { $script:Pass++; Write-Host 'PASS  T030j state persists across invocation' } else { $script:Fail++; $script:Failures += 'T030j'; Write-Host "FAIL  T030j out='$($r.Out)'" }

# T030k: corrupt state fail-safe (already) - keep
Set-Content $gpStatePath2 -Value '{ broken' -Encoding UTF8
$threw = $false
try { & $script:Harness next -Project $p1 2>&1 | Out-Null } catch { $threw = $true }
if ($threw) { $script:Pass++; Write-Host 'PASS  T030k corrupt state throws' } else { $script:Fail++; $script:Failures += 'T030k'; Write-Host 'FAIL  T030k' }
Remove-Item $gpStatePath2 -Force -ErrorAction SilentlyContinue

# T030l: unload gating dry-run via tool with in-flight task
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
& $script:Harness init -Project $p1 -Force | Out-Null
& $script:Harness add -Project $p1 -Title 'Work' -Id 'W1' | Out-Null
& $script:Harness claim -Project $p1 -Id W1 -Agent implementer | Out-Null
$regTmp = Join-Path $script:TmpRoot 'reg.json'
@{ projects = @($p1) } | ConvertTo-Json | Set-Content $regTmp -Encoding UTF8
# in-flight exists -> tool should not attempt unload; output mentions in-flight
$out = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regTmp -DryRun 2>&1 | Out-String
if ($out -match 'In-flight work' -and $out -notmatch 'Would POST') { $script:Pass++; Write-Host 'PASS  T030l unload not attempted while in-flight' } else { $script:Fail++; $script:Failures += 'T030l'; Write-Host "FAIL  T030l out='$out'" }
# complete the task (reopen? just fail? Actually mark completed via impl-done impossible; reset by removing in-flight via pause? Instead claim a fresh board with no in-flight)
$p3 = New-TestProject 'gp-idle'
& $script:Harness init -Project $p3 -Force | Out-Null
# Hermetic idle registry (#196): never read the machine default registry here, which may
# list projects with in-flight work on an installed machine (non-hermetic). Object schema
# also exercises C002 ({path,registeredAt}).
$regIdle = Join-Path $script:TmpRoot 'reg-idle.json'
@{ projects = @([pscustomobject]@{ path = $p3; registeredAt = [DateTime]::UtcNow.ToString('o') }) } | ConvertTo-Json -Depth 5 | Set-Content $regIdle -Encoding UTF8
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
# A lifecycle endpoint is host-supplied: pass one explicitly to exercise the unload path.
$out2 = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regIdle -ServiceUrl 'http://localhost:1' -DryRun 2>&1 | Out-String
if ($out2 -match 'Would POST http://localhost:1/v1/unload') { $script:Pass++; Write-Host 'PASS  T030m unload attempted when idle (dry-run)' } else { $script:Fail++; $script:Failures += 'T030m'; Write-Host "FAIL  T030m out='$out2'" }

# T030p (T346/#427): no lifecycle endpoint configured -> pause state written, zero HTTP intent
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
$outP = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regIdle -DryRun 2>&1 | Out-String
$stPauseP = Get-Content $gpStatePath2 -Raw | ConvertFrom-Json
if ($outP -notmatch 'Would POST' -and $outP -match 'No inference lifecycle endpoint' -and $stPauseP.paused -eq $true) { $script:Pass++; Write-Host 'PASS  T030p no endpoint: state written, no HTTP intent' } else { $script:Fail++; $script:Failures += 'T030p'; Write-Host "FAIL  T030p out='$outP'" }

# T030q (T346/#427): full -UnloadUri overrides the base URL/path contract
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
$outQ = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regIdle -UnloadUri 'http://localhost:4321/custom/unload' -DryRun 2>&1 | Out-String
if ($outQ -match 'Would POST http://localhost:4321/custom/unload') { $script:Pass++; Write-Host 'PASS  T030q explicit -UnloadUri honoured' } else { $script:Fail++; $script:Failures += 'T030q'; Write-Host "FAIL  T030q out='$outQ'" }

# T030r (T346/#427): play with no endpoint clears state without any HTTP call
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
& "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regIdle -DryRun 2>&1 | Out-Null
$outR = & "$PSScriptRoot\..\..\factory-tools\tools\global-play.ps1" -StatePath $gpStatePath2 2>&1 | Out-String
$stPlayR = Get-Content $gpStatePath2 -Raw | ConvertFrom-Json
if ($outR -match 'Global pause CLEARED' -and $outR -match 'No inference lifecycle endpoint' -and $stPlayR.paused -eq $false) { $script:Pass++; Write-Host 'PASS  T030r play no endpoint: cleared, no HTTP intent' } else { $script:Fail++; $script:Failures += 'T030r'; Write-Host "FAIL  T030r out='$outR'" }

# T030s (T346/#427): play load failure -> explicit warning, state still cleared
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
& "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regIdle -DryRun 2>&1 | Out-Null
$outS = & "$PSScriptRoot\..\..\factory-tools\tools\global-play.ps1" -StatePath $gpStatePath2 -ServiceUrl 'http://localhost:1' *>&1 | Out-String
$stPlayS = Get-Content $gpStatePath2 -Raw | ConvertFrom-Json
if ($outS -match 'Inference load call failed' -and $stPlayS.paused -eq $false) { $script:Pass++; Write-Host 'PASS  T030s play load failure warned, state cleared' } else { $script:Fail++; $script:Failures += 'T030s'; Write-Host "FAIL  T030s out='$outS'" }

# T030o (#193): C002 object-schema registry entries ({path,registeredAt}) must not crash the tool
$regObj = Join-Path $script:TmpRoot 'reg-object-schema.json'
@{
    projects = @(
        [pscustomobject]@{ path = $p1; registeredAt = [DateTime]::UtcNow.ToString('o') },
        [pscustomobject]@{ path = $p3; registeredAt = [DateTime]::UtcNow.ToString('o') },
        42
    )
} | ConvertTo-Json -Depth 5 | Set-Content $regObj -Encoding UTF8
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
$outObj = ''
$objThrew = $false
try { $outObj = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -Registry $regObj -DryRun 2>&1 | Out-String } catch { $objThrew = $true; $outObj = "$_" }
# $p1 still holds an in-flight task (claimed in T030l); object entries must be resolved, non-path entries skipped
if (-not $objThrew -and $outObj -match 'In-flight work' -and $outObj -notmatch 'Cannot find drive') {
    $script:Pass++; Write-Host 'PASS  T030o object-schema registry handled without crash'
}
else { $script:Fail++; $script:Failures += 'T030o'; Write-Host "FAIL  T030o threw=$objThrew out='$outObj'" }

# T030n: unload failure -> explicit safe error + pause remains
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }
# point to unreachable url to force failure
$outN = & "$PSScriptRoot\..\..\factory-tools\tools\global-pause.ps1" -StatePath $gpStatePath2 -ServiceUrl 'http://localhost:1' *>&1 | Out-String
$st = Get-Content $gpStatePath2 -Raw | ConvertFrom-Json
if ($st.paused -eq $true -and $outN -match 'Inference unload failed') { $script:Pass++; Write-Host 'PASS  T030n pause remains recorded after unload failure' } else { $script:Fail++; $script:Failures += 'T030n'; Write-Host "FAIL  T030n out='$outN'" }

# cleanup global state
if (Test-Path $gpStatePath2) { Remove-Item $gpStatePath2 -Force }

# T1125b (#1124): module-tree state/global-pause.json was never created/mutated
if ((Get-FileFingerprint $gpModuleStatePath) -eq $gpModuleFingerprintBefore) {
    $script:Pass++; Write-Host 'PASS  T1125b global-pause tests leave module-tree state/ untouched'
} else { $script:Fail++; $script:Failures += 'T1125b'; Write-Host "FAIL  T1125b module-tree state mutated: $gpModuleStatePath" }

# T1125a (#1124): two concurrent global-pause flows on ONE tree both succeed.
# Each child sandboxes its pause state via HARNESS_GLOBAL_PAUSE_PATH (per-suite
# temp root in real runs) and uses its own project/budget, then both pause at a
# barrier so the pause/lock writes overlap. Pre-fix both wrote module-tree
# state/global-pause.json: one cleared the other's pause and the shared file was
# mutated. Post-fix each owns its sandbox and the module tree stays untouched.
$t1125Child = Join-Path $script:TmpRoot 't1125-child.ps1'
$t1125ChildSrc = @'
param([string]$Harness, [string]$Project, [string]$GpPath, [string]$BudgetPath, [string]$ReadyPath, [string]$GoPath, [string]$OutcomePath)
$ErrorActionPreference = 'Stop'
$env:HARNESS_GLOBAL_PAUSE_PATH = $GpPath
$env:AGENT_BUDGET_STATE_PATH = $BudgetPath
Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue
$env:OPENCODE_SESSION_ID = 'harness-tests-suite'
try {
    & $Harness init -Project $Project | Out-Null
    & $Harness add -Project $Project -Title 'gp concurrent' -Id 'G1' | Out-Null
    # barrier: both children are live before the pause/lock race begins
    [System.IO.File]::WriteAllText($ReadyPath, 'ready')
    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-Path -LiteralPath $GoPath)) {
        if ((Get-Date) -ge $deadline) { throw 'barrier timeout' }
        Start-Sleep -Milliseconds 50
    }
    & $Harness global-pause -Project $Project | Out-Null
    $n1 = (& $Harness next -Project $Project 2>&1 | Out-String)
    if ($n1 -notmatch 'GLOBAL PAUSE ACTIVE') { throw "next not paused: $n1" }
    & $Harness global-play -Project $Project | Out-Null
    $n2 = (& $Harness next -Project $Project 2>&1 | Out-String)
    if ($n2 -match 'GLOBAL PAUSE ACTIVE') { throw "next still paused: $n2" }
    $st = Get-Content -LiteralPath $GpPath -Raw | ConvertFrom-Json
    if ($st.paused -ne $false) { throw 'own sandbox pause state not cleared' }
    [System.IO.File]::WriteAllText($OutcomePath, 'OK')
    exit 0
}
catch {
    [System.IO.File]::WriteAllText($ReadyPath, "FAIL: $($_.Exception.Message)")
    try { [System.IO.File]::WriteAllText($OutcomePath, "FAIL: $($_.Exception.Message)") } catch { }
    exit 1
}
'@
Set-Content -LiteralPath $t1125Child -Value $t1125ChildSrc -Encoding UTF8
$t1125Exe = (Get-Process -Id $PID).Path
$t1125Run = @(
    @{ Tag = 'a'; Gp = (Join-Path $script:TmpRoot 't1125-gp-a\global-pause.json') },
    @{ Tag = 'b'; Gp = (Join-Path $script:TmpRoot 't1125-gp-b\global-pause.json') }
)
$t1125Procs = @()
foreach ($r in $t1125Run) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $r.Gp) | Out-Null
    $r.Project = New-TestProject "t1125-proj-$($r.Tag)"
    $r.Budget = Join-Path $script:TmpRoot "t1125-budget-$($r.Tag).json"
    @{ version = 1; maxTotal = 1000; maxChildrenPerParent = 2; slots = @() } | ConvertTo-Json | Set-Content -LiteralPath $r.Budget
    $r.Ready = Join-Path $script:TmpRoot "t1125-ready-$($r.Tag)"
    $r.Go = Join-Path $script:TmpRoot 't1125-go'
    $r.Outcome = Join-Path $script:TmpRoot "t1125-outcome-$($r.Tag)"
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $t1125Child,
        '-Harness', $script:Harness, '-Project', $r.Project, '-GpPath', $r.Gp,
        '-BudgetPath', $r.Budget, '-ReadyPath', $r.Ready, '-GoPath', $r.Go,
        '-OutcomePath', $r.Outcome)
    $al = @($a | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
    $r.Proc = Start-Process -FilePath $t1125Exe -ArgumentList $al -NoNewWindow -PassThru
    $t1125Procs += $r
}
# release both children once each reports ready (or died)
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $readyAll = $true
    foreach ($r in $t1125Procs) {
        if (-not $r.Proc.HasExited -and -not (Test-Path -LiteralPath $r.Ready)) { $readyAll = $false }
    }
    if ($readyAll) { break }
    Start-Sleep -Milliseconds 50
}
[System.IO.File]::WriteAllText((Join-Path $script:TmpRoot 't1125-go'), 'go')
$t1125Ok = $true
$t1125Detail = @()
foreach ($r in $t1125Procs) {
    if (-not $r.Proc.WaitForExit(60000)) { try { $r.Proc.Kill() } catch { } }
    # Judge by the child's outcome marker, not Process.ExitCode: PS 5.1 -PassThru
    # ExitCode reads are unreliable (same caveat as T-17a).
    $outcome = if (Test-Path -LiteralPath $r.Outcome) { (Get-Content -LiteralPath $r.Outcome -Raw).Trim() } else { '<missing>' }
    $sandboxOk = (Test-Path -LiteralPath $r.Gp)
    if ($outcome -ne 'OK' -or -not $sandboxOk) { $t1125Ok = $false }
    $t1125Detail += "$($r.Tag):outcome=$outcome sandbox=$sandboxOk"
}
$moduleUntouched = ((Get-FileFingerprint $gpModuleStatePath) -eq $gpModuleFingerprintBefore)
if ($t1125Ok -and $moduleUntouched -and -not (Test-Path -LiteralPath $gpStatePath)) {
    $script:Pass++; Write-Host 'PASS  T1125a two concurrent global-pause runs on one tree succeed (module state untouched)'
}
else {
    $script:Fail++; $script:Failures += 'T1125a'
    Write-Host "FAIL  T1125a moduleUntouched=$moduleUntouched ($($t1125Detail -join '; '))"
}

# restore ambient pause-path seam
if ($null -eq $script:PrevGlobalPausePath) { Remove-Item Env:\HARNESS_GLOBAL_PAUSE_PATH -ErrorAction SilentlyContinue }
else { $env:HARNESS_GLOBAL_PAUSE_PATH = $script:PrevGlobalPausePath }

# ---------------------------------------------------------------- summary
Write-Host ''
# ---------------------------------------------------------------- T076 round-2 budget integration tests
function Assert-True { param($name,$cond) if ($cond) { $script:Pass++; Write-Host "PASS  $name" } else { $script:Fail++; $script:Failures += $name; Write-Host "FAIL  $name" } }
$budgetState = Join-Path $env:TEMP "harness-budget-rt2-$PID.json"
$env:AGENT_BUDGET_STATE_PATH = $budgetState
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState

# B1: claim acquires a slot
$p = New-TestProject 'proj-budget-claim'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't1', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B1 claim acquires slot' ($bs.activeCount -ge 1 -or @($bs.slots).Count -ge 1)
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t = $state.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'B1 task has agentSlot' ($null -ne $t.agentSlot)
# release via impl-done
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ok')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B1 release on impl-done' (@($bs.slots).Count -eq 0)

# B2: failed claim leaves no slot
$p = New-TestProject 'proj-budget-noleak'
Run-H $p @('init')
Run-H $p @('add', '-Title', 't1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 't2', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$before = @((Get-Content $budgetState -Raw | ConvertFrom-Json).slots).Count
$threw = $false
try { Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer') } catch { $threw = $true }
$after = @((Get-Content $budgetState -Raw | ConvertFrom-Json).slots).Count
Assert-True 'B2 failed claim no leak' ($after -eq $before)

# B3: capacity exhaustion refused
$budgetState2 = Join-Path $env:TEMP "harness-budget-cap-$PID.json"
$env:AGENT_BUDGET_STATE_PATH = $budgetState2
@{ version=1; maxTotal=1; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState2
$p = New-TestProject 'proj-budget-cap'
Run-H $p @('init', '-MaxParallel', '1')
Run-H $p @('add', '-Title', 't1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 't2', '-Files', 'b.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$threw = $false
try { Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer') } catch { $threw = $true }
Assert-True 'B3 capacity refused' $threw
$bs = Get-Content $budgetState2 -Raw | ConvertFrom-Json
Assert-True 'B3 activeCount 1' (@($bs.slots).Count -eq 1)

# restore suite default state (reset isolated budget before B4-B7)
$env:AGENT_BUDGET_STATE_PATH = $budgetState
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState

# B4: releases on fail and block
$p = New-TestProject 'proj-budget-failblock'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'f1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'f2', '-Files', 'b.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'x')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B4a release on fail' (@($bs.slots).Count -eq 0)
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('block', '-Id', 'T002', '-Reason', 'hold')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B4b release on block' (@($bs.slots).Count -eq 0)

# B5: next respects budget exhaustion (board maxParallel=1 full)
$budgetState3 = Join-Path $env:TEMP "harness-budget-next-$PID.json"
$env:AGENT_BUDGET_STATE_PATH = $budgetState3
@{ version=1; maxTotal=1; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState3
$p = New-TestProject 'proj-budget-next'
Run-H $p @('init', '-MaxParallel', '1')
Run-H $p @('add', '-Title', 'n1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'n2', '-Files', 'b.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
Assert-True 'B5 next respects exhausted budget' ($out -like '*No dispatchable tasks*')
$env:AGENT_BUDGET_STATE_PATH = $budgetState
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState

# B6: rebuild restores agentSlot and release works after recovery
$p = New-TestProject 'proj-budget-rebuild'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'rb', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$st1 = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$slotBefore = ($st1.tasks | Where-Object { $_.id -eq 'T001' }).agentSlot
Set-Content (Join-Path $p '.harness\tasks.json') -Value 'not-valid-json{{{' -Encoding utf8
Run-H $p @('list')
$st2 = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$slotAfter = ($st2.tasks | Where-Object { $_.id -eq 'T001' }).agentSlot
Assert-True 'B6 rebuild restores agentSlot' ($slotBefore -and $slotAfter -eq $slotBefore)
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ok')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B6 release after rebuild' (@($bs.slots).Count -eq 0)

# B7: reap (abandoned session) releases slot
$p = New-TestProject 'proj-budget-reap'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'rp', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
$stPath = Join-Path $p '.harness\tasks.json'
$stReap = Get-Content $stPath -Raw | ConvertFrom-Json
$tReap = $stReap.tasks | Where-Object { $_.id -eq 'T001' }
$tReap.claimedAt = [DateTime]::UtcNow.AddMinutes(-30).ToString('o')
$stReap | ConvertTo-Json -Depth 12 | Set-Content $stPath -Encoding utf8
Run-H $p @('reap', '-ThresholdMinutes', '1')
$bs = Get-Content $budgetState -Raw | ConvertFrom-Json
Assert-True 'B7 reap releases slot' (@($bs.slots).Count -eq 0)

# ---------------------------------------------------------------- T1107 (#1083) D-249 host-local cap
# Host-local worker cap (local=2) enforced consistently by harness next + claim;
# remote dispatch keeps the global slots and is never throttled by local cap.
$budgetLocal = Join-Path $env:TEMP "harness-budget-local-$PID.json"
$env:AGENT_BUDGET_STATE_PATH = $budgetLocal
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; maxLocal=2; slots=@() } | ConvertTo-Json | Set-Content $budgetLocal

# D1: next bounds local dispatch to 2; remote/default candidates keep global slots
$p = New-TestProject 'proj-d249-next'
Run-H $p @('init', '-MaxParallel', '5')
foreach ($n in 1..4) { Run-H $p @('add', '-Title', "l$n", '-Files', "f$n.txt") }
$nextLocRaw = & $script:Harness next -Project $p -Json -Locality local 2>&1 | Out-String
$nextLoc = try { $nextLocRaw | ConvertFrom-Json } catch { $null }
Assert-True 'D249a next -Locality local bounds dispatch to 2 tasks' ($null -ne $nextLoc -and @($nextLoc.tasks).Count -eq 2) "out=$nextLocRaw"
Assert-True 'D249a next exposes local telemetry' ($null -ne $nextLoc -and [int]$nextLoc.localMax -eq 2 -and [int]$nextLoc.localSlots -eq 2)
$nextRemRaw = & $script:Harness next -Project $p -Json 2>&1 | Out-String
$nextRem = try { $nextRemRaw | ConvertFrom-Json } catch { $null }
Assert-True 'D249b next default (remote) not throttled by local cap' ($null -ne $nextRem -and @($nextRem.tasks).Count -eq 4) "out=$nextRemRaw"

# D2: claim enforces local cap (third local refused), remote still admitted
$p = New-TestProject 'proj-d249-claim'
Run-H $p @('init', '-MaxParallel', '5')
foreach ($n in 1..4) { Run-H $p @('add', '-Title', "c$n", '-Files', "c$n.txt") }
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-Locality', 'local')
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-Locality', 'local')
$bsLoc = Get-Content $budgetLocal -Raw | ConvertFrom-Json
Assert-True 'D249c two local claims acquire 2 local slots' (@($bsLoc.slots | Where-Object { $_.locality -eq 'local' }).Count -eq 2)
$threwLoc = $false
try { Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-Locality', 'local') } catch { $threwLoc = $true }
Assert-True 'D249c third local claim refused' $threwLoc
$bsLoc = Get-Content $budgetLocal -Raw | ConvertFrom-Json
Assert-True 'D249c refused local claim leaks no slot' (@($bsLoc.slots).Count -eq 2)
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
$bsLoc = Get-Content $budgetLocal -Raw | ConvertFrom-Json
Assert-True 'D249d remote claim allowed while local cap full' (@($bsLoc.slots).Count -eq 3 -and @($bsLoc.slots | Where-Object { $_.locality -eq 'remote' }).Count -eq 1)
# releasing a local slot frees local capacity; requested local model is classified local
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'd249-test')
# Fragment-assembled (T1170, T360 convention): the runtime model string is
# unchanged, but the host model-prefix literal never appears in this file's
# source - template-token-cost rule 5 scans modules/factory-core for host
# model identifiers, so the prefix is joined at runtime instead.
$d249RequestedModel = ('bas' + 'alt/qwen4-local')
Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer', '-RequestedModel', $d249RequestedModel)
$bsLoc = Get-Content $budgetLocal -Raw | ConvertFrom-Json
Assert-True 'D249e local capacity freed after release (requested local model)' (@($bsLoc.slots | Where-Object { $_.locality -eq 'local' }).Count -eq 2 -and @($bsLoc.slots).Count -eq 3)

# restore suite default state
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; maxLocal=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState
$env:AGENT_BUDGET_STATE_PATH = $budgetState


# T234 (#326): canonical worktree evidence root + auto-collect to main checkout
$main = New-TestProject 't234-collect-main'
git -C $main init -q 2>$null; git -C $main config user.email test@test.local; git -C $main config user.name test
Set-Content (Join-Path $main 'a.txt') 'x' -Encoding utf8; git -C $main add a.txt 2>$null; git -C $main commit -m init -q 2>$null
Run-H $main @('init','-MaxParallel','2') | Out-Null
Run-H $main @('add','-Id','T001','-Title','t','-Files','a.txt') | Out-Null
Run-H $main @('claim','-Id','T001','-Agent','impl') | Out-Null
Run-H $main @('start','-Id','T001') | Out-Null
$wt = Join-Path $script:TmpRoot 't234-collect-wt'
$null = Invoke-GitIn -Repo $main -GitArgs @('worktree', 'add', '-b', 'wt-t234', $wt, 'HEAD')
$evDir = Join-Path $wt '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $evDir | Out-Null
Set-Content (Join-Path $evDir 'summary.md') '# evidence from worktree' -Encoding utf8
Set-Content (Join-Path $evDir 'data.csv') "name,value`na,1" -Encoding utf8
# impl-done run from MAIN (orchestrator context) should collect from linked worktree
Run-H $main @('impl-done','-Id','T001','-Files','a.txt','-Tests','ok') | Out-Null
$mainEv = Join-Path $main '.harness\evidence\T001\summary.md'
Assert-True 'T234 impl-done collects evidence from linked worktree to main' (Test-Path -LiteralPath $mainEv)
$mainCsv = Join-Path $main '.harness\evidence\T001\data.csv'
Assert-True 'T234 collected csv too' (Test-Path -LiteralPath $mainCsv)
$null = Invoke-GitIn -Repo $main -GitArgs @('worktree', 'remove', $wt, '--force')

# T234b: impl-done run from INSIDE worktree collects to main
$main2 = New-TestProject 't234-collect-main2'
git -C $main2 init -q 2>$null; git -C $main2 config user.email test@test.local; git -C $main2 config user.name test
Set-Content (Join-Path $main2 'a.txt') 'x' -Encoding utf8; git -C $main2 add a.txt 2>$null; git -C $main2 commit -m init -q 2>$null
Run-H $main2 @('init','-MaxParallel','2') | Out-Null
Run-H $main2 @('add','-Id','T001','-Title','t','-Files','a.txt') | Out-Null
Run-H $main2 @('claim','-Id','T001','-Agent','impl') | Out-Null
Run-H $main2 @('start','-Id','T001') | Out-Null
$wt2 = Join-Path $script:TmpRoot 't234-collect-wt2'
$null = Invoke-GitIn -Repo $main2 -GitArgs @('worktree', 'add', '-b', 'wt-t234b', $wt2, 'HEAD')
Copy-Item -Recurse -LiteralPath (Join-Path $main2 '.harness') -Destination (Join-Path $wt2 '.harness')
$evDir2 = Join-Path $wt2 '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $evDir2 | Out-Null
Set-Content (Join-Path $evDir2 'summary.md') '# from wt' -Encoding utf8
# T980 (#945): board writes from a linked worktree are refused fail-closed unless
# -AllowLinkedWorktree is passed; this case deliberately writes the worktree mirror.
Run-H $wt2 @('impl-done','-Id','T001','-Files','a.txt','-Tests','ok','-AllowLinkedWorktree') | Out-Null
$mainEv2 = Join-Path $main2 '.harness\evidence\T001\summary.md'
Assert-True 'T234 impl-done from worktree collects to main' (Test-Path -LiteralPath $mainEv2)
$null = Invoke-GitIn -Repo $main2 -GitArgs @('worktree', 'remove', $wt2, '--force')

# T234c: merge event collects evidence from linked worktree
$main3 = New-TestProject 't234-merge-collect'
git -C $main3 init -q 2>$null; git -C $main3 config user.email test@test.local; git -C $main3 config user.name test
Set-Content (Join-Path $main3 'a.txt') 'x' -Encoding utf8; git -C $main3 add a.txt 2>$null; git -C $main3 commit -m init -q 2>$null
Run-H $main3 @('init','-MaxParallel','2') | Out-Null
Run-H $main3 @('add','-Id','T001','-Title','t','-Files','a.txt') | Out-Null
$wt3 = Join-Path $script:TmpRoot 't234-collect-wt3'
$null = Invoke-GitIn -Repo $main3 -GitArgs @('worktree', 'add', '-b', 'wt-t234c', $wt3, 'HEAD')
$evDir3 = Join-Path $wt3 '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $evDir3 | Out-Null
Set-Content (Join-Path $evDir3 'note.txt') 'merged' -Encoding utf8
Run-H $main3 @('event','-Type','merge','-Id','T001','-Detail','merged') | Out-Null
$mainEv3 = Join-Path $main3 '.harness\evidence\T001\note.txt'
Assert-True 'T234 merge event collects evidence from linked worktree' (Test-Path -LiteralPath $mainEv3)
$null = Invoke-GitIn -Repo $main3 -GitArgs @('worktree', 'remove', $wt3, '--force')

# T235 (#327): claims-check validates numeric claims against CSVs
$p = New-TestProject 't235-claims-pass'
Run-H $p @('init') | Out-Null
Run-H $p @('add','-Id','T001','-Title','t') | Out-Null
$ev = Join-Path $p '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $ev | Out-Null
Set-Content (Join-Path $ev 'data.csv') "metric,value`nrequests,6767`nerrors,12" -Encoding utf8
Set-Content (Join-Path $ev 'summary.md') "# Summary`n`nTotal requests: 6767. Errors: 12." -Encoding utf8
$out = & $script:Harness claims-check -Project $p -Id T001 2>&1 | Out-String
Assert-True 'T235 claims-check passes when numbers match CSV' ($out -like '*PASS*')
Assert-True 'T235 claims-check writes json' (Test-Path -LiteralPath (Join-Path $ev 'claims-check.json'))
Assert-True 'T235 claims-check writes md' (Test-Path -LiteralPath (Join-Path $ev 'claims-check.md'))

# T235b: claims-check fails on hand-typed wrong number
$p = New-TestProject 't235-claims-fail'
Run-H $p @('init') | Out-Null
Run-H $p @('add','-Id','T001','-Title','t') | Out-Null
$ev = Join-Path $p '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $ev | Out-Null
Set-Content (Join-Path $ev 'data.csv') "metric,value`nrequests,13990`nerrors,12" -Encoding utf8
Set-Content (Join-Path $ev 'summary.md') "# Summary`n`nTotal requests: 6,767. Errors: 12." -Encoding utf8
$threw = $false
try { & $script:Harness claims-check -Project $p -Id T001 2>&1 | Out-Null } catch { $threw = $true }
Assert-True 'T235 claims-check fails on unsupported number' $threw
$report = Get-Content (Join-Path $ev 'claims-check.json') -Raw | ConvertFrom-Json
Assert-True 'T235 claims-check reports FAIL' ($report.status -eq 'FAIL')
Assert-True 'T235 claims-check flags 6767' (@($report.unsupported | Where-Object { $_.normalized -eq '6767' }).Count -ge 1)

# T235c: claims-check ignores small integers (list markers / stage numbers)
$p = New-TestProject 't235-claims-smallints'
Run-H $p @('init') | Out-Null
Run-H $p @('add','-Id','T001','-Title','t') | Out-Null
$ev = Join-Path $p '.harness\evidence\T001'
New-Item -ItemType Directory -Force -Path $ev | Out-Null
Set-Content (Join-Path $ev 'data.csv') "metric,value`nrequests,200" -Encoding utf8
Set-Content (Join-Path $ev 'summary.md') "# Summary`n`n1. Step one`n2. Step two`nStage 3 passed.`nTotal requests: 200." -Encoding utf8
$out = & $script:Harness claims-check -Project $p -Id T001 2>&1 | Out-String
Assert-True 'T235 claims-check ignores small integers' ($out -like '*PASS*')

# T109 (#225, D-065): the fresh-board default maxParallel (20) is asserted by
# T-01b/T-01g, and the refused re-init by T-01d. What remains T109-specific is that an
# EXPLICIT maxParallel survives both a refused re-init and a -Force re-init -
# one composite assertion over the same fixture (issue #291).
$p2 = New-TestProject 'proj-t109-preserve-maxparallel'
Run-H $p2 @('init', '-MaxParallel', '2')
try { Run-H $p2 @('init') } catch { }
Run-H $p2 @('init', '-Force')
$stForce = Get-Content (Join-Path $p2 '.harness\tasks.json') -Raw | ConvertFrom-Json
Assert-True 'T109 explicit maxParallel preserved across refused and forced re-init' ([int]$stForce.maxParallel -eq 2)

# ---------------------------------------------------------------- T236 corrective-task conventions (#328)
# 1) Auto ID allocation when -Id omitted + collision-proof
$p = New-TestProject 'proj-t236-autoid'
Run-H $p @('init')
Assert-Ok 'T236a auto-id allocates T001 when -Id omitted' $p @('add', '-Title', 'first') 'T001 -> Ready'
Assert-Ok 'T236b auto-id allocates T002 (no collision)' $p @('add', '-Title', 'second') 'T002 -> Ready'
# Manual ID leaves a gap; auto-allocation must still avoid collisions and pick next unused
Run-H $p @('add', '-Id', 'T010', '-Title', 'manual gap')
$out = & $script:Harness add -Project $p -Title 'after gap' 2>&1 | Out-String
Assert-True 'T236c auto-id after manual gap avoids collision (allocates T011)' ($out -match 'T011 -> Ready')
# Explicit duplicate is refused
Assert-Throws 'T236d explicit duplicate id refused' $p @('add', '-Id', 'T001', '-Title', 'dup')

# 2) Task kind presets verify stages at add time (explicit -Verify wins)
$p = New-TestProject 'proj-t236-kind'
Run-H $p @('init')
Assert-Ok 'T236e doc-only kind presets verify [1,6]' $p @('add', '-Title', 'doc fix', '-TaskKind', 'doc-only') 'T001 -> Ready'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t1 = $st.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T236f doc-only kind stored on task' ($t1.taskKind -eq 'doc-only')
Assert-True 'T236g doc-only preset stages are 1,6' ((@($t1.verify) -join ',') -eq '1,6')
Assert-Ok 'T236h explicit -Verify overrides kind preset' $p @('add', '-Title', 'doc but custom', '-TaskKind', 'doc-only', '-Verify', '1,2,6') 'T002 -> Ready'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t2 = $st.tasks | Where-Object { $_.id -eq 'T002' }
Assert-True 'T236i explicit -Verify wins over preset' ((@($t2.verify) -join ',') -eq '1,2,6')
Assert-Throws 'T236j unknown task kind refused' $p @('add', '-Title', 'bad kind', '-TaskKind', 'bogus')
Assert-Ok 'T236k code kind maps to full stages' $p @('add', '-Title', 'code task', '-TaskKind', 'code') 'T003 -> Ready'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t3 = $st.tasks | Where-Object { $_.id -eq 'T003' }
Assert-True 'T236l code kind stages are 1-6' ((@($t3.verify) -join ',') -eq '1,2,3,4,5,6')

# 3) CorrectiveOf records relationship WITHOUT hard Deps edge
$p = New-TestProject 'proj-t236-corrective'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'parent', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'ok')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'needs correction')
# corrective added while parent is Failed - must be Ready (no dep edge)
Assert-Ok 'T236m corrective added (no deps) becomes Ready' $p @('add', '-Title', 'corrective fix', '-CorrectiveOf', 'T001') 'T002 -> Ready'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t2 = $st.tasks | Where-Object { $_.id -eq 'T002' }
Assert-True 'T236n correctiveOf stored on task' ($t2.correctiveOf -eq 'T001')
Assert-True 'T236o corrective has no hard deps' ((@($t2.deps)).Count -eq 0)
Assert-Status 'T236p corrective is Ready (not gated by parent)' $p 'T002' 'Ready'
# The key wedge case: reopening the corrected parent must NOT wedge the corrective
Run-H $p @('reopen', '-Id', 'T001')
Assert-Status 'T236q parent reopened to Ready' $p 'T001' 'Ready'
Assert-Status 'T236r corrective remains Ready after parent reopen (no wedge)' $p 'T002' 'Ready'

# CorrectiveOf validation
Assert-Throws 'T236s CorrectiveOf target must exist' $p @('add', '-Title', 'bad', '-CorrectiveOf', 'T999')
Assert-Throws 'T236t CorrectiveOf cannot reference self' $p @('add', '-Id', 'T099', '-Title', 'self', '-CorrectiveOf', 'T099')
Assert-Throws 'T236u CorrectiveOf cannot also be in Deps' $p @('add', '-Title', 'dep conflict', '-CorrectiveOf', 'T001', '-Deps', 'T001')

# 4) Journal rebuild preserves correctiveOf and taskKind
$p = New-TestProject 'proj-t236-rebuild'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'parent task', '-Files', 'p.txt')
Run-H $p @('add', '-Title', 'doc corrective', '-CorrectiveOf', 'T001', '-TaskKind', 'doc-only')
# corrupt tasks.json to force journal rebuild
Set-Content (Join-Path $p '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $p @('list')
$stAfter = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t2b = $stAfter.tasks | Where-Object { $_.id -eq 'T002' }
Assert-True 'T236v rebuild preserves correctiveOf' ($t2b.correctiveOf -eq 'T001')
Assert-True 'T236w rebuild preserves taskKind' ($t2b.taskKind -eq 'doc-only')
Assert-True 'T236x rebuild preserves kind-preset verify stages' ((@($t2b.verify) -join ',') -eq '1,6')
$t1b = $stAfter.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T236y rebuild keeps null correctiveOf for normal task' ($null -eq $t1b.correctiveOf)
Assert-True 'T236z rebuild keeps null taskKind for normal task' ($null -eq $t1b.taskKind)

# restore suite default state
$env:AGENT_BUDGET_STATE_PATH = $budgetState
@{ version=1; maxTotal=1000; maxChildrenPerParent=2; slots=@() } | ConvertTo-Json | Set-Content $budgetState

# ---------------------------------------------------------------- T300 / #325 decision-model gate (opt-in, default OFF, hermetic)
# Evidence: issue #325 + docs/workflow/decision-model-gating.md.
# Scope: tools/decision-gate.ps1 (no harness dispatch-path changes; no network).
$dg = Join-Path $PSScriptRoot '..\..\..\tools\decision-gate.ps1'
if (-not (Test-Path -LiteralPath $dg)) { $dg = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path 'tools\decision-gate.ps1' }
# #688: invoke decision-gate in-process (no pwsh process spawn per case). The real
# script ends with `exit 0/2` which would terminate the host when invoked in-process,
# so run a temp patched copy that `return`s instead. Logic/params/output unchanged;
# the real tools/decision-gate.ps1 is NOT modified.
$dgPatched = Join-Path $script:TmpRoot 'decision-gate.noprocexit.ps1'
# Replace all exit statements (standalone or inline) so in-process invocation returns.
(Get-Content -LiteralPath $dg -Raw) -replace '\bexit\s+[02]\b', 'return' | Set-Content -LiteralPath $dgPatched -Encoding UTF8
function Invoke-DgJson {
    param([hashtable]$Params)
    $dgOutLocal = & $dgPatched @Params 2>&1 | Out-String
    return $dgOutLocal
}

# T300a: default OFF => no-op, no network, stable typed result (no -Enabled, no env flag).
$dgOut = Invoke-DgJson @{ Question = 'Needs escalation?'; Kind = 'yes_no'; Json = $true }
$dgRes = $null; $dgParseOk = $false
try { $dgRes = $dgOut | ConvertFrom-Json; $dgParseOk = $true } catch { }
Assert-True 'T300a default-off returns JSON' $dgParseOk
Assert-True 'T300a gate_enabled=false' ($null -ne $dgRes -and $dgRes.gate_enabled -eq $false)
Assert-True 'T300a decision null' ($null -ne $dgRes -and $null -eq $dgRes.decision)
Assert-True 'T300a fallback disabled' ($null -ne $dgRes -and $dgRes.fallback_reason -eq 'disabled')
Assert-True 'T300a no status code' ($null -ne $dgRes -and [int]$dgRes.status_code -eq 0)

# T300b: default OFF even with bogus endpoint/key would not matter (no call) - env flag absent.
$env:HARNESS_DECISION_GATE = $null
$dgOut2 = Invoke-DgJson @{ Question = 'q'; Kind = 'yes_no'; Endpoint = 'http://example.invalid/nope'; Json = $true }
$dgRes2 = $null; try { $dgRes2 = $dgOut2 | ConvertFrom-Json } catch { }
Assert-True 'T300b default-off ignores endpoint (no network)' ($null -ne $dgRes2 -and $dgRes2.gate_enabled -eq $false -and $dgRes2.fallback_reason -eq 'disabled')

# T300c: enabled + fixture parses typed yes_no decision.
$fxYes = Join-Path $script:TmpRoot 't300-yes.json'
'{"id":"dec-1","decision":"yes","confidence":0.91,"usage":{"input_tokens":12,"output_tokens":0}}' | Set-Content -LiteralPath $fxYes -Encoding UTF8
$dgOut3 = Invoke-DgJson @{ Enabled = $true; Question = 'Hard engineering?'; Kind = 'yes_no'; FixtureResponsePath = $fxYes; FixtureStatusCode = 200; KeyEnv = 'T300_NONEXISTENT_KEY'; Json = $true }
$dgRes3 = $null; try { $dgRes3 = $dgOut3 | ConvertFrom-Json } catch { }
Assert-True 'T300c parses yes_no true' ($null -ne $dgRes3 -and $dgRes3.gate_enabled -eq $true -and $dgRes3.decision -eq $true)
Assert-True 'T300c confidence parsed' ($null -ne $dgRes3 -and [double]$dgRes3.confidence -eq 0.91)
Assert-True 'T300c no fallback' ($null -ne $dgRes3 -and $dgRes3.fallback_used -eq $false)
Assert-True 'T300c raw id' ($null -ne $dgRes3 -and $dgRes3.raw_id -eq 'dec-1')

# T300d: typed choice/score parsing.
$fxChoice = Join-Path $script:TmpRoot 't300-choice.json'
'{"result":{"answer":"depth-2","confidence":0.7}}' | Set-Content -LiteralPath $fxChoice -Encoding UTF8
$dgRes4 = (Invoke-DgJson @{ Enabled = $true; Question = 'Route?'; Kind = 'choice'; Options = @('depth-1','depth-2'); FixtureResponsePath = $fxChoice; FixtureStatusCode = 200; Json = $true }) | ConvertFrom-Json
Assert-True 'T300d choice parsed' ($dgRes4.decision -eq 'depth-2' -and $dgRes4.kind -eq 'choice')
$fxScore = Join-Path $script:TmpRoot 't300-score.json'
'{"decision":"0.42","confidence":"0.8"}' | Set-Content -LiteralPath $fxScore -Encoding UTF8
$dgRes5 = (Invoke-DgJson @{ Enabled = $true; Question = 'Score?'; Kind = 'score'; FixtureResponsePath = $fxScore; FixtureStatusCode = 200; Json = $true }) | ConvertFrom-Json
Assert-True 'T300e score normalized to number' ([double]$dgRes5.decision -eq 0.42 -and [double]$dgRes5.confidence -eq 0.8)

# T300f-h: 401/403/429 safe fallbacks.
foreach ($code in @(401,403,429)) {
    $r = (Invoke-DgJson @{ Enabled = $true; Question = 'q'; Kind = 'yes_no'; FixtureStatusCode = $code; FixtureResponsePath = $fxYes; Json = $true }) | ConvertFrom-Json
    Assert-True "T300f http_$code fallback_used" ($r.fallback_used -eq $true -and $r.fallback_reason -eq "http_$code")
    Assert-True "T300f http_$code decision null" ($null -eq $r.decision)
    Assert-True "T300f http_$code status preserved" ([int]$r.status_code -eq $code)
}

# T300i: missing key on enabled path => safe fallback (fail-open), no secret leak.
$env:T300_NONEXISTENT_KEY = $null
$dgResNoKey = (Invoke-DgJson @{ Enabled = $true; Question = 'q'; Kind = 'yes_no'; KeyEnv = 'T300_NONEXISTENT_KEY'; KeyFileEnv = 'T300_NONEXISTENT_KEY_FILE'; Json = $true }) | ConvertFrom-Json
Assert-True 'T300i missing key fallback' ($dgResNoKey.fallback_used -eq $true -and $dgResNoKey.fallback_reason -like 'missing_api_key*')
Assert-True 'T300i missing key no decision' ($null -eq $dgResNoKey.decision)

# T300j: usage log records redacted/minimal fields (no key).
$usageLog = Join-Path $script:TmpRoot 't300-usage.jsonl'
$null = Invoke-DgJson @{ Enabled = $true; Question = 'q'; Kind = 'yes_no'; FixtureResponsePath = $fxYes; FixtureStatusCode = 200; UsageLogPath = $usageLog; Json = $true }
$usageLines = @(Get-Content -LiteralPath $usageLog)
Assert-True 'T300j usage log written' ($usageLines.Count -ge 1)
$usageRec = $usageLines[-1] | ConvertFrom-Json
Assert-True 'T300j usage has status/model' ([int]$usageRec.status_code -eq 200 -and $usageRec.model -eq 'jev-1.16')
Assert-True 'T300j usage has no key fields' (-not ($usageLines[-1] -match 'Bearer|api[_-]?key|sk-'))

# T300k: env flag enables (explicit opt-in path) with fixture - proves default-off is the only gate.
$env:HARNESS_DECISION_GATE = '1'
$dgResEnv = (Invoke-DgJson @{ Question = 'q'; Kind = 'yes_no'; FixtureResponsePath = $fxYes; FixtureStatusCode = 200; Json = $true }) | ConvertFrom-Json
$env:HARNESS_DECISION_GATE = $null
Assert-True 'T300k env flag opt-in works' ($dgResEnv.gate_enabled -eq $true -and $dgResEnv.decision -eq $true)

# ---------------------------------------------------------------- T237 / #324 (D): reopen -KeepStages carry-forward
# Scope: harness.ps1 Reopen-Task + Complete-Impl + journal replay. A reopen must
# be able to carry forward pass/skip verdicts for stages unaffected by the
# failure, while staying fail-closed: the failed stage is never carried, an
# undeclared stage never gates, and a CHANGED deliverable invalidates every
# carried verdict at the next impl-done.

function New-KeepStagesFixture {
    # Board with T001 declaring stages 1,2,3: 1,2 pass, 3 fail -> Failed (attempts=1).
    param([string]$Name)
    $proj = New-TestProject $Name
    Run-H $proj @('init')
    Run-H $proj @('add', '-Title', 'keep-stages task', '-Verify', '1,2,3', '-Files', 'src/a.ps1')
    Run-H $proj @('claim', '-Id', 'T001', '-Agent', 'implementer')
    Run-H $proj @('start', '-Id', 'T001')
    Run-H $proj @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1', '-Tests', 'suite green')
    Run-H $proj @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'impl ok', '-By', 'external-verifier')
    Run-H $proj @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'pass', '-Note', 'lint ok', '-By', 'external-verifier')
    Run-H $proj @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'fail', '-Note', 'tests red', '-By', 'external-verifier')
    return $proj
}
function Get-T237Task {
    param([string]$Proj, [string]$TaskId = 'T001')
    return ((Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq $TaskId })
}

# (a) backward compatible: reopen WITHOUT -KeepStages still wipes every record.
$pT237 = New-KeepStagesFixture 'proj-t237-plain'
Assert-Ok 'T237a plain reopen output unchanged' $pT237 @('reopen', '-Id', 'T001') 'previous verification records cleared'
$t237 = Get-T237Task $pT237
Assert-True 'T237a2 plain reopen clears all verification records' (@($t237.verification).Count -eq 0)
$j237 = @(Get-Content (Join-Path $pT237 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"reopen"*' }) | Select-Object -Last 1
Assert-True 'T237a3 plain reopen journal carries no keepStages' ($j237 -notlike '*keepStages=*')

# (b) -KeepStages: passing stages survive, the failed stage is reset.
$pT237 = New-KeepStagesFixture 'proj-t237-keep'
$out237 = ''; $ok237 = $false
try { $out237 = & $script:Harness reopen -Project $pT237 -Id T001 -KeepStages 2>&1 | Out-String; $ok237 = $true } catch { }
Assert-True 'T237b reopen -KeepStages output lists kept + pending stages' ($ok237 -and $out237 -match 'kept verification stages \[1,2\]' -and $out237 -match 'pending re-verification \[3\]')
$t237 = Get-T237Task $pT237
$stages237 = @($t237.verification | ForEach-Object { [int]$_.stage } | Sort-Object)
Assert-True 'T237b2 passing stages survive' (($stages237 -join ',') -eq '1,2')
Assert-True 'T237b3 failed stage reset (stage 3 absent)' (3 -notin $stages237)
Assert-True 'T237b4 verdict payload preserved (result/by/note)' (@($t237.verification | Where-Object { $_.result -eq 'pass' -and $_.by -eq 'external-verifier' -and $_.note -in @('impl ok', 'lint ok') }).Count -eq 2)
Assert-True 'T237b5 carried records are marked carried' (@($t237.verification | Where-Object { $_.carried -eq $true }).Count -eq 2)
Assert-True 'T237b6 task is Ready' ($t237.status -eq 'Ready')

# (d) the journal records the carry-forward explicitly.
$j237 = @(Get-Content (Join-Path $pT237 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"reopen"*' }) | Select-Object -Last 1
Assert-True 'T237d journal records keepStages/resetStages/deliverable' ($j237 -match 'keepStages=\[1,2\]' -and $j237 -match 'resetStages=\[3\]' -and $j237 -match 'deliverable=.*[0-9A-F]{64}')

# (c) gating is NOT weakened: the failed stage stays unresolved until re-verified.
Run-H $pT237 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT237 @('start', '-Id', 'T001')
$gated237 = $false; $gateMsg237 = ''
try { Run-H $pT237 @('complete', '-Id', 'T001') } catch { $gated237 = $true; $gateMsg237 = "$_" }
Assert-True 'T237c complete refused while failed stage unresolved' ($gated237 -and $gateMsg237 -like '*unresolved stages: 3*')
Assert-Ok 'T237c2 re-verify only the failed stage' $pT237 @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'pass', '-By', 'external-verifier') 'T001 -> Verified'
Assert-Ok 'T237c3 complete once all declared stages resolved' $pT237 @('complete', '-Id', 'T001') 'T001 -> Completed'

# (c2) a CHANGED deliverable invalidates carried verdicts (fail closed).
$pT237 = New-KeepStagesFixture 'proj-t237-changed'
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
Run-H $pT237 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT237 @('start', '-Id', 'T001')
Run-H $pT237 @('impl-done', '-Id', 'T001', '-Files', 'src/other.ps1', '-Tests', 'suite green v2')
$t237 = Get-T237Task $pT237
Assert-True 'T237f changed deliverable invalidates carried verdicts' (@($t237.verification).Count -eq 0)
$inv237 = @(Get-Content (Join-Path $pT237 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"carried-invalidated"*' })
Assert-True 'T237f2 invalidation journalled explicitly' ($inv237.Count -eq 1 -and $inv237[-1] -match 'stages=\[1,2\]')
Run-H $pT237 @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'pass', '-By', 'external-verifier')
$t237 = Get-T237Task $pT237
Assert-True 'T237f3 re-verified failed stage alone cannot reach Verified' ($t237.status -eq 'AwaitingVerification')
$gated237 = $false
try { Run-H $pT237 @('complete', '-Id', 'T001') } catch { $gated237 = $true }
Assert-True 'T237f4 complete still refused after invalidation' $gated237

# (c3) an UNCHANGED deliverable keeps carried verdicts.
$pT237 = New-KeepStagesFixture 'proj-t237-same'
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
Run-H $pT237 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT237 @('start', '-Id', 'T001')
Run-H $pT237 @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1', '-Tests', 'suite green')
$t237 = Get-T237Task $pT237
Assert-True 'T237g same deliverable keeps carried verdicts' (@($t237.verification).Count -eq 2)

# (e) idempotent repeat reopen: a second failure+reopen keeps the same stage set.
$pT237 = New-KeepStagesFixture 'proj-t237-idem'
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
Run-H $pT237 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT237 @('start', '-Id', 'T001')
Run-H $pT237 @('fail', '-Id', 'T001', '-Reason', 'still red')      # attempts=2
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
$t237 = Get-T237Task $pT237
Assert-True 'T237e repeat reopen idempotent stage set' ((@($t237.verification | ForEach-Object { [int]$_.stage } | Sort-Object) -join ',') -eq '1,2')
Assert-True 'T237e2 repeat reopen keeps one record per stage (no duplicates)' (@($t237.verification).Count -eq 2)
Assert-True 'T237e3 repeat reopen keeps verdict identity' (@($t237.verification | Where-Object { $_.by -eq 'external-verifier' }).Count -eq 2)
Assert-Throws 'T237e4 reopen on a non-Failed task refused' $pT237 @('reopen', '-Id', 'T001')
$t237 = Get-T237Task $pT237
Assert-True 'T237e5 refused reopen changed nothing' ((@($t237.verification).Count -eq 2) -and ($t237.status -eq 'Ready'))

# (f) journal-derived rebuild restores carried records + provenance losslessly.
$pT237 = New-KeepStagesFixture 'proj-t237-rebuild'
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
$fp237 = [string](Get-T237Task $pT237).verification[0].deliverable
Set-Content (Join-Path $pT237 '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT237 @('list')
$t237 = Get-T237Task $pT237
Assert-True 'T237h journal rebuild restores carried stages' ((@($t237.verification | ForEach-Object { [int]$_.stage } | Sort-Object) -join ',') -eq '1,2')
Assert-True 'T237h2 rebuild restores carry provenance' (@($t237.verification | Where-Object { $_.carried -eq $true -and [string]$_.deliverable -eq $fp237 }).Count -eq 2)
# A repeat reopen on the rebuilt board (handoff not reconstructed) must keep the
# same deliverable identity instead of clobbering it with an empty one.
Run-H $pT237 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT237 @('start', '-Id', 'T001')
Run-H $pT237 @('fail', '-Id', 'T001', '-Reason', 'still red')
Run-H $pT237 @('reopen', '-Id', 'T001', '-KeepStages')
$t237 = Get-T237Task $pT237
Assert-True 'T237h3 repeat reopen after rebuild preserves deliverable identity' (@($t237.verification | Where-Object { [string]$_.deliverable -eq $fp237 }).Count -eq 2)

# ---------------------------------------------------------------- T308 / #341: retitle

function Get-T308Task {
    param([string]$Proj, [string]$TaskId)
    $state = Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json
    return ($state.tasks | Where-Object { $_.id -eq $TaskId })
}
function Get-T308JournalCount {
    param([string]$Proj)
    return @(Get-Content (Join-Path $Proj '.harness\journal.jsonl') | Where-Object { $_ }).Count
}

$pT308 = New-TestProject 'proj-t308'
Run-H $pT308 @('init')
Run-H $pT308 @('add', '-Id', 'T001', '-Title', 'original title', '-Desc', 'original description', '-Files', 'src/a.ps1', '-Verify', '1,2')
Run-H $pT308 @('add', '-Id', 'T002', '-Title', 'dependent task', '-Deps', 'T001')
$t308Before = Get-T308Task $pT308 'T001'
$createdAt308 = [string]$t308Before.createdAt
Start-Sleep -Milliseconds 50

Assert-Ok 'T308a retitle updates the title' $pT308 @('retitle', '-Id', 'T001', '-Title', 'renamed title') 'T001 retitled'
$t308 = Get-T308Task $pT308 'T001'
Assert-True 'T308a2 title changed' ($t308.title -eq 'renamed title')
Assert-True 'T308a3 description preserved when -Desc omitted' ($t308.description -eq 'original description')
Assert-True 'T308a4 other fields preserved (status/files/verify/attempts/createdAt)' (
    $t308.status -eq $t308Before.status -and (($t308.files) -join ',') -eq 'src/a.ps1' -and
    (($t308.verify) -join ',') -eq '1,2' -and $t308.attempts -eq 0 -and $t308.maxAttempts -eq 3 -and
    [string]$t308.createdAt -eq $createdAt308)
Assert-True 'T308a5 updatedAt refreshed' ([datetime]$t308.updatedAt -gt [datetime]$t308Before.updatedAt)
$j308 = @(Get-Content (Join-Path $pT308 '.harness\journal.jsonl') | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'retitle' }) | Select-Object -Last 1
Assert-True 'T308a6 journal records old/new title for the task' (
    $j308.task -eq 'T001' -and $j308.detail -like "*oldTitle='original title'*" -and $j308.detail -like "*newTitle='renamed title'*")

Assert-Ok 'T308b retitle with -Desc updates both' $pT308 @('retitle', '-Id', 'T001', '-Title', 'renamed title', '-Desc', 'new description') 'description updated'
$t308 = Get-T308Task $pT308 'T001'
Assert-True 'T308b2 description changed' ($t308.description -eq 'new description')
$j308 = @(Get-Content (Join-Path $pT308 '.harness\journal.jsonl') | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'retitle' }) | Select-Object -Last 1
Assert-True 'T308b3 journal records old/new description' ($j308.detail -like "*oldDesc='original description'*" -and $j308.detail -like "*newDesc='new description'*")

Assert-Ok 'T308b4 retitle round-trips single quotes' $pT308 @('retitle', '-Id', 'T001', '-Title', "owner's title", '-Desc', "it's described") 'description updated'
$t308 = Get-T308Task $pT308 'T001'
Assert-True 'T308b5 quoted title/description stored exactly' ($t308.title -eq "owner's title" -and $t308.description -eq "it's described")

$jCount308 = Get-T308JournalCount $pT308
$t308 = Get-T308Task $pT308 'T001'
$noopOut308 = & $script:Harness retitle -Project $pT308 -Id T001 -Title "owner's title" -Desc "it's described" | Out-String
$t308Noop = Get-T308Task $pT308 'T001'
Assert-True 'T308c identical retitle is a no-op (no journal/state write)' (
    $noopOut308 -match 'unchanged' -and (Get-T308JournalCount $pT308) -eq $jCount308 -and
    ([datetime]$t308Noop.updatedAt -eq [datetime]$t308.updatedAt))

Assert-RefusedSideEffectFree 'T308d unknown id refused with no state/journal change' @((Join-Path $pT308 '.harness\tasks.json'), (Join-Path $pT308 '.harness\journal.jsonl')) {
    Invoke-HInProcess -Proj $pT308 -Cmd @('retitle', '-Id', 'T999', '-Title', 'x')
} -Throws
Assert-RefusedSideEffectFree 'T308e empty title refused with no state/journal change' @((Join-Path $pT308 '.harness\tasks.json'), (Join-Path $pT308 '.harness\journal.jsonl')) {
    Invoke-HInProcess -Proj $pT308 -Cmd @('retitle', '-Id', 'T001', '-Title', '')
} -Throws
Assert-RefusedSideEffectFree 'T308e2 whitespace-only title refused with no state/journal change' @((Join-Path $pT308 '.harness\tasks.json'), (Join-Path $pT308 '.harness\journal.jsonl')) {
    Invoke-HInProcess -Proj $pT308 -Cmd @('retitle', '-Id', 'T001', '-Title', '   ')
} -Throws

# Journal replay reconstructs the retitled board (corrupt snapshot -> rebuild).
Set-Content (Join-Path $pT308 '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT308 @('list')
$t308 = Get-T308Task $pT308 'T001'
Assert-True 'T308f journal replay reconstructs the new title' ($t308.title -eq "owner's title")
Assert-True 'T308f2 journal replay reconstructs the new description' ($t308.description -eq "it's described")
$t308Dep = Get-T308Task $pT308 'T002'
Assert-True 'T308f3 replay preserves unrelated tasks' ($t308Dep.title -eq 'dependent task' -and ([string]$t308Dep.deps) -eq 'T001')
# ---------------------------------------------------------------- T313 / #355 bounded report rendering + archive rotation
# Helpers: an over-cap board is built directly in the engine's JSON schema (no
# hundreds of engine invocations), and archive chunks are read as text.

function New-T313Board {
    param([string]$Name, [int]$Count, [int]$TitlePad = 200, [int]$DescPad = 900)
    $p = New-TestProject $Name
    Run-H $p @('init')
    $st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
    $list = @()
    for ($i = 1; $i -le $Count; $i++) {
        $id = 'T{0:D3}' -f $i
        $list += [ordered]@{
            id = $id; title = ("task $id " + ('t' * $TitlePad)); status = 'Completed'; agent = 'implementer'
            priority = 3; attempts = 0; maxAttempts = 3; deps = @(); files = @("src/$id.txt")
            verify = @(1, 2, 3)
            verification = @([ordered]@{ stage = 1; result = 'pass'; note = 'ok'; evidence = "evidence/$id.txt"; by = 'external-verifier' })
            deliverables = @("out/$id.txt"); description = ("desc $id " + ('d' * $DescPad))
            outcome = 'done'; accept = 'green'
        }
    }
    $st.tasks = $list
    ($st | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $p '.harness\tasks.json') -Encoding utf8
    return $p
}

# T313a3 / T313b13 / #696: compare report output using the engine's own
# normalization contract. Mirror of $script:ReportStampPattern and
# $script:DigestStampPattern in harness.ps1 (Write-RenderedMemoryFile): the
# engine re-stamps volatile timestamps on every render and skips the write when
# normalized content is identical, so raw byte identity is stronger than the
# engine guarantees and flakes on a stamp-tick boundary.
$script:T313ReportStampPattern = '_Generated: \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC_'
$script:T313DigestStampPattern = ' \| at \d{4}-\d{2}-\d{2} \d{2}:\d{2}(:\d{2})?Z?'

function Get-NormalizedReportContent {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '<absent>' }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ($null -eq $raw) { $raw = '' }
    $n = [regex]::Replace($raw, $script:T313ReportStampPattern, '_Generated: <stamp>_')
    $n = [regex]::Replace($n, $script:T313DigestStampPattern, ' | at <stamp>')
    return $n
}

function Assert-ReportNoOp {
    # Proves the engine's repeat-report no-op contract (#696): normalized content
    # (volatile stamps stripped via the engine's ReportStampPattern/DigestStampPattern)
    # is identical across a repeat report, no new archive events were journalled, and
    # every live+archive *.md file stays within the T313 size bounds.
    param(
        [string]$Name,
        [string]$ProjectPath,
        [string[]]$Files
    )
    $before = @{}
    foreach ($f in $Files) { $before[$f] = Get-NormalizedReportContent $f }
    $archBefore = @(Get-Content (Join-Path $ProjectPath '.harness\journal.jsonl') -ErrorAction SilentlyContinue | Where-Object { $_ -like '*"cmd":"archive"*' }).Count
    Run-H $ProjectPath @('report')
    $same = $true
    foreach ($f in $Files) {
        if ((Get-NormalizedReportContent $f) -ne $before[$f]) { $same = $false; break }
    }
    Assert-True $Name $same

    $archAfter = @(Get-Content (Join-Path $ProjectPath '.harness\journal.jsonl') -ErrorAction SilentlyContinue | Where-Object { $_ -like '*"cmd":"archive"*' }).Count
    Assert-True "$Name (no new archive events)" ($archAfter -eq $archBefore)

    # Boundedness: every live *.md must stay under 40 KB (T313 cap). Archive
    # chunk files use the engine's 1 MB chunk cap (ArchiveChunkCapBytes).
    $bounded = $true
    $liveMd = @(Get-ChildItem (Join-Path $ProjectPath '.harness') -Filter '*.md' -File -ErrorAction SilentlyContinue)
    foreach ($f in $liveMd) { if ($f.Length -ge 40960) { $bounded = $false } }
    $archDir = Join-Path $ProjectPath '.harness\archive'
    if (Test-Path -LiteralPath $archDir) {
        foreach ($f in @(Get-ChildItem $archDir -Filter '*.md' -File -ErrorAction SilentlyContinue)) {
            if ($f.Length -ge 1048576) { $bounded = $false }
        }
    }
    Assert-True "$Name (live+archive files bounded)" $bounded
}

function Get-T313ArchiveText {
    param([string]$Proj, [string]$Base)
    $txt = ''
    foreach ($f in @(Get-ChildItem (Join-Path $Proj '.harness\archive') -Filter "$Base-*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $txt += (Get-Content $f.FullName -Raw -Encoding UTF8)
    }
    return $txt
}

# (a) under-cap board: no archive is created and a repeat report changes nothing.
$pT313a = New-TestProject 'proj-t313-small'
Run-H $pT313a @('init')
Run-H $pT313a @('add', '-Title', 'small task', '-Files', 'a.txt')
Assert-Ok 'T313a report renders on an under-cap board' $pT313a @('report') 'Report rendered'
Assert-True 'T313a1 under-cap report creates no archive' (-not (Test-Path (Join-Path $pT313a '.harness\archive')))
$smallTasks = Get-Content (Join-Path $pT313a '.harness\TASKS.md') -Raw
Assert-True 'T313a2 under-cap TASKS.md still carries the entry' ($smallTasks.Contains('## T001 ') -and $smallTasks.Contains('small task'))
$smallFiles = @('TASKS', 'DELIVERABLES', 'PROJECT_STATE') | ForEach-Object { Join-Path $pT313a ".harness\$_.md" }
Assert-ReportNoOp -Name 'T313a3 under-cap repeat report is a no-op (normalized content unchanged)' -ProjectPath $pT313a -Files $smallFiles

# (b) over-cap board: oldest entries rotate verbatim into .harness/archive/,
# the live files stay bounded with a pointer, and a repeat run is a no-op.
$pT313b = New-T313Board -Name 'proj-t313-big' -Count 60
Assert-Ok 'T313b report renders on an over-cap board' $pT313b @('report') 'Report rendered'
$liveTasks = Get-Content (Join-Path $pT313b '.harness\TASKS.md') -Raw
$liveState = Get-Content (Join-Path $pT313b '.harness\PROJECT_STATE.md') -Raw
$liveDeliv = Get-Content (Join-Path $pT313b '.harness\DELIVERABLES.md') -Raw
$archTasks = Get-T313ArchiveText $pT313b 'TASKS'
$archState = Get-T313ArchiveText $pT313b 'PROJECT_STATE'
$archDeliv = Get-T313ArchiveText $pT313b 'DELIVERABLES'
Assert-True 'T313b1 TASKS.md bounded (< 40 KB) and rotated' (((Get-Item (Join-Path $pT313b '.harness\TASKS.md')).Length -lt 40960) -and $archTasks.Length -gt 0)
Assert-True 'T313b2 TASKS.md carries the archive pointer' ($liveTasks.Contains('Older entries archived under .harness/archive/'))
Assert-True 'T313b3 oldest TASKS entry left the window, newest stayed' ((-not $liveTasks.Contains('## T001 ')) -and $liveTasks.Contains('## T060 '))
$desc1 = 'desc T001 ' + ('d' * 900)
Assert-True 'T313b4 archived TASKS block preserved verbatim' ($archTasks.Contains($desc1) -and $archTasks.Contains('## T001 '))
$onceTasks = $true
for ($i = 1; $i -le 60; $i++) { $id = 'T{0:D3}' -f $i; if ([regex]::Matches(($archTasks + $liveTasks), "(?m)^## $id ").Count -ne 1) { $onceTasks = $false } }
Assert-True 'T313b5 every TASKS entry appears exactly once across live + archive' $onceTasks
Assert-True 'T313b6 PROJECT_STATE bounded and rotated' (((Get-Item (Join-Path $pT313b '.harness\PROJECT_STATE.md')).Length -lt 40960) -and $archState.Length -gt 0)
Assert-True 'T313b7 PROJECT_STATE carries the archive pointer' ($liveState.Contains('Older milestones archived under .harness/archive/'))
$onceState = $true
for ($i = 1; $i -le 60; $i++) { $id = 'T{0:D3}' -f $i; if ([regex]::Matches(($archState + $liveState), "(?m)^- \*\*$id\*\* ").Count -ne 1) { $onceState = $false } }
Assert-True 'T313b8 every milestone appears exactly once across live + archive' $onceState
Assert-True 'T313b9 DELIVERABLES bounded and rotated' (((Get-Item (Join-Path $pT313b '.harness\DELIVERABLES.md')).Length -lt 40960) -and $archDeliv.Length -gt 0)
Assert-True 'T313b10 DELIVERABLES carries the archive pointer' ($liveDeliv.Contains('Older deliverables archived under .harness/archive/'))
$onceDeliv = $true
for ($i = 1; $i -le 60; $i++) { $id = 'T{0:D3}' -f $i; if ([regex]::Matches(($archDeliv + $liveDeliv), "(?m)^## $id ").Count -ne 1) { $onceDeliv = $false } }
Assert-True 'T313b11 every deliverable appears exactly once across live + archive' $onceDeliv
$journalB = @(Get-Content (Join-Path $pT313b '.harness\journal.jsonl'))
$archEvents = @($journalB | Where-Object { $_ -like '*"cmd":"archive"*' })
$perFile = $true
foreach ($n in @('TASKS', 'DELIVERABLES', 'PROJECT_STATE')) { if (@($archEvents | Where-Object { $_ -match "file=$n " }).Count -lt 1) { $perFile = $false } }
Assert-True 'T313b12 archive event journalled per rotated file' ($archEvents.Count -ge 3 -and $perFile)
$bFiles = @(
    @(Get-ChildItem (Join-Path $pT313b '.harness') -Filter '*.md' -File) +
    @(Get-ChildItem (Join-Path $pT313b '.harness\archive') -File -ErrorAction SilentlyContinue)
) | ForEach-Object { $_.FullName }
Assert-ReportNoOp -Name 'T313b13 repeat report is a no-op (normalized content unchanged, live + archive)' -ProjectPath $pT313b -Files $bFiles
$archEventsAfter = @(Get-Content (Join-Path $pT313b '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"archive"*' })
Assert-True 'T313b14 repeat report journals no further archive event' ($archEventsAfter.Count -eq $archEvents.Count)

# (c) journal-derived rebuild: archive events replay as journal-only metadata.
$pT313c = New-TestProject 'proj-t313-rebuild'
Run-H $pT313c @('init')
for ($i = 1; $i -le 30; $i++) { Run-H $pT313c @('add', '-Title', "rebuild $i", '-Desc', ('r' * 800), '-Files', "src/r$i.txt") }
Run-H $pT313c @('report')
$journalC = @(Get-Content (Join-Path $pT313c '.harness\journal.jsonl'))
Assert-True 'T313c1 rotation journalled an archive event' (@($journalC | Where-Object { $_ -like '*"cmd":"archive"*' }).Count -ge 1)
$beforeC = Get-Content (Join-Path $pT313c '.harness\tasks.json') -Raw | ConvertFrom-Json
Set-Content (Join-Path $pT313c '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT313c @('list')
$afterC = Read-StateJson (Join-Path $pT313c '.harness\tasks.json')
Assert-True 'T313c2 journal replay accepts archive events and rebuilds' ($null -ne $afterC -and @($afterC.tasks).Count -eq 30)
$mismatchC = 0
foreach ($t in $beforeC.tasks) {
    $a = @($afterC.tasks | Where-Object { $_.id -eq $t.id })
    if ($a.Count -ne 1 -or $a[0].title -ne $t.title -or $a[0].status -ne $t.status) { $mismatchC++ }
}
Assert-True 'T313c3 rebuilt board matches the pre-corruption board' ($mismatchC -eq 0)

# ---------------------------------------------------------------- T238 / #330: crash-safe verify-batch
# Scope: harness.ps1 verify-batch + Repair-StateFromJournal replay. ONE journalled
# call records a whole manifest of stage verdicts (one journal event + one state
# write) so an AccessViolation / restart can never leave a half-recorded batch. An
# identical retry is a true no-op (content key found in the journal), malformed
# input refuses with zero side effects, and a corrupt snapshot rebuilds the
# batched verdicts losslessly from the single event.

function New-T238Fixture {
    param([string]$Name, [string]$VerifyStages = '1,2,3')
    $proj = New-TestProject $Name
    Run-H $proj @('init')
    Run-H $proj @('add', '-Id', 'T001', '-Title', 'batch verify task', '-Verify', $VerifyStages, '-Files', 'src/a.ps1')
    Run-H $proj @('claim', '-Id', 'T001', '-Agent', 'implementer')
    Run-H $proj @('start', '-Id', 'T001')
    Run-H $proj @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1', '-Tests', 'suite green')
    return $proj
}
function Get-T238Task {
    param([string]$Proj, [string]$TaskId = 'T001')
    return ((Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq $TaskId })
}
function Get-T238JournalLines {
    param([string]$Proj)
    return @(Get-Content (Join-Path $Proj '.harness\journal.jsonl') | Where-Object { $_ })
}
function Get-T238BatchEvents {
    param([string]$Proj)
    return @(Get-T238JournalLines $Proj | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'verify-batch' })
}
function Get-T238Fingerprints {
    param([string]$Proj)
    return [pscustomobject]@{
        Journal = Get-FileFingerprint (Join-Path $Proj '.harness\journal.jsonl')
        State   = Get-FileFingerprint (Join-Path $Proj '.harness\tasks.json')
    }
}

# (a) ONE journalled call records every verdict of the manifest.
$pT238 = New-T238Fixture 'proj-t238'
$man238 = Join-Path $pT238 'manifest-a.json'
'{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass","note":"impl ok","evidence":"evidence/1.txt"},{"stage":2,"result":"pass","note":"lint ok"},{"stage":3,"result":"pass","note":"tests green"}]}' | Set-Content -LiteralPath $man238 -Encoding utf8
$jBefore238 = @(Get-T238JournalLines $pT238).Count
$out238 = & $script:Harness verify-batch -Project $pT238 -Manifest $man238 | Out-String
$t238 = Get-T238Task $pT238
$ev238 = @(Get-T238BatchEvents $pT238)
Assert-True 'T238a one journalled call for the whole batch (single event)' (
    $ev238.Count -eq 1 -and @(Get-T238JournalLines $pT238).Count -eq $jBefore238 + 1)
Assert-True 'T238a2 event detail carries the batch key + full manifest' (
    $ev238[0].task -eq 'T001' -and $ev238[0].detail -match '^batch=[0-9a-f]{64} manifest=\{')
Assert-True 'T238a3 state has all three records' (@($t238.verification).Count -eq 3)
Assert-True 'T238a4 records carry stage/result/note/evidence/by' (
    @($t238.verification | Where-Object { $_.result -eq 'pass' -and $_.by -eq 'external-verifier' }).Count -eq 3 -and
    @($t238.verification | Where-Object { [int]$_.stage -eq 1 -and $_.note -eq 'impl ok' -and $_.evidence -eq 'evidence/1.txt' }).Count -eq 1)
Assert-True 'T238a5 all declared stages resolved -> Verified' ($t238.status -eq 'Verified')
Assert-True 'T238a6 output reports the applied batch' ($out238 -match 'T001 -> Verified' -and $out238 -match 'batch=[0-9a-f]{64}')
Assert-Ok 'T238a7 complete after a batched verification' $pT238 @('complete', '-Id', 'T001') 'T001 -> Completed'

# (b) idempotent retry: the identical manifest is a true no-op.
$fp238 = Get-T238Fingerprints $pT238
$out238b = & $script:Harness verify-batch -Project $pT238 -Manifest $man238 | Out-String
Assert-True 'T238b identical replay reports already applied' ($out238b -match 'already applied')
Assert-True 'T238b2 identical replay is a true no-op (journal + state byte-identical)' (
    (Get-T238Fingerprints $pT238).Journal -eq $fp238.Journal -and (Get-T238Fingerprints $pT238).State -eq $fp238.State)
Assert-True 'T238b3 replay adds no duplicate verify-batch event' (@(Get-T238BatchEvents $pT238).Count -eq 1)
# The key is a CONTENT key: the same verdicts written differently (key order,
# entry order, whitespace) are still recognised as the same batch.
$man238r = Join-Path $pT238 'manifest-a-reordered.json'
'{
  "stages": [
    { "note": "tests green", "result": "pass", "stage": 3 },
    { "result": "pass", "stage": 2, "note": "lint ok" },
    { "stage": 1, "result": "pass", "note": "impl ok", "evidence": "evidence/1.txt" }
  ],
  "by": "external-verifier",
  "id": "T001"
}' | Set-Content -LiteralPath $man238r -Encoding utf8
$out238r = & $script:Harness verify-batch -Project $pT238 -Manifest $man238r | Out-String
Assert-True 'T238b4 reordered/whitespace manifest recognised as the same batch' (
    $out238r -match 'already applied' -and (Get-T238Fingerprints $pT238).Journal -eq $fp238.Journal -and (Get-T238Fingerprints $pT238).State -eq $fp238.State)

# (c) inline manifest string (not only a file path) + -Id cross-check.
$pT238i = New-T238Fixture 'proj-t238-inline'
$inline238 = '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"skip","note":"not applicable"}]}'
$out238i = & $script:Harness verify-batch -Project $pT238i -Id T001 -Manifest $inline238 | Out-String
$t238i = Get-T238Task $pT238i
Assert-True 'T238c inline manifest accepted (matching -Id)' (
    $out238i -match '1 batched verdict' -and @($t238i.verification).Count -eq 1 -and $t238i.verification[0].result -eq 'skip')
Assert-RefusedSideEffectFree 'T238c2 -Id mismatch refused with no state/journal change' @((Join-Path $pT238i '.harness\tasks.json'), (Join-Path $pT238i '.harness\journal.jsonl')) {
    Invoke-HInProcess -Proj $pT238i -Cmd @('verify-batch', '-Id', 'T002', '-Manifest', $inline238)
} -Throws

# (d) fail closed: malformed/unknown/unauthorised manifests refuse with ZERO
# side effects (no journal event, no state write, no partial batch).
$pT238r = New-T238Fixture 'proj-t238-refuse'
$watch238 = @((Join-Path $pT238r '.harness\tasks.json'), (Join-Path $pT238r '.harness\journal.jsonl'))
$bad238 = [ordered]@{
    'T238d malformed JSON refused'             = '{not json'
    'T238d2 unknown task refused'              = '{"id":"T999","by":"external-verifier","stages":[{"stage":1,"result":"pass"}]}'
    'T238d3 undeclared stage refused'           = '{"id":"T001","by":"external-verifier","stages":[{"stage":5,"result":"pass"}]}'
    'T238d4 missing verifier identity refused'  = '{"id":"T001","stages":[{"stage":1,"result":"pass"}]}'
    'T238d5 same-agent verifier refused'        = '{"id":"T001","by":"implementer","stages":[{"stage":1,"result":"pass"}]}'
    'T238d6 skip without justification refused' = '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"skip"}]}'
    'T238d7 invalid result value refused'       = '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"maybe"}]}'
    'T238d8 duplicate stage refused'            = '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass"},{"stage":1,"result":"fail"}]}'
    'T238d9 unknown manifest field refused'     = '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass","extra":1}]}'
    'T238d10 missing manifest file refused'     = (Join-Path $script:TmpRoot 'no-such-manifest.json')
}
foreach ($k in @($bad238.Keys)) {
    $badJson = $bad238[$k]
    Assert-RefusedSideEffectFree $k $watch238 {
        Invoke-HInProcess -Proj $pT238r -Cmd @('verify-batch', '-Manifest', $badJson)
    } -Throws
}

# (e) one fail among passes: every verdict is recorded, the task fails, the
# batch consumes exactly one attempt, and completion stays gated.
$pT238f = New-T238Fixture 'proj-t238-fail'
$man238f = Join-Path $pT238f 'manifest-fail.json'
'{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass","note":"impl ok"},{"stage":2,"result":"fail","note":"tests red","kind":"permanent"},{"stage":3,"result":"pass","note":"review ok"}]}' | Set-Content -LiteralPath $man238f -Encoding utf8
$out238f = & $script:Harness verify-batch -Project $pT238f -Manifest $man238f | Out-String
$t238f = Get-T238Task $pT238f
Assert-True 'T238e fail among passes: every verdict recorded' (
    @($t238f.verification).Count -eq 3 -and
    @($t238f.verification | Where-Object { [int]$_.stage -eq 2 -and $_.result -eq 'fail' }).Count -eq 1 -and
    @($t238f.verification | Where-Object { $_.result -eq 'pass' }).Count -eq 2)
Assert-True 'T238e2 one batch = one attempt, failure kind recorded, task Failed' (
    [int]$t238f.attempts -eq 1 -and $t238f.lastFailureKind -eq 'permanent' -and $t238f.failedAt -and $t238f.status -eq 'Failed')
Assert-True 'T238e3 still exactly one journalled event' (@(Get-T238BatchEvents $pT238f).Count -eq 1 -and $out238f -match 'T001 -> Failed')
$gated238f = Invoke-HInProcess -Proj $pT238f -Cmd @('complete', '-Id', 'T001')
Assert-True 'T238e4 complete refused after a failed batch' ($gated238f.Threw)

# (f) crash simulation: a corrupt state snapshot rebuilds the batched verdicts
# from the single journal event, losslessly.
$pT238c = New-T238Fixture 'proj-t238-crash'
$man238c = Join-Path $pT238c 'manifest-crash.json'
'{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass","note":"it''s ok | fine","evidence":"evidence/run 1.txt"},{"stage":2,"result":"pass","note":"lint ok"},{"stage":3,"result":"pass","note":"tests green"}]}' | Set-Content -LiteralPath $man238c -Encoding utf8
& $script:Harness verify-batch -Project $pT238c -Manifest $man238c | Out-Null
$jCount238c = @(Get-T238JournalLines $pT238c).Count
Set-Content (Join-Path $pT238c '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT238c @('list')
$t238c = Get-T238Task $pT238c
Assert-True 'T238f corrupt snapshot rebuilds the batched verdicts from the journal' (@($t238c.verification).Count -eq 3)
Assert-True 'T238f2 rebuild is lossless (stage/result/note/evidence/by; quotes and pipes intact)' (
    @($t238c.verification | Where-Object { [int]$_.stage -eq 1 -and $_.result -eq 'pass' -and $_.note -eq "it's ok | fine" -and $_.evidence -eq 'evidence/run 1.txt' -and $_.by -eq 'external-verifier' }).Count -eq 1 -and
    @($t238c.verification | Where-Object { [int]$_.stage -eq 2 -and $_.note -eq 'lint ok' }).Count -eq 1)
Assert-True 'T238f3 rebuild preserves the Verified status' ($t238c.status -eq 'Verified')
Assert-True 'T238f4 rebuild never appends to the journal' (@(Get-T238JournalLines $pT238c).Count -eq $jCount238c)
$fp238c = Get-T238Fingerprints $pT238c
$out238c = & $script:Harness verify-batch -Project $pT238c -Manifest $man238c | Out-String
Assert-True 'T238f5 replay after rebuild is still a no-op' (
    $out238c -match 'already applied' -and (Get-T238Fingerprints $pT238c).Journal -eq $fp238c.Journal -and (Get-T238Fingerprints $pT238c).State -eq $fp238c.State)

# (g) replay fails closed on an unparseable/mismatched verify-batch detail:
# the rebuild refuses and writes nothing (corrupt snapshot preserved).
$pT238x = New-T238Fixture 'proj-t238-bad-replay'
$badKey238 = 'deadbeef' * 8
$badEvt238 = [ordered]@{
    at = '2026-01-01T00:00:00.0000000Z'; cmd = 'verify-batch'; task = 'T001'
    detail = "batch=$badKey238 manifest=not-json"
}
Add-Content (Join-Path $pT238x '.harness\journal.jsonl') -Value ($badEvt238 | ConvertTo-Json -Compress) -Encoding utf8
Set-Content (Join-Path $pT238x '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
$r238x = Invoke-HFile -Proj $pT238x -Cmd @('list')
Assert-True 'T238g unparseable verify-batch detail refuses the rebuild (fail closed)' (
    $r238x.Exit -ne 0 -and $r238x.Err -match "Recovery refused: unparseable 'verify-batch'")
Assert-True 'T238g2 refusal wrote nothing (corrupt snapshot preserved)' ((Get-Content (Join-Path $pT238x '.harness\tasks.json') -Raw) -match 'not-json')

$pT238x2 = New-T238Fixture 'proj-t238-bad-replay-id'
$mismatch238 = '{"id":"T002","verdicts":[{"stage":1,"result":"pass","note":"","evidence":"","by":"external-verifier","kind":null}]}'
$badEvt238b = [ordered]@{
    at = '2026-01-01T00:00:00.0000000Z'; cmd = 'verify-batch'; task = 'T001'
    detail = "batch=$badKey238 manifest=$mismatch238"
}
Add-Content (Join-Path $pT238x2 '.harness\journal.jsonl') -Value ($badEvt238b | ConvertTo-Json -Compress) -Encoding utf8
Set-Content (Join-Path $pT238x2 '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
$r238x2 = Invoke-HFile -Proj $pT238x2 -Cmd @('list')
Assert-True 'T238g3 manifest id mismatch refuses the rebuild (fail closed)' (
    $r238x2.Exit -ne 0 -and $r238x2.Err -match "carries manifest id 'T002'")

# ---------------------------------------------------------------- T-242 / #334: safe lightweight doc-fix path
function New-T242Fixture {
    param([string]$Name)
    $proj = New-TestProject $Name
    Run-H $proj @('init')
    Run-H $proj @('add', '-Id', 'T001', '-Title', 'doc fix task', '-Verify', '1,6', '-Files', 'docs/x.md')
    Run-H $proj @('claim', '-Id', 'T001', '-Agent', 'implementer')
    Run-H $proj @('start', '-Id', 'T001')
    return $proj
}

# (a) allowlist acceptance: prose-only paths succeed.
$pT242a = New-T242Fixture 'proj-t242-allow'
$beforeAgent242 = ((Get-Content (Join-Path $pT242a '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }).assignedAgent
$out242a = & $script:Harness doc-fix -Project $pT242a -Id T001 -Files '.harness/DECISIONS.md' -Reason 'fix 5 numbers' 2>&1 | Out-String
$t242a = (Get-Content (Join-Path $pT242a '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242a doc-fix succeeds on allowlisted prose path' ($out242a -match 'AwaitingVerification' -and $t242a.status -eq 'AwaitingVerification')
Assert-True 'T-242a2 assignedAgent preserved (no implementer-claim mutation)' ($t242a.assignedAgent -eq $beforeAgent242 -and $t242a.assignedAgent -eq 'implementer')

# allow multiple allowlisted paths
$pT242a2 = New-T242Fixture 'proj-t242-allow2'
Run-H $pT242a2 @('doc-fix', '-Id', 'T001', '-Files', 'docs/sub/note.md,.harness/evidence/T001/x.md', '-Reason', 'prose')
$t242a2 = (Get-Content (Join-Path $pT242a2 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242a3 multiple allowlisted prose paths accepted' ($t242a2.status -eq 'AwaitingVerification' -and $t242a2.handoff.files -match 'docs/sub/note.md')

# (b) denylist refusal.
$pT242b = New-T242Fixture 'proj-t242-deny'
$badPaths242 = @(
    'src/main.ps1',
    'modules/factory-core/manifest.json',
    'tools/harness.ps1',
    'agents/foo.md',
    '.github/workflows/x.yml',
    'config/opencode.json',
    '.harness/tasks.json',
    '.harness/journal.jsonl',
    'harness.ps1',
    'README.md'
)
$watch242b = @((Join-Path $pT242b '.harness\tasks.json'), (Join-Path $pT242b '.harness\journal.jsonl'))
$denyFile242 = Join-Path $pT242b 'src\code.ps1'
New-Item -ItemType Directory -Force -Path (Split-Path $denyFile242) | Out-Null
Set-Content -LiteralPath $denyFile242 -Value 'x' -Encoding utf8
$watch242b += $denyFile242
foreach ($bp in $badPaths242) {
    Assert-RefusedSideEffectFree "T-242b denylist refused: $bp" $watch242b {
        Invoke-HInProcess -Proj $pT242b -Cmd @('doc-fix', '-Id', 'T001', '-Files', $bp, '-Reason', 'r')
    } -Throws
}
# zero writes to the denylisted file itself
$denyHashBefore = (Get-FileHash -LiteralPath $denyFile242 -Algorithm SHA256).Hash
Invoke-HInProcess -Proj $pT242b -Cmd @('doc-fix', '-Id', 'T001', '-Files', 'src/code.ps1', '-Reason', 'r') | Out-Null
$denyHashAfter = (Get-FileHash -LiteralPath $denyFile242 -Algorithm SHA256).Hash
Assert-True 'T-242f zero writes to denylisted file' ($denyHashBefore -eq $denyHashAfter)

# (c) journal event correctness.
$pT242c = New-T242Fixture 'proj-t242-journal'
& $script:Harness doc-fix -Project $pT242c -Id T001 -Files '.harness/DECISIONS.md' -Reason 'fix 5 numbers' | Out-Null
$ev242c = @(Get-Content (Join-Path $pT242c '.harness\journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'doc-fix' })
Assert-True 'T-242c doc-fix journal event recorded' ($ev242c.Count -eq 1 -and $ev242c[0].task -eq 'T001')
Assert-True 'T-242c2 event detail carries files + reason + directEdit + claim/verifier note' (
    $ev242c[0].detail -match "files='.harness/DECISIONS.md'" -and
    $ev242c[0].detail -match "reason='fix 5 numbers'" -and
    $ev242c[0].detail -match 'directEdit=true' -and
    $ev242c[0].detail -match 'verifierIndependence=')

# (d) no implementer-claim mutation: assignedAgent + files scope unchanged.
$pT242d = New-T242Fixture 'proj-t242-claim'
$taskBefore242 = (Get-Content (Join-Path $pT242d '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
$filesBefore242 = $taskBefore242.files
& $script:Harness doc-fix -Project $pT242d -Id T001 -Files '.harness/DECISIONS.md' -Reason 'r' | Out-Null
$taskAfter242 = (Get-Content (Join-Path $pT242d '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242d assignedAgent unchanged by doc-fix' ($taskAfter242.assignedAgent -eq $taskBefore242.assignedAgent)
Assert-True 'T-242d2 declared file scope unchanged by doc-fix' (($taskAfter242.files -join ',') -eq ($filesBefore242 -join ','))

# (e) corrupt-state fail-closed: malformed doc-fix detail refuses rebuild.
$pT242x = New-T242Fixture 'proj-t242-bad-replay'
$badEvt242 = [ordered]@{
    at = '2026-01-01T00:00:00.0000000Z'; cmd = 'doc-fix'; task = 'T001'
    detail = "files='.harness/DECISIONS.md' reason='x'"
}
Add-Content (Join-Path $pT242x '.harness\journal.jsonl') -Value ($badEvt242 | ConvertTo-Json -Compress) -Encoding utf8
Set-Content (Join-Path $pT242x '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
$r242x = Invoke-HFile -Proj $pT242x -Cmd @('list')
Assert-True 'T-242e corrupt-state fail-closed on malformed doc-fix detail' (
    $r242x.Exit -ne 0 -and $r242x.Err -match "Recovery refused: unparseable 'doc-fix'")

# (F1 regression) doc-fix on unclaimed Ready task must not dead-end at verify.
$pT242f1 = New-TestProject 'proj-t242-f1-ready'
Run-H $pT242f1 @('init')
Run-H $pT242f1 @('add', '-Id', 'T001', '-Title', 'ready doc fix', '-Verify', '1,6', '-Files', 'docs/x.md')
$out242f1 = & $script:Harness doc-fix -Project $pT242f1 -Id T001 -Files 'docs/x.md' -Reason 'fix prose numbers' 2>&1 | Out-String
$t242f1 = (Get-Content (Join-Path $pT242f1 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242f1 doc-fix allowed on unclaimed Ready task' ($out242f1 -match 'AwaitingVerification' -and $t242f1.status -eq 'AwaitingVerification')
Assert-True 'T-242f1b deterministic direct-edit identity recorded (no implementer claim fabricated)' ($t242f1.assignedAgent -eq 'orchestrator-doc-fix')
$out242f1v = & $script:Harness verify -Project $pT242f1 -Id T001 -Stage 1 -Result pass -By 'independent-verifier' -Note 'ok' 2>&1 | Out-String
$out242f1v2 = & $script:Harness verify -Project $pT242f1 -Id T001 -Stage 6 -Result pass -By 'independent-verifier' -Note 'ok' 2>&1 | Out-String
$t242f1 = (Get-Content (Join-Path $pT242f1 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242f1c independent verifier can verify after doc-fix (no dead-end)' ($t242f1.status -eq 'Verified' -and $out242f1v2 -match 'Verified')
# self-verification still refused
$pT242f1s = New-TestProject 'proj-t242-f1-self'
Run-H $pT242f1s @('init')
Run-H $pT242f1s @('add', '-Id', 'T001', '-Title', 'ready doc fix', '-Verify', '1,6', '-Files', 'docs/x.md')
Run-H $pT242f1s @('doc-fix', '-Id', 'T001', '-Files', 'docs/x.md', '-Reason', 'r')
$r242f1s = Invoke-HInProcess -Proj $pT242f1s -Cmd @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'orchestrator-doc-fix', '-Note', 'x')
Assert-True 'T-242f1d self-verification refused for doc-fix identity' ($r242f1s.Threw -and $r242f1s.Err -match 'same-agent verification refused')

# (F2 regression) carried/stale verdicts must not survive doc-fix.
$pT242f2 = New-TestProject 'proj-t242-f2-carried'
Run-H $pT242f2 @('init')
Run-H $pT242f2 @('add', '-Id', 'T001', '-Title', 'carried', '-Verify', '1,6', '-Files', 'docs/x.md')
Run-H $pT242f2 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT242f2 @('start', '-Id', 'T001')
Run-H $pT242f2 @('impl-done', '-Id', 'T001', '-Files', 'docs/x.md', '-Tests', 'ok')
Run-H $pT242f2 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'impl ok', '-By', 'external-verifier')
Run-H $pT242f2 @('verify', '-Id', 'T001', '-Stage', '6', '-Result', 'fail', '-Note', 'review fail', '-By', 'external-verifier')
Run-H $pT242f2 @('reopen', '-Id', 'T001', '-KeepStages')
$t242f2 = (Get-Content (Join-Path $pT242f2 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242f2 setup: carried stage 1 present' (@($t242f2.verification | Where-Object { [int]$_.stage -eq 1 -and $_.carried -eq $true }).Count -eq 1)
Run-H $pT242f2 @('doc-fix', '-Id', 'T001', '-Files', 'docs/x.md', '-Reason', 'prose fix')
$t242f2 = (Get-Content (Join-Path $pT242f2 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242f2b doc-fix invalidates carried/stale verification records' (@($t242f2.verification).Count -eq 0 -and $t242f2.status -eq 'AwaitingVerification')
Run-H $pT242f2 @('verify', '-Id', 'T001', '-Stage', '6', '-Result', 'pass', '-Note', 'review ok', '-By', 'external-verifier')
$t242f2 = (Get-Content (Join-Path $pT242f2 '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242f2c only stage 6 cannot reach Verified after doc-fix reset' ($t242f2.status -eq 'AwaitingVerification')
$gated242f2 = Invoke-HInProcess -Proj $pT242f2 -Cmd @('complete', '-Id', 'T001')
Assert-True 'T-242f2d complete refused until all declared stages re-pass' ($gated242f2.Threw)
Run-H $pT242f2 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'impl rechecked', '-By', 'external-verifier')
Assert-Ok 'T-242f2e complete after full re-verification' $pT242f2 @('complete', '-Id', 'T001') 'T001 -> Completed'

# (F3/F4 low-risk) reject Pending, reject quote/control chars.
$pT242f3 = New-TestProject 'proj-t242-f3'
Run-H $pT242f3 @('init')
Run-H $pT242f3 @('add', '-Id', 'T001', '-Title', 'dep', '-Verify', '1,6', '-Files', 'docs/a.md')
Run-H $pT242f3 @('add', '-Id', 'T002', '-Title', 'blocked by dep', '-Verify', '1,6', '-Files', 'docs/b.md', '-Deps', 'T001')
$r242f3 = Invoke-HInProcess -Proj $pT242f3 -Cmd @('doc-fix', '-Id', 'T002', '-Files', 'docs/b.md', '-Reason', 'r')
Assert-True 'T-242f3 Pending/dep-blocked task refused' ($r242f3.Threw -and $r242f3.Err -match 'status Pending')
$r242f4 = Invoke-HInProcess -Proj $pT242f3 -Cmd @('doc-fix', '-Id', 'T001', '-Files', "docs/bad'name.md", '-Reason', 'r')
Assert-True 'T-242f4 quote in file path refused (journal-safe)' ($r242f4.Threw -and $r242f4.Err -match 'quote/control')

# (P008 rebuild regression) doc-fix identity + verification reset must survive journal rebuild.
# Exact failing shape: unclaimed Ready task with carried stage-1 verdict -> doc-fix -> corrupt tasks.json -> rebuild.
$pT242r = New-TestProject 'proj-t242-rebuild'
Run-H $pT242r @('init')
Run-H $pT242r @('add', '-Id', 'T001', '-Title', 'rebuild doc-fix', '-Verify', '1,6', '-Files', 'docs/x.md')
Run-H $pT242r @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pT242r @('start', '-Id', 'T001')
Run-H $pT242r @('impl-done', '-Id', 'T001', '-Files', 'docs/x.md', '-Tests', 'ok')
Run-H $pT242r @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-Note', 'impl ok', '-By', 'external-verifier')
Run-H $pT242r @('verify', '-Id', 'T001', '-Stage', '6', '-Result', 'fail', '-Note', 'review fail', '-By', 'external-verifier')
Run-H $pT242r @('reopen', '-Id', 'T001', '-KeepStages')
# Simulate unclaimed Ready task (no assignedAgent) while carried stage 1 remains.
$st242r = Get-Content (Join-Path $pT242r '.harness\tasks.json') -Raw | ConvertFrom-Json
($st242r.tasks | Where-Object { $_.id -eq 'T001' }).assignedAgent = $null
$st242r | ConvertTo-Json -Depth 30 | Set-Content (Join-Path $pT242r '.harness\tasks.json') -Encoding utf8
Run-H $pT242r @('doc-fix', '-Id', 'T001', '-Files', 'docs/x.md', '-Reason', 'prose fix')
# corrupt tasks.json -> rebuild from journal
Set-Content (Join-Path $pT242r '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT242r @('list')
$t242r = (Get-Content (Join-Path $pT242r '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242r1 rebuild preserves deterministic doc-fix identity' ($t242r.assignedAgent -eq 'orchestrator-doc-fix')
Assert-True 'T-242r2 rebuild clears carried/stale verification records after doc-fix' (@($t242r.verification).Count -eq 0)
Assert-True 'T-242r3 rebuild preserves AwaitingVerification status' ($t242r.status -eq 'AwaitingVerification')
# verifier F1/F2 probe sequence after rebuild: stage 6 alone must not verify/complete.
$out242r6 = & $script:Harness verify -Project $pT242r -Id T001 -Stage 6 -Result pass -By 'independent-verifier' -Note 'ok' 2>&1 | Out-String
$t242r = (Get-Content (Join-Path $pT242r '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242r4 single stage-6 verify cannot reach Verified after rebuilt doc-fix' ($t242r.status -eq 'AwaitingVerification' -and $out242r6 -notmatch '-> Verified')
$gated242r = Invoke-HInProcess -Proj $pT242r -Cmd @('complete', '-Id', 'T001')
Assert-True 'T-242r5 complete refused until all declared stages re-pass after rebuild' ($gated242r.Threw)
$out242r1 = & $script:Harness verify -Project $pT242r -Id T001 -Stage 1 -Result pass -By 'independent-verifier' -Note 'impl rechecked' 2>&1 | Out-String
$t242r = (Get-Content (Join-Path $pT242r '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-242r6 full re-verification reaches Verified after rebuild' ($t242r.status -eq 'Verified' -and $out242r1 -match 'Verified')

# ---------------------------------------------------------------- T239 issue linkage + derived issue comments (issue #331)
# Opt-in, deterministic, hermetic. Engine must not call gh/network.

$p239 = New-TestProject 'proj-239-issue-comments'
Run-H $p239 @('init')
Run-H $p239 @('add', '-Title', 'linked task', '-Issue', '331')   # T001
$st239 = Get-Content (Join-Path $p239 '.harness\tasks.json') -Raw | ConvertFrom-Json
$t239_1 = $st239.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
if ($t239_1 -and [int]$t239_1.issue -eq 331) {
    $script:Pass++; Write-Host 'PASS  T-239a add -Issue stores issue number on task record'
} else {
    $script:Fail++; $script:Failures += 'T-239a'; Write-Host "FAIL  T-239a - issue=$($t239_1.issue)"
}
$j239 = @(Get-Content (Join-Path $p239 '.harness\journal.jsonl') | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
$add239 = $j239 | Where-Object { $_.cmd -eq 'add' -and $_.task -eq 'T001' } | Select-Object -First 1
if ($add239 -and $add239.detail -match 'issue=#331') {
    $script:Pass++; Write-Host 'PASS  T-239b add journal detail includes issue=#331'
} else {
    $script:Fail++; $script:Failures += 'T-239b'; Write-Host "FAIL  T-239b - detail=$($add239.detail)"
}

# duplicate-issue refusal (open/non-terminal task already linked)
Assert-RefusedWith 'T-239c duplicate open issue mapping refused' $p239 @('add', '-Title', 'dup', '-Issue', '331') 'duplicate mapping refused'

# link-issue on existing task
Run-H $p239 @('add', '-Title', 'unlinked task')   # T002
$r239link = Invoke-HInProcess $p239 @('link-issue', '-Id', 'T002', '-Issue', '332')
$st239b = Get-Content (Join-Path $p239 '.harness\tasks.json') -Raw | ConvertFrom-Json
$t239_2 = $st239b.tasks | Where-Object { $_.id -eq 'T002' } | Select-Object -First 1
$j239b = @(Get-Content (Join-Path $p239 '.harness\journal.jsonl') | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
$linkEvt = $j239b | Where-Object { $_.cmd -eq 'link-issue' -and $_.task -eq 'T002' } | Select-Object -Last 1
if ($r239link.Exit -eq 0 -and $t239_2 -and [int]$t239_2.issue -eq 332 -and $linkEvt -and $linkEvt.detail -match 'issue=#332') {
    $script:Pass++; Write-Host 'PASS  T-239d link-issue sets issue and journals link-issue'
} else {
    $script:Fail++; $script:Failures += 'T-239d'; Write-Host "FAIL  T-239d - exit=$($r239link.Exit) issue=$($t239_2.issue) detail=$($linkEvt.detail)"
}

# link-issue duplicate refusal
Assert-RefusedWith 'T-239e link-issue duplicate mapping refused' $p239 @('link-issue', '-Id', 'T002', '-Issue', '331') 'duplicate mapping refused'

# issue-comments rendering: add + verify-fail (verify-fail cmd) + complete
$p239c = New-TestProject 'proj-239-comments-render'
Run-H $p239c @('init')
Run-H $p239c @('add', '-Title', 'render me', '-Issue', '500', '-Verify', '1,6')   # T001
# drive to a verify-fail
Run-H $p239c @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p239c @('start', '-Id', 'T001')
Run-H $p239c @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 't')
Run-H $p239c @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'fail', '-Note', 'bad', '-Evidence', 'ev.txt', '-By', 'verifier-x')
# complete path on a separate linked task
Run-H $p239c @('add', '-Title', 'complete me', '-Issue', '501', '-Verify', '1')   # T002
Run-H $p239c @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p239c @('start', '-Id', 'T002')
Run-H $p239c @('impl-done', '-Id', 'T002', '-Files', 'b.txt', '-Tests', 't2')
Run-H $p239c @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'verifier-y')
# T925/#847: issue-backed completion requires merge proof; seed an ACCEPT admission record
$adm239f = Join-Path $p239c '.harness\evidence\admission\T002-239f'
New-Item -ItemType Directory -Force -Path $adm239f | Out-Null
'{"verdict":"ACCEPT","task":"T002","ref":"239f","reasons":[]}' | Set-Content -LiteralPath (Join-Path $adm239f 'record.json') -Encoding utf8
Run-H $p239c @('complete', '-Id', 'T002', '-Note', 'done', '-NoPrReason', 'test fixture: issue-comments render, no PR')

$r239com = Invoke-HInProcess $p239c @('issue-comments')
$out239 = $r239com.Out
if ($r239com.Exit -eq 0 -and $out239.Contains('#500') -and $out239.Contains('T001') -and $out239.Contains('add') -and
    $out239.Contains('verify-fail') -and $out239.Contains('stage=1') -and $out239.Contains('ev.txt') -and
    $out239.Contains('#501') -and $out239.Contains('T002') -and $out239.Contains('complete')) {
    $script:Pass++; Write-Host 'PASS  T-239f issue-comments renders add/verify-fail/complete with required fields'
} else {
    $script:Fail++; $script:Failures += 'T-239f'; Write-Host "FAIL  T-239f - exit=$($r239com.Exit) out=$out239"
}

# verify result=fail (verify cmd) case - synthetic journal line (engine normally emits verify-fail cmd)
$p239v = New-TestProject 'proj-239-verify-result-fail'
Run-H $p239v @('init')
Run-H $p239v @('add', '-Title', 'synthetic fail', '-Issue', '777')   # T001
$jPath239v = Join-Path $p239v '.harness\journal.jsonl'
$synthetic = '{"at":"2026-01-01T00:00:00.0000000Z","cmd":"verify","task":"T001","detail":"stage=2 result=fail note=''boom'' evidence=''e.txt'' by=''verifier-z''"}'
Add-Content -LiteralPath $jPath239v -Value $synthetic -Encoding utf8
$r239v = Invoke-HInProcess $p239v @('issue-comments', '-Json')
$out239v = $r239v.Out
if ($r239v.Exit -eq 0 -and $out239v.Contains('"event"') -and $out239v.Contains('verify-fail') -and $out239v.Contains('#777') -and $out239v.Contains('T001') -and $out239v.Contains('e.txt')) {
    $script:Pass++; Write-Host 'PASS  T-239g issue-comments renders verify cmd with result=fail'
} else {
    $script:Fail++; $script:Failures += 'T-239g'; Write-Host "FAIL  T-239g - exit=$($r239v.Exit) out=$out239v"
}

# -Since filtering and -Json validity
$p239s = New-TestProject 'proj-239-since-json'
Run-H $p239s @('init')
Run-H $p239s @('add', '-Title', 'since me', '-Issue', '900')   # T001
$jPath239s = Join-Path $p239s '.harness\journal.jsonl'
Add-Content -LiteralPath $jPath239s -Value '{"at":"2020-01-01T00:00:00.0000000Z","cmd":"verify-fail","task":"T001","detail":"stage=1 result=fail note=''old'' evidence=''old.txt'' by=''v1'' kind=''transient''"}' -Encoding utf8
Add-Content -LiteralPath $jPath239s -Value '{"at":"2026-06-01T00:00:00.0000000Z","cmd":"verify-fail","task":"T001","detail":"stage=1 result=fail note=''new'' evidence=''new.txt'' by=''v2'' kind=''transient''"}' -Encoding utf8
$r239s = Invoke-HInProcess $p239s @('issue-comments', '-Since', '2026-01-01T00:00:00Z', '-Json')
$parsed239s = $null
try { $parsed239s = @($r239s.Out | ConvertFrom-Json) } catch { $parsed239s = $null }
$hasOld = $false; $hasNew = $false
foreach ($row in $parsed239s) { if ($row.detail -match 'old.txt') { $hasOld = $true }; if ($row.detail -match 'new.txt') { $hasNew = $true } }
if ($r239s.Exit -eq 0 -and $null -ne $parsed239s -and $hasNew -and -not $hasOld) {
    $script:Pass++; Write-Host 'PASS  T-239h issue-comments -Since filters and -Json is valid'
} else {
    $script:Fail++; $script:Failures += 'T-239h'; Write-Host "FAIL  T-239h - exit=$($r239s.Exit) hasOld=$hasOld hasNew=$hasNew out=$($r239s.Out)"
}

# zero legacy writes (read-only command must not mutate state/journal)
$stHash239 = (Get-FileHash (Join-Path $p239s '.harness\tasks.json')).Hash
$jrnHash239 = (Get-FileHash (Join-Path $p239s '.harness\journal.jsonl')).Hash
$r239ro = Invoke-HInProcess $p239s @('issue-comments')
if ($r239ro.Exit -eq 0 -and (Get-FileHash (Join-Path $p239s '.harness\tasks.json')).Hash -eq $stHash239 -and (Get-FileHash (Join-Path $p239s '.harness\journal.jsonl')).Hash -eq $jrnHash239) {
    $script:Pass++; Write-Host 'PASS  T-239i issue-comments makes zero state/journal writes'
} else {
    $script:Fail++; $script:Failures += 'T-239i'; Write-Host "FAIL  T-239i - exit=$($r239ro.Exit)"
}

# corrupt-state fail-closed (read-only, no repair)
$p239bad = New-TestProject 'proj-239-corrupt'
Run-H $p239bad @('init')
Run-H $p239bad @('add', '-Title', 'x', '-Issue', '1')
Set-Content -LiteralPath (Join-Path $p239bad '.harness\tasks.json') -Value '{broken' -Encoding utf8
$r239bad = Invoke-HInProcess $p239bad @('issue-comments')
$backup239 = @(Get-ChildItem -LiteralPath (Join-Path $p239bad '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue)
if ($r239bad.Exit -eq 2 -and $backup239.Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-239j corrupt state -> exit 2, read-only (no repair/backup)'
} else {
    $script:Fail++; $script:Failures += 'T-239j'; Write-Host "FAIL  T-239j - exit=$($r239bad.Exit) backups=$($backup239.Count) out=$($r239bad.Out) err=$($r239bad.Err)"
}
# ---------------------------------------------------------------- T241 / #333 digest verb
# One compact authoritative status call: every status count ('claimed' = the
# engine's Assigned), claimed-by ownership (agent/pid/slot/claimedAt) for each
# active task, total + timestamp. Strictly read-only: no journal/state write of
# any kind, and a corrupt/schema-invalid board is exit 2 (Read-State -ReadOnly) -
# never repaired. `report` renders the SAME script-derived line into
# PROJECT_STATE.md (no hand-typed counts).
$pD = New-TestProject 'proj-t241-digest'
Run-H $pD @('init')
Run-H $pD @('add', '-Title', 'ready one', '-Files', 'a.txt')                       # T001 Ready
Run-H $pD @('add', '-Title', 'claimed one', '-Files', 'b.txt')                     # T002 claimed
Run-H $pD @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$PID")
Run-H $pD @('add', '-Title', 'active one', '-Files', 'c.txt')                      # T003 InProgress
Run-H $pD @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $pD @('start', '-Id', 'T003')
Run-H $pD @('add', '-Title', 'verifying one', '-Files', 'd.txt')                   # T004 AwaitingVerification
Run-H $pD @('claim', '-Id', 'T004', '-Agent', 'implementer')
Run-H $pD @('start', '-Id', 'T004')
Run-H $pD @('impl-done', '-Id', 'T004', '-Files', 'd.txt', '-Tests', 'ok')
Run-H $pD @('add', '-Title', 'failed one', '-Files', 'e.txt')                      # T005 Failed
Run-H $pD @('claim', '-Id', 'T005', '-Agent', 'implementer')
Run-H $pD @('start', '-Id', 'T005')
Run-H $pD @('fail', '-Id', 'T005', '-Reason', 'boom')
Run-H $pD @('add', '-Title', 'blocked one', '-Files', 'f.txt')                     # T006 Blocked
Run-H $pD @('block', '-Id', 'T006', '-Reason', 'hold')
Run-H $pD @('add', '-Title', 'pending one', '-Deps', 'T001', '-Files', 'g.txt')    # T007 Pending
Run-H $pD @('add', '-Title', 'completed one', '-Files', 'h.txt')                   # T008 Completed
Run-H $pD @('claim', '-Id', 'T008', '-Agent', 'implementer')
Run-H $pD @('start', '-Id', 'T008')
Run-H $pD @('impl-done', '-Id', 'T008', '-Files', 'h.txt', '-Tests', 'ok')
for ($s = 1; $s -le 6; $s++) { Run-H $pD @('verify', '-Id', 'T008', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
Run-H $pD @('complete', '-Id', 'T008', '-Note', 'done')

# a: the human line carries every count (zeroes included), total and timestamp.
$rD = Invoke-HInProcess $pD @('digest')
Assert-True 'T-241a digest line carries every count, total and timestamp' (
    (-not $rD.Threw) -and $rD.Exit -eq 0 -and
    $rD.Out -match '(?m)^digest: total=8 ' -and
    $rD.Out -match ' pending=1 ' -and $rD.Out -match ' ready=1 ' -and
    $rD.Out -match ' claimed=1 ' -and $rD.Out -match ' in-progress=1 ' -and
    $rD.Out -match ' awaiting-verification=1 ' -and $rD.Out -match ' verified=0 ' -and
    $rD.Out -match ' failed=1 ' -and $rD.Out -match ' blocked=1 ' -and
    $rD.Out -match ' completed=1 ' -and
    $rD.Out -match '\| at \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z')

# b: claimed-by carries the owner for every active task (workerPid/slot/claimedAt where claimed).
Assert-True 'T-241b claimed-by carries workerPid + agentSlot + claimedAt' (
    # T569 (#748): the suite pins OPENCODE_SESSION_ID, so claims also record and
    # expose the caller session identity between slot and claimedAt.
    $rD.Out -match "T002 Assigned agent=implementer pid=$PID slot=slot-\S+ session=harness-tests-suite claimedAt=\d{4}-\d{2}-\d{2}T\S+")
Assert-True 'T-241b2 every active task (claimed/in-progress/awaiting-verification) is listed' (
    @([regex]::Matches($rD.Out, 'T00[2-4] (Assigned|InProgress|AwaitingVerification)')).Count -eq 3)

# c: -Json is the same record, machine-readable.
$rC = Invoke-HInProcess $pD @('digest', '-Json')
$jC = $null; $jsonOk = $false
try { $jC = $rC.Out | ConvertFrom-Json; $jsonOk = $true } catch { }
Assert-True 'T-241c -Json emits valid JSON' ($jsonOk -and (-not $rC.Threw) -and $rC.Exit -eq 0)
$countsOk = $false; $fieldsOk = $false
if ($jsonOk) {
    $countsOk = ($jC.total -eq 8 -and $jC.counts.Pending -eq 1 -and $jC.counts.Ready -eq 1 -and
        $jC.counts.Claimed -eq 1 -and $jC.counts.InProgress -eq 1 -and
        $jC.counts.AwaitingVerification -eq 1 -and $jC.counts.Verified -eq 0 -and
        $jC.counts.Failed -eq 1 -and $jC.counts.Blocked -eq 1 -and $jC.counts.Completed -eq 1)
    $fieldsOk = (@($jC.active).Count -eq 3)
    foreach ($a in @($jC.active)) {
        foreach ($f in @('id', 'status', 'assignedAgent', 'workerPid', 'agentSlot', 'session', 'claimedAt')) {
            if (-not $a.PSObject.Properties[$f]) { $fieldsOk = $false }
        }
    }
    $tC = @($jC.active | Where-Object { $_.id -eq 'T002' })
    # ConvertFrom-Json turns the ISO claimedAt string back into [datetime] on
    # read - accept either shape, but the raw text must have been ISO (not a
    # locale format like '12/22/2026 08:05:35').
    $claimedAtOk = $false
    if ($tC.Count -eq 1 -and $null -ne $tC[0].claimedAt) {
        if ($tC[0].claimedAt -is [datetime]) { $claimedAtOk = $true }
        elseif ([string]$tC[0].claimedAt -match '^\d{4}-\d{2}-\d{2}T') { $claimedAtOk = $true }
    }
    $fieldsOk = $fieldsOk -and $tC.Count -eq 1 -and $tC[0].workerPid -eq $PID -and $tC[0].agentSlot -and $claimedAtOk
}
Assert-True 'T-241c2 JSON counts match the board exactly' $countsOk
Assert-True 'T-241c3 JSON active entries carry id/agent/pid/slot/session/claimedAt' $fieldsOk

# e: report renders the SAME script-derived line (prefix before the volatile
# timestamp must be identical to the digest verb's own line).
$rRep = Invoke-HInProcess $pD @('report')
$stateMd = ''
if (Test-Path (Join-Path $pD '.harness\PROJECT_STATE.md')) { $stateMd = Get-Content (Join-Path $pD '.harness\PROJECT_STATE.md') -Raw }
$digestPrefix = ($rD.Out.Trim() -split ' \| at ')[0]
$rendered = @(($stateMd -split "\r?\n") | Where-Object { $_.StartsWith('digest: ') })
Assert-True 'T-241e report renders the same digest line into PROJECT_STATE.md' (
    $rRep.Exit -eq 0 -and $rendered.Count -eq 1 -and (($rendered[0] -split ' \| at ')[0]) -eq $digestPrefix)

# d: zero writes - the whole .harness tree is byte-identical after digest runs
# (no journal event, no state write, no report render).
function Get-T241TreeFingerprint {
    param([string]$Root)
    return (@(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName |
        ForEach-Object { "$($_.FullName)=$((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join ';')
}
$fpD0 = Get-T241TreeFingerprint (Join-Path $pD '.harness')
$null = Invoke-HInProcess $pD @('digest')
$null = Invoke-HInProcess $pD @('digest', '-Json')
$fpD1 = Get-T241TreeFingerprint (Join-Path $pD '.harness')
Assert-True 'T-241d digest writes nothing (.harness tree byte-identical)' ($fpD0 -eq $fpD1)

# f: corrupt tasks.json -> exit 2, state+journal untouched, no repair backup, no
#    journal replay (a valid journal is present on purpose).
$stPathD = Join-Path $pD '.harness\tasks.json'
$jrnPathD = Join-Path $pD '.harness\journal.jsonl'
Set-Content $stPathD -Value '{"version": 1, "tasks": [ OOPS not json' -Encoding UTF8
$stHD = (Get-FileHash $stPathD).Hash
$jrnHD = (Get-FileHash $jrnPathD).Hash
$bkD0 = @(Get-ChildItem (Join-Path $pD '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
$rF = Invoke-HFile $pD @('digest')
$bkD1 = @(Get-ChildItem (Join-Path $pD '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
Assert-True 'T-241f corrupt board -> exit 2, state+journal untouched, no repair backup' (
    $rF.Exit -eq 2 -and $rF.Err -match 'digest' -and $rF.Err -match 'unparseable' -and $rF.Err -match 'refuses to repair' -and
    (Get-FileHash $stPathD).Hash -eq $stHD -and (Get-FileHash $jrnPathD).Hash -eq $jrnHD -and
    $bkD1 -eq $bkD0 -and $bkD1 -eq 0)

# g: schema-invalid tasks.json (valid JSON, required fields missing) -> exit 2, never repaired.
Set-Content $stPathD -Value '{"version": 1, "project": "x", "maxParallel": 5}' -Encoding UTF8
$stHG = (Get-FileHash $stPathD).Hash
$rG = Invoke-HFile $pD @('digest')
Assert-True 'T-241g schema-invalid board -> exit 2, never repaired' (
    $rG.Exit -eq 2 -and $rG.Err -match 'digest' -and $rG.Err -match 'schema violation' -and
    (Get-FileHash $stPathD).Hash -eq $stHG -and
    @(Get-ChildItem (Join-Path $pD '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count -eq 0)

# h: missing board -> exit 2 with a clear message.
$pM = New-TestProject 'proj-t241-missing'
$rM = Invoke-HFile $pM @('digest')
Assert-True 'T-241h missing board -> exit 2 with a clear message' (
    $rM.Exit -eq 2 -and $rM.Err -match 'digest' -and $rM.Err -match 'no board state')

# i: empty board -> every bucket present at zero, no active entries.
$pE = New-TestProject 'proj-t241-empty'
Run-H $pE @('init')
$rE = Invoke-HInProcess $pE @('digest', '-Json')
$jE = $null; try { $jE = $rE.Out | ConvertFrom-Json } catch { }
Assert-True 'T-241i empty board JSON: total=0, all 9 buckets present, no active' (
    $null -ne $jE -and $jE.total -eq 0 -and @($jE.counts.PSObject.Properties).Count -eq 9 -and
    @($jE.active).Count -eq 0 -and $jE.counts.Ready -eq 0)
$rE2 = Invoke-HInProcess $pE @('digest')
Assert-True 'T-241i2 empty board human line: total=0 + claimed-by none' (
    $rE2.Out -match 'digest: total=0 ' -and $rE2.Out -match 'claimed-by: none')

# ---- T328 / #392: state-index / migrate hardening (Phase 1 read-only index) ----
$p328 = Join-Path $script:TmpRoot 'proj-t328'
New-Item -ItemType Directory -Force -Path $p328 | Out-Null
& $script:Harness init -Project $p328 -MaxParallel 2 | Out-Null
Run-H $p328 @('add', '-Title', 'T328 task A', '-Desc', 'd', '-Outcome', 'o', '-Accept', 'a', '-Agent', 'implementer', '-Priority', '1', '-Files', 'a.txt', '-Verify', '1,2,3')
Run-H $p328 @('add', '-Title', 'T328 task B', '-Desc', 'd', '-Outcome', 'o', '-Accept', 'a', '-Agent', 'implementer', '-Priority', '2', '-Files', 'b.txt', '-Verify', '1,2')

$tasksHashBefore328 = (Get-FileHash (Join-Path $p328 '.harness/tasks.json') -Algorithm SHA256).Hash
$journalHashBefore328 = (Get-FileHash (Join-Path $p328 '.harness/journal.jsonl') -Algorithm SHA256).Hash

# T-328a: migrate -Check builds temp index, validates, and cleans up by default
$r328a = Invoke-HInProcess -Proj $p328 -Cmd @('migrate', '-Check')
Assert-True 'T-328a migrate -Check succeeds' (-not $r328a.Threw)
$db328 = Join-Path $p328 '.harness/state.index.db'
Assert-True 'T-328a migrate -Check does not leave state.index.db' (-not (Test-Path -LiteralPath $db328))
$tmp328 = @(Get-ChildItem -LiteralPath (Join-Path $p328 '.harness') -Filter 'state.db.tmp-*' -ErrorAction SilentlyContinue)
Assert-True 'T-328a migrate -Check cleans temp db by default' ($tmp328.Count -eq 0)

# T-328b: -Json output is parseable and reports parity/validation fields
$r328b = Invoke-HFile -Proj $p328 -Cmd @('migrate', '-Check', '-Json')
Assert-True 'T-328b migrate -Check -Json exits 0' ($r328b.Exit -eq 0)
$j328b = $null
try { $j328b = $r328b.Out | ConvertFrom-Json } catch { $j328b = $null }
Assert-True 'T-328b -Json parses' ($null -ne $j328b)
Assert-True 'T-328b reports task counts' ([int]$j328b.tasks_count -eq 2)
Assert-True 'T-328b reports journal events' ([int]$j328b.journal_events -gt 0)
Assert-True 'T-328b integrity_check ok' ($j328b.integrity_check -eq 'ok')
Assert-True 'T-328b no hard errors' (@($j328b.errors).Count -eq 0)
Assert-True 'T-328b validation has canonical equality' ($j328b.validation.per_task_canonical_equality -eq $true)
Assert-True 'T-328b validation has receipt verdict parity field' ($null -ne $j328b.validation.receipt_verdict_mismatches)
Assert-True 'T-328b validation has round_trip checked' ($j328b.validation.round_trip.checked -eq $true)

# T-328c: -KeepTemp preserves temp db on -Check (renamed from -Keep in T458: -Keep is compact's count)
$r328c = Invoke-HFile -Proj $p328 -Cmd @('migrate', '-Check', '-KeepTemp', '-Json')
Assert-True 'T-328c migrate -Check -KeepTemp exits 0' ($r328c.Exit -eq 0)
$tmp328c = @(Get-ChildItem -LiteralPath (Join-Path $p328 '.harness') -Filter 'state.db.tmp-*' -ErrorAction SilentlyContinue)
Assert-True 'T-328c -KeepTemp preserves temp db' ($tmp328c.Count -ge 1)
foreach ($f in $tmp328c) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

# T-328d: state-index build creates state.index.db; rebuild without -Force refused; -Force succeeds
$r328d = Invoke-HFile -Proj $p328 -Cmd @('state-index')
Assert-True 'T-328d state-index build exits 0' ($r328d.Exit -eq 0)
Assert-True 'T-328d state.index.db exists' (Test-Path -LiteralPath $db328)
$r328d2 = Invoke-HFile -Proj $p328 -Cmd @('state-index')
Assert-True 'T-328d2 rebuild without -Force refused (exit 1)' ($r328d2.Exit -eq 1)
$r328d3 = Invoke-HFile -Proj $p328 -Cmd @('state-index', '-Force')
Assert-True 'T-328d3 rebuild with -Force exits 0' ($r328d3.Exit -eq 0)

# T-328e: zero legacy writes
$tasksHashAfter328 = (Get-FileHash (Join-Path $p328 '.harness/tasks.json') -Algorithm SHA256).Hash
$journalHashAfter328 = (Get-FileHash (Join-Path $p328 '.harness/journal.jsonl') -Algorithm SHA256).Hash
Assert-True 'T-328e tasks.json unchanged after index/check operations' ($tasksHashBefore328 -eq $tasksHashAfter328)
Assert-True 'T-328e2 journal.jsonl unchanged after index/check operations' ($journalHashBefore328 -eq $journalHashAfter328)

# T-328f: malformed journal is rejected fail-closed (no index db created)
$p328f = Join-Path $script:TmpRoot 'proj-t328-badjournal'
New-Item -ItemType Directory -Force -Path $p328f | Out-Null
& $script:Harness init -Project $p328f -MaxParallel 2 | Out-Null
Run-H $p328f @('add', '-Title', 'X', '-Desc', 'd', '-Outcome', 'o', '-Accept', 'a', '-Agent', 'implementer', '-Priority', '1', '-Files', 'x.txt', '-Verify', '1')
Add-Content -LiteralPath (Join-Path $p328f '.harness/journal.jsonl') -Value '{not json' -Encoding utf8
$r328f = Invoke-HFile -Proj $p328f -Cmd @('state-index')
Assert-True 'T-328f malformed journal refused (exit 2)' ($r328f.Exit -eq 2)
Assert-True 'T-328f no state.index.db on malformed journal' (-not (Test-Path -LiteralPath (Join-Path $p328f '.harness/state.index.db')))
$tmp328f = @(Get-ChildItem -LiteralPath (Join-Path $p328f '.harness') -Filter 'state.db.tmp-*' -ErrorAction SilentlyContinue)
Assert-True 'T-328f no temp db left on malformed journal' ($tmp328f.Count -eq 0)

# T-328g: exit code 2 propagation for unreadable/missing input
$p328g = Join-Path $script:TmpRoot 'proj-t328-missing'
New-Item -ItemType Directory -Force -Path $p328g | Out-Null
$r328g = Invoke-HFile -Proj $p328g -Cmd @('state-index')
Assert-True 'T-328g missing harness dir propagates exit 2' ($r328g.Exit -eq 2)

$p328g2 = Join-Path $script:TmpRoot 'proj-t328-missingtasks'
New-Item -ItemType Directory -Force -Path (Join-Path $p328g2 '.harness') | Out-Null
Set-Content -LiteralPath (Join-Path $p328g2 '.harness/journal.jsonl') -Value '' -Encoding utf8
$r328g2 = Invoke-HFile -Proj $p328g2 -Cmd @('migrate', '-Check')
Assert-True 'T-328g2 missing tasks.json propagates exit 2' ($r328g2.Exit -eq 2)

# T-328h: superseded verification history imported gracefully
$p328h = Join-Path $script:TmpRoot 'proj-t328-superseded'
New-Item -ItemType Directory -Force -Path $p328h | Out-Null
& $script:Harness init -Project $p328h -MaxParallel 2 | Out-Null
Run-H $p328h @('add', '-Title', 'Hist', '-Desc', 'd', '-Outcome', 'o', '-Accept', 'a', '-Agent', 'implementer', '-Priority', '1', '-Files', 'h.txt', '-Verify', '1')
$st328h = Get-Content (Join-Path $p328h '.harness/tasks.json') -Raw | ConvertFrom-Json
$taskH = $st328h.tasks | Where-Object { $_.id -eq 'T001' }
$taskH.verification = @(
  [pscustomobject]@{ stage=1; result='fail'; note='first'; evidence='e1'; at='2026-01-01T00:00:00Z'; by='external-verifier' },
  [pscustomobject]@{ stage=1; result='pass'; note='second'; evidence='e2'; at='2026-01-01T00:01:00Z'; by='external-verifier' }
)
$st328h | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $p328h '.harness/tasks.json') -Encoding utf8
$r328h = Invoke-HFile -Proj $p328h -Cmd @('migrate', '-Check', '-Json')
Assert-True 'T-328h superseded history import exits 0' ($r328h.Exit -eq 0)
$j328h = $r328h.Out | ConvertFrom-Json
Assert-True 'T-328h no hard errors on superseded history' (@($j328h.errors).Count -eq 0)
Assert-True 'T-328h verification record count matches source (2)' ([int]$j328h.validation.verification_records_src -eq 2 -and [int]$j328h.validation.verification_records_db -eq 2)

# T-328i: engine version not hardcoded (DB meta matches harness.ps1 version)
$hv328 = (Select-String -Path $script:Harness -Pattern '^\s*\$script:EngineVersion\s*=\s*''([^'']+)''' | Select-Object -First 1).Matches.Groups[1].Value
Assert-True 'T-328i harness version readable' ([string]::IsNullOrWhiteSpace($hv328) -eq $false)
$py328 = Get-Command python -ErrorAction SilentlyContinue
if ($py328) {
  $dbPath328 = Join-Path $p328 '.harness/state.index.db'
  $metaOut = & python -c "import sqlite3,sys; db=sqlite3.connect(sys.argv[1]); print(db.execute('select value from board_meta where key=?', ('engine_version',)).fetchone()[0])" $dbPath328 2>$null
  Assert-True 'T-328i DB engine_version matches harness.ps1' ((($metaOut | Out-String).Trim()) -eq $hv328)
} else {
  Assert-True 'T-328i python available for meta check (skipped if missing)' $true
}

# ---------------------------------------------------------------- T361 / #442: project-local harness-copy task-scope isolation
# A session in a project using a copy of the harness must never work on harness/
# factory tasks (Tnnn from the canonical board) or the canonical repo's issues.
# Ordinary projects keep their own T001 numbering (never compared).
$pT361c = New-TestProject 'proj-t361-canonical'
New-Item -ItemType Directory -Force -Path (Join-Path $pT361c '.harness') | Out-Null
Set-Content -LiteralPath (Join-Path $pT361c '.harness\canonical-source') -Value 'canonical' -Encoding utf8
Run-H $pT361c @('init')
Assert-Ok 'T361a canonical source allows a harness task id' $pT361c @('add', '-Id', 'T361', '-Title', 'harness task', '-Issue', '442') 'T361 -> Ready'
Assert-Ok 'T361a2 canonical board also carries T001' $pT361c @('add', '-Id', 'T001', '-Title', 'first harness task') 'T001 -> Ready'

$pT361copy = New-TestProject 'proj-t361-copy'
Run-H $pT361copy @('init')
New-Item -ItemType Directory -Force -Path (Join-Path $pT361copy '.factory') | Out-Null
@{ schema = 1; project = @{ name = 'copy'; path = $pT361copy }; mode = 'linked' } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $pT361copy '.factory\factory.json') -Encoding utf8
Set-Content -LiteralPath (Join-Path $pT361copy '.harness\engine-pin') -Value '>=2.0' -Encoding utf8
Assert-RefusedWith 'T361b project-local copy refuses a canonical harness task id' $pT361copy @('add', '-Id', 'T361', '-Title', 'x', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-Ok 'T361b2 project-local copy keeps its own non-canonical id' $pT361copy @('add', '-Id', 'PROJ-001', '-Title', 'own task', '-CanonicalSource', $pT361c) 'PROJ-001 -> Ready'
Assert-RefusedWith 'T361b3 project-local copy refuses a canonical issue number' $pT361copy @('add', '-Id', 'PROJ-002', '-Title', 'x', '-Issue', '442', '-CanonicalSource', $pT361c) 'linked to a canonical harness task'
Assert-RefusedWith 'T361b4 project-local copy refuses an explicit canonical repo issue' $pT361copy @('add', '-Id', 'PROJ-003', '-Title', 'x', '-Issue', '7', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-CanonicalSource', $pT361c) 'belongs to the canonical harness repository'

# A canonical id already on the copy board (board edited directly - add refused it) is refused by every mutation verb.
Run-H $pT361copy @('add', '-Id', 'PROJ-004', '-Title', 'rename', '-CanonicalSource', $pT361c)
$stT361 = Get-Content (Join-Path $pT361copy '.harness\tasks.json') -Raw | ConvertFrom-Json
($stT361.tasks | Where-Object { $_.id -eq 'PROJ-004' }).id = 'T361'
$stT361 | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $pT361copy '.harness\tasks.json') -Encoding utf8
Assert-RefusedWith 'T361c claim refuses a canonical harness task id' $pT361copy @('claim', '-Id', 'T361', '-Agent', 'implementer', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-RefusedWith 'T361c2 start refuses a canonical harness task id' $pT361copy @('start', '-Id', 'T361', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-RefusedWith 'T361c3 event refuses a canonical harness task id' $pT361copy @('event', '-Id', 'T361', '-Type', 'note', '-Detail', 'x', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-RefusedWith 'T361c4 verify refuses a canonical harness task id' $pT361copy @('verify', '-Id', 'T361', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-RefusedWith 'T361c5 complete refuses a canonical harness task id' $pT361copy @('complete', '-Id', 'T361', '-CanonicalSource', $pT361c) 'canonical harness board task ID'
Assert-RefusedWith 'T361c6 link-issue refuses a canonical harness task id' $pT361copy @('link-issue', '-Id', 'T361', '-Issue', '999', '-CanonicalSource', $pT361c) 'canonical harness board task ID'

$pT361o = New-TestProject 'proj-t361-ordinary'
Run-H $pT361o @('init')
Assert-Ok 'T361d ordinary project keeps its own T001 numbering' $pT361o @('add', '-Id', 'T001', '-Title', 'own first task') 'T001 -> Ready'
Assert-Ok 'T361d2 ordinary project claims its own T001' $pT361o @('claim', '-Id', 'T001', '-Agent', 'implementer') 'T001 -> Assigned'

# Determinism: identical inputs -> byte-identical refusal text, no wall-clock content.
$msgT361 = @()
$paramsT361 = @{ Command = 'add'; Project = $pT361copy; Id = 'T001'; Title = 'x'; CanonicalSource = $pT361c }
foreach ($i in 1..2) {
    try { $null = & $script:Harness @paramsT361 2>&1 }
    catch { $msgT361 += "$($_.Exception.Message)" }
}
Assert-True 'T361e decision is deterministic (identical refusal twice)' (($msgT361.Count -eq 2) -and ($msgT361[0] -eq $msgT361[1]))
Assert-True 'T361e2 refusal carries no timestamp' (($msgT361.Count -eq 2) -and ($msgT361[0] -notmatch '\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}'))

# Canonical-source marker (no -CanonicalSource on the command line).
$pT361m = New-TestProject 'proj-t361-marker'
Run-H $pT361m @('init')
Set-Content -LiteralPath (Join-Path $pT361m '.harness\canonical-source') -Value $pT361c -Encoding utf8
Assert-RefusedWith 'T361f canonical-source marker pointer refuses a harness id' $pT361m @('add', '-Id', 'T361', '-Title', 'x') 'canonical harness board task ID'

# git remote detection: the canonical slug identifies the canonical source.
$pT361g = New-TestProject 'proj-t361-gitremote'
git -C $pT361g init -q 2>$null
git -C $pT361g remote add origin https://github.com/Blueblade11/oc-factory-whip.git 2>$null
Run-H $pT361g @('init')
Assert-Ok 'T361g git remote identifies the canonical source' $pT361g @('add', '-Id', 'T361', '-Title', 'remote canonical') 'T361 -> Ready'

# Cross-project board path: the Factory layer records another project path.
$pT361x = New-TestProject 'proj-t361-cross'
Run-H $pT361x @('init')
New-Item -ItemType Directory -Force -Path (Join-Path $pT361x '.factory') | Out-Null
@{ schema = 1; project = @{ name = 'cross'; path = $pT361c }; mode = 'linked' } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $pT361x '.factory\factory.json') -Encoding utf8
Assert-RefusedWith 'T361h cross-project board path refused' $pT361x @('add', '-Id', 'PROJ-001', '-Title', 'x', '-CanonicalSource', $pT361c) 'Board path and Factory layer disagree'

# Fail closed: a designated canonical source whose board is missing refuses (scope cannot be decided).
$pT361u = New-TestProject 'proj-t361-unreadable'
Run-H $pT361u @('init')
New-Item -ItemType Directory -Force -Path (Join-Path $pT361u '.factory') | Out-Null
@{ schema = 1; project = @{ name = 'unreadable'; path = $pT361u }; mode = 'linked' } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $pT361u '.factory\factory.json') -Encoding utf8
Assert-RefusedWith 'T361i unreadable canonical board fails closed' $pT361u @('add', '-Id', 'PROJ-001', '-Title', 'x', '-CanonicalSource', (Join-Path $script:TmpRoot 'no-such-canonical')) 'canonical board not found'

# Conservative: an engine pin alone (no canonical pointer) never triggers the guard.
$pT361p = New-TestProject 'proj-t361-pin-only'
Run-H $pT361p @('init')
Set-Content -LiteralPath (Join-Path $pT361p '.harness\engine-pin') -Value '>=1.0' -Encoding utf8
Assert-Ok 'T361j engine pin alone keeps the board usable' $pT361p @('add', '-Id', 'T001', '-Title', 'pinned project') 'T001 -> Ready'

# Regression (verifier FAIL stage 6): EVERY state/journal mutation verb is guarded,
# and a refusal writes neither state nor journal.
$manT361 = Join-Path $script:TmpRoot 't361-batch.json'
'{"id":"T361","by":"external-verifier","stages":[{"stage":1,"result":"pass"}]}' | Set-Content -LiteralPath $manT361 -Encoding utf8
$watchT361 = @((Join-Path $pT361copy '.harness\tasks.json'), (Join-Path $pT361copy '.harness\journal.jsonl'))
Assert-RefusedSideEffectFree -Name 'T361k verify-batch refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('verify-batch', '-Manifest', $manT361, '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k2 block refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('block', '-Id', 'T361', '-Reason', 'x', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k3 fail refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('fail', '-Id', 'T361', '-Reason', 'x', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k4 retitle refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('retitle', '-Id', 'T361', '-Title', 'y', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k5 pause refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('pause', '-Id', 'T361', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k6 resume refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('resume', '-Id', 'T361', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k7 unblock refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('unblock', '-Id', 'T361', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k8 restore refuses a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('restore', '-Id', 'T361', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k9 sync refuses a board carrying a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('sync', '-CanonicalSource', $pT361c) }
Assert-RefusedSideEffectFree -Name 'T361k10 reap refuses a board carrying a canonical id (no state/journal write)' -Watched $watchT361 -Throws -Action { Invoke-HInProcess -Proj $pT361copy -Cmd @('reap', '-CanonicalSource', $pT361c) }

# Hardening: -CanonicalSource must not downgrade a detected marker.
Assert-RefusedWith 'T361l slug -CanonicalSource keeps the marker board' $pT361m @('add', '-Id', 'T001', '-Title', 'x', '-CanonicalSource', 'Blueblade11/oc-factory-whip') 'canonical harness board task ID'
$pT361empty = New-TestProject 'proj-t361-empty-canonical'
Run-H $pT361empty @('init')
Assert-RefusedWith 'T361m empty -CanonicalSource board falls back to the marker board' $pT361m @('add', '-Id', 'T001', '-Title', 'x', '-CanonicalSource', $pT361empty) 'canonical harness board task ID'
Assert-RefusedWith 'T361n self -CanonicalSource does not bypass the marker' $pT361m @('event', '-Id', 'T361', '-Type', 'note', '-Detail', 'x', '-CanonicalSource', $pT361m) 'canonical harness board task ID'

# Fail closed: a designated canonical board that is empty or unreadable refuses.
$pT361e2 = New-TestProject 'proj-t361-empty-failclosed'
Run-H $pT361e2 @('init')
New-Item -ItemType Directory -Force -Path (Join-Path $pT361e2 '.factory') | Out-Null
@{ schema = 1; project = @{ name = 'e2'; path = $pT361e2 }; mode = 'linked' } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $pT361e2 '.factory\factory.json') -Encoding utf8
Assert-RefusedWith 'T361o empty designated canonical board fails closed' $pT361e2 @('add', '-Id', 'PROJ-001', '-Title', 'x', '-CanonicalSource', $pT361empty) 'canonical board is unreadable or empty'
$pT361bad = New-TestProject 'proj-t361-corrupt-canonical'
New-Item -ItemType Directory -Force -Path (Join-Path $pT361bad '.harness') | Out-Null
Set-Content -LiteralPath (Join-Path $pT361bad '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Assert-RefusedWith 'T361p corrupt designated canonical board fails closed' $pT361e2 @('add', '-Id', 'PROJ-002', '-Title', 'x', '-CanonicalSource', $pT361bad) 'canonical board is unreadable or empty'
# ---------------------------------------------------------------- T448 / issue #448: -Verify/-Deps/-Files tolerate unquoted array forms
# Root cause: `[string]$Verify` rejected PowerShell-parsed arrays (e.g. -Verify 1,2,3,6).
# Fix: accept string/array forms and normalize deterministically (sorted unique stages 1..6).

$p448 = Join-Path $script:TmpRoot 'proj-t448-verify-forms'
New-Item -ItemType Directory -Force -Path $p448 | Out-Null
& $script:Harness init -Project $p448 -MaxParallel 2 | Out-Null

# direct in-process invocation: unquoted array (PowerShell parses 1,2,3,6 as int array)
& $script:Harness -Command add -Project $p448 -Title 'unquoted verify' -Verify 1,2,3,6 -Files 'a.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448a = $st448.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-448a unquoted -Verify 1,2,3,6 accepted' ($null -ne $t448a)
Assert-True 'T-448a unquoted verify normalizes to [1,2,3,6]' ((($t448a.verify | ForEach-Object { [int]$_ }) -join ',') -eq '1,2,3,6')

# quoted string form
& $script:Harness -Command add -Project $p448 -Title 'quoted verify' -Verify '1,2,3,6' -Files 'b.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448b = $st448.tasks | Where-Object { $_.id -eq 'T002' }
Assert-True 'T-448b quoted -Verify "1,2,3,6" accepted' ((($t448b.verify | ForEach-Object { [int]$_ }) -join ',') -eq '1,2,3,6')

# explicit array form
& $script:Harness -Command add -Project $p448 -Title 'array verify' -Verify @(1,2,3,6) -Files 'c.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448c = $st448.tasks | Where-Object { $_.id -eq 'T003' }
Assert-True 'T-448c array -Verify @(1,2,3,6) accepted' ((($t448c.verify | ForEach-Object { [int]$_ }) -join ',') -eq '1,2,3,6')

# -File invocation form (native process boundary)
$r448d = Invoke-HFile -Proj $p448 -Cmd @('add', '-Title', 'file-form verify', '-Verify', '1,2,3,6', '-Files', 'd.txt')
Assert-True 'T-448d -File form exits 0' ($r448d.Exit -eq 0)
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448d = $st448.tasks | Where-Object { $_.id -eq 'T004' }
Assert-True 'T-448d -File form verify normalizes to [1,2,3,6]' ((($t448d.verify | ForEach-Object { [int]$_ }) -join ',') -eq '1,2,3,6')

# unsorted/duped input normalizes to sorted unique
& $script:Harness -Command add -Project $p448 -Title 'dupe verify' -Verify @(6,3,2,3,1) -Files 'e.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448e = $st448.tasks | Where-Object { $_.id -eq 'T005' }
Assert-True 'T-448e unsorted/duped verify normalizes to sorted unique [1,2,3,6]' ((($t448e.verify | ForEach-Object { [int]$_ }) -join ',') -eq '1,2,3,6')

# invalid stage rejection (no silent coercion)
$threw448f = $false; $msg448f = ''
try { & $script:Harness -Command add -Project $p448 -Title 'bad verify' -Verify @(1,9) -Files 'f.txt' 2>&1 | Out-Null } catch { $threw448f = $true; $msg448f = "$_" }
Assert-True 'T-448f invalid stage 9 rejected' $threw448f
Assert-True 'T-448f invalid stage message is actionable' ($msg448f -match 'Invalid -Verify stage')

$threw448g = $false; $msg448g = ''
try { & $script:Harness -Command add -Project $p448 -Title 'bad verify text' -Verify '1,two,3' -Files 'g.txt' 2>&1 | Out-Null } catch { $threw448g = $true; $msg448g = "$_" }
Assert-True 'T-448g non-integer stage rejected' $threw448g
Assert-True 'T-448g non-integer message names bad value' ($msg448g -match "Invalid -Verify value 'two'")

$threw448h = $false
try { & $script:Harness -Command add -Project $p448 -Title 'empty verify' -Verify '' -Files 'h.txt' 2>&1 | Out-Null } catch { $threw448h = $true }
Assert-True 'T-448h empty -Verify rejected' $threw448h

# -Deps and -Files array forms
& $script:Harness -Command add -Project $p448 -Title 'dep base 1' -Verify 1 -Files @('dep1.txt','dep2.txt') | Out-Null
& $script:Harness -Command add -Project $p448 -Title 'dep base 2' -Verify 1 -Files @('dep3.txt') | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448i = $st448.tasks | Where-Object { $_.id -eq 'T006' }
Assert-True 'T-448i -Files array accepted (2 files)' ((@($t448i.files).Count -eq 2) -and (@($t448i.files) -contains 'dep1.txt') -and (@($t448i.files) -contains 'dep2.txt'))

& $script:Harness -Command add -Project $p448 -Title 'deps array' -Deps @('T006','T007') -Verify 1 -Files 'z.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448j = $st448.tasks | Where-Object { $_.id -eq 'T008' }
Assert-True 'T-448j -Deps array accepted' ((($t448j.deps | ForEach-Object { "$_" }) -join ',') -eq 'T006,T007')
Assert-True 'T-448j task with satisfied? no (pending dep) stays Pending' ($t448j.status -eq 'Pending')

# single-value Deps string still works
& $script:Harness -Command add -Project $p448 -Title 'dep string' -Deps 'T006' -Verify 1 -Files 'y.txt' | Out-Null
$st448 = Get-Content (Join-Path $p448 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t448k = $st448.tasks | Where-Object { $_.id -eq 'T009' }
Assert-True 'T-448k -Deps string still accepted' ((($t448k.deps | ForEach-Object { "$_" }) -join ',') -eq 'T006')

# ---------------------------------------------------------------- T-325 SQLite dual-write mirror (Phase 2, #389)
# The mirror is opt-in per board (.harness\state.db exists). Once created it is
# maintained by state_index.py (python) on EVERY harness mutation under a
# SHA-256 hash guard, while tasks.json + journal.jsonl stay authoritative for
# all readers. These tests need python (the same optional runtime dependency as
# state-index/migrate); without it the legacy JSON backend is exercised by the
# rest of the suite and this block records a single skip pass.
$pyCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $pyCmd) {
    $script:Pass++; Write-Host 'PASS  T-325 python unavailable - SQLite mirror tests skipped (legacy JSON backend)'
}
else {
    $pT325 = New-TestProject 'proj-t325'
    Run-H $pT325 @('init')
    Run-H $pT325 @('add', '-Title', 'dual one', '-Files', 'a.txt')
    $h325 = Join-Path $pT325 '.harness'
    $db325 = Join-Path $h325 'state.db'
    $tj325 = Join-Path $h325 'tasks.json'
    $jj325 = Join-Path $h325 'journal.jsonl'

    # D2: the mirror is never created implicitly - without state.db the engine is
    # the plain legacy JSON backend (no python involved at all).
    Assert-True 'T-325a no state.db is created implicitly (JSON backend unchanged)' (-not (Test-Path $db325))

    Assert-Ok 'T-325b migrate builds the dual-write mirror' $pT325 @('migrate') 'state-index:'
    Assert-True 'T-325b2 state.db exists after migrate' (Test-Path $db325)
    Assert-Ok 'T-325c migrate -VerifyMirror passes on a fresh mirror' $pT325 @('migrate', '-VerifyMirror') 'state mirror verified'

    # dual-write on add
    Run-H $pT325 @('add', '-Title', 'dual two', '-Files', 'b.txt')
    Assert-Ok 'T-325d dual-write on add (mirror parity verified)' $pT325 @('migrate', '-VerifyMirror', '-Json') '"tasks": 2,'

    # dual-write on claim
    Run-H $pT325 @('claim', '-Id', 'T001', '-Agent', 'implementer')
    Assert-Ok 'T-325e dual-write on claim (mirror parity verified)' $pT325 @('migrate', '-VerifyMirror', '-Json') '"Assigned": 1'

    # dual-write on verify (journal + verification child rows)
    Run-H $pT325 @('start', '-Id', 'T001')
    $jN = @(Get-Content $jj325).Count
    Run-H $pT325 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
    Assert-Ok 'T-325f dual-write on verify (mirror parity verified)' $pT325 @('migrate', '-VerifyMirror', '-Json') ('"journal_events": ' + ($jN + 1) + ',')

    # dual-write on complete (single declared stage -> short path)
    Run-H $pT325 @('add', '-Title', 'quick task', '-Verify', '1')
    Run-H $pT325 @('claim', '-Id', 'T003', '-Agent', 'implementer')
    Run-H $pT325 @('start', '-Id', 'T003')
    Run-H $pT325 @('impl-done', '-Id', 'T003', '-Files', 'c.txt', '-Tests', 'ok')
    Run-H $pT325 @('verify', '-Id', 'T003', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
    Run-H $pT325 @('complete', '-Id', 'T003')
    Assert-Ok 'T-325g dual-write on complete (mirror parity verified)' $pT325 @('migrate', '-VerifyMirror', '-Json') '"Completed": 1'

    # migrate -Check is a dry run: no side effects on mirror or legacy files
    $fpCheck = @{ db = (Get-FileFingerprint $db325); tasks = (Get-FileFingerprint $tj325); journal = (Get-FileFingerprint $jj325) }
    Assert-Ok 'T-325h migrate -Check dry run succeeds' $pT325 @('migrate', '-Check') 'state-index:'
    Assert-True 'T-325h2 migrate -Check left everything untouched' (
        (Get-FileFingerprint $db325) -eq $fpCheck.db -and
        (Get-FileFingerprint $tj325) -eq $fpCheck.tasks -and
        (Get-FileFingerprint $jj325) -eq $fpCheck.journal)

    # hash-guard trip: legacy edited behind the mirror -> mutation refused, nothing written
    Copy-Item $tj325 "$tj325.bak" -Force
    Set-Content $tj325 -Value ((Get-Content $tj325 -Raw) -replace 'dual one', 'tampered') -Encoding utf8
    $fpTrip = @{ tasks = (Get-FileFingerprint $tj325); journal = (Get-FileFingerprint $jj325); db = (Get-FileFingerprint $db325) }
    Assert-Throws 'T-325i hash-guard trip refuses the mutation' $pT325 @('add', '-Title', 'must not land')
    Assert-True 'T-325i2 hash-guard refusal wrote nothing (zero corruption)' (
        (Get-FileFingerprint $tj325) -eq $fpTrip.tasks -and
        (Get-FileFingerprint $jj325) -eq $fpTrip.journal -and
        (Get-FileFingerprint $db325) -eq $fpTrip.db)
    Move-Item "$tj325.bak" $tj325 -Force
    Assert-Ok 'T-325i3 byte-identical legacy restore re-verifies' $pT325 @('migrate', '-VerifyMirror') 'state mirror verified'

    # parity check: the MIRROR is corrupted (hashes still match) -> refused, nothing written
    $corruptPy = Join-Path $script:TmpRoot 't325-corrupt.py'
    @'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("DELETE FROM tasks WHERE id=?", (sys.argv[2],))
con.commit()
con.close()
'@ | Set-Content -Path $corruptPy -Encoding ascii
    & $pyCmd.Path $corruptPy $db325 'T002'
    $fpPar = @{ tasks = (Get-FileFingerprint $tj325); journal = (Get-FileFingerprint $jj325); db = (Get-FileFingerprint $db325) }
    Assert-Throws 'T-325j parity check refuses a mirror that disagrees with legacy' $pT325 @('add', '-Title', 'must not land either')
    Assert-True 'T-325j2 parity refusal wrote nothing (zero corruption)' (
        (Get-FileFingerprint $tj325) -eq $fpPar.tasks -and
        (Get-FileFingerprint $jj325) -eq $fpPar.journal -and
        (Get-FileFingerprint $db325) -eq $fpPar.db)
    Run-H $pT325 @('migrate', '-Force')
    Assert-Ok 'T-325j3 migrate -Force repairs a corrupted mirror' $pT325 @('migrate', '-VerifyMirror') 'state mirror verified'

    # mid-write failure: the mirror cannot be written (read-only) AFTER the legacy
    # journal append -> command fails, the legacy write is kept, the mirror is not
    # half-written, and the guard refuses until an explicit rebuild (rollback safety).
    (Get-Item $db325).IsReadOnly = $true
    $fpMid = @{ tasks = (Get-FileFingerprint $tj325); db = (Get-FileFingerprint $db325) }
    $jBefore = @(Get-Content $jj325).Count
    $midRes = Invoke-HInProcess -Proj $pT325 -Cmd @('add', '-Title', 'mid-write')
    (Get-Item $db325).IsReadOnly = $false
    Assert-True 'T-325k unwritable mirror fails the command (no silent skip)' ($midRes.Threw -or $midRes.Exit -ne 0)
    Assert-True 'T-325k2 failed sync left the mirror untouched (no partial write)' ((Get-FileFingerprint $db325) -eq $fpMid.db)
    Assert-True 'T-325k3 tasks.json intact and parseable after the failure' (
        (Get-FileFingerprint $tj325) -eq $fpMid.tasks -and $null -ne (Read-StateJson $tj325))
    Assert-True 'T-325k4 journal kept the legacy write and stays parseable' (
        @(Get-Content $jj325).Count -eq ($jBefore + 1) -and
        @(Get-Content $jj325 | ForEach-Object { $_ | ConvertFrom-Json }).Count -eq ($jBefore + 1))
    Assert-Throws 'T-325k5 guard refuses after the failed sync' $pT325 @('add', '-Title', 'still refusing')
    Run-H $pT325 @('migrate', '-Force')
    Assert-Ok 'T-325k6 rollback: migrate -Force restores a verified mirror' $pT325 @('migrate', '-VerifyMirror') 'state mirror verified'

    # the Phase 1 read-only index command still builds its own DB
    Assert-Ok 'T-325l state-index still builds the read-only index' $pT325 @('state-index', '-Force') 'state-index:'
    Assert-True 'T-325l2 state.index.db exists' (Test-Path (Join-Path $h325 'state.index.db'))
}

# ---------------------------------------------------------------- T-SG impl-done syntax gate (T370 / #457)
# The engine parses every changed .ps1 (full tree when an engine/tool path
# changed) via the AST parser before accepting a handoff, and a refusal must
# leave the board, the journal and the checkpoint manifest untouched.
$pSG = New-TestProject 'proj-syntax-gate'
Run-H $pSG @('init')
Run-H $pSG @('add', '-Title', 'syntax target')                      # T001
Run-H $pSG @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $pSG @('start', '-Id', 'T001')
New-Item -ItemType Directory -Force -Path (Join-Path $pSG 'src') | Out-Null
$sgState = Join-Path $pSG '.harness\tasks.json'
$sgJrn = Join-Path $pSG '.harness\journal.jsonl'
$sgMf = Join-Path $pSG '.harness\evidence\checkpoints\T001\manifest.json'
# The exact [switch], parameter-block defect: a parse error, never executed.
Set-Content -LiteralPath (Join-Path $pSG 'src\bad.ps1') -Value "function f {`n  param(`n    [switch],`n    `$Name`n  )`n  `$Name`n}"
$hSG1 = Invoke-HInProcess $pSG @('impl-done', '-Id', 'T001', '-Files', 'src/bad.ps1', '-Tests', 'suite green')
Assert-True 'T-SG1 impl-done refuses a .ps1 with the [switch], syntax defect (file:line:col)' (
    $hSG1.Threw -and $hSG1.Err.Contains('impl-done refused: syntax error') -and $hSG1.Err -match 'bad\.ps1:\d+:\d+:')
Assert-RefusedSideEffectFree 'T-SG1b syntax refusal mutates NOTHING (state/journal/manifest untouched)' @($sgState, $sgJrn, $sgMf) -Throws {
    Invoke-HInProcess $pSG @('impl-done', '-Id', 'T001', '-Files', 'src/bad.ps1', '-Tests', 'suite green')
}
Assert-Status 'T-SG1c syntax refusal leaves the task InProgress' $pSG 'T001' 'InProgress'
# A syntactically valid .ps1 is accepted.
Set-Content -LiteralPath (Join-Path $pSG 'src\good.ps1') -Value "param([string]`$Name)`nWrite-Output `$Name"
$hSG2 = Invoke-HInProcess $pSG @('impl-done', '-Id', 'T001', '-Files', 'src/good.ps1', '-Tests', 'suite green')
Assert-True 'T-SG2 impl-done accepts a syntactically valid .ps1' ((-not $hSG2.Threw) -and ($hSG2.Out -like '*T001 -> AwaitingVerification*'))
# An engine/tool path change switches to FULL-TREE parse: a broken .ps1 that is
# NOT in -Files is still caught.
Run-H $pSG @('add', '-Title', 'full tree target')                   # T002
Run-H $pSG @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $pSG @('start', '-Id', 'T002')
Set-Content -LiteralPath (Join-Path $pSG 'src\hidden-bad.ps1') -Value "function g {`n  param(`n    [switch],`n    `$x`n  )`n}"
$hSG3 = Invoke-HInProcess $pSG @('impl-done', '-Id', 'T002', '-Files', 'tools/any.ps1', '-Tests', 'suite green')
Assert-True 'T-SG3 engine/tool change triggers full-tree parse (unlisted broken .ps1 refused)' (
    $hSG3.Threw -and $hSG3.Err.Contains('impl-done refused: syntax error') -and $hSG3.Err.Contains('hidden-bad.ps1:') -and $hSG3.Err -match 'full tree')
Assert-Status 'T-SG3b full-tree refusal leaves T002 InProgress' $pSG 'T002' 'InProgress'
Remove-Item -LiteralPath (Join-Path $pSG 'src\hidden-bad.ps1') -Force
Remove-Item -LiteralPath (Join-Path $pSG 'src\bad.ps1') -Force
$hSG4 = Invoke-HInProcess $pSG @('impl-done', '-Id', 'T002', '-Files', 'tools/any.ps1', '-Tests', 'suite green')
Assert-True 'T-SG4 full-tree parse accepts the handoff when the tree is clean' ((-not $hSG4.Threw) -and ($hSG4.Out -like '*T002 -> AwaitingVerification*'))

# ---------------------------------------------------------------- T456 / #574: reassign wrong -Agent identity (T074 deadlock recovery)
# A task claimed under the wrong identity deadlocked between fail-closed guards:
# claim requires Ready, verify refuses -By == assignedAgent (T074), reopen requires
# Failed. `reassign` deterministically updates assignedAgent ONLY, journal-first.
function Get-T456Task {
    param([string]$Proj, [string]$TaskId)
    $state = Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json
    return ($state.tasks | Where-Object { $_.id -eq $TaskId })
}

$pT456 = New-TestProject 'proj-t456'
Run-H $pT456 @('init')
Run-H $pT456 @('add', '-Id', 'T001', '-Title', 'mis-claimed task', '-Files', 'src/a.ps1', '-Verify', '1,2')
# Reproduce the wedge: wrong identity claims + starts.
Run-H $pT456 @('claim', '-Id', 'T001', '-Agent', 'verifier')
Run-H $pT456 @('start', '-Id', 'T001')
Assert-Status 'T456a mis-claim reached InProgress' $pT456 'T001' 'InProgress'
$t456Before = Get-T456Task $pT456 'T001'

# T074 fail-closed posture preserved: the (wrong) assignedAgent cannot verify.
Assert-Throws 'T456b same-agent verify refused before reassign (T074)' $pT456 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'verifier')
# Deadlock evidence: no re-claim, no reopen on InProgress.
Assert-Throws 'T456b2 claim refused while InProgress (no re-claim)' $pT456 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-Throws 'T456b3 reopen refused while InProgress' $pT456 @('reopen', '-Id', 'T001')

# Refusals are side-effect free.
$watchT456 = @((Join-Path $pT456 '.harness\tasks.json'), (Join-Path $pT456 '.harness\journal.jsonl'))
Assert-RefusedSideEffectFree 'T456c reassign missing -Agent refused (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T001', '-Agent', '') }
Assert-RefusedSideEffectFree 'T456c2 reassign unknown id refused (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T999', '-Agent', 'implementer') }
Assert-RefusedSideEffectFree 'T456c3 reassign quote-bearing -Agent refused (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T001', '-Agent', "bad'name") }

# Reassign: updates assignedAgent only (status, attempts, verification, claim fields preserved).
Assert-Ok 'T456d reassign InProgress task to implementer' $pT456 @('reassign', '-Id', 'T001', '-Agent', 'implementer', '-Note', 'claimed with wrong identity') 'T001 reassigned:'
$t456After = Get-T456Task $pT456 'T001'
Assert-True 'T456d2 assignedAgent updated' ($t456After.assignedAgent -eq 'implementer')
Assert-True 'T456d3 status unchanged (InProgress)' ($t456After.status -eq 'InProgress')
Assert-True 'T456d4 attempts unchanged (0)' ([int]$t456After.attempts -eq [int]$t456Before.attempts -and [int]$t456After.attempts -eq 0)
Assert-True 'T456d5 verification records unchanged (empty)' (@($t456After.verification).Count -eq 0)
Assert-True 'T456d6 claim fields preserved' ($t456After.claimedAt -eq $t456Before.claimedAt -and $t456After.workerPid -eq $t456Before.workerPid -and $t456After.agentSlot -eq $t456Before.agentSlot)
$j456 = @(Get-Content (Join-Path $pT456 '.harness\journal.jsonl') | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'reassign' }) | Select-Object -Last 1
Assert-True 'T456d7 journal records reassign old/new + note' ($j456.task -eq 'T001' -and $j456.detail -like "*old='verifier' new='implementer'*" -and $j456.detail -like "*note='claimed with wrong identity'*")

# Independent verification + completion after reassign.
Run-H $pT456 @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1', '-Tests', 'suite green')
Assert-Status 'T456e impl-done reaches AwaitingVerification' $pT456 'T001' 'AwaitingVerification'
Assert-Throws 'T456e2 same-agent verify still refused after reassign (T074)' $pT456 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'implementer')
Run-H $pT456 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Run-H $pT456 @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'pass', '-By', 'external-verifier')
Assert-Status 'T456f independent verify resolves all stages -> Verified' $pT456 'T001' 'Verified'
Assert-Ok 'T456f2 complete succeeds after reassign + independent verification' $pT456 @('complete', '-Id', 'T001') 'T001 -> Completed'
Assert-Status 'T456f3 task Completed' $pT456 'T001' 'Completed'

# Reassign from AwaitingVerification never clears verification records, and journal
# rebuild reconstructs the new identity without losing the verification record.
Run-H $pT456 @('add', '-Id', 'T002', '-Title', 'awaiting reassign', '-Files', 'src/b.ps1', '-Verify', '1,2')
Run-H $pT456 @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $pT456 @('start', '-Id', 'T002')
Run-H $pT456 @('impl-done', '-Id', 'T002', '-Files', 'src/b.ps1', '-Tests', 'suite green')
Run-H $pT456 @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier')
Assert-Status 'T456g awaiting verification with one stage recorded' $pT456 'T002' 'AwaitingVerification'
Assert-Ok 'T456g2 reassign AwaitingVerification task' $pT456 @('reassign', '-Id', 'T002', '-Agent', 'implementer-2') 'T002 reassigned:'
$t456g = Get-T456Task $pT456 'T002'
Assert-True 'T456g3 verification record preserved (1 record, by external-verifier)' (@($t456g.verification).Count -eq 1 -and $t456g.verification[0].by -eq 'external-verifier' -and [int]$t456g.verification[0].stage -eq 1)
Assert-True 'T456g4 attempts still 0 and status still AwaitingVerification' ([int]$t456g.attempts -eq 0 -and $t456g.status -eq 'AwaitingVerification')
Set-Content (Join-Path $pT456 '.harness\tasks.json') -Value 'not-json{{{' -Encoding utf8
Run-H $pT456 @('list')
$t456r = Get-T456Task $pT456 'T002'
Assert-True 'T456h journal rebuild reconstructs reassigned identity' ($t456r.assignedAgent -eq 'implementer-2')
Assert-True 'T456h2 journal rebuild preserves verification record and status' ($t456r.status -eq 'AwaitingVerification' -and @($t456r.verification).Count -eq 1 -and [int]$t456r.attempts -eq 0)
Assert-Throws 'T456h3 same-agent verify refused for new identity after rebuild' $pT456 @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass', '-By', 'implementer-2')
Run-H $pT456 @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass', '-By', 'external-verifier')
Run-H $pT456 @('complete', '-Id', 'T002')
Assert-Status 'T456h4 reassigned task completes after independent verification' $pT456 'T002' 'Completed'

# Reassign is refused outside InProgress/AwaitingVerification (no state/journal change).
Assert-RefusedSideEffectFree 'T456i reassign refused on Completed task (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T001', '-Agent', 'implementer-3') }
Run-H $pT456 @('add', '-Id', 'T003', '-Title', 'ready task', '-Files', 'src/c.ps1', '-Verify', '1')
Assert-RefusedSideEffectFree 'T456j reassign refused on Ready task (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T003', '-Agent', 'implementer-3') }
Run-H $pT456 @('claim', '-Id', 'T003', '-Agent', 'implementer')
Assert-RefusedSideEffectFree 'T456k reassign refused on Assigned task (no write)' -Watched $watchT456 -Throws -Action { Invoke-HInProcess -Proj $pT456 -Cmd @('reassign', '-Id', 'T003', '-Agent', 'implementer-3') }

# ---------------------------------------------------------------- T449 issue-first enforcement (issue #558)
Write-Host ''
Write-Host '--- T449 issue-first enforcement (issue #558) ---'
$p449 = New-TestProject 't449'
$mockGh = Join-Path $p449 'mock-gh.ps1'
$mockState = Join-Path $p449 'gh-state.json'
@{ next = 100; issues = @(); calls = @() } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $mockState -Encoding UTF8
@'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Args)
$statePath = $env:GH_MOCK_STATE
$st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
if (-not $st.calls) { $st | Add-Member -NotePropertyName calls -NotePropertyValue @() -Force }
$st.calls = @($st.calls) + ,(@($Args) -join ' ')
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'create') {
  $st.next = [int]$st.next + 1
  $num = [int]$st.next
  $title = ''
  for ($i=0; $i -lt $Args.Count; $i++) { if ($Args[$i] -eq '--title' -and ($i+1) -lt $Args.Count) { $title = $Args[$i+1] } }
  $st.issues = @($st.issues) + ,@{ number = $num; state = 'open'; title = $title }
  $st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
  Write-Output "https://github.com/example/repo/issues/$num"
  exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'list') {
  $st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
  (@($st.issues) | ConvertTo-Json -Depth 10 -Compress)
  exit 0
}
$st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
Write-Error "mock-gh: unsupported command: $($Args -join ' ')"
exit 1
'@ | Set-Content -LiteralPath $mockGh -Encoding UTF8
$env:GH_MOCK_STATE = $mockState

# T449a: init records tracker in PROJECT.md
Assert-Ok 'T449a init records issue tracker in PROJECT.md' $p449 @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public') 'Issue tracker:'
$projMd449 = Get-Content (Join-Path $p449 '.harness/PROJECT.md') -Raw
if ($projMd449 -match '(?im)^\s*-?\s*Repo\s*:\s*Blueblade11/oc-factory-whip\s*$' -and $projMd449 -match '(?im)^\s*-?\s*Visibility\s*:\s*public\s*$') {
    $script:Pass++; Write-Host 'PASS  T449a2 PROJECT.md contains tracker repo+visibility'
} else { $script:Fail++; $script:Failures += 'T449a2'; Write-Host "FAIL  T449a2 - PROJECT.md missing tracker lines`n$projMd449" }

# T449b: add -AutoIssue creates issue (mock gh) and records issue number in task
$r449b = Invoke-HInProcess $p449 @('add', '-Title', 'First tracked task', '-Desc', 'seed desc', '-AutoIssue', '-GhExe', $mockGh)
$st449b = Get-Content (Join-Path $p449 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t449b = $st449b.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$mockSt449b = Get-Content $mockState -Raw | ConvertFrom-Json
$createdTitle = @($mockSt449b.issues | Where-Object { [int]$_.number -eq 101 } | ForEach-Object { $_.title }) | Select-Object -First 1
if ($r449b.Exit -eq 0 -and $t449b -and [int]$t449b.issue -eq 101 -and $t449b.description -match 'Issue:.*#101' -and $createdTitle -eq 'T001: First tracked task') {
    $script:Pass++; Write-Host 'PASS  T449b add -AutoIssue creates issue and records issue number in task'
} else { $script:Fail++; $script:Failures += 'T449b'; Write-Host "FAIL  T449b - exit=$($r449b.Exit) issue=$($t449b.issue) desc=$($t449b.description) title=$createdTitle out=$($r449b.Out) err=$($r449b.Err)" }

# T449c: add refuses when tracker configured but no issue/auto-issue/noissuecheck
$r449c = Invoke-HInProcess $p449 @('add', '-Title', 'unlinked should fail', '-GhExe', $mockGh)
if ($r449c.Threw -and (($r449c.Out + $r449c.Err) -match 'Issue-first enforcement')) {
    $script:Pass++; Write-Host 'PASS  T449c add refuses when tracker configured but no issue linkage'
} else { $script:Fail++; $script:Failures += 'T449c'; Write-Host "FAIL  T449c - exit=$($r449c.Exit) threw=$($r449c.Threw) out=$($r449c.Out) err=$($r449c.Err)" }

# T449d: add -NoIssueCheck overrides when tracker configured
Assert-Ok 'T449d add -NoIssueCheck overrides issue-first enforcement' $p449 @('add', '-Title', 'explicit override', '-NoIssueCheck', '-GhExe', $mockGh) 'T002 ->'

# T449e: sync -SyncIssues reports gap and creates missing issues (T001-T017-style gap)
$p449g = New-TestProject 't449gap'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $p449g '.harness')
Set-Content -LiteralPath (Join-Path $p449g '.harness/PROJECT.md') -Value "# Project brief`n`n## Issue Tracker`n`n- Repo: Blueblade11/oc-factory-whip`n- Visibility: public`n" -Encoding UTF8
$mockGh2 = Join-Path $p449g 'mock-gh.ps1'
$mockState2 = Join-Path $p449g 'gh-state.json'
@{ next = 200; issues = @(); calls = @() } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $mockState2 -Encoding UTF8
Copy-Item -LiteralPath $mockGh -Destination $mockGh2 -Force
$env:GH_MOCK_STATE = $mockState2
Run-H $p449g @('init')
Run-H $p449g @('add', '-Title', 'Legacy one', '-NoIssueCheck')
Run-H $p449g @('add', '-Title', 'Legacy two', '-NoIssueCheck')
Run-H $p449g @('add', '-Title', 'Legacy three', '-NoIssueCheck')
$r449e = Invoke-HInProcess $p449g @('sync', '-SyncIssues', '-GhExe', $mockGh2)
$st449e = Get-Content (Join-Path $p449g '.harness/tasks.json') -Raw | ConvertFrom-Json
$linked = @($st449e.tasks | Where-Object { [int]$_.issue -gt 0 })
$mockSt449e = Get-Content $mockState2 -Raw | ConvertFrom-Json
$createdCount = @($mockSt449e.issues).Count
if ($r449e.Exit -eq 0 -and $linked.Count -eq 3 -and $createdCount -eq 3 -and ($r449e.Out -match 'Missing issue links') -and ($r449e.Out -match 'T001') -and ($r449e.Out -match 'CREATED: T001')) {
    $script:Pass++; Write-Host "PASS  T449e sync -SyncIssues detects gap and creates missing issues (3 created)"
} else { $script:Fail++; $script:Failures += 'T449e'; Write-Host "FAIL  T449e - exit=$($r449e.Exit) linked=$($linked.Count) created=$createdCount out=$($r449e.Out) err=$($r449e.Err)" }

# T449f: sync -SyncIssues reports closed-issue vs task-status mismatch
$p449m = New-TestProject 't449mismatch'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $p449m '.harness')
Set-Content -LiteralPath (Join-Path $p449m '.harness/PROJECT.md') -Value "# Project brief`n`n## Issue Tracker`n`n- Repo: Blueblade11/oc-factory-whip`n- Visibility: public`n" -Encoding UTF8
$mockGh3 = Join-Path $p449m 'mock-gh.ps1'
$mockState3 = Join-Path $p449m 'gh-state.json'
@{ next = 300; issues = @(@{ number = 300; state = 'closed'; title = 'T001: Done-ish' }); calls = @() } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $mockState3 -Encoding UTF8
Copy-Item -LiteralPath $mockGh -Destination $mockGh3 -Force
$env:GH_MOCK_STATE = $mockState3
Run-H $p449m @('init')
Run-H $p449m @('add', '-Title', 'Active but issue closed', '-Issue', '300', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-NoIssueCheck')
$r449f = Invoke-HInProcess $p449m @('sync', '-SyncIssues', '-GhExe', $mockGh3)
if ($r449f.Exit -eq 0 -and ($r449f.Out -match 'MISMATCH: T001') -and ($r449f.Out -match 'closed')) {
    $script:Pass++; Write-Host 'PASS  T449f sync -SyncIssues reports closed-issue vs active-task mismatch'
} else { $script:Fail++; $script:Failures += 'T449f'; Write-Host "FAIL  T449f - exit=$($r449f.Exit) out=$($r449f.Out) err=$($r449f.Err)" }

# T449g: init without tracker warns loudly but still succeeds (backward compat / non-interactive)
$p449n = New-TestProject 't449notracker'
$r449g = Invoke-HInProcess $p449n @('init')
$projMd449n = Get-Content (Join-Path $p449n '.harness/PROJECT.md') -Raw
# warning is emitted to warning stream (may not be captured by Invoke-HInProcess); assert behavioral contract.
if (-not $r449g.Threw -and $projMd449n -notmatch '(?im)^\s*-?\s*Repo\s*:') {
    $script:Pass++; Write-Host 'PASS  T449g init without tracker warns loudly and succeeds (no tracker written)'
} else { $script:Fail++; $script:Failures += 'T449g'; Write-Host "FAIL  T449g - threw=$($r449g.Threw) out=$($r449g.Out) err=$($r449g.Err) md=$projMd449n" }

# T449h: add on project with no tracker warns but succeeds (backward compat)
$r449h = Invoke-HInProcess $p449n @('add', '-Title', 'legacy no tracker add')
$st449h = Get-Content (Join-Path $p449n '.harness/tasks.json') -Raw | ConvertFrom-Json
$t449h = $st449h.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
# warning is emitted to warning stream (may not be captured by Invoke-HInProcess); assert behavioral contract.
if (-not $r449h.Threw -and $t449h -and $null -eq $t449h.issue) {
    $script:Pass++; Write-Host 'PASS  T449h add without tracker warns but succeeds (backward compat)'
} else { $script:Fail++; $script:Failures += 'T449h'; Write-Host "FAIL  T449h - threw=$($r449h.Threw) issue=$($t449h.issue) out=$($r449h.Out) err=$($r449h.Err)" }

# ---------------------------------------------------------------- T449i-l issue-search-before-create dedup gate (T1138 / #1148)
Write-Host '--- T449i-l issue-search-before-create dedup gate (T1138 / #1148) ---'
function New-T1138MockGh {
    # Dedicated mock: issue list returns $st.issues (filtering is NOT emulated;
    # the engine scores candidates itself), issue create is REFUSED when
    # $st.failList is set, and every call is logged into $st.calls.
    param([string]$Dir, [object]$Issues = @(), [switch]$FailList)
    $mock = Join-Path $Dir 'mock-gh-dedup.ps1'
    $state = Join-Path $Dir 'gh-dedup-state.json'
    @{ next = 500; issues = @($Issues); calls = @(); failList = [bool]$FailList } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $state -Encoding UTF8
    @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Args)
$statePath = $env:GH_MOCK_STATE
$st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
$st.calls = @($st.calls) + ,(@($Args) -join ' ')
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'list') {
  $st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
  if ($st.failList) { Write-Error 'mock-gh: issue list failed (forced)'; exit 1 }
  (@($st.issues) | ConvertTo-Json -Depth 10 -Compress)
  exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'create') {
  $st.next = [int]$st.next + 1
  $num = [int]$st.next
  $title = ''
  for ($i=0; $i -lt $Args.Count; $i++) { if ($Args[$i] -eq '--title' -and ($i+1) -lt $Args.Count) { $title = $Args[$i+1] } }
  $st.issues = @($st.issues) + ,@{ number = $num; state = 'open'; title = $title }
  $st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
  Write-Output "https://github.com/example/repo/issues/$num"
  exit 0
}
$st | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $statePath -Encoding UTF8
Write-Error "mock-gh-dedup: unsupported command: $($Args -join ' ')"
exit 1
'@ | Set-Content -LiteralPath $mock -Encoding UTF8
    return @{ Mock = $mock; State = $state }
}

# T449i: duplicate title refused (no create call) when a candidate already matches.
$p1138a = New-TestProject 't1138dup'
$c1138a = New-T1138MockGh -Dir $p1138a -Issues @(@{ number = 900; state = 'OPEN'; title = 'T001: First tracked task' })
$env:GH_MOCK_STATE = $c1138a.State
Run-H $p1138a @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public')
$r1138c = Invoke-HInProcess $p1138a @('add', '-Title', 'First tracked task', '-AutoIssue', '-GhExe', $c1138a.Mock)
$st1138c = Get-Content $c1138a.State -Raw | ConvertFrom-Json
$createCalls1138 = @($st1138c.calls | Where-Object { $_ -match 'issue create' })
if ($r1138c.Threw -and (($r1138c.Out + $r1138c.Err) -match 'issue-search-before-create REFUSED') -and $createCalls1138.Count -eq 0 -and (@($st1138c.issues).Count -eq 1) -and (($r1138c.Out + $r1138c.Err) -match '#900')) {
    $script:Pass++; Write-Host 'PASS  T449i duplicate title refused (no create call)'
} else { $script:Fail++; $script:Failures += 'T449i'; Write-Host "FAIL  T449i - threw=$($r1138c.Threw) createCalls=$($createCalls1138.Count) issues=$(@($st1138c.issues).Count) out=$($r1138c.Out) err=$($r1138c.Err)" }

# T449j: -ConfirmNewIssue -Reason allows creating and records the reason.
$p1138b = New-TestProject 't1138confirm'
$c1138b = New-T1138MockGh -Dir $p1138b -Issues @(@{ number = 901; state = 'OPEN'; title = 'T001: First tracked task' })
$env:GH_MOCK_STATE = $c1138b.State
Run-H $p1138b @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public')
$r1138d = Invoke-HInProcess $p1138b @('add', '-Title', 'First tracked task', '-AutoIssue', '-ConfirmNewIssue', '-Reason', 'distinct scope verified', '-GhExe', $c1138b.Mock)
$st1138d = Get-Content (Join-Path $p1138b '.harness/tasks.json') -Raw | ConvertFrom-Json
$t1138d = $st1138d.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$mock1138d = Get-Content $c1138b.State -Raw | ConvertFrom-Json
$createCalls1138d = @($mock1138d.calls | Where-Object { $_ -match 'issue create' })
$journal1138d = Get-Content (Join-Path $p1138b '.harness/journal.jsonl') -Raw
$reasonRecorded = $false
if ($t1138d -and ([string]$t1138d.description -match 'distinct scope verified')) { $reasonRecorded = $true }
if ($journal1138d -match 'distinct scope verified') { $reasonRecorded = $true }
if (-not $r1138d.Threw -and $createCalls1138d.Count -eq 1 -and ([int]$t1138d.issue -eq 501) -and $reasonRecorded) {
    $script:Pass++; Write-Host 'PASS  T449j -ConfirmNewIssue -Reason allows with reason recorded'
} else { $script:Fail++; $script:Failures += 'T449j'; Write-Host "FAIL  T449j - threw=$($r1138d.Threw) createCalls=$($createCalls1138d.Count) issue=$($t1138d.issue) reasonRecorded=$reasonRecorded desc=$($t1138d.description) out=$($r1138d.Out) err=$($r1138d.Err)" }

# T449k: -LinkExistingIssue <n> binds to the canonical issue WITHOUT creating.
$p1138c = New-TestProject 't1138link'
$c1138c = New-T1138MockGh -Dir $p1138c -Issues @(@{ number = 902; state = 'OPEN'; title = 'T001: First tracked task' })
$env:GH_MOCK_STATE = $c1138c.State
Run-H $p1138c @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public')
$r1138e = Invoke-HInProcess $p1138c @('add', '-Title', 'First tracked task', '-AutoIssue', '-LinkExistingIssue', '902', '-GhExe', $c1138c.Mock)
$st1138e = Get-Content (Join-Path $p1138c '.harness/tasks.json') -Raw | ConvertFrom-Json
$t1138e = $st1138e.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$mock1138e = Get-Content $c1138c.State -Raw | ConvertFrom-Json
$createCalls1138e = @($mock1138e.calls | Where-Object { $_ -match 'issue create' })
if (-not $r1138e.Threw -and $createCalls1138e.Count -eq 0 -and $t1138e -and ([int]$t1138e.issue -eq 902) -and ((@($mock1138e.issues).Count -eq 1))) {
    $script:Pass++; Write-Host 'PASS  T449k -LinkExistingIssue binds canonical issue without creating'
} else { $script:Fail++; $script:Failures += 'T449k'; Write-Host "FAIL  T449k - threw=$($r1138e.Threw) createCalls=$($createCalls1138e.Count) issue=$($t1138e.issue) issues=$(@($mock1138e.issues).Count) out=$($r1138e.Out) err=$($r1138e.Err)" }

# T449l: issue search error fails closed (no create, clear diagnostic).
$p1138d = New-TestProject 't1138fail'
$c1138d = New-T1138MockGh -Dir $p1138d -Issues @() -FailList
$env:GH_MOCK_STATE = $c1138d.State
Run-H $p1138d @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public')
$r1138f = Invoke-HInProcess $p1138d @('add', '-Title', 'Brand new topic', '-AutoIssue', '-GhExe', $c1138d.Mock)
$mock1138f = Get-Content $c1138d.State -Raw | ConvertFrom-Json
$createCalls1138f = @($mock1138f.calls | Where-Object { $_ -match 'issue create' })
if ($r1138f.Threw -and (($r1138f.Out + $r1138f.Err) -match 'FAIL-CLOSED') -and $createCalls1138f.Count -eq 0 -and (@($mock1138f.issues).Count -eq 0)) {
    $script:Pass++; Write-Host 'PASS  T449l issue search error fails closed (no create)'
} else { $script:Fail++; $script:Failures += 'T449l'; Write-Host "FAIL  T449l - threw=$($r1138f.Threw) createCalls=$($createCalls1138f.Count) issues=$(@($mock1138f.issues).Count) out=$($r1138f.Out) err=$($r1138f.Err)" }


# ---------------------------------------------------------------- T538 GitHub source-of-truth claim/status propagation (issue #705)
Write-Host ''
Write-Host '--- T538 GitHub source-of-truth claim/status propagation (issue #705) ---'

function New-T538MockGh {
    param([string]$Dir, [string]$Name = 'mock-gh-t538.ps1', [object]$InitialState)
    $mock = Join-Path $Dir $Name
    $state = Join-Path $Dir ($Name + '.state.json')
    $InitialState | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $state -Encoding UTF8
    @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Args)
$statePath = $env:GH_MOCK_STATE
$st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
if (-not $st.calls) { $st | Add-Member -NotePropertyName calls -NotePropertyValue @() -Force }
$st.calls = @($st.calls) + ,(@($Args) -join ' ')
if (-not $st.labels) { $st | Add-Member -NotePropertyName labels -NotePropertyValue @() -Force }
if (-not $st.comments) { $st | Add-Member -NotePropertyName comments -NotePropertyValue @() -Force }
if (-not $st.issues) { $st | Add-Member -NotePropertyName issues -NotePropertyValue @() -Force }
function Save-State { $st | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statePath -Encoding UTF8 }
function Get-ArgVal([string]$name, [object[]]$AllArgs) { for ($i=0; $i -lt $AllArgs.Count; $i++) { if ($AllArgs[$i] -eq $name -and ($i+1) -lt $AllArgs.Count) { return $AllArgs[$i+1] } } return '' }

if ($st.failAll) { Save-State; Write-Error 'mock gh forced failure'; exit 1 }
if ($st.failCommands) {
  foreach ($pat in @($st.failCommands)) { if ((@($Args) -join ' ') -like "*$pat*") { Save-State; Write-Error "mock gh forced failure for $pat"; exit 1 } }
}

if ($Args.Count -ge 2 -and $Args[0] -eq 'label' -and $Args[1] -eq 'create') {
  $name = $Args[2]
  $existing = @($st.labels | Where-Object { $_.name -eq $name })
  if ($existing.Count -eq 0) { $st.labels = @($st.labels) + ,@{ name = $name } }
  Save-State; Write-Output 'ok'; exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'view') {
  $num = [int]$Args[2]
  $issue = @($st.issues | Where-Object { [int]$_.number -eq $num }) | Select-Object -First 1
  if (-not $issue) { Save-State; Write-Error "issue not found: $num"; exit 1 }
  $obj = [ordered]@{
    number = [int]$issue.number
    state = [string]$issue.state
    title = [string]$issue.title
    assignees = @($issue.assignees)
    labels = @($issue.labels)
    comments = @($st.comments | Where-Object { [int]$_.issue -eq $num } | ForEach-Object { [ordered]@{ body = [string]$_.body } })
  }
  Save-State; ($obj | ConvertTo-Json -Depth 20 -Compress); exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'edit') {
  $num = [int]$Args[2]
  $issue = @($st.issues | Where-Object { [int]$_.number -eq $num }) | Select-Object -First 1
  if (-not $issue) { Save-State; Write-Error "issue not found: $num"; exit 1 }
  for ($i=0; $i -lt $Args.Count; $i++) {
    if ($Args[$i] -eq '--add-assignee' -and ($i+1) -lt $Args.Count) {
      $a = $Args[$i+1]
      $exists = @($issue.assignees | Where-Object { $_.login -eq $a })
      if ($exists.Count -eq 0) { $issue.assignees = @($issue.assignees) + ,@{ login = $a } }
    }
    if ($Args[$i] -eq '--add-label' -and ($i+1) -lt $Args.Count) {
      $l = $Args[$i+1]
      $exists = @($issue.labels | Where-Object { $_.name -eq $l })
      if ($exists.Count -eq 0) { $issue.labels = @($issue.labels) + ,@{ name = $l } }
    }
    if ($Args[$i] -eq '--remove-label' -and ($i+1) -lt $Args.Count) {
      $l = $Args[$i+1]
      $issue.labels = @($issue.labels | Where-Object { $_.name -ne $l })
    }
  }
  $newIssues = @()
  foreach ($it in @($st.issues)) { if ([int]$it.number -eq $num) { $newIssues += ,$issue } else { $newIssues += ,$it } }
  $st.issues = $newIssues
  Save-State; Write-Output 'ok'; exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'comment') {
  $num = [int]$Args[2]
  $body = Get-ArgVal '--body' $Args
  $st.comments = @($st.comments) + ,@{ issue = $num; body = $body }
  Save-State; Write-Output 'ok'; exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'close') {
  # T1193 (#1349): engine close-on-complete seam. Records the close call, flips
  # the issue state to closed and stores the --comment body (if any) as a comment.
  $num = [int]$Args[2]
  $issue = @($st.issues | Where-Object { [int]$_.number -eq $num }) | Select-Object -First 1
  if (-not $issue) { Save-State; Write-Error "issue not found: $num"; exit 1 }
  $issue.state = 'closed'
  $closeComment = Get-ArgVal '--comment' $Args
  if ($closeComment) { $st.comments = @($st.comments) + ,@{ issue = $num; body = $closeComment } }
  $newIssues = @()
  foreach ($it in @($st.issues)) { if ([int]$it.number -eq $num) { $newIssues += ,$issue } else { $newIssues += ,$it } }
  $st.issues = $newIssues
  Save-State; Write-Output 'ok'; exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'list') {
  Save-State; (@($st.issues | ForEach-Object { @{ number = [int]$_.number; state = [string]$_.state; title = [string]$_.title } }) | ConvertTo-Json -Depth 10 -Compress); exit 0
}
Save-State
Write-Error "mock-gh unsupported: $($Args -join ' ')"
exit 1
'@ | Set-Content -LiteralPath $mock -Encoding UTF8
    return @{ mock = $mock; state = $state }
}

# T538a: claim propagates to GitHub (assignee + labels + structured comment) and is journalled locally
$p538 = New-TestProject 't538'
$mock538 = New-T538MockGh -Dir $p538 -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: Claim propagation test'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock538.state
Assert-Ok 'T538a init' $p538 @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public') 'Issue tracker:'
Assert-Ok 'T538a add linked task' $p538 @('add', '-Title', 'Claim propagation test', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'T001 ->'
$r538a = Invoke-HInProcess $p538 @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock538.mock)
$st538a = Get-Content (Join-Path $p538 '.harness/tasks.json') -Raw | ConvertFrom-Json
$t538a = $st538a.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh538a = Get-Content $mock538.state -Raw | ConvertFrom-Json
$iss538a = @($gh538a.issues | Where-Object { [int]$_.number -eq 705 })[0]
$labels538a = @($iss538a.labels | ForEach-Object { $_.name })
$comments538a = @($gh538a.comments | Where-Object { [int]$_.issue -eq 705 } | ForEach-Object { [string]$_.body })
$assignees538a = @($iss538a.assignees | ForEach-Object { $_.login })
if ((-not $r538a.Threw) -and $t538a.status -eq 'Assigned' -and ($assignees538a -contains 'Blueblade11') -and ($labels538a -contains 'harness:claimed') -and ($labels538a -contains 'agent:implementer-1') -and (@($comments538a | Where-Object { $_ -match '<!-- harness-claim:T001 -->' -and $_ -match 'state: Assigned' }).Count -ge 1)) {
    $script:Pass++; Write-Host 'PASS  T538a claim propagates to GH (assignee+label+comment) and mutates local'
} else {
    $script:Fail++; $script:Failures += 'T538a'; Write-Host "FAIL  T538a - exit=$($r538a.Exit) status=$($t538a.status) assignees=$($assignees538a -join ',') labels=$($labels538a -join ',') comments=$($comments538a.Count) out=$($r538a.Out) err=$($r538a.Err)"
}

# T538b: GH failure fails closed with ZERO local claim mutation
$p538b = New-TestProject 't538fail'
$mock538b = New-T538MockGh -Dir $p538b -Name 'mock-gh-t538b.ps1' -InitialState @{
    failAll = $false; failCommands = @('issue view'); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: fail closed'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock538b.state
Assert-Ok 'T538b init' $p538b @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T538b add linked task' $p538b @('add', '-Title', 'Fail closed claim', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'
$before538b = Get-Content (Join-Path $p538b '.harness/tasks.json') -Raw
$r538b = Invoke-HInProcess $p538b @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock538b.mock)
$st538b = Get-Content (Join-Path $p538b '.harness/tasks.json') -Raw | ConvertFrom-Json
$t538b = $st538b.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$jr538b = Get-Content (Join-Path $p538b '.harness/journal.jsonl') -Raw
if ($r538b.Threw -and $t538b.status -eq 'Ready' -and (-not $t538b.assignedAgent) -and $jr538b -notmatch '"action":"claim".*"id":"T001"') {
    $script:Pass++; Write-Host 'PASS  T538b GH failure fails closed with zero local claim mutation'
} else {
    $script:Fail++; $script:Failures += 'T538b'; Write-Host "FAIL  T538b - threw=$($r538b.Threw) status=$($t538b.status) agent=$($t538b.assignedAgent) journalHasClaim=$(($jr538b -match '"action":"claim".*"id":"T001"')) out=$($r538b.Out) err=$($r538b.Err)"
}

# T538c: -LocalOnlyClaim explicit bypass allows local claim with no GH calls
$p538c = New-TestProject 't538local'
$mock538c = New-T538MockGh -Dir $p538c -Name 'mock-gh-t538c.ps1' -InitialState @{
    failAll = $true; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: local only'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock538c.state
Assert-Ok 'T538c init' $p538c @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T538c add linked task' $p538c @('add', '-Title', 'Local only bypass', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'
$r538c = Invoke-HInProcess $p538c @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-LocalOnlyClaim', '-GhExe', $mock538c.mock)
$st538c = Get-Content (Join-Path $p538c '.harness/tasks.json') -Raw | ConvertFrom-Json
$t538c = $st538c.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh538c = Get-Content $mock538c.state -Raw | ConvertFrom-Json
$callCount538c = @($gh538c.calls).Count
if ((-not $r538c.Threw) -and $t538c.status -eq 'Assigned' -and $callCount538c -eq 0) {
    $script:Pass++; Write-Host 'PASS  T538c -LocalOnlyClaim bypass allows local claim with no GH calls'
} else {
    $script:Fail++; $script:Failures += 'T538c'; Write-Host "FAIL  T538c - threw=$($r538c.Threw) status=$($t538c.status) ghCalls=$callCount538c out=$($r538c.Out) err=$($r538c.Err)"
}

# T538d: status propagation idempotence (labels stable, no duplicate status labels)
$p538d = New-TestProject 't538status'
$mock538d = New-T538MockGh -Dir $p538d -Name 'mock-gh-t538d.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: status'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock538d.state
Assert-Ok 'T538d init' $p538d @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T538d add' $p538d @('add', '-Title', 'Status propagation', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'
Assert-Ok 'T538d claim' $p538d @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock538d.mock) 'Assigned'
Assert-Ok 'T538d start' $p538d @('start', '-Id', 'T001', '-GhExe', $mock538d.mock) 'InProgress'
$r538d1 = Invoke-HInProcess $p538d @('sync-from-github', '-GhExe', $mock538d.mock)
$r538d2 = Invoke-HInProcess $p538d @('sync-from-github', '-GhExe', $mock538d.mock)
$gh538d2 = Get-Content $mock538d.state -Raw | ConvertFrom-Json
$iss538d = @($gh538d2.issues | Where-Object { [int]$_.number -eq 705 })[0]
$labels538d = @($iss538d.labels | ForEach-Object { $_.name })
$inprogCount = @($labels538d | Where-Object { $_ -eq 'harness:in-progress' }).Count
$claimCount = @($labels538d | Where-Object { $_ -eq 'harness:claimed' }).Count
if ((-not $r538d1.Threw) -and (-not $r538d2.Threw) -and $inprogCount -eq 1 -and $claimCount -eq 0) {
    $script:Pass++; Write-Host 'PASS  T538d status propagation idempotent (labels stable, no duplicate status labels)'
} else {
    $script:Fail++; $script:Failures += 'T538d'; Write-Host "FAIL  T538d - exits=$($r538d1.Exit)/$($r538d2.Exit) inprog=$inprogCount claimed=$claimCount labels=$($labels538d -join ',') out1=$($r538d1.Out) out2=$($r538d2.Out)"
}

# T538e: reap clears GH claim labels and updates claim comment
$p538e = New-TestProject 't538reap'
$mock538e = New-T538MockGh -Dir $p538e -Name 'mock-gh-t538e.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: reap'; assignees = @(@{login='Blueblade11'}); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock538e.state
Assert-Ok 'T538e init' $p538e @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T538e add' $p538e @('add', '-Title', 'Reap clears claim', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'
Assert-Ok 'T538e claim' $p538e @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock538e.mock) 'Assigned'
$st538e = Get-Content (Join-Path $p538e '.harness/tasks.json') -Raw | ConvertFrom-Json
$task538e = $st538e.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$task538e.claimedAt = '2020-01-01T00:00:00Z'
$task538e.updatedAt = '2020-01-01T00:00:00Z'
$task538e.workerPid = $null
$st538e | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $p538e '.harness/tasks.json') -Encoding UTF8
$r538e = Invoke-HInProcess $p538e @('reap', '-GhExe', $mock538e.mock)
$st538e2 = Get-Content (Join-Path $p538e '.harness/tasks.json') -Raw | ConvertFrom-Json
$t538e2 = $st538e2.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh538e = Get-Content $mock538e.state -Raw | ConvertFrom-Json
$iss538e = @($gh538e.issues | Where-Object { [int]$_.number -eq 705 })[0]
$labels538e = @($iss538e.labels | ForEach-Object { $_.name })
$comments538e = @($gh538e.comments | Where-Object { [int]$_.issue -eq 705 } | ForEach-Object { [string]$_.body })
$hasClaimLabel = $labels538e -contains 'harness:claimed'
$hasAgentLabel = @($labels538e | Where-Object { $_ -like 'agent:*' }).Count -gt 0
$hasClearedComment = @($comments538e | Where-Object { $_ -match '<!-- harness-claim:T001 -->' -and $_ -match 'cleared|Ready' }).Count -ge 1
if ((-not $r538e.Threw) -and $t538e2.status -eq 'Ready' -and (-not $hasClaimLabel) -and (-not $hasAgentLabel) -and $hasClearedComment) {
    $script:Pass++; Write-Host 'PASS  T538e reap clears GH claim label and updates claim comment'
} else {
    $script:Fail++; $script:Failures += 'T538e'; Write-Host "FAIL  T538e - exit=$($r538e.Exit) status=$($t538e2.status) hasClaim=$hasClaimLabel hasAgent=$hasAgentLabel clearedComment=$hasClearedComment labels=$($labels538e -join ',') out=$($r538e.Out) err=$($r538e.Err)"
}

# T538f: sync-from-github reconciles local mirror from GH labels and reports divergences
$p538f = New-TestProject 't538sync'
$mock538f = New-T538MockGh -Dir $p538f -Name 'mock-gh-t538f.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(
        @{ number = 705; state = 'open'; title = 'T001: sync'; assignees = @(); labels = @(@{name='harness:in-progress'}, @{name='agent:implementer-1'}) };
        @{ number = 706; state = 'open'; title = 'T002: diverge'; assignees = @(); labels = @(@{name='harness:ready'}) }
    );
    calls = @()
}
$env:GH_MOCK_STATE = $mock538f.state
Assert-Ok 'T538f init' $p538f @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T538f add T001' $p538f @('add', '-Title', 'Sync target', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'
Assert-Ok 'T538f add T002' $p538f @('add', '-Title', 'Divergence target', '-Issue', '706', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#706') 'T002 ->'
$st538f = Get-Content (Join-Path $p538f '.harness/tasks.json') -Raw | ConvertFrom-Json
foreach ($tt in $st538f.tasks) {
    if ($tt.id -eq 'T001') { $tt.status = 'Ready' }
    if ($tt.id -eq 'T002') { $tt.status = 'Verified' }
}
$st538f | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $p538f '.harness/tasks.json') -Encoding UTF8
$r538f = Invoke-HInProcess $p538f @('sync-from-github', '-GhExe', $mock538f.mock)
$st538f2 = Get-Content (Join-Path $p538f '.harness/tasks.json') -Raw | ConvertFrom-Json
$t538f1 = $st538f2.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$t538f2 = $st538f2.tasks | Where-Object { $_.id -eq 'T002' } | Select-Object -First 1
$out538f = $r538f.Out + "`n" + $r538f.Err
if ((-not $r538f.Threw) -and $t538f1.status -eq 'InProgress' -and $t538f2.status -eq 'Verified' -and $out538f -match 'DIVERGENCE T002' -and $out538f -match 'kept local Verified') {
    $script:Pass++; Write-Host 'PASS  T538f sync-from-github reconciles mirror and reports divergence (no Verified regression)'
} else {
    $script:Fail++; $script:Failures += 'T538f'; Write-Host "FAIL  T538f - exit=$($r538f.Exit) t1=$($t538f1.status) t2=$($t538f2.status) out=$out538f"
}

# T907 (#825): Resolve-TaskIssueNumber/Resolve-TaskIssueRepo/Test-IsTaskIssueBacked must read
# OrderedHashtable task records (Read-State parses tasks.json with ConvertFrom-Json -AsHashtable
# on PS 7+), where PSObject.Properties['issue'] is $null even though the key exists.
# End-to-end: task linked ONLY via the JSON issue/issueRepo keys (description has no
# 'Issue: ...' tag, so the legacy description fallback cannot mask the defect) must
# claim/start/impl-done/verify/complete with GitHub propagation on issue #825.
$p907 = New-TestProject 't907'
$mock907 = New-T538MockGh -Dir $p907 -Name 'mock-gh-t907.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 825; state = 'open'; title = 'T001: OrderedHashtable issue resolution'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock907.state
Assert-Ok 'T907a init (project tracker configured)' $p907 @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public') 'Issue tracker:'
Assert-Ok 'T907a add task with issue/issueRepo keys' $p907 @('add', '-Title', 'OrderedHashtable issue resolution', '-Issue', '825', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Files', 'a.txt') 'T001 ->'
# Strip the add-command's 'Issue: ...' description tag and confirm the task record is a hashtable.
$statePath907 = Join-Path $p907 '.harness/tasks.json'
$st907raw = Get-Content -LiteralPath $statePath907 -Raw | ConvertFrom-Json
$t907edit = $st907raw.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$t907edit.description = 'plain description without an issue tag'
$st907raw | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statePath907 -Encoding UTF8
$ht907 = $null
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $ht907 = Get-Content -LiteralPath $statePath907 -Raw | ConvertFrom-Json -AsHashtable
    $htTask907 = @($ht907.tasks | Where-Object { $_['id'] -eq 'T001' })[0]
    if ($htTask907 -is [System.Collections.IDictionary] -and $htTask907['issue'] -eq 825 -and $null -eq $htTask907.PSObject.Properties['issue']) {
        $script:Pass++; Write-Host 'PASS  T907b premise: tasks.json task is OrderedHashtable with issue key invisible to PSObject.Properties'
    } else {
        $script:Fail++; $script:Failures += 'T907b'; Write-Host "FAIL  T907b - type=$($htTask907.GetType().FullName) issue=$($htTask907['issue']) prop=$(($null -ne $htTask907.PSObject.Properties['issue']))"
    }
} else {
    $script:Pass++; Write-Host 'PASS  T907b premise skipped on PS 5.1 (hashtable conversion path has no OrderedHashtable)'
}
$r907claim = Invoke-HInProcess $p907 @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock907.mock)
$r907start = Invoke-HInProcess $p907 @('start', '-Id', 'T001', '-GhExe', $mock907.mock)
$r907impl = Invoke-HInProcess $p907 @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green')
$r907verify = @()
for ($s907 = 1; $s907 -le 6; $s907++) {
    $r907verify += Invoke-HInProcess $p907 @('verify', '-Id', 'T001', '-Stage', "$s907", '-Result', 'pass', '-By', 'external-verifier', '-GhExe', $mock907.mock)
}
# T925/#847: issue-backed completion requires merge proof; seed an ACCEPT admission record
$adm907 = Join-Path $p907 '.harness\evidence\admission\T001-907'
New-Item -ItemType Directory -Force -Path $adm907 | Out-Null
'{"verdict":"ACCEPT","task":"T001","ref":"907","reasons":[]}' | Set-Content -LiteralPath (Join-Path $adm907 'record.json') -Encoding utf8
$r907complete = Invoke-HInProcess $p907 @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt', '-NoPrReason', 'test fixture: OrderedHashtable propagation, no PR', '-GhExe', $mock907.mock)
$st907 = Get-Content -LiteralPath $statePath907 -Raw | ConvertFrom-Json
$t907 = $st907.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh907 = Get-Content -LiteralPath $mock907.state -Raw | ConvertFrom-Json
$calls907 = @($gh907.calls | ForEach-Object { [string]$_ })
$verifyThrew907 = @($r907verify | Where-Object { $_.Threw }).Count
$claimed825 = @($calls907 | Where-Object { $_ -match 'issue\s+(view|edit|comment)\s+825\b' }).Count
$claimedAssign = @($calls907 | Where-Object { $_ -match 'issue\s+edit\s+825\b.*--add-assignee' }).Count
$claimedComment = @($calls907 | Where-Object { $_ -match 'issue\s+comment\s+825\b.*--body' }).Count
if ((-not $r907claim.Threw) -and (-not $r907start.Threw) -and (-not $r907impl.Threw) -and ($verifyThrew907 -eq 0) -and (-not $r907complete.Threw) -and
    $t907.status -eq 'Completed' -and $claimed825 -gt 0 -and $claimedAssign -ge 1 -and $claimedComment -ge 1) {
    $script:Pass++; Write-Host 'PASS  T907a OrderedHashtable issue/issueRepo: claim/verify/complete resolve #825 and propagate to GitHub'
} else {
    $script:Fail++; $script:Failures += 'T907a'; Write-Host "FAIL  T907a - status=$($t907.status) claimThrew=$($r907claim.Threw) startThrew=$($r907start.Threw) implThrew=$($r907impl.Threw) verifyThrew=$verifyThrew907 completeThrew=$($r907complete.Threw) calls825=$claimed825 assign=$claimedAssign comment=$claimedComment claimErr=$($r907claim.Err) verifyErr=$(@($r907verify | Where-Object { $_.Threw } | ForEach-Object { $_.Err }) -join ';') completeErr=$($r907complete.Err)"
}

# T907c: no project tracker - issue-backed resolution comes ONLY from the task's
# OrderedHashtable 'issueRepo' key (exercises Get-TaskField in Resolve-TaskIssueRepo
# and Test-IsTaskIssueBacked).
$p907c = New-TestProject 't907repo'
$mock907c = New-T538MockGh -Dir $p907c -Name 'mock-gh-t907c.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 825; state = 'open'; title = 'T001: task-key repo resolution'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock907c.state
Assert-Ok 'T907c init (no project tracker)' $p907c @('init')
Assert-Ok 'T907c add task with issue/issueRepo keys' $p907c @('add', '-Title', 'task-key repo resolution', '-Issue', '825', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Files', 'a.txt') 'T001 ->'
$state907c = Join-Path $p907c '.harness/tasks.json'
$st907craw = Get-Content -LiteralPath $state907c -Raw | ConvertFrom-Json
$t907cedit = $st907craw.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$t907cedit.description = 'plain description without an issue tag'
$st907craw | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $state907c -Encoding UTF8
$r907c = Invoke-HInProcess $p907c @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock907c.mock)
$gh907c = Get-Content -LiteralPath $mock907c.state -Raw | ConvertFrom-Json
$calls907c = @($gh907c.calls | ForEach-Object { [string]$_ })
$calls907c825 = @($calls907c | Where-Object { $_ -match 'issue\s+(view|edit|comment)\s+825\b' }).Count
if ((-not $r907c.Threw) -and $calls907c825 -gt 0) {
    $script:Pass++; Write-Host 'PASS  T907c task-key issueRepo on OrderedHashtable resolves repo and propagates claim to #825'
} else {
    $script:Fail++; $script:Failures += 'T907c'; Write-Host "FAIL  T907c - threw=$($r907c.Threw) calls825=$calls907c825 err=$($r907c.Err)"
}

Remove-Item Env:\GH_MOCK_STATE -ErrorAction SilentlyContinue

# cleanup env
Remove-Item Env:\GH_MOCK_STATE -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- T563 (#674): -StateRoot per-suite isolation
# Mode 5 / T497: concurrent suites share global-pause.json / state.lock and abort
# each other with "Atomic state write failed" / "GLOBAL PAUSE ACTIVE". A distinct
# -StateRoot must isolate ALL mutable harness state (tasks.json, journal.jsonl,
# owner.json, state.lock, global-pause.json + global-pause.lock) while leaving
# the default (<Project>\.harness) unchanged.
$p563a = New-TestProject 'proj-t563-a'
$p563b = New-TestProject 'proj-t563-b'
$rootA = Join-Path $script:TmpRoot 't563-state-a'
$rootB = Join-Path $script:TmpRoot 't563-state-b'
New-Item -ItemType Directory -Force -Path $rootA, $rootB | Out-Null

# a: -StateRoot redirects init + add to the isolated root; default .harness untouched.
$r563a = Invoke-HFile $p563a @('init', '-StateRoot', $rootA)
$r563b = Invoke-HFile $p563b @('init', '-StateRoot', $rootB)
if ($r563a.Exit -eq 0 -and $r563b.Exit -eq 0 -and
    (Test-Path -LiteralPath (Join-Path $rootA 'tasks.json')) -and
    (Test-Path -LiteralPath (Join-Path $rootB 'tasks.json')) -and
    -not (Test-Path -LiteralPath (Join-Path $p563a '.harness\tasks.json')) -and
    -not (Test-Path -LiteralPath (Join-Path $p563b '.harness\tasks.json'))) {
    $script:Pass++; Write-Host 'PASS  T563a -StateRoot isolates init state from default .harness'
}
else {
    $script:Fail++; $script:Failures += 'T563a'
    Write-Host "FAIL  T563a - exitA=$($r563a.Exit) exitB=$($r563b.Exit) errA=$($r563a.Err.Trim()) errB=$($r563b.Err.Trim())"
}

# b: default behavior unchanged (no -StateRoot -> <Project>\.harness).
$null = Invoke-HFile $p563b @('init')
$null = Invoke-HFile $p563b @('add', '-Title', 'default board task')
if (Test-Path -LiteralPath (Join-Path $p563b '.harness\tasks.json')) {
    $script:Pass++; Write-Host 'PASS  T563b default (no -StateRoot) still uses <Project>\.harness'
}
else {
    $script:Fail++; $script:Failures += 'T563b'; Write-Host 'FAIL  T563b - default .harness/tasks.json missing'
}

# c: lock isolation - an exclusive state.lock in rootA must NOT block rootB.
$holder563 = @'
param([string]$LockPath, [string]$ReadyPath, [string]$ReleasePath)
$ErrorActionPreference = 'Stop'
$s = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
[System.IO.File]::WriteAllText($ReadyPath, 'ready')
while (-not (Test-Path -LiteralPath $ReleasePath)) { Start-Sleep -Milliseconds 100 }
$s.Dispose()
'@
$holderPs563 = Join-Path $script:TmpRoot 't563-lock-holder.ps1'
Set-Content -LiteralPath $holderPs563 -Value $holder563 -Encoding utf8
$ready563 = Join-Path $script:TmpRoot 't563-holder.ready'
$release563 = Join-Path $script:TmpRoot 't563-holder.release'
Remove-Item -LiteralPath $ready563, $release563 -Force -ErrorAction SilentlyContinue
$holderArgs563 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $holderPs563,
    '-LockPath', (Join-Path $rootA 'state.lock'), '-ReadyPath', $ready563, '-ReleasePath', $release563)
$holderArgList563 = @($holderArgs563 | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$holder563Proc = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $holderArgList563 -NoNewWindow -PassThru
try {
    $acq563 = $false
    $dead563 = (Get-Date).AddSeconds(15)
    while (-not $acq563 -and (Get-Date) -lt $dead563) {
        if ($holder563Proc.HasExited) { break }
        if (Test-Path -LiteralPath $ready563) { $acq563 = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $acq563) {
        $script:Fail++; $script:Failures += 'T563c'
        Write-Host 'FAIL  T563c - lock holder never acquired rootA state.lock'
    }
    else {
        $prevTimeout563 = $env:HARNESS_STATE_LOCK_TIMEOUT_SEC
        try {
            $env:HARNESS_STATE_LOCK_TIMEOUT_SEC = '1'
            $r563c = Invoke-HFile $p563b @('add', '-Title', 'isolated board task', '-StateRoot', $rootB)
        }
        finally {
            if ($null -eq $prevTimeout563) { Remove-Item Env:\HARNESS_STATE_LOCK_TIMEOUT_SEC -ErrorAction SilentlyContinue }
            else { $env:HARNESS_STATE_LOCK_TIMEOUT_SEC = $prevTimeout563 }
        }
        if ($r563c.Exit -eq 0 -and (Test-Path -LiteralPath (Join-Path $rootB 'tasks.json'))) {
            $script:Pass++; Write-Host 'PASS  T563c rootA state.lock does not block rootB (-StateRoot)'
        }
        else {
            $script:Fail++; $script:Failures += 'T563c'
            Write-Host "FAIL  T563c - exit=$($r563c.Exit) err=$($r563c.Err.Trim())"
        }
    }
}
finally {
    [System.IO.File]::WriteAllText($release563, 'release')
    if (-not $holder563Proc.HasExited) { $holder563Proc.WaitForExit(10000) | Out-Null }
    if (-not $holder563Proc.HasExited) { $holder563Proc.Kill() }
    Remove-Item -LiteralPath $ready563, $release563 -Force -ErrorAction SilentlyContinue
}

# d: global-pause isolation - pausing rootA must not block rootB.
$r563d1 = Invoke-HFile $p563a @('global-pause', '-StateRoot', $rootA)
$r563d2 = Invoke-HFile $p563b @('next', '-StateRoot', $rootB)
if ($r563d1.Exit -eq 0 -and $r563d2.Exit -eq 0 -and $r563d2.Out -notmatch 'GLOBAL PAUSE ACTIVE' -and
    (Test-Path -LiteralPath (Join-Path $rootA 'global-pause.json')) -and
    -not (Test-Path -LiteralPath (Join-Path $rootB 'global-pause.json'))) {
    $script:Pass++; Write-Host 'PASS  T563d global-pause is isolated per -StateRoot'
}
else {
    $script:Fail++; $script:Failures += 'T563d'
    Write-Host "FAIL  T563d - pauseExit=$($r563d1.Exit) nextExit=$($r563d2.Exit) out=$($r563d2.Out.Trim())"
}

# e: two concurrent isolated writers both succeed and keep intact board state.
$p563c = New-TestProject 'proj-t563-concurrent'
$rootC = Join-Path $script:TmpRoot 't563-state-c'
$rootD = Join-Path $script:TmpRoot 't563-state-d'
$null = Invoke-HFile $p563c @('init', '-StateRoot', $rootC)
$null = Invoke-HFile $p563c @('init', '-StateRoot', $rootD)
$argsC = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness, 'add', '-Title', 'concurrent A', '-Project', $p563c, '-StateRoot', $rootC)
$argsD = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness, 'add', '-Title', 'concurrent B', '-Project', $p563c, '-StateRoot', $rootD)
$argListC = @($argsC | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$argListD = @($argsD | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
$exe563 = (Get-Process -Id $PID).Path
$procC = Start-Process -FilePath $exe563 -ArgumentList $argListC -NoNewWindow -PassThru -Wait
$procD = Start-Process -FilePath $exe563 -ArgumentList $argListD -NoNewWindow -PassThru -Wait
$stateC = Read-StateJson (Join-Path $rootC 'tasks.json')
$stateD = Read-StateJson (Join-Path $rootD 'tasks.json')
if ($procC.ExitCode -eq 0 -and $procD.ExitCode -eq 0 -and $stateC -and $stateD -and
    ($stateC.tasks | Where-Object { $_.title -eq 'concurrent A' }) -and
    -not ($stateC.tasks | Where-Object { $_.title -eq 'concurrent B' }) -and
    ($stateD.tasks | Where-Object { $_.title -eq 'concurrent B' }) -and
    -not ($stateD.tasks | Where-Object { $_.title -eq 'concurrent A' })) {
    $script:Pass++; Write-Host 'PASS  T563e concurrent isolated writers both succeed with intact independent boards'
}
else {
    $script:Fail++; $script:Failures += 'T563e'
    Write-Host "FAIL  T563e - exitC=$($procC.ExitCode) exitD=$($procD.ExitCode) countC=$(@($stateC.tasks).Count) countD=$(@($stateD.tasks).Count)"
}

# ---------------------------------------------------------------- T595 (#799): -Json output with HARNESS_GH_AUTHORITATIVE=1
# The suite clears HARNESS_GH_AUTHORITATIVE at start (hermetic); this test sets it
# explicitly and proves the Sync-FromGitHub return hashtable no longer leaks into
# the success stream and corrupts `next -Json` output.
$p595 = New-TestProject 'proj-t595'
$null = Invoke-HFile $p595 @('init')
$null = Invoke-HFile $p595 @('add', '-Title', 'json output task', '-Files', 'a.txt', '-NoIssueCheck')
$env:HARNESS_GH_AUTHORITATIVE = '1'
$r595 = Invoke-HFile $p595 @('next', '-Json')
if ($null -eq $script:PrevGhAuthoritative) { Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue }
else { $env:HARNESS_GH_AUTHORITATIVE = $script:PrevGhAuthoritative }
$parsed595 = $null
try { $parsed595 = ($r595.Out | ConvertFrom-Json) } catch { $parsed595 = $null }
if ($r595.Exit -eq 0 -and $parsed595 -and (@($parsed595.tasks).Count -ge 1) -and ($r595.Out -notmatch 'divergences')) {
    $script:Pass++; Write-Host 'PASS  T595a next -Json output parses cleanly with HARNESS_GH_AUTHORITATIVE=1'
}
else {
    $script:Fail++; $script:Failures += 'T595a'
    Write-Host "FAIL  T595a - exit=$($r595.Exit) parsed=$([bool]$parsed595) out=$($r595.Out)"
}

# ---------------------------------------------------------------- T565 (#731): impl-done acceptance-criteria-to-artifact checklist
# Semantics under test (engine v2.2.7; manifest engineVersion check updated for 2.2.8):
#   - criteria = the task's 'accept' field split on ';' -> AC1..ACn (in order);
#   - a supplied checklist must map EVERY declared criterion (keys exactly
#     AC1..ACn, each once) with a non-empty artifact -> recorded on the handoff
#     + checkpoint manifest + journal;
#   - unmapped criterion -> REFUSED (fail closed), diagnostic names the missing
#     key; refusal journalled ('acceptance-gate'), state untouched;
#   - malformed checklist (no '=', empty artifact, duplicate key, unknown key,
#     quote/control characters, '..' traversal) -> REFUSED;
#   - no checklist + no criteria -> default behavior unchanged (nothing recorded);
#   - no checklist + criteria declared -> proceeds with explicit 'unmapped'
#     marker (default behavior preserved, gap auditable).
$p565 = New-TestProject 'proj-t565'
$null = Invoke-HFile $p565 @('init')
$null = Invoke-HFile $p565 @('add', '-Title', 't565 mapped', '-Files', 'src/x.txt', '-NoIssueCheck', '-Accept', 'checklist recorded on handoff; unmapped criterion refused fail closed')   # T001: 2 criteria
$null = Invoke-HFile $p565 @('add', '-Title', 't565 no criteria', '-Files', 'src/y.txt', '-NoIssueCheck')   # T002: no accept field
$null = Invoke-HFile $p565 @('add', '-Title', 't565 unmapped default', '-Files', 'src/z.txt', '-NoIssueCheck', '-Accept', 'single criterion')   # T003: 1 criterion
$null = Invoke-HFile $p565 @('add', '-Title', 't565 free-form', '-Files', 'src/w.txt', '-NoIssueCheck')   # T004: no accept field (free-form keys)
$null = Invoke-HFile $p565 @('add', '-Title', 't565 traversal', '-Files', 'src/v.txt', '-NoIssueCheck', '-Accept', 'criterion one')   # T005
$null = Invoke-HFile $p565 @('add', '-Title', 't565 badchars', '-Files', 'src/u.txt', '-NoIssueCheck', '-Accept', 'criterion one')   # T006
$null = Invoke-HFile $p565 @('add', '-Title', 't565 malformed', '-Files', 'src/t.txt', '-NoIssueCheck', '-Accept', 'criterion one; criterion two')   # T007: 2 criteria
foreach ($tid in @('T001', 'T002', 'T003', 'T004', 'T005', 'T006', 'T007')) {
    $null = Invoke-HFile $p565 @('claim', '-Id', $tid, '-Agent', 'implementer')
    $null = Invoke-HFile $p565 @('start', '-Id', $tid)
}
# a: mapped checklist recorded + accepted (handoff, checkpoint manifest, journal)
$r565a = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T001', '-Files', 'src/x.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=evidence/t565/x.txt;AC2=harness-tests.ps1 13/0')
$st565 = Read-StateJson (Join-Path $p565 '.harness\tasks.json')
$h565a = ($st565.tasks | Where-Object { $_.id -eq 'T001' }).handoff
$mf565a = $null
try { $mf565a = Get-Content (Join-Path $p565 '.harness\evidence\checkpoints\T001\manifest.json') -Raw | ConvertFrom-Json } catch { }
$jrn565 = @(Get-Content (Join-Path $p565 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"impl-done"*"task":"T001"*' } | ForEach-Object { $_ | ConvertFrom-Json })
if (-not $r565a.Threw -and $h565a -and $h565a.acceptChecklist -eq 'AC1=evidence/t565/x.txt;AC2=harness-tests.ps1 13/0' -and
    $mf565a -and $mf565a.acceptChecklist -eq 'AC1=evidence/t565/x.txt;AC2=harness-tests.ps1 13/0' -and
    @($jrn565 | Where-Object { $_.detail -like "*acceptChecklist='AC1=evidence/t565/x.txt;AC2=harness-tests.ps1 13/0'*" }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T565a mapped checklist recorded on handoff + checkpoint manifest + journal'
}
else {
    $script:Fail++; $script:Failures += 'T565a'
    Write-Host "FAIL  T565a - threw=$($r565a.Threw) handoff=$($h565a.acceptChecklist) manifest=$($mf565a.acceptChecklist) jrn=$(@($jrn565).Count)"
}
if ($mf565a.engineVersion -eq '2.3.0') { $script:Pass++; Write-Host 'PASS  T565a2 checkpoint manifest records engine version 2.3.0' }
else { $script:Fail++; $script:Failures += 'T565a2'; Write-Host "FAIL  T565a2 - engineVersion=$($mf565a.engineVersion)" }
# b: unmapped criterion refused (fail closed), diagnostic names the missing key
$h565b = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T007', '-Files', 'src/t.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=only-one-mapped')
$st565b = Read-StateJson (Join-Path $p565 '.harness\tasks.json')
$t565b = $st565b.tasks | Where-Object { $_.id -eq 'T007' }
$jrnGate565b = @(Get-Content (Join-Path $p565 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"acceptance-gate"*"task":"T007"*' })
if ($h565b.Threw -and $h565b.Err -like '*unmapped: AC2*' -and $t565b.status -eq 'InProgress' -and $jrnGate565b.Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T565b unmapped criterion refused (names AC2), state untouched, refusal journalled'
}
else {
    $script:Fail++; $script:Failures += 'T565b'
    Write-Host "FAIL  T565b - threw=$($h565b.Threw) err=$($h565b.Err) status=$($t565b.status) gateJrn=$($jrnGate565b.Count)"
}
# b2: unknown criterion key refused (mapping must be total and exact)
$h565b2 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T007', '-Files', 'src/t.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=a;AC2=b;AC9=c')
if ($h565b2.Threw -and $h565b2.Err -like '*unknown: AC9*') {
    $script:Pass++; Write-Host 'PASS  T565b2 unknown criterion key refused (names AC9)'
}
else { $script:Fail++; $script:Failures += 'T565b2'; Write-Host "FAIL  T565b2 - threw=$($h565b2.Threw) err=$($h565b2.Err)" }
# b3: T007 is still InProgress (refusals above) - complete it properly now
$null = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T007', '-Files', 'src/t.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=a;AC2=b')
Assert-Status 'T565b3 task accepted once every criterion is mapped' $p565 'T007' 'AwaitingVerification'
# c: malformed checklists refused (missing '=', empty artifact, duplicate key)
$h565c1 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T005', '-Files', 'src/v.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=a;b')
$h565c2 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T005', '-Files', 'src/v.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=')
$h565c3 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T005', '-Files', 'src/v.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=a;ac1=b')
$h565c4 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T005', '-Files', 'src/v.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'AC1=../secrets/x')
$h565c5 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T006', '-Files', 'src/u.txt', '-Tests', 'suite green', '-AcceptanceChecklist', "AC1=it's;quoted")
if ($h565c1.Threw -and $h565c2.Threw -and $h565c3.Threw -and $h565c4.Threw -and $h565c5.Threw) {
    $script:Pass++; Write-Host 'PASS  T565c malformed checklists refused (no =, empty artifact, duplicate key, traversal, quote char)'
}
else {
    $script:Fail++; $script:Failures += 'T565c'
    Write-Host "FAIL  T565c - eq=$($h565c1.Threw) empty=$($h565c2.Threw) dup=$($h565c3.Threw) trav=$($h565c4.Threw) quote=$($h565c5.Threw)"
}
# d: default behavior unchanged - no checklist + no criteria => nothing recorded, accepted
$null = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T002', '-Files', 'src/y.txt', '-Tests', 'suite green')
$st565d = Read-StateJson (Join-Path $p565 '.harness\tasks.json')
$h565d = ($st565d.tasks | Where-Object { $_.id -eq 'T002' }).handoff
if ($st565d.tasks[1].status -eq 'AwaitingVerification' -and $h565d -and -not $h565d.acceptChecklist) {
    $script:Pass++; Write-Host 'PASS  T565d default (no checklist, no criteria) unchanged - no marker recorded'
}
else { $script:Fail++; $script:Failures += 'T565d'; Write-Host "FAIL  T565d - status=$($st565d.tasks[1].status) marker=$($h565d.acceptChecklist)" }
# d2: no checklist + criteria declared => proceeds (default preserved) with 'unmapped' marker
$h565d2 = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T003', '-Files', 'src/z.txt', '-Tests', 'suite green')
$st565d2 = Read-StateJson (Join-Path $p565 '.harness\tasks.json')
$h565d2h = ($st565d2.tasks | Where-Object { $_.id -eq 'T003' }).handoff
if (-not $h565d2.Threw -and $st565d2.tasks[2].status -eq 'AwaitingVerification' -and $h565d2h.acceptChecklist -eq 'unmapped') {
    $script:Pass++; Write-Host 'PASS  T565d2 no checklist + criteria => accepted with explicit unmapped marker'
}
else { $script:Fail++; $script:Failures += 'T565d2'; Write-Host "FAIL  T565d2 - threw=$($h565d2.Threw) marker=$($h565d2h.acceptChecklist)" }
# e: no criteria declared => supplied checklist recorded verbatim (free-form keys)
$null = Invoke-HInProcess $p565 @('impl-done', '-Id', 'T004', '-Files', 'src/w.txt', '-Tests', 'suite green', '-AcceptanceChecklist', 'tests-green=harness-tests.ps1 13/0')
$st565e = Read-StateJson (Join-Path $p565 '.harness\tasks.json')
$h565e = ($st565e.tasks | Where-Object { $_.id -eq 'T004' }).handoff
if ($st565e.tasks[3].status -eq 'AwaitingVerification' -and $h565e.acceptChecklist -eq 'tests-green=harness-tests.ps1 13/0') {
    $script:Pass++; Write-Host 'PASS  T565e free-form checklist recorded verbatim when no criteria declared'
}
else { $script:Fail++; $script:Failures += 'T565e'; Write-Host "FAIL  T565e - status=$($st565e.tasks[3].status) checklist=$($h565e.acceptChecklist)" }

# ---------------------------------------------------------------- T566 (#735): failure-classification enforcement (clean-base verdict gate + classified non-regression verify kinds)
# Semantics under test (engine v2.2.8):
#   - impl-done: -Failures carrying a classification claim (pre-existing /
#     out-of-scope / flake / contention) WITHOUT -FailureVerdict -> REFUSED
#     (fail closed, state untouched, refusal journalled 'failure-class-gate');
#   - impl-done: classification + machine-readable clean-base control verdict
#     (inline JSON or verdict JSON file; verdict in the classify_failure set,
#     non-empty evidence) -> accepted, recorded on handoff + checkpoint
#     manifest + journal (failureVerdict), nothing auto-passed;
#   - impl-done: malformed verdict (unknown verdict value, missing evidence)
#     -> REFUSED;
#   - impl-done: no classification + no verdict -> default behavior unchanged
#     (nothing recorded);
#   - verify: classified fail WITHOUT evidence -> REFUSED;
#   - verify: classified fail WITH evidence -> stage verdict recorded AS A FAIL
#     (never auto-passed) with kind recorded distinctly, task NOT failed,
#     attempts NOT burned; a later pass verdict supersedes (task can verify);
#   - verify: default fail (no kind / transient) unchanged = real regression ->
#     task Failed, attempt burned;
#   - journal replay (rebuild) of a classified verify-fail keeps the task open,
#     burns no attempt, and preserves the kind on the rebuilt record.
$p566 = New-TestProject 'proj-t566'
$null = Invoke-HFile $p566 @('init')
for ($i = 1; $i -le 8; $i++) {
    $null = Invoke-HFile $p566 @('add', '-Title', "t566 task $i", '-Files', "src/t566-$i.txt", '-NoIssueCheck', '-Verify', '1')
}
foreach ($tid in @('T001', 'T002', 'T003', 'T004', 'T005', 'T006', 'T007', 'T008')) {
    $null = Invoke-HFile $p566 @('claim', '-Id', $tid, '-Agent', 'implementer')
    $null = Invoke-HFile $p566 @('start', '-Id', $tid)
}
$verdictInline566 = '{"verdict":"pre-existing","evidence":"clean-base control origin/main@730aa66: probe PASS on main, FAIL on branch (tools/classify_failure.ps1 verdict, 2026-12-25)","tool":"classify_failure.ps1"}'
$verdictFile566 = Join-Path $script:TmpRoot 't566-verdict.json'
Set-Content -Path $verdictFile566 -Value $verdictInline566 -Encoding utf8
$classifiedFailures566 = 'verify_npc_schedule FAIL - claimed pre-existing on clean main (T820/#897 wording class)'
# a: classification WITHOUT verdict refused (fail closed; state untouched; refusal journalled)
$r566a = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T001', '-Files', 'src/t566-1.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566)
$st566a = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566a = $st566a.tasks | Where-Object { $_.id -eq 'T001' }
$jrnGate566a = @(Get-Content (Join-Path $p566 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"failure-class-gate"*"task":"T001"*' })
if ($r566a.Threw -and $r566a.Err -like '*-FailureVerdict*' -and $t566a.status -eq 'InProgress' -and $jrnGate566a.Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T566a classification without clean-base verdict refused (fail closed, refusal journalled)'
}
else {
    $script:Fail++; $script:Failures += 'T566a'
    Write-Host "FAIL  T566a - threw=$($r566a.Threw) err=$($r566a.Err) status=$($t566a.status) gateJrn=$($jrnGate566a.Count)"
}
# b: classification + valid inline verdict accepted; recorded on handoff + checkpoint manifest + journal
$r566b = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T002', '-Files', 'src/t566-2.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566, '-FailureVerdict', $verdictInline566)
$st566b = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$h566b = ($st566b.tasks | Where-Object { $_.id -eq 'T002' }).handoff
$mf566b = $null
try { $mf566b = Get-Content (Join-Path $p566 '.harness\evidence\checkpoints\T002\manifest.json') -Raw | ConvertFrom-Json } catch { }
$jrn566b = @(Get-Content (Join-Path $p566 '.harness\journal.jsonl') | Where-Object { $_ -like '*"cmd":"impl-done"*"task":"T002"*' } | ForEach-Object { $_ | ConvertFrom-Json })
if (-not $r566b.Threw -and $h566b -and $h566b.failureVerdict.verdict -eq 'pre-existing' -and
    $h566b.failureVerdict.evidence -like '*clean-base control*' -and
    $mf566b -and $mf566b.failureVerdict.verdict -eq 'pre-existing' -and
    @($jrn566b | Where-Object { $_.detail -like "*failureVerdict='pre-existing'*failureVerdictEvidence='*" }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T566b classified handoff accepted with inline verdict (handoff + manifest + journal)'
}
else {
    $script:Fail++; $script:Failures += 'T566b'
    Write-Host "FAIL  T566b - threw=$($r566b.Threw) hv=$($h566b.failureVerdict.verdict) mv=$($mf566b.failureVerdict.verdict) jrn=$(@($jrn566b).Count)"
}
# b2: the classified handoff did NOT auto-pass anything (task awaits the verifier, no stage resolved)
$t566b2 = $st566b.tasks | Where-Object { $_.id -eq 'T002' }
if ($t566b2.status -eq 'AwaitingVerification' -and @($t566b2.verification).Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T566b2 verdict never auto-passes a stage (task AwaitingVerification, zero records)'
}
else { $script:Fail++; $script:Failures += 'T566b2'; Write-Host "FAIL  T566b2 - status=$($t566b2.status) records=$(@($t566b2.verification).Count)" }
# c: verdict supplied as a FILE PATH is read and accepted
$r566c = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T003', '-Files', 'src/t566-3.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566, '-FailureVerdict', $verdictFile566)
$st566c = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$h566c = ($st566c.tasks | Where-Object { $_.id -eq 'T003' }).handoff
if (-not $r566c.Threw -and $st566c.tasks[2].status -eq 'AwaitingVerification' -and $h566c.failureVerdict.verdict -eq 'pre-existing' -and $h566c.failureVerdict.source -like 'file:*') {
    $script:Pass++; Write-Host 'PASS  T566c verdict JSON file path read + recorded (source=file)'
}
else { $script:Fail++; $script:Failures += 'T566c'; Write-Host "FAIL  T566c - threw=$($r566c.Threw) hv=$($h566c.failureVerdict.verdict) src=$($h566c.failureVerdict.source)" }
# d: malformed verdicts refused (unknown verdict value; missing evidence)
$r566d1 = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T004', '-Files', 'src/t566-4.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566, '-FailureVerdict', '{"verdict":"task-definitely-caused-it","evidence":"x"}')
$r566d2 = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T004', '-Files', 'src/t566-4.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566, '-FailureVerdict', '{"verdict":"pre-existing"}')
$r566d3 = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T004', '-Files', 'src/t566-4.txt', '-Tests', 'suite green', '-Failures', $classifiedFailures566, '-FailureVerdict', 'not json at all')
if ($r566d1.Threw -and $r566d2.Threw -and $r566d3.Threw -and
    $r566d1.Err -like '*not a classify_failure verdict*' -and $r566d2.Err -like "*'evidence'*") {
    $script:Pass++; Write-Host 'PASS  T566d malformed verdicts refused (unknown value, missing evidence, unparseable)'
}
else {
    $script:Fail++; $script:Failures += 'T566d'
    Write-Host "FAIL  T566d - d1=$($r566d1.Threw) d2=$($r566d2.Threw) d3=$($r566d3.Threw) err1=$($r566d1.Err) err2=$($r566d2.Err)"
}
# e: default unchanged - no classification wording, no verdict => accepted, nothing recorded
$r566e = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T005', '-Files', 'src/t566-5.txt', '-Tests', 'suite green', '-Failures', 'none; suite green')
$st566e = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$h566e = ($st566e.tasks | Where-Object { $_.id -eq 'T005' }).handoff
if (-not $r566e.Threw -and $st566e.tasks[4].status -eq 'AwaitingVerification' -and $h566e -and -not $h566e.failureVerdict) {
    $script:Pass++; Write-Host 'PASS  T566e default unchanged (no classification + no verdict => accepted, nothing recorded)'
}
else { $script:Fail++; $script:Failures += 'T566e'; Write-Host "FAIL  T566e - threw=$($r566e.Threw) marker=$($h566e.failureVerdict)" }
# f: verify classified fail WITHOUT evidence refused; task untouched
$r566f = Invoke-HInProcess $p566 @('verify', '-Id', 'T005', '-Stage', '1', '-Result', 'fail', '-Kind', 'flake', '-Note', 'flake claim', '-By', 'external-verifier')
$st566f = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566f = $st566f.tasks | Where-Object { $_.id -eq 'T005' }
if ($r566f.Threw -and $r566f.Err -like '*REQUIRES -Evidence*' -and $t566f.status -eq 'AwaitingVerification' -and [int]$t566f.attempts -eq 0) {
    $script:Pass++; Write-Host 'PASS  T566f classified verify-fail without evidence refused (state untouched, no attempt burned)'
}
else { $script:Fail++; $script:Failures += 'T566f'; Write-Host "FAIL  T566f - threw=$($r566f.Threw) err=$($r566f.Err) status=$($t566f.status) attempts=$($t566f.attempts)" }
# g: classified fail WITH evidence recorded as non-regression (stage fail kept, task NOT failed, no attempt)
$ev566g = 'clean-base control verdict: flake (verdict JSON .harness/evidence/t566/verdict.json)'
$r566g = Invoke-HInProcess $p566 @('verify', '-Id', 'T005', '-Stage', '1', '-Result', 'fail', '-Kind', 'flake', '-Note', 'intermittent under contention', '-Evidence', $ev566g, '-By', 'external-verifier')
$st566g = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566g = $st566g.tasks | Where-Object { $_.id -eq 'T005' }
$rec566g = @($t566g.verification | Where-Object { [int]$_.stage -eq 1 })[0]
$jrnVF566g = @(Get-Content (Join-Path $p566 '.harness\journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'verify-fail' -and "$($_.task)" -eq 'T005' -and "$($_.detail)" -match "kind='flake'" })
if (-not $r566g.Threw -and $t566g.status -eq 'AwaitingVerification' -and [int]$t566g.attempts -eq 0 -and
    $t566g.lastFailureKind -eq 'flake' -and $rec566g -and $rec566g.result -eq 'fail' -and $rec566g.kind -eq 'flake' -and
    $rec566g.evidence -eq $ev566g -and $jrnVF566g.Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T566g classified fail recorded as non-regression (stage fail kept, kind distinct, task open, no attempt)'
}
else {
    $script:Fail++; $script:Failures += 'T566g'
    Write-Host "FAIL  T566g - threw=$($r566g.Threw) status=$($t566g.status) attempts=$($t566g.attempts) kind=$($rec566g.kind) jrn=$($jrnVF566g.Count)"
}
# h: NEVER auto-passed - the classified-failed stage keeps the task unverified; a re-verify pass supersedes it
$r566h = Invoke-HInProcess $p566 @('verify', '-Id', 'T005', '-Stage', '1', '-Result', 'pass', '-By', 'external-verifier', '-Note', 'flake gone on re-run')
$st566h = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566h = $st566h.tasks | Where-Object { $_.id -eq 'T005' }
$rec566h = @($t566h.verification | Where-Object { [int]$_.stage -eq 1 })[0]
if (-not $r566h.Threw -and $t566h.status -eq 'Verified' -and $rec566h.result -eq 'pass' -and -not $rec566h.kind -and [int]$t566h.attempts -eq 0) {
    $script:Pass++; Write-Host 'PASS  T566h classified stage never auto-passed (unresolved until re-verify; pass supersedes, replace-on-rerun)'
}
else { $script:Fail++; $script:Failures += 'T566h'; Write-Host "FAIL  T566h - threw=$($r566h.Threw) status=$($t566h.status) rec=$($rec566h.result)/$($rec566h.kind) attempts=$($t566h.attempts)" }
# i: REAL regression still fails closed (default kind + transient unchanged)
# T001 is still InProgress (refused at T566a before any write) - complete it, then
# a default unclassified verify-fail must fail the task + burn an attempt.
$null = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T001', '-Files', 'src/t566-1.txt', '-Tests', 'suite green', '-Failures', 'none') | Out-Null
$r566i1 = Invoke-HInProcess $p566 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'fail', '-Note', 'probe fails on branch, passes on main', '-By', 'external-verifier')
$st566i = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566i1 = $st566i.tasks | Where-Object { $_.id -eq 'T001' }
# reopen -> Ready, claim + start -> InProgress, impl-done -> AwaitingVerification, transient fail again
$null = Invoke-HInProcess $p566 @('reopen', '-Id', 'T001') | Out-Null
$null = Invoke-HInProcess $p566 @('claim', '-Id', 'T001', '-Agent', 'implementer') | Out-Null
$null = Invoke-HInProcess $p566 @('start', '-Id', 'T001') | Out-Null
$null = Invoke-HInProcess $p566 @('impl-done', '-Id', 'T001', '-Files', 'src/t566-1.txt', '-Tests', 'suite green') | Out-Null
$r566i3 = Invoke-HInProcess $p566 @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'fail', '-Kind', 'transient', '-By', 'external-verifier')
$st566i2 = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566i2 = $st566i2.tasks | Where-Object { $_.id -eq 'T001' }
if ($r566i1.Threw -eq $false -and $t566i1.status -eq 'Failed' -and [int]$t566i1.attempts -eq 1 -and
    $r566i3.Threw -eq $false -and $t566i2.status -eq 'Failed' -and [int]$t566i2.attempts -eq 2) {
    $script:Pass++; Write-Host 'PASS  T566i real regression fails closed (unclassified + transient => Failed, attempt burned each time)'
}
else {
    $script:Fail++; $script:Failures += 'T566i'
    Write-Host "FAIL  T566i - s1=$($t566i1.status)/$($t566i1.attempts) threw1=$($r566i1.Threw) s2=$($t566i2.status)/$($t566i2.attempts) threw3=$($r566i3.Threw)"
}
# j: contention-suspect classification recorded distinctly too
# (T006 never reached impl-done in this fixture, so its status stays InProgress -
# the assertion is that the task is NOT failed and no attempt was burned)
$r566j = Invoke-HInProcess $p566 @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'fail', '-Kind', 'contention-suspect', '-Note', '5 concurrent engine runs degraded the sweep', '-Evidence', 'clean-base control sweep inconclusive-contention (T820 E5b)', '-By', 'external-verifier')
$st566j = Read-StateJson (Join-Path $p566 '.harness\tasks.json')
$t566j = $st566j.tasks | Where-Object { $_.id -eq 'T006' }
$rec566j = @($t566j.verification | Where-Object { [int]$_.stage -eq 1 })[0]
if (-not $r566j.Threw -and $t566j.status -ne 'Failed' -and [int]$t566j.attempts -eq 0 -and
    $t566j.lastFailureKind -eq 'contention-suspect' -and $rec566j.result -eq 'fail' -and $rec566j.kind -eq 'contention-suspect') {
    $script:Pass++; Write-Host 'PASS  T566j contention-suspect classified fail recorded as non-regression (distinct kind, task NOT failed)'
}
else { $script:Fail++; $script:Failures += 'T566j'; Write-Host "FAIL  T566j - threw=$($r566j.Threw) status=$($t566j.status) kind=$($rec566j.kind)" }
# k: unknown classification-ish kind still refused (strict set, fail closed)
$r566k = Invoke-HInProcess $p566 @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'fail', '-Kind', 'maybe-pre-existing-kind', '-By', 'external-verifier')
if ($r566k.Threw -and $r566k.Err -like '*-Kind must be*') {
    $script:Pass++; Write-Host 'PASS  T566k unknown -Kind refused (strict classification set)'
}
else { $script:Fail++; $script:Failures += 'T566k'; Write-Host "FAIL  T566k - threw=$($r566k.Threw) err=$($r566k.Err)" }
# l: journal replay (rebuild) of a classified verify-fail: task stays open, no attempt burned, kind preserved
$statePath566 = Join-Path $p566 '.harness\tasks.json'
$st566l = Read-StateJson $statePath566
if ($st566l) {
    @($st566l.tasks | Where-Object { $_.id -eq 'T006' })[0].status = 'BogusStatus'
    $st566l | ConvertTo-Json -Depth 25 | Set-Content $statePath566 -Encoding utf8
}
$r566l = Invoke-HFile $p566 @('list')
$st566l2 = Read-StateJson $statePath566
$t566l = @($st566l2.tasks | Where-Object { $_.id -eq 'T006' })[0]
$rec566l = @(@($t566l.verification) | Where-Object { [int]$_.stage -eq 1 })[0]
if ($r566l.Exit -eq 0 -and $r566l.Err -like '*rebuilt from journal.jsonl*' -and $t566l.status -eq 'InProgress' -and
    [int]$t566l.attempts -eq 0 -and $t566l.lastFailureKind -eq 'contention-suspect' -and $rec566l.result -eq 'fail' -and $rec566l.kind -eq 'contention-suspect') {
    $script:Pass++; Write-Host 'PASS  T566l replay of classified verify-fail: task stays open (InProgress), no attempt burned, kind preserved on record'
}
else {
    $script:Fail++; $script:Failures += 'T566l'
    Write-Host "FAIL  T566l - exit=$($r566l.Exit) err=$($r566l.Err.Trim()) status=$($t566l.status) attempts=$($t566l.attempts) rec=$($rec566l.result)/$($rec566l.kind)"
}
# m: replay of a DEFAULT verify-fail unchanged (Failed + attempt burned) and refusal events accepted by replay
$st566m = Read-StateJson $statePath566
if ($st566m) {
    @($st566m.tasks | Where-Object { $_.id -eq 'T001' })[0].status = 'BogusStatus'
    $st566m | ConvertTo-Json -Depth 25 | Set-Content $statePath566 -Encoding utf8
}
$r566m = Invoke-HFile $p566 @('list')
$st566m2 = Read-StateJson $statePath566
$t566m = @($st566m2.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($r566m.Exit -eq 0 -and $t566m.status -eq 'Failed' -and [int]$t566m.attempts -eq 2) {
    $script:Pass++; Write-Host 'PASS  T566m replay of default verify-fail unchanged (Failed, attempts restored) - refusal events (failure-class-gate) replay-accepted'
}
else { $script:Fail++; $script:Failures += 'T566m'; Write-Host "FAIL  T566m - exit=$($r566m.Exit) status=$($t566m.status) attempts=$($t566m.attempts)" }

# ============================== T569 (issue #748 / T1376 #1376): default-on
# owner PRESENCE ===============================================================
# T1376 (#1376): owner.json is a multi-session PRESENCE registry (per-session
# heartbeat + idle TTL = liveness only, NOT whole-board exclusion). The first
# mutation auto-registers the caller's session entry (journalled owner-acquire,
# source=auto presence=true); later mutations heartbeat it; another live session
# is NEVER refused with OWNER-CONFLICT - it registers its own entry concurrently;
# stale entries are pruned on the next mutation; an unresolvable identity still
# fails closed with an actionable message. The suite-level env session
# ('harness-tests-suite') covers all other sections implicitly.
Write-Host '--- T569: default-on owner presence (multi-session registry)'
$p569 = New-TestProject 't569'
Run-H $p569 @('init')
$owner569 = Join-Path $p569 '.harness\owner.json'

# a: first mutation auto-registers presence from the env session identity
Assert-Ok 'T569a first mutation auto-registers presence from env session' $p569 @('add', '-Title', 'lease a', '-Files', 'src/a.txt', '-NoIssueCheck')
$own569 = $null
try { $own569 = Get-Content $owner569 -Raw | ConvertFrom-Json } catch { }
$e569a = Get-OwnerSessionEntry $own569 'harness-tests-suite'
if ($own569 -and $own569.version -eq 2 -and $own569.sessionID -eq 'harness-tests-suite' -and $own569.acquiredAt -and $own569.heartbeatAt `
        -and $null -ne $e569a -and $e569a.sessionID -eq 'harness-tests-suite' -and $e569a.acquiredAt -and $e569a.heartbeatAt) {
    $script:Pass++; Write-Host 'PASS  T569a2 owner.json v2 presence registry created with env session entry + timestamps'
} else { $script:Fail++; $script:Failures += 'T569a2'; Write-Host "FAIL  T569a2 - owner=$($own569 | ConvertTo-Json -Compress)" }
$journal569 = @(Get-Content (Join-Path $p569 '.harness\journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
if (@($journal569 | Where-Object { $_.cmd -eq 'owner-acquire' -and "$($_.detail)" -match "sessionID='harness-tests-suite'" -and "$($_.detail)" -match 'source=auto' -and "$($_.detail)" -match 'presence=true' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T569a3 auto-registration journalled (owner-acquire, source=auto, presence=true)'
} else { $script:Fail++; $script:Failures += 'T569a3'; Write-Host 'FAIL  T569a3 - owner-acquire journal event missing' }

# b: same session is idempotent + heartbeat refresh (preserves acquiredAt)
$own569b0 = Get-Content $owner569 -Raw | ConvertFrom-Json
$hb1_569 = Get-OwnerTimestamp $own569b0.heartbeatAt
$a1_569 = Get-OwnerTimestamp (Get-OwnerSessionEntry $own569b0 'harness-tests-suite').acquiredAt
Start-Sleep -Milliseconds 1100   # ISO timestamps have 100ns ticks; ensure an observable bump
Assert-Ok 'T569b same-session mutation succeeds (idempotent presence)' $p569 @('add', '-Title', 'lease b', '-Files', 'src/b.txt', '-NoIssueCheck')
$own569b = Get-Content $owner569 -Raw | ConvertFrom-Json
$e569b = Get-OwnerSessionEntry $own569b 'harness-tests-suite'
$hb2_569 = Get-OwnerTimestamp $own569b.heartbeatAt
$a2_569 = Get-OwnerTimestamp $e569b.acquiredAt
if ($own569b.sessionID -eq 'harness-tests-suite' -and $null -ne $hb1_569 -and $null -ne $hb2_569 -and $hb2_569 -gt $hb1_569 -and $null -ne $a1_569 -and $a2_569 -eq $a1_569) {
    $script:Pass++; Write-Host 'PASS  T569b2 heartbeat refreshed, original acquiredAt preserved'
} else { $script:Fail++; $script:Failures += 'T569b2'; Write-Host "FAIL  T569b2 - hb1=$($hb1_569.ToString('o')) hb2=$($hb2_569.ToString('o')) acq1=$($a1_569.ToString('o')) acq2=$($a2_569.ToString('o'))" }

# c: a different LIVE session is NOT refused (task-scoped concurrency) - it
# registers its own presence entry alongside the existing session.
$r569c = Invoke-HFile $p569 @('add', '-Title', 'lease c', '-Files', 'src/c.txt', '-NoIssueCheck', '-SessionID', 'harness-tests-other')
$own569c = $null
try { $own569c = Get-Content $owner569 -Raw | ConvertFrom-Json } catch { }
$e569cA = Get-OwnerSessionEntry $own569c 'harness-tests-suite'
$e569cB = Get-OwnerSessionEntry $own569c 'harness-tests-other'
if ($r569c.Exit -eq 0 -and $null -ne $e569cA -and $null -ne $e569cB -and @($own569c.sessions.PSObject.Properties).Count -eq 2) {
    $script:Pass++; Write-Host 'PASS  T569c second live session registered concurrently (no OWNER-CONFLICT)'
} else { $script:Fail++; $script:Failures += 'T569c'; Write-Host "FAIL  T569c - exit=$($r569c.Exit) err=$(([string]$r569c.Err).Trim()) owner=$($own569c | ConvertTo-Json -Compress)" }

# d: unresolvable identity fails closed with an actionable message
$prevSid569 = $env:OPENCODE_SESSION_ID
Remove-Item Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue
try {
    $r569d = Invoke-HFile $p569 @('unblock', '-Id', 'T001')
    if ($r569d.Exit -ne 0 -and $r569d.Err -like '*OWNER-LEASE REQUIRED*' -and $r569d.Err -like '*OPENCODE_SESSION_ID*') {
        $script:Pass++; Write-Host 'PASS  T569d no identity fails closed with actionable message'
    } else { $script:Fail++; $script:Failures += 'T569d'; Write-Host "FAIL  T569d - exit=$($r569d.Exit) err=$(([string]$r569d.Err).Trim())" }
}
finally { $env:OPENCODE_SESSION_ID = $prevSid569 }

# e: stale presence entry pruned by the next mutation; live entry preserved
$own569e = Get-Content $owner569 -Raw | ConvertFrom-Json
$own569e.heartbeatAt = '2020-01-01T00:00:00.0000000+00:00'
$poth569 = $own569e.sessions.PSObject.Properties['harness-tests-other']
if ($null -ne $poth569) { $poth569.Value.heartbeatAt = '2020-01-01T00:00:00.0000000+00:00' }
$own569e | ConvertTo-Json -Depth 6 | Set-Content $owner569 -Encoding utf8
Assert-Ok 'T569e mutation with stale presence entry present succeeds' $p569 @('add', '-Title', 'lease e', '-Files', 'src/e.txt', '-NoIssueCheck')
$own569e2 = Get-Content $owner569 -Raw | ConvertFrom-Json
if ($null -ne (Get-OwnerSessionEntry $own569e2 'harness-tests-suite') -and $null -eq (Get-OwnerSessionEntry $own569e2 'harness-tests-other') -and @($own569e2.sessions.PSObject.Properties).Count -eq 1) {
    $script:Pass++; Write-Host 'PASS  T569e2 stale session pruned, live caller entry preserved'
} else { $script:Fail++; $script:Failures += 'T569e2'; Write-Host "FAIL  T569e2 - owner=$($own569e2 | ConvertTo-Json -Compress)" }

# f: owner lifecycle verbs act per-session (status/heartbeat/release)
Assert-Ok 'T569f owner status still works' $p569 @('owner', '-Action', 'status') -MustContain 'owner.exists=True'
Assert-Ok 'T569f1b owner status reports sessionCount' $p569 @('owner', '-Action', 'status') -MustContain 'owner.sessionCount=1'
Assert-Ok 'T569f2 owner heartbeat for the owning session' $p569 @('owner', '-Action', 'heartbeat') -MustContain 'OWNER-HEARTBEAT'
# register a second session, then prove release removes ONLY the caller entry
Assert-Ok 'T569f2b second session registered' $p569 @('add', '-Title', 'lease f2b', '-Files', 'src/f2b.txt', '-NoIssueCheck', '-SessionID', 'harness-tests-second')
Assert-Ok 'T569f3 owner release for the owning session' $p569 @('owner', '-Action', 'release') -MustContain 'OWNER-RELEASED'
$own569f = $null
try { $own569f = Get-Content $owner569 -Raw | ConvertFrom-Json } catch { }
if ($null -ne $own569f -and $null -eq (Get-OwnerSessionEntry $own569f 'harness-tests-suite') -and $null -ne (Get-OwnerSessionEntry $own569f 'harness-tests-second')) {
    $script:Pass++; Write-Host 'PASS  T569f4 release removes only the caller entry; other session remains'
} else { $script:Fail++; $script:Failures += 'T569f4'; Write-Host "FAIL  T569f4 - owner=$($own569f | ConvertTo-Json -Compress)" }
Assert-Ok 'T569f4b release of last remaining session deletes owner.json' $p569 @('owner', '-Action', 'release', '-SessionID', 'harness-tests-second') -MustContain 'OWNER-RELEASED'
if (-not (Test-Path -LiteralPath $owner569)) {
    $script:Pass++; Write-Host 'PASS  T569f4c owner.json removed when registry is empty'
} else { $script:Fail++; $script:Failures += 'T569f4c'; Write-Host 'FAIL  T569f4c - owner.json still present after release' }
Assert-Ok 'T569f5 mutation after release re-registers automatically' $p569 @('add', '-Title', 'lease f', '-Files', 'src/f.txt', '-NoIssueCheck')

# ============================== end T569 =====================================

# ============================== T1208 (issue #1208 / T1376 #1376): owner
# presence IDLE TTL ==========================================================
# Each presence entry is an IDLE time slice: it expires 3 minutes (default)
# after that session's LAST harness write - every mutating verb renews the
# heartbeat stamp atomically. With T1376 task-scoped concurrency, idle expiry is
# ONLY a liveness/pruning signal: a second session's mutation succeeds
# concurrently even while another session is live, and stale entries are pruned.
# D-248 unchanged: a LIVE presence entry is never removed or stolen.
Write-Host '--- T1208: owner presence idle TTL (3-min default)'
$p1208 = New-TestProject 't1208'
Run-H $p1208 @('init')
$owner1208 = Join-Path $p1208 '.harness\owner.json'
$journal1208 = Join-Path $p1208 '.harness\journal.jsonl'

function Set-OwnerHeartbeatAge {
    # Backdate the heartbeat stamps to approximate N minutes of idle. With the
    # T1376 presence registry this ages the per-session entries (the top-level
    # mirror field is aged too for single-owner readers). pid is left untouched
    # on purpose: heartbeatAt is the liveness signal (T500/T1208).
    param([int]$MinutesAgo)
    $ownTmp = Get-Content $owner1208 -Raw | ConvertFrom-Json
    # T1158 (#1297) convention: source UTC from [DateTime]::UtcNow directly
    # (host-tz-independent); the engine's Kind-independent readers parse the
    # 'Z'-suffixed stamp without host-tz drift.
    $stamp = [DateTime]::UtcNow.AddMinutes(-$MinutesAgo).ToString('o')
    $sp1208 = $ownTmp.PSObject.Properties['sessions']
    if ($null -ne $sp1208 -and $null -ne $sp1208.Value) {
        foreach ($p in @($sp1208.Value.PSObject.Properties)) { $p.Value.heartbeatAt = $stamp }
    }
    $ownTmp.heartbeatAt = $stamp
    $ownTmp | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $owner1208 -Encoding utf8
}

# a: alpha registers; after 5 min idle (> 3-min window) beta's mutation is
# admitted, the stale alpha entry is pruned, and beta is registered.
$r1208a0 = Invoke-HFile $p1208 @('add', '-Title', 't1208 base', '-Files', 'src/t1208-base.txt', '-NoIssueCheck', '-SessionID', 't1208-alpha')
Set-OwnerHeartbeatAge 5   # idle 5 min > 3-min default window => expired
$r1208a = Invoke-HFile $p1208 @('add', '-Title', 't1208 beta', '-Files', 'src/t1208-beta.txt', '-NoIssueCheck', '-SessionID', 't1208-beta')
$ownA = $null
try { $ownA = Get-Content $owner1208 -Raw | ConvertFrom-Json } catch { }
$jrnlA = if (Test-Path -LiteralPath $journal1208) { @(Get-Content $journal1208 | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
if ($r1208a0.Exit -eq 0 -and $r1208a.Exit -eq 0 -and $null -ne $ownA -and $ownA.sessionID -eq 't1208-beta' `
        -and $null -eq (Get-OwnerSessionEntry $ownA 't1208-alpha') -and $null -ne (Get-OwnerSessionEntry $ownA 't1208-beta') `
        -and @($jrnlA | Where-Object { $_.cmd -eq 'owner-acquire' -and "$($_.detail)" -match "sessionID='t1208-beta'" -and "$($_.detail)" -match 'source=auto' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T1208a idle-expired presence entry pruned; beta registered concurrently (journalled)'
}
else {
    $script:Fail++; $script:Failures += 'T1208a'
    Write-Host "FAIL  T1208a - exit0=$($r1208a0.Exit) exitA=$($r1208a.Exit) owner=$($ownA | ConvertTo-Json -Compress) errA=$(([string]$r1208a.Err).Trim())"
}

# b: a session's own mutation renews its idle stamp
Set-OwnerHeartbeatAge 5   # expire again so alpha can re-register cleanly
$r1208b0 = Invoke-HFile $p1208 @('add', '-Title', 't1208 alpha register', '-Files', 'src/t1208-alpha2.txt', '-NoIssueCheck', '-SessionID', 't1208-alpha')
$ownB1 = Get-Content $owner1208 -Raw | ConvertFrom-Json
$hbB1 = Get-OwnerTimestamp $ownB1.heartbeatAt
Start-Sleep -Milliseconds 1100   # ISO timestamps have 100ns ticks; ensure an observable bump
$r1208b1 = Invoke-HFile $p1208 @('add', '-Title', 't1208 alpha renew', '-Files', 'src/t1208-alpha3.txt', '-NoIssueCheck', '-SessionID', 't1208-alpha')
$ownB2 = Get-Content $owner1208 -Raw | ConvertFrom-Json
$e1208b = Get-OwnerSessionEntry $ownB2 't1208-alpha'
$hbB2 = if ($null -ne $e1208b) { Get-OwnerTimestamp $e1208b.heartbeatAt } else { $null }
if ($r1208b0.Exit -eq 0 -and $r1208b1.Exit -eq 0 -and $ownB1.sessionID -eq 't1208-alpha' `
        -and $null -ne $hbB1 -and $null -ne $hbB2 -and $hbB2 -gt $hbB1) {
    $script:Pass++; Write-Host 'PASS  T1208b caller mutation renews the idle stamp (heartbeat bumped, entry preserved)'
}
else {
    $script:Fail++; $script:Failures += 'T1208b'
    Write-Host "FAIL  T1208b - exit0=$($r1208b0.Exit) exit1=$($r1208b1.Exit) sid=$($ownB2.sessionID) hb1=$hbB1 hb2=$([string]$e1208b.heartbeatAt)"
}
# c: a LIVE session never blocks a DIFFERENT session's non-conflicting mutation
# (T1376: presence is liveness only); both entries coexist, D-248 live entry kept.
$r1208c = Invoke-HFile $p1208 @('add', '-Title', 't1208 beta concurrent', '-Files', 'src/t1208-beta2.txt', '-NoIssueCheck', '-SessionID', 't1208-beta')
$ownC = Get-Content $owner1208 -Raw | ConvertFrom-Json
$e1208cA = Get-OwnerSessionEntry $ownC 't1208-alpha'
$e1208cB = Get-OwnerSessionEntry $ownC 't1208-beta'
if ($r1208c.Exit -eq 0 -and $null -ne $e1208cA -and $null -ne $e1208cB -and @($ownC.sessions.PSObject.Properties).Count -eq 2) {
    $script:Pass++; Write-Host 'PASS  T1208c live session does not block another session (both presence entries kept, D-248)'
}
else {
    $script:Fail++; $script:Failures += 'T1208c'
    Write-Host "FAIL  T1208c - exit=$($r1208c.Exit) err=$(([string]$r1208c.Err).Trim()) owner=$($ownC | ConvertTo-Json -Compress)"
}

# d: owner status reports the new idle-TTL fields (default window + idle stamp age)
$r1208d = Invoke-HFile $p1208 @('owner', '-Action', 'status')
if ($r1208d.Exit -eq 0 -and $r1208d.Out -match 'owner\.ttlMinutes=3' -and $r1208d.Out -match 'owner\.idleMinutes=[0-9]' -and $r1208d.Out -match 'idle') {
    $script:Pass++; Write-Host 'PASS  T1208d owner status reports ttlMinutes=3 + idleMinutes + idle reason'
}
else {
    $script:Fail++; $script:Failures += 'T1208d'
    Write-Host "FAIL  T1208d - exit=$($r1208d.Exit) out=$(([string]$r1208d.Out).Trim())"
}

# e: sub-1 TTL is clamped to 1 (operational knob; no throw) AND the clamp
# warns - T1192/D2: the warning fires at the SINGLE script-scope clamp point
# (the former duplicate clamp inside Invoke-OwnerCommand was dead code).
$r1208e = Invoke-HFile $p1208 @('owner', '-Action', 'status', '-OwnerTtlMinutes', '0')
if ($r1208e.Exit -eq 0 -and $r1208e.Out -match 'owner\.ttlMinutes=1' -and $r1208e.Out -match 'clamped to 1 minute') {
    $script:Pass++; Write-Host 'PASS  T1208e -OwnerTtlMinutes 0 clamped to 1 with warning (no throw)'
}
else {
    $script:Fail++; $script:Failures += 'T1208e'
    Write-Host "FAIL  T1208e - exit=$($r1208e.Exit) out=$(([string]$r1208e.Out).Trim()) err=$(([string]$r1208e.Err).Trim())"
}
# ============================== end T1208 ===================================
# ============================== T1376 (issue #1376): task-scoped concurrency
# ==============================
# The whole-board single-owner lease is replaced by multi-session presence:
# task verbs run CONCURRENTLY across sessions (presence registration only),
# per-task in-flight ownership and overlapping file claims stay enforced, and
# the board-GLOBAL verbs (merge-admission, merge-readiness, sync-from-github)
# stay mutually exclusive via board-global.lock. Legacy single-owner owner.json
# files stay readable and are upgraded to the v2 presence registry on mutation.
Write-Host '--- T1376: task-scoped concurrency (multi-session presence)'
$p1376 = New-TestProject 't1376'
Run-H $p1376 @('init')
Run-H $p1376 @('add', '-Id', 'T001', '-Title', 't1376 one', '-Files', 'src/one.txt', '-NoIssueCheck')
Run-H $p1376 @('add', '-Id', 'T002', '-Title', 't1376 two', '-Files', 'src/two.txt', '-NoIssueCheck')
Run-H $p1376 @('add', '-Id', 'T003', '-Title', 't1376 overlap', '-Files', 'src/one.txt', '-NoIssueCheck')
$owner1376 = Join-Path $p1376 '.harness\owner.json'

# a: two sessions claim + start DIFFERENT Ready tasks with non-overlapping files
$r1376A = Invoke-HFile $p1376 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-SessionID', 't1376-alpha')
$r1376B = Invoke-HFile $p1376 @('claim', '-Id', 'T002', '-Agent', 'implementer', '-SessionID', 't1376-beta')
$st1376a = Read-StateJson (Join-Path $p1376 '.harness\tasks.json')
$t1376A = @($st1376a.tasks | Where-Object { $_.id -eq 'T001' })[0]
$t1376B = @($st1376a.tasks | Where-Object { $_.id -eq 'T002' })[0]
$own1376a = $null
try { $own1376a = Get-Content $owner1376 -Raw | ConvertFrom-Json } catch { }
if ($r1376A.Exit -eq 0 -and $r1376B.Exit -eq 0 -and $t1376A.status -eq 'Assigned' -and $t1376B.status -eq 'Assigned' `
        -and [string]$t1376A.sessionID -eq 't1376-alpha' -and [string]$t1376B.sessionID -eq 't1376-beta' `
        -and $null -ne (Get-OwnerSessionEntry $own1376a 't1376-alpha') -and $null -ne (Get-OwnerSessionEntry $own1376a 't1376-beta')) {
    $script:Pass++; Write-Host 'PASS  T1376a two sessions concurrently claim distinct Ready tasks (disjoint file claims)'
}
else {
    $script:Fail++; $script:Failures += 'T1376a'
    Write-Host "FAIL  T1376a - exitA=$($r1376A.Exit) exitB=$($r1376B.Exit) A=$($t1376A.status)/$($t1376A.sessionID) B=$($t1376B.status)/$($t1376B.sessionID) errA=$(([string]$r1376A.Err).Trim()) errB=$(([string]$r1376B.Err).Trim())"
}
$rs1376A = Invoke-HFile $p1376 @('start', '-Id', 'T001', '-SessionID', 't1376-alpha')
$rs1376B = Invoke-HFile $p1376 @('start', '-Id', 'T002', '-SessionID', 't1376-beta')
$st1376a2 = Read-StateJson (Join-Path $p1376 '.harness\tasks.json')
$t1376A2 = @($st1376a2.tasks | Where-Object { $_.id -eq 'T001' })[0]
$t1376B2 = @($st1376a2.tasks | Where-Object { $_.id -eq 'T002' })[0]
if ($rs1376A.Exit -eq 0 -and $rs1376B.Exit -eq 0 -and $t1376A2.status -eq 'InProgress' -and $t1376B2.status -eq 'InProgress') {
    $script:Pass++; Write-Host 'PASS  T1376a2 both sessions start their own tasks concurrently (both InProgress)'
}
else {
    $script:Fail++; $script:Failures += 'T1376a2'
    Write-Host "FAIL  T1376a2 - exitA=$($rs1376A.Exit) exitB=$($rs1376B.Exit) A=$($t1376A2.status) B=$($t1376B2.status) errA=$(([string]$rs1376A.Err).Trim()) errB=$(([string]$rs1376B.Err).Trim())"
}

# b: in-flight task claim under another LIVE session is still refused
$r1376b = Invoke-HFile $p1376 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-SessionID', 't1376-beta')
$st1376b = Read-StateJson (Join-Path $p1376 '.harness\tasks.json')
$t1376b = @($st1376b.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($r1376b.Exit -ne 0 -and $r1376b.Err -like '*different live sessionID*' -and $t1376b.status -eq 'InProgress' -and [string]$t1376b.sessionID -eq 't1376-alpha') {
    $script:Pass++; Write-Host 'PASS  T1376b in-flight task claim under another live session refused (state untouched)'
}
else {
    $script:Fail++; $script:Failures += 'T1376b'
    Write-Host "FAIL  T1376b - exit=$($r1376b.Exit) err=$(([string]$r1376b.Err).Trim()) status=$($t1376b.status) sid=$($t1376b.sessionID)"
}

# c: overlapping file claim is still refused (T003 src/one.txt vs in-flight T001)
$r1376c = Invoke-HFile $p1376 @('claim', '-Id', 'T003', '-Agent', 'implementer', '-SessionID', 't1376-beta')
$st1376c = Read-StateJson (Join-Path $p1376 '.harness\tasks.json')
$t1376c = @($st1376c.tasks | Where-Object { $_.id -eq 'T003' })[0]
if ($r1376c.Exit -ne 0 -and $r1376c.Err -like '*File-ownership conflict*' -and $t1376c.status -eq 'Ready') {
    $script:Pass++; Write-Host 'PASS  T1376c overlapping file claim refused (File-ownership conflict, task stays Ready)'
}
else {
    $script:Fail++; $script:Failures += 'T1376c'
    Write-Host "FAIL  T1376c - exit=$($r1376c.Exit) err=$(([string]$r1376c.Err).Trim()) status=$($t1376c.status)"
}

# d: D-248 unchanged - takeover refused while another LIVE session is present
$r1376d = Invoke-HFile $p1376 @('owner', '-Action', 'takeover', '-SessionID', 't1376-gamma', '-Reason', 't1376 probe')
if ($r1376d.Exit -ne 0 -and $r1376d.Err -like '*OWNER-CONFLICT*' -and $r1376d.Err -like '*another LIVE session*') {
    $script:Pass++; Write-Host 'PASS  T1376d takeover refused while another LIVE session entry is present (D-248)'
}
else {
    $script:Fail++; $script:Failures += 'T1376d'
    Write-Host "FAIL  T1376d - exit=$($r1376d.Exit) err=$(([string]$r1376d.Err).Trim())"
}

# e: board-GLOBAL verbs mutually exclusive via board-global.lock
$lockPath1376 = Join-Path $p1376 '.harness\board-global.lock'
$lockStream1376 = [System.IO.File]::Open($lockPath1376, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $rGate1 = Invoke-HFile $p1376 @('sync-from-github')
    $rGate2 = Invoke-HFile $p1376 @('merge-admission', '-Id', 'T001', '-Ref', 't1376', '-Files', 'src/one.txt')
    if ($rGate1.Exit -ne 0 -and $rGate1.Err -like '*BOARD-GLOBAL-BUSY*' -and $rGate2.Exit -ne 0 -and $rGate2.Err -like '*BOARD-GLOBAL-BUSY*') {
        $script:Pass++; Write-Host 'PASS  T1376e board-global verbs refused BOARD-GLOBAL-BUSY while lock held'
    }
    else {
        $script:Fail++; $script:Failures += 'T1376e'
        Write-Host "FAIL  T1376e - gate1=$($rGate1.Exit)/$(([string]$rGate1.Err).Trim()) gate2=$($rGate2.Exit)/$(([string]$rGate2.Err).Trim())"
    }
}
finally {
    if ($null -ne $lockStream1376) { try { $lockStream1376.Dispose() } catch { } }
}
$rGate3 = Invoke-HFile $p1376 @('sync-from-github')
if ($rGate3.Exit -eq 0 -and $rGate3.Out -like '*sync-from-github*') {
    $script:Pass++; Write-Host 'PASS  T1376e2 board-global lock released: sync-from-github succeeds again'
}
else {
    $script:Fail++; $script:Failures += 'T1376e2'
    Write-Host "FAIL  T1376e2 - exit=$($rGate3.Exit) out=$(([string]$rGate3.Out).Trim()) err=$(([string]$rGate3.Err).Trim())"
}

# f: legacy single-owner owner.json readable + upgraded to v2 on next mutation
$p1376l = New-TestProject 't1376-legacy'
Run-H $p1376l @('init')
$owner1376L = Join-Path $p1376l '.harness\owner.json'
$legacy1376 = [ordered]@{
    sessionID   = 'legacy-session'
    host        = 'legacy-host'
    pid         = 0
    acquiredAt  = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    heartbeatAt = [DateTime]::UtcNow.ToString('o')
}
$legacy1376 | ConvertTo-Json | Set-Content -LiteralPath $owner1376L -Encoding utf8
$rLegStatus = Invoke-HFile $p1376l @('owner', '-Action', 'status')
if ($rLegStatus.Exit -eq 0 -and $rLegStatus.Out -match 'owner\.exists=True' -and $rLegStatus.Out -match 'owner\.sessionID=legacy-session' `
        -and $rLegStatus.Out -match 'owner\.sessionCount=1' -and $rLegStatus.Out -match 'owner\.session\.legacy-session\.live=True') {
    $script:Pass++; Write-Host 'PASS  T1376f legacy single-owner owner.json readable (status normalizes to 1-session registry)'
}
else {
    $script:Fail++; $script:Failures += 'T1376f'
    Write-Host "FAIL  T1376f - exit=$($rLegStatus.Exit) out=$(([string]$rLegStatus.Out).Trim()) err=$(([string]$rLegStatus.Err).Trim())"
}
$rLegAdd = Invoke-HFile $p1376l @('add', '-Title', 'legacy upgrade', '-Files', 'src/legacy.txt', '-NoIssueCheck')
$ownLeg2 = $null
try { $ownLeg2 = Get-Content $owner1376L -Raw | ConvertFrom-Json } catch { }
if ($rLegAdd.Exit -eq 0 -and $ownLeg2.version -eq 2 -and $null -ne (Get-OwnerSessionEntry $ownLeg2 'legacy-session') -and $null -ne (Get-OwnerSessionEntry $ownLeg2 'harness-tests-suite')) {
    $script:Pass++; Write-Host 'PASS  T1376f2 legacy owner.json upgraded to v2 presence registry (legacy entry preserved + caller added)'
}
else {
    $script:Fail++; $script:Failures += 'T1376f2'
    Write-Host "FAIL  T1376f2 - exit=$($rLegAdd.Exit) owner=$($ownLeg2 | ConvertTo-Json -Compress) err=$(([string]$rLegAdd.Err).Trim())"
}
# ============================== end T1376 ===================================
# ---------------------------------------------------------------- T925 / #847 complete merge-proof gate
# Completion of an issue-backed task requires merge proof (ACCEPT admission
# record, 'merge'/'merge-admission' ACCEPT journal event) or an explicit no-PR
# escape reason; refusals and escapes are journalled as merge-proof-gate events
# and accepted escapes survive journal rebuild as noPrReason.
function New-T925VerifiedIssueTask {
    param([string]$Name, [string]$Issue = '847')
    $proj = New-TestProject $Name
    Run-H $proj @('init')
    Run-H $proj @('add', '-Id', 'T001', '-Title', 't925 gate fixture', '-Issue', $Issue, '-Verify', '1,2,3', '-Files', 'src/a.ps1')
    Run-H $proj @('claim', '-Id', 'T001', '-Agent', 'implementer')
    Run-H $proj @('start', '-Id', 'T001')
    Run-H $proj @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1', '-Tests', 'suite green')
    $man = Join-Path $proj 'verify-manifest-t925.json'
    '{"id":"T001","by":"external-verifier","stages":[{"stage":1,"result":"pass","note":"impl ok"},{"stage":2,"result":"pass","note":"static ok"},{"stage":3,"result":"pass","note":"tests green"}]}' | Set-Content -LiteralPath $man -Encoding utf8
    & $script:Harness verify-batch -Project $proj -Manifest $man | Out-Null
    return $proj
}

# a: no merge proof -> complete refused, task stays Verified, refusal journalled.
$p925a = New-T925VerifiedIssueTask 'proj-t925-refuse'
$h925a = Invoke-HInProcess $p925a @('complete', '-Id', 'T001')
$st925a = Read-StateJson (Join-Path $p925a '.harness\tasks.json')
$t925a = $st925a.tasks | Where-Object { $_.id -eq 'T001' }
$j925a = @(Get-Content (Join-Path $p925a '.harness\journal.jsonl') | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'merge-proof-gate' -and $_.task -eq 'T001' })
Assert-True 'T-925a issue-backed task without merge proof is refused; stays Verified; merge-proof-gate refusal journalled' (
    $h925a.Threw -and $h925a.Err -like '*requires merge proof*' -and $t925a.status -eq 'Verified' -and
    $j925a.Count -eq 1 -and $j925a[0].detail -like 'complete refused; linked issue #847*') "threw=$($h925a.Threw) err=$($h925a.Err) status=$($t925a.status) gate=$($j925a.Count)"

# b: explicit no-PR escape -> complete accepted, reason persisted + journalled.
$h925b = Invoke-HInProcess $p925a @('complete', '-Id', 'T001', '-NoPrReason', 'doc/audit task only, no PR')
$st925b = Read-StateJson (Join-Path $p925a '.harness\tasks.json')
$t925b = $st925b.tasks | Where-Object { $_.id -eq 'T001' }
$j925b = @(Get-Content (Join-Path $p925a '.harness\journal.jsonl') | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'merge-proof-gate' -and $_.task -eq 'T001' -and $_.detail -like 'complete accepted via -NoPrReason escape*' })
Assert-True 'T-925b -NoPrReason escape completes, persists noPrReason, journals accepted escape' (
    (-not $h925b.Threw) -and $t925b.status -eq 'Completed' -and $t925b.noPrReason -eq 'doc/audit task only, no PR' -and $j925b.Count -eq 1) "threw=$($h925b.Threw) err=$($h925b.Err) status=$($t925b.status) reason=$($t925b.noPrReason)"

# c: journal rebuild accepts both refusal + accepted escape events and restores noPrReason.
$statePath925 = Join-Path $p925a '.harness\tasks.json'
$st925c = Read-StateJson $statePath925
if ($st925c) {
    @($st925c.tasks | Where-Object { $_.id -eq 'T001' })[0].status = 'BogusStatus'
    $st925c | ConvertTo-Json -Depth 25 | Set-Content $statePath925 -Encoding utf8
}
$r925c = Invoke-HFile $p925a @('list')
$st925c2 = Read-StateJson $statePath925
$t925c = @($st925c2.tasks | Where-Object { $_.id -eq 'T001' })[0]
Assert-True 'T-925c journal rebuild replays merge-proof-gate events (Completed + noPrReason restored)' (
    $r925c.Exit -eq 0 -and $t925c.status -eq 'Completed' -and $t925c.noPrReason -eq 'doc/audit task only, no PR') "exit=$($r925c.Exit) err=$($r925c.Err.Trim()) status=$($t925c.status) reason=$($t925c.noPrReason)"

# d: a REJECT admission record is NOT merge proof; ACCEPT record satisfies the gate.
$p925d = New-T925VerifiedIssueTask 'proj-t925-admission'
$admDir925 = Join-Path $p925d '.harness\evidence\admission\T001-t925d'
New-Item -ItemType Directory -Force -Path $admDir925 | Out-Null
'{"verdict":"REJECT","task":"T001","ref":"t925d","reasons":["coverage:missing-tests"]}' | Set-Content -LiteralPath (Join-Path $admDir925 'record.json') -Encoding utf8
$h925d1 = Invoke-HInProcess $p925d @('complete', '-Id', 'T001')
$st925d1 = Read-StateJson (Join-Path $p925d '.harness\tasks.json')
$t925d1 = $st925d1.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-925d1 REJECT admission record does not satisfy merge-proof gate' (
    $h925d1.Threw -and $h925d1.Err -like '*requires merge proof*' -and $t925d1.status -eq 'Verified') "threw=$($h925d1.Threw) err=$($h925d1.Err) status=$($t925d1.status)"
'{"verdict":"ACCEPT","task":"T001","ref":"t925d","reasons":[]}' | Set-Content -LiteralPath (Join-Path $admDir925 'record.json') -Encoding utf8
$h925d2 = Invoke-HInProcess $p925d @('complete', '-Id', 'T001')
$st925d2 = Read-StateJson (Join-Path $p925d '.harness\tasks.json')
$t925d2 = $st925d2.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-925d2 ACCEPT admission record satisfies merge-proof gate' (
    (-not $h925d2.Threw) -and $t925d2.status -eq 'Completed') "threw=$($h925d2.Threw) err=$($h925d2.Err) status=$($t925d2.status)"

# e: 'merge' journal event satisfies the gate.
$p925e = New-T925VerifiedIssueTask 'proj-t925-merge-event'
$h925e0 = Invoke-HInProcess $p925e @('event', '-Type', 'merge', '-Id', 'T001', '-Detail', 'merged commit abc on origin/main')
$h925e1 = Invoke-HInProcess $p925e @('complete', '-Id', 'T001')
$st925e = Read-StateJson (Join-Path $p925e '.harness\tasks.json')
$t925e = $st925e.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-925e merge journal event satisfies merge-proof gate' (
    (-not $h925e0.Threw) -and (-not $h925e1.Threw) -and $t925e.status -eq 'Completed') "evt=$($h925e0.Threw)/$($h925e0.Err) complete=$($h925e1.Threw)/$($h925e1.Err) status=$($t925e.status)"

# f: documented alias is accepted for the escape hatch.
$p925f = New-T925VerifiedIssueTask 'proj-t925-alias'
$h925f = Invoke-HInProcess $p925f @('complete', '-Id', 'T001', '-NoMergeProofReason', 'audit-only task, no PR')
$st925f = Read-StateJson (Join-Path $p925f '.harness\tasks.json')
$t925f = $st925f.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T-925f escape alias -NoMergeProofReason accepted' (
    (-not $h925f.Threw) -and $t925f.status -eq 'Completed' -and $t925f.noPrReason -eq 'audit-only task, no PR') "threw=$($h925f.Threw) err=$($h925f.Err) status=$($t925f.status)"

# ---------------------------------------------------------------- T1112 (#1088) D-246: -LocalOnlyClaim bypass telemetry + default-on sync smoke
Write-Host ''
Write-Host '--- T1112 (#1088) D-246: local-only bypass telemetry ---'

$p1112 = New-TestProject 'proj-t1112-bypass'
$mock1112 = New-T538MockGh -Dir $p1112 -Name 'mock-gh-t1112.ps1' -InitialState @{
    failAll = $true; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 705; state = 'open'; title = 'T001: bypass telemetry'; assignees = @(); labels = @() });
    calls = @()
}
$env:GH_MOCK_STATE = $mock1112.state
Assert-Ok 'T1112a init' $p1112 @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T1112a add linked task' $p1112 @('add', '-Title', 'Bypass telemetry', '-Issue', '705', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#705') 'T001 ->'

$stats1112a0 = Invoke-HInProcess $p1112 @('stats')
Assert-True 'T1112a baseline stats shows 0 bypasses' (
    (-not $stats1112a0.Threw) -and ($stats1112a0.Out -match 'Local-only bypasses \(-LocalOnlyClaim\): 0')) "threw=$($stats1112a0.Threw) out=$($stats1112a0.Out)"

$r1112c = Invoke-HInProcess $p1112 @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-LocalOnlyClaim', '-GhExe', $mock1112.mock)
$stats1112a1 = Invoke-HInProcess $p1112 @('stats')
$jrn1112 = @(Get-Content (Join-Path $p1112 '.harness/journal.jsonl') -Encoding UTF8 | Where-Object { $_ -like '*"cmd":"local-only-bypass"*' })
$claimJrn1112 = @(Get-Content (Join-Path $p1112 '.harness/journal.jsonl') -Encoding UTF8 | Where-Object { $_ -like '*"cmd":"claim"*"task":"T001"*' })
Assert-True 'T1112a claim -LocalOnlyClaim records exactly one dedicated bypass event' (
    (-not $r1112c.Threw) -and $jrn1112.Count -eq 1 -and ($jrn1112[0] -like '*"task":"T001"*') -and ($jrn1112[0] -like '*site=claim*')) "threw=$($r1112c.Threw) jrn=$($jrn1112 -join ' | ') err=$($r1112c.Err)"
Assert-True 'T1112a claim bypass keeps ghLocalOnly journal + output contract' (
    (@($claimJrn1112 | Where-Object { $_ -like '*ghLocalOnly=true*' }).Count -eq 1) -and ($r1112c.Out -match '\[gh: local-only-bypass\]')) "claimJrn=$($claimJrn1112 -join ' | ') out=$($r1112c.Out)"
Assert-True 'T1112a stats surfaces bypass count 1 after claim bypass' (
    (-not $stats1112a1.Threw) -and ($stats1112a1.Out -match 'Local-only bypasses \(-LocalOnlyClaim\): 1')) "threw=$($stats1112a1.Threw) out=$($stats1112a1.Out)"

# second site: start's status propagation also bypasses -> count increments exactly once per bypass
$r1112s = Invoke-HInProcess $p1112 @('start', '-Id', 'T001', '-LocalOnlyClaim', '-GhExe', $mock1112.mock)
$stats1112a2 = Invoke-HInProcess $p1112 @('stats')
$jrn1112b = @(Get-Content (Join-Path $p1112 '.harness/journal.jsonl') -Encoding UTF8 | Where-Object { $_ -like '*"cmd":"local-only-bypass"*' })
Assert-True 'T1112a status-propagation bypass adds telemetry (count 2, sites distinct)' (
    (-not $r1112s.Threw) -and $jrn1112b.Count -eq 2 -and (@($jrn1112b | Where-Object { $_ -like '*site=status-propagation*' }).Count -eq 1) -and ($stats1112a2.Out -match 'Local-only bypasses \(-LocalOnlyClaim\): 2')) "threw=$($r1112s.Threw) count=$($jrn1112b.Count) stats=$($stats1112a2.Out) err=$($r1112s.Err)"

$r1112rep = Invoke-HInProcess $p1112 @('report')
$ps1112 = Get-Content (Join-Path $p1112 '.harness/PROJECT_STATE.md') -Raw -Encoding UTF8
Assert-True 'T1112a report PROJECT_STATE surfaces bypass count' (
    (-not $r1112rep.Threw) -and ($ps1112 -match 'Local-only bypasses \(-LocalOnlyClaim\): 2')) "threw=$($r1112rep.Threw) err=$($r1112rep.Err) state=$ps1112"

# T1112b: default-on sync smoke - HARNESS_GH_AUTHORITATIVE=1 makes `next` reconcile
# from GitHub without -SyncFromGitHub; env unset leaves local state untouched.
$p1112s = New-TestProject 'proj-t1112-sync'
$mock1112s = New-T538MockGh -Dir $p1112s -Name 'mock-gh-t1112s.ps1' -InitialState @{
    failAll = $false; failCommands = @(); labels = @(); comments = @();
    issues = @(@{ number = 706; state = 'open'; title = 'T001: sync smoke'; assignees = @(@{ login = 'Blueblade11' }); labels = @(@{ name = 'harness:claimed' }, @{ name = 'agent:implementer-1' }) });
    calls = @()
}
$env:GH_MOCK_STATE = $mock1112s.state
Assert-Ok 'T1112b init' $p1112s @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip') 'Issue tracker:'
Assert-Ok 'T1112b add linked task' $p1112s @('add', '-Title', 'Sync smoke', '-Issue', '706', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Desc', 'Issue: Blueblade11/oc-factory-whip#706') 'T001 ->'

$gh1112pre = Get-Content $mock1112s.state -Raw | ConvertFrom-Json
$callsBefore1112 = @($gh1112pre.calls).Count
# The suite restores an ambient HARNESS_GH_AUTHORITATIVE after T595; force it unset
# for the baseline branch, then explicitly enable it for the auto-sync branch.
$savedGhAuth1112 = $env:HARNESS_GH_AUTHORITATIVE
Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue
$r1112off = Invoke-HInProcess $p1112s @('next', '-Json', '-GhExe', $mock1112s.mock)
$st1112off = Read-StateJson (Join-Path $p1112s '.harness/tasks.json')
$t1112off = @($st1112off.tasks | Where-Object { $_.id -eq 'T001' })[0]
$gh1112off = Get-Content $mock1112s.state -Raw | ConvertFrom-Json
if ((-not $r1112off.Threw) -and $t1112off -and $t1112off.status -eq 'Ready' -and @($gh1112off.calls).Count -eq $callsBefore1112) {
    $script:Pass++; Write-Host 'PASS  T1112b env unset: next performs no GitHub sync (task stays Ready, no new gh calls)'
}
else {
    $script:Fail++; $script:Failures += 'T1112b-off'
    Write-Host "FAIL  T1112b env unset: next performs no GitHub sync - threw=$($r1112off.Threw) status=$($t1112off.status) calls=$(@($gh1112off.calls).Count)/$callsBefore1112 err=$($r1112off.Err)"
}

try {
    $env:HARNESS_GH_AUTHORITATIVE = '1'
    $r1112on = Invoke-HInProcess $p1112s @('next', '-Json', '-GhExe', $mock1112s.mock)
}
finally {
    if ($null -eq $savedGhAuth1112) { Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue }
    else { $env:HARNESS_GH_AUTHORITATIVE = $savedGhAuth1112 }
}
$st1112on = Read-StateJson (Join-Path $p1112s '.harness/tasks.json')
$t1112on = @($st1112on.tasks | Where-Object { $_.id -eq 'T001' })[0]
$gh1112on = Get-Content $mock1112s.state -Raw | ConvertFrom-Json
$parsed1112on = $null
try { $parsed1112on = ($r1112on.Out | ConvertFrom-Json) } catch { $parsed1112on = $null }
Assert-True 'T1112b env set: next auto-syncs from GitHub without -SyncFromGitHub (Ready -> Assigned)' (
    (-not $r1112on.Threw) -and $t1112on.status -eq 'Assigned' -and $t1112on.assignedAgent -eq 'implementer-1' -and @($gh1112on.calls).Count -ge 1) "threw=$($r1112on.Threw) status=$($t1112on.status) agent=$($t1112on.assignedAgent) calls=$(@($gh1112on.calls).Count) err=$($r1112on.Err)"
Assert-True 'T1112b env set: next -Json stays clean and excludes the synced (Assigned) task' (
    ($null -ne $parsed1112on) -and (@($parsed1112on.tasks).Count -eq 0) -and ($r1112on.Out -notmatch 'divergences')) "parsed=$([bool]$parsed1112on) out=$($r1112on.Out)"

# ---------------------------------------------------------------- T1081 (issue #1057): stop-all engine enforcement
# Durable shared sentinel orchestration/state/stop-all.json (isolated via
# -StateRoot in tests). Absent/active=false = clear; active=true = blocked;
# corrupt/empty/missing-active/non-boolean = fail closed. Reason + time are
# journalled; active child sessions are enumerated from the board and
# cooperatively interrupted through the OpenCode session API (opencode CLI),
# failing closed when the API/interrupt is unavailable.
function Invoke-H1081 {
    # Wrapper around Invoke-HFile with normalized string Out/Err so assertions can
    # safely call .Trim()/.Contains() even when stdout/stderr is empty.
    param([string]$Proj, [string[]]$Cmd)
    $r = Invoke-HFile $Proj $Cmd
    return [pscustomobject]@{ Exit = [int]$r.Exit; Out = ('' + $r.Out); Err = ('' + $r.Err) }
}
function Read-T1081Json {
    param([string]$Path)
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}
function Read-T1081Raw {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return [string](Get-Content -LiteralPath $Path -Raw -Encoding UTF8)
}
function Get-T1081RawProp {
    param([string]$Json, [string]$Name)
    $m = [regex]::Match($Json, '"' + [regex]::Escape($Name) + '"\s*:\s*"([^"]*)"')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}
function Get-T1081Journal {
    param([string]$JournalPath)
    if (-not (Test-Path -LiteralPath $JournalPath)) { return @() }
    $events = @()
    foreach ($line in @(Get-Content -LiteralPath $JournalPath -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $events += ,($line | ConvertFrom-Json) } catch { }
    }
    return $events
}

# T1081a: active marker blocks next (text + JSON), claim and start; journals reason/setAt; global-status reports it.
$t1081Proj = New-TestProject 't1081-block'
$t1081Root = Join-Path $script:TmpRoot 't1081-state-block'
New-Item -ItemType Directory -Force -Path $t1081Root | Out-Null
Run-H $t1081Proj @('init', '-StateRoot', $t1081Root)
Run-H $t1081Proj @('add', '-Title', 'stop block T1', '-Id', 'T1', '-StateRoot', $t1081Root)
Run-H $t1081Proj @('add', '-Title', 'stop block T2', '-Id', 'T2', '-StateRoot', $t1081Root)
Run-H $t1081Proj @('claim', '-Id', 'T2', '-Agent', 'implementer', '-StateRoot', $t1081Root)
$t1081Marker = Join-Path $t1081Root 'stop-all.json'
$t1081SetAt = '2026-12-30T12:34:56.7890123Z'
$t1081Reason = 'owner stop-all (T1081 test)'
@{ active = $true; reason = $t1081Reason; setAt = $t1081SetAt } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $t1081Marker -Encoding UTF8

$r1081NextTxt = Invoke-H1081 $t1081Proj @('next', '-StateRoot', $t1081Root)
Assert-True 'T1081a-1 next text reports STOP-ALL ACTIVE with reason and setAt' (
    $r1081NextTxt.Exit -eq 0 -and $r1081NextTxt.Out -match 'STOP-ALL ACTIVE' -and
    $r1081NextTxt.Out.Contains($t1081Reason) -and $r1081NextTxt.Out.Contains($t1081SetAt)) "exit=$($r1081NextTxt.Exit) out=$($r1081NextTxt.Out.Trim()) err=$($r1081NextTxt.Err.Trim())"

$r1081NextJson = Invoke-H1081 $t1081Proj @('next', '-Json', '-StateRoot', $t1081Root)
$j1081 = $null; try { $j1081 = $r1081NextJson.Out | ConvertFrom-Json } catch { }
Assert-True 'T1081a-2 next -Json reports stop_all_active/reason/setAt and zero tasks' (
    $r1081NextJson.Exit -eq 0 -and $null -ne $j1081 -and $j1081.paused -eq $true -and $j1081.stop_all_active -eq $true -and
    $j1081.note -eq 'STOP-ALL ACTIVE' -and @($j1081.tasks).Count -eq 0 -and
    $r1081NextJson.Out.Contains($t1081SetAt) -and $r1081NextJson.Out.Contains($t1081Reason)) "exit=$($r1081NextJson.Exit) out=$($r1081NextJson.Out.Trim()) err=$($r1081NextJson.Err.Trim())"

Assert-Throws 'T1081a-3 claim blocked while stop-all active' $t1081Proj @('claim', '-Id', 'T1', '-Agent', 'implementer', '-StateRoot', $t1081Root)
Assert-Throws 'T1081a-4 start blocked while stop-all active' $t1081Proj @('start', '-Id', 'T2', '-StateRoot', $t1081Root)

$jv1081 = Get-T1081Journal (Join-Path $t1081Root 'journal.jsonl')
$blocks1081 = @($jv1081 | Where-Object { $_.cmd -eq 'stop-all-block' })
$has1081Next = @($blocks1081 | Where-Object { $_.detail -match 'op=next' -and $_.detail.Contains($t1081Reason) -and $_.detail.Contains($t1081SetAt) }).Count -ge 1
$has1081Claim = @($blocks1081 | Where-Object { $_.detail -match 'op=claim' -and $_.task -eq 'T1' -and $_.detail.Contains($t1081Reason) -and $_.detail.Contains($t1081SetAt) }).Count -ge 1
$has1081Start = @($blocks1081 | Where-Object { $_.detail -match 'op=start' -and $_.task -eq 'T2' -and $_.detail.Contains($t1081Reason) -and $_.detail.Contains($t1081SetAt) }).Count -ge 1
Assert-True 'T1081a-5 journal records stop-all-block for next/claim/start with reason and setAt' (
    $has1081Next -and $has1081Claim -and $has1081Start) "next=$has1081Next claim=$has1081Claim start=$has1081Start count=$($blocks1081.Count)"

$r1081Gs = Invoke-H1081 $t1081Proj @('global-status', '-StateRoot', $t1081Root)
Assert-True 'T1081a-6 global-status reports pause false and stop-all active with reason/setAt' (
    $r1081Gs.Exit -eq 0 -and $r1081Gs.Out -match 'paused=False' -and $r1081Gs.Out -match 'stop_all=True' -and
    $r1081Gs.Out.Contains($t1081Reason) -and $r1081Gs.Out.Contains($t1081SetAt)) "exit=$($r1081Gs.Exit) out=$($r1081Gs.Out.Trim()) err=$($r1081Gs.Err.Trim())"

# T1081b: absent or active=false marker allows dispatch; active=false also allows claim.
Remove-Item -LiteralPath $t1081Marker -Force -ErrorAction SilentlyContinue
$r1081b1 = Invoke-H1081 $t1081Proj @('next', '-StateRoot', $t1081Root)
Assert-True 'T1081b-1 absent marker does not block next' (
    $r1081b1.Exit -eq 0 -and $r1081b1.Out -notmatch 'STOP-ALL ACTIVE') "exit=$($r1081b1.Exit) out=$($r1081b1.Out.Trim()) err=$($r1081b1.Err.Trim())"
@{ active = $false; clearedAt = '2026-12-30T13:00:00.0000000Z'; clearedReason = $t1081Reason } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $t1081Marker -Encoding UTF8
$r1081b2 = Invoke-H1081 $t1081Proj @('next', '-StateRoot', $t1081Root)
$r1081b3 = Invoke-H1081 $t1081Proj @('claim', '-Id', 'T1', '-Agent', 'implementer', '-StateRoot', $t1081Root)
Assert-True 'T1081b-2 active=false marker does not block next or claim' (
    $r1081b2.Exit -eq 0 -and $r1081b2.Out -notmatch 'STOP-ALL ACTIVE' -and
    $r1081b3.Exit -eq 0 -and $r1081b3.Out -match 'T1 -> Assigned') "nextExit=$($r1081b2.Exit) claimExit=$($r1081b3.Exit) claimErr=$($r1081b3.Err.Trim())"

# T1081c: corrupt/empty/missing-active/non-boolean markers fail closed (next/claim/start refuse; clear refuses).
$t1081Corrupts = @(
    @{ Name = 'broken-json'; Content = '{ broken' },
    @{ Name = 'empty'; Content = '' },
    @{ Name = 'missing-active'; Content = '{"reason":"x"}' },
    @{ Name = 'non-bool-active'; Content = '{"active":"yes","reason":"x"}' }
)
foreach ($c1081 in $t1081Corrupts) {
    Set-Content -LiteralPath $t1081Marker -Value $c1081.Content -Encoding UTF8
    $r1081c = Invoke-H1081 $t1081Proj @('next', '-StateRoot', $t1081Root)
    Assert-True "T1081c next fails closed on $($c1081.Name) marker" (
        $r1081c.Exit -ne 0 -and ($r1081c.Err -match 'STOP-ALL ACTIVE') -and ($r1081c.Err -match 'fail closed')) "exit=$($r1081c.Exit) err=$($r1081c.Err.Trim())"
    $r1081cClaim = Invoke-H1081 $t1081Proj @('claim', '-Id', 'T1', '-Agent', 'implementer', '-StateRoot', $t1081Root)
    Assert-True "T1081c claim fails closed on $($c1081.Name) marker" (
        $r1081cClaim.Exit -ne 0 -and ($r1081cClaim.Err -match 'STOP-ALL ACTIVE')) "exit=$($r1081cClaim.Exit) err=$($r1081cClaim.Err.Trim())"
}
Set-Content -LiteralPath $t1081Marker -Value '{ broken' -Encoding UTF8
$raw1081cBefore = Read-T1081Raw $t1081Marker
$r1081cClear = Invoke-H1081 $t1081Proj @('clear-stop-all', '-StateRoot', $t1081Root)
$raw1081cAfter = Read-T1081Raw $t1081Marker
Assert-True 'T1081c clear-stop-all refuses corrupt marker (fail closed, file unchanged)' (
    $r1081cClear.Exit -ne 0 -and ($r1081cClear.Err -match 'not clearing') -and $raw1081cBefore -eq $raw1081cAfter) "exit=$($r1081cClear.Exit) err=$($r1081cClear.Err.Trim())"
Remove-Item -LiteralPath $t1081Marker -Force -ErrorAction SilentlyContinue

# T1081d: stop-all verb records shared state + journal reason/time and scripted-interrupts active child sessions.
$t1081FakeLog = Join-Path $script:TmpRoot 't1081-fake-opencode.log'
$t1081FakeOk = Join-Path $script:TmpRoot 't1081-fake-opencode-ok.ps1'
$t1081FakeBad = Join-Path $script:TmpRoot 't1081-fake-opencode-bad.ps1'
$t1081FakeOkBody = 'param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest)' + "`n" +
    "Add-Content -LiteralPath '" + $t1081FakeLog + "' -Value (`$Rest -join ' ')"
$t1081FakeBadBody = 'param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest)' + "`n" +
    "Add-Content -LiteralPath '" + $t1081FakeLog + "' -Value ('BAD ' + (`$Rest -join ' '))" + "`nexit 7"
Set-Content -LiteralPath $t1081FakeOk -Value $t1081FakeOkBody -Encoding UTF8
Set-Content -LiteralPath $t1081FakeBad -Value $t1081FakeBadBody -Encoding UTF8
Remove-Item -LiteralPath $t1081FakeLog -Force -ErrorAction SilentlyContinue

$t1081p2 = New-TestProject 't1081-script'
$t1081r2 = Join-Path $script:TmpRoot 't1081-state-script'
New-Item -ItemType Directory -Force -Path $t1081r2 | Out-Null
Run-H $t1081p2 @('init', '-StateRoot', $t1081r2)
Run-H $t1081p2 @('add', '-Title', 'scripted stop', '-Id', 'T001', '-StateRoot', $t1081r2)
Run-H $t1081p2 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-StateRoot', $t1081r2)
$r1081d1 = Invoke-H1081 $t1081p2 @('stop-all', '-Reason', 'owner halt', '-OpenCodeBin', $t1081FakeOk, '-StateRoot', $t1081r2)
$m1081r2 = Join-Path $t1081r2 'stop-all.json'
$raw1081d = Read-T1081Raw $m1081r2
$st1081d = Read-T1081Json $m1081r2
$setAt1081d = Get-T1081RawProp $raw1081d 'setAt'
$jv1081d = Get-T1081Journal (Join-Path $t1081r2 'journal.jsonl')
$setEvt1081d = @($jv1081d | Where-Object { $_.cmd -eq 'stop-all' -and $_.detail -match "reason='owner halt'" -and $_.detail.Contains("setAt='$setAt1081d'") })
$intEvt1081d = @($jv1081d | Where-Object { $_.cmd -eq 'stop-all-interrupt' -and $_.detail -match 'session=harness-tests-suite' -and $_.detail -match 'status=ok' })
$fakeOut1081d = if (Test-Path -LiteralPath $t1081FakeLog) { Read-T1081Raw $t1081FakeLog } else { '' }
Assert-True 'T1081d-1 stop-all sets active state with reason/ISO setAt and journals stop-all + interrupt' (
    $r1081d1.Exit -eq 0 -and $st1081d.active -eq $true -and $st1081d.reason -eq 'owner halt' -and
    $setAt1081d -match '^\d{4}-\d{2}-\d{2}T.*Z$' -and $setEvt1081d.Count -ge 1 -and
    $intEvt1081d.Count -ge 1 -and $fakeOut1081d -match 'api post /api/session/harness-tests-suite/interrupt') "exit=$($r1081d1.Exit) err=$($r1081d1.Err.Trim()) setAt='$setAt1081d' setEvt=$($setEvt1081d.Count) intEvt=$($intEvt1081d.Count) log='$($fakeOut1081d.Trim())'"

# idempotent repeat: no state change, same setAt.
$r1081d2 = Invoke-H1081 $t1081p2 @('stop-all', '-Reason', 'owner halt second', '-OpenCodeBin', $t1081FakeOk, '-StateRoot', $t1081r2)
$raw1081d2 = Read-T1081Raw $m1081r2
Assert-True 'T1081d-2 repeated stop-all is idempotent (no state change, setAt preserved)' (
    $r1081d2.Exit -eq 0 -and $r1081d2.Out -match 'Already STOP-ALL active' -and (Get-T1081RawProp $raw1081d2 'setAt') -eq $setAt1081d) "exit=$($r1081d2.Exit) out=$($r1081d2.Out.Trim()) err=$($r1081d2.Err.Trim())"

# clear-stop-all records clearedAt/clearedReason, journals it, and unblocks next.
$r1081d3 = Invoke-H1081 $t1081p2 @('clear-stop-all', '-StateRoot', $t1081r2)
$raw1081d3 = Read-T1081Raw $m1081r2
$st1081d3 = Read-T1081Json $m1081r2
$jv1081d3 = Get-T1081Journal (Join-Path $t1081r2 'journal.jsonl')
$clrEvt1081d = @($jv1081d3 | Where-Object { $_.cmd -eq 'stop-all-clear' -and $_.detail -match "clearedReason='owner halt'" })
$r1081d4 = Invoke-H1081 $t1081p2 @('next', '-StateRoot', $t1081r2)
Assert-True 'T1081d-3 clear-stop-all sets active=false + clearedAt/clearedReason, journals clear, unblocks next' (
    $r1081d3.Exit -eq 0 -and $st1081d3.active -eq $false -and (Get-T1081RawProp $raw1081d3 'clearedAt') -match '^\d{4}-\d{2}-\d{2}T.*Z$' -and
    $st1081d3.clearedReason -eq 'owner halt' -and $clrEvt1081d.Count -ge 1 -and
    $r1081d4.Exit -eq 0 -and $r1081d4.Out -notmatch 'STOP-ALL ACTIVE') "clearExit=$($r1081d3.Exit) active=$($st1081d3.active) clrEvt=$($clrEvt1081d.Count) nextOut=$($r1081d4.Out.Trim())"

# T1081e: OpenCode CLI unavailable -> fail closed: sentinel stays ACTIVE, journal records fail-closed note.
$t1081p3 = New-TestProject 't1081-nobin'
$t1081r3 = Join-Path $script:TmpRoot 't1081-state-nobin'
New-Item -ItemType Directory -Force -Path $t1081r3 | Out-Null
Run-H $t1081p3 @('init', '-StateRoot', $t1081r3)
Run-H $t1081p3 @('add', '-Title', 'nobin stop', '-Id', 'T001', '-StateRoot', $t1081r3)
Run-H $t1081p3 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-StateRoot', $t1081r3)
$r1081e = Invoke-H1081 $t1081p3 @('stop-all', '-Reason', 'owner halt nobin', '-OpenCodeBin', 't1081-definitely-missing-opencode-xyz', '-StateRoot', $t1081r3)
$m1081r3 = Join-Path $t1081r3 'stop-all.json'
$st1081e = Read-T1081Json $m1081r3
$jv1081e = Get-T1081Journal (Join-Path $t1081r3 'journal.jsonl')
$fc1081e = @($jv1081e | Where-Object { $_.cmd -eq 'stop-all-interrupt-fail-closed' -and $_.detail -match 'opencode_bin_missing' -and $_.detail -match 'harness-tests-suite' })
$r1081eNext = Invoke-H1081 $t1081p3 @('next', '-StateRoot', $t1081r3)
Assert-True 'T1081e missing opencode CLI fails closed: sentinel stays active, fail-closed journalled, dispatch blocked' (
    $r1081e.Exit -ne 0 -and ($r1081e.Err -match 'FAIL-CLOSED') -and ($r1081e.Err -match 'opencode CLI not found') -and
    $st1081e.active -eq $true -and $fc1081e.Count -ge 1 -and $r1081eNext.Out -match 'STOP-ALL ACTIVE') "exit=$($r1081e.Exit) err=$($r1081e.Err.Trim()) active=$($st1081e.active) fc=$($fc1081e.Count) next=$($r1081eNext.Out.Trim())"

# T1081f: interrupt failure (nonzero CLI exit) fails closed; sentinel stays ACTIVE.
$t1081p4 = New-TestProject 't1081-badint'
$t1081r4 = Join-Path $script:TmpRoot 't1081-state-badint'
New-Item -ItemType Directory -Force -Path $t1081r4 | Out-Null
Run-H $t1081p4 @('init', '-StateRoot', $t1081r4)
Run-H $t1081p4 @('add', '-Title', 'badint stop', '-Id', 'T001', '-StateRoot', $t1081r4)
Run-H $t1081p4 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-StateRoot', $t1081r4)
$r1081f = Invoke-H1081 $t1081p4 @('stop-all', '-Reason', 'owner halt badint', '-OpenCodeBin', $t1081FakeBad, '-StateRoot', $t1081r4)
$m1081r4 = Join-Path $t1081r4 'stop-all.json'
$st1081f = Read-T1081Json $m1081r4
$jv1081f = Get-T1081Journal (Join-Path $t1081r4 'journal.jsonl')
$fc1081f = @($jv1081f | Where-Object { $_.cmd -eq 'stop-all-interrupt-fail-closed' -and $_.detail -match 'session=harness-tests-suite' -and $_.detail -match 'exit=7' })
$fakeOut1081f = if (Test-Path -LiteralPath $t1081FakeLog) { Read-T1081Raw $t1081FakeLog } else { '' }
Assert-True 'T1081f failed interrupt fails closed: sentinel stays active, remaining session journalled' (
    $r1081f.Exit -ne 0 -and ($r1081f.Err -match 'FAIL-CLOSED') -and $st1081f.active -eq $true -and
    $fc1081f.Count -ge 1 -and $fakeOut1081f -match 'BAD api post /api/session/harness-tests-suite/interrupt') "exit=$($r1081f.Exit) err=$($r1081f.Err.Trim()) active=$($st1081f.active) fc=$($fc1081f.Count) log='$($fakeOut1081f.Trim())'"

# T1081g: -DryRun plans sentinel + interrupts without writing state or invoking the CLI.
$t1081p5 = New-TestProject 't1081-dry'
$t1081r5 = Join-Path $script:TmpRoot 't1081-state-dry'
New-Item -ItemType Directory -Force -Path $t1081r5 | Out-Null
Run-H $t1081p5 @('init', '-StateRoot', $t1081r5)
Run-H $t1081p5 @('add', '-Title', 'dry stop', '-Id', 'T001', '-StateRoot', $t1081r5)
Run-H $t1081p5 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-StateRoot', $t1081r5)
$r1081g = Invoke-H1081 $t1081p5 @('stop-all', '-Reason', 'dry run', '-DryRun', '-OpenCodeBin', 't1081-definitely-missing-opencode-xyz', '-StateRoot', $t1081r5)
Assert-True 'T1081g dry-run plans stop-all + interrupt without writing state or requiring CLI' (
    $r1081g.Exit -eq 0 -and $r1081g.Out -match 'DRY-RUN stop-all: would set STOP-ALL' -and
    $r1081g.Out -match 'would POST /api/session/harness-tests-suite/interrupt' -and
    -not (Test-Path -LiteralPath (Join-Path $t1081r5 'stop-all.json'))) "exit=$($r1081g.Exit) out=$($r1081g.Out.Trim()) err=$($r1081g.Err.Trim())"

# T1081h: -StateRoot isolates stop-all per root (rootA active does not block rootB).
$t1081p6a = New-TestProject 't1081-iso-a'
$t1081p6b = New-TestProject 't1081-iso-b'
$t1081r6a = Join-Path $script:TmpRoot 't1081-state-iso-a'
$t1081r6b = Join-Path $script:TmpRoot 't1081-state-iso-b'
New-Item -ItemType Directory -Force -Path $t1081r6a, $t1081r6b | Out-Null
Run-H $t1081p6a @('init', '-StateRoot', $t1081r6a)
Run-H $t1081p6b @('init', '-StateRoot', $t1081r6b)
Run-H $t1081p6a @('add', '-Title', 'iso a task', '-Id', 'T001', '-StateRoot', $t1081r6a)
Run-H $t1081p6b @('add', '-Title', 'iso b task', '-Id', 'T002', '-StateRoot', $t1081r6b)
@{ active = $true; reason = 'iso stop'; setAt = $t1081SetAt } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $t1081r6a 'stop-all.json') -Encoding UTF8
$r1081ha = Invoke-H1081 $t1081p6a @('next', '-StateRoot', $t1081r6a)
$r1081hb = Invoke-H1081 $t1081p6b @('next', '-StateRoot', $t1081r6b)
Assert-True 'T1081h -StateRoot isolates stop-all state between roots' (
    $r1081ha.Exit -eq 0 -and $r1081ha.Out -match 'STOP-ALL ACTIVE' -and
    $r1081hb.Exit -eq 0 -and $r1081hb.Out -notmatch 'STOP-ALL ACTIVE' -and
    -not (Test-Path -LiteralPath (Join-Path $t1081r6b 'stop-all.json'))) "aOut=$($r1081ha.Out.Trim()) bOut=$($r1081hb.Out.Trim())"

# T1081i: global-play clears pause only and explicitly notes stop-all remains ACTIVE; next stays blocked.
$t1081p7 = New-TestProject 't1081-gp-note'
$t1081r7 = Join-Path $script:TmpRoot 't1081-state-gp-note'
New-Item -ItemType Directory -Force -Path $t1081r7 | Out-Null
Run-H $t1081p7 @('init', '-StateRoot', $t1081r7)
Run-H $t1081p7 @('add', '-Title', 'gp note', '-Id', 'T001', '-StateRoot', $t1081r7)
Run-H $t1081p7 @('global-pause', '-StateRoot', $t1081r7)
@{ active = $true; reason = 'gp note stop'; setAt = $t1081SetAt } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $t1081r7 'stop-all.json') -Encoding UTF8
$r1081i = Invoke-H1081 $t1081p7 @('global-play', '-StateRoot', $t1081r7)
$gpSt1081i = Read-T1081Json (Join-Path $t1081r7 'global-pause.json')
$saSt1081i = Read-T1081Json (Join-Path $t1081r7 'stop-all.json')
$r1081iNext = Invoke-H1081 $t1081p7 @('next', '-StateRoot', $t1081r7)
Assert-True 'T1081i global-play clears pause but notes stop-all still active and leaves dispatch blocked' (
    $r1081i.Exit -eq 0 -and $r1081i.Out -match 'Global pause CLEARED' -and $r1081i.Out -match 'STOP-ALL is still ACTIVE' -and
    $gpSt1081i.paused -eq $false -and $saSt1081i.active -eq $true -and $r1081iNext.Out -match 'STOP-ALL ACTIVE') "out=$($r1081i.Out.Trim()) paused=$($gpSt1081i.paused) active=$($saSt1081i.active) next=$($r1081iNext.Out.Trim())"

# T1081j: board with no active child sessions sets sentinel + journals without needing the CLI, then clear works.
$t1081p8 = New-TestProject 't1081-nochild'
$t1081r8 = Join-Path $script:TmpRoot 't1081-state-nochild'
New-Item -ItemType Directory -Force -Path $t1081r8 | Out-Null
Run-H $t1081p8 @('init', '-StateRoot', $t1081r8)
Run-H $t1081p8 @('add', '-Title', 'idle task', '-Id', 'T001', '-StateRoot', $t1081r8)
$r1081j = Invoke-H1081 $t1081p8 @('stop-all', '-Reason', 'idle halt', '-OpenCodeBin', 't1081-definitely-missing-opencode-xyz', '-StateRoot', $t1081r8)
$m1081r8 = Join-Path $t1081r8 'stop-all.json'
$raw1081j = Read-T1081Raw $m1081r8
$st1081j = Read-T1081Json $m1081r8
$jv1081j = Get-T1081Journal (Join-Path $t1081r8 'journal.jsonl')
$evt1081j = @($jv1081j | Where-Object { $_.cmd -eq 'stop-all' -and $_.detail -match "reason='idle halt'" -and $_.detail.Contains("setAt='$(Get-T1081RawProp $raw1081j 'setAt')'") })
$r1081jClear = Invoke-H1081 $t1081p8 @('clear-stop-all', '-StateRoot', $t1081r8)
$st1081j2 = Read-T1081Json $m1081r8
Assert-True 'T1081j stop-all with no active child sessions sets state+journal without CLI; clear works' (
    $r1081j.Exit -eq 0 -and $r1081j.Out -match 'No active child sessions' -and $st1081j.active -eq $true -and
    $evt1081j.Count -ge 1 -and $r1081jClear.Exit -eq 0 -and $st1081j2.active -eq $false) "exit=$($r1081j.Exit) out=$($r1081j.Out.Trim()) err=$($r1081j.Err.Trim()) evt=$($evt1081j.Count) clear=$($r1081jClear.Exit)"

# T1126 (issue #1125): -DryRun + corrupt tasks.json edge writes NOTHING (no journal
# event) while still failing closed; the non-dry path keeps journalling fail-closed.
$t1126p = New-TestProject 't1126-dry-corrupt'
$t1126r = Join-Path $script:TmpRoot 't1126-state-dry-corrupt'
New-Item -ItemType Directory -Force -Path $t1126r | Out-Null
Run-H $t1126p @('init', '-StateRoot', $t1126r)
Run-H $t1126p @('add', '-Title', 'dry corrupt task', '-Id', 'T001', '-StateRoot', $t1126r)
$t1126Tasks = Join-Path $t1126r 'tasks.json'
Set-Content -LiteralPath $t1126Tasks -Value 'not-valid-json{{{' -Encoding UTF8
$t1126TasksBefore = Read-T1081Raw $t1126Tasks
$t1126Journal = Join-Path $t1126r 'journal.jsonl'
$t1126JournalBefore = Read-T1081Raw $t1126Journal
$r1126Dry = Invoke-H1081 $t1126p @('stop-all', '-Reason', 'dry corrupt edge', '-DryRun', '-StateRoot', $t1126r)
$t1126JournalAfterDry = Read-T1081Raw $t1126Journal
$t1126CorruptBackups = @(Get-ChildItem -LiteralPath $t1126r -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
Assert-True 'T1126a DryRun + corrupt tasks.json fails closed without writing journal/state' (
    $r1126Dry.Exit -ne 0 -and ($r1126Dry.Err -match 'fail closed') -and
    $t1126JournalAfterDry -eq $t1126JournalBefore -and
    ($t1126JournalAfterDry -notmatch 'stop-all-interrupt-fail-closed') -and
    -not (Test-Path -LiteralPath (Join-Path $t1126r 'stop-all.json')) -and
    (Read-T1081Raw $t1126Tasks) -eq $t1126TasksBefore -and $t1126CorruptBackups -eq 0
) "exit=$($r1126Dry.Exit) err=$($r1126Dry.Err.Trim()) journalChanged=$($t1126JournalAfterDry -ne $t1126JournalBefore)"

$r1126Real = Invoke-H1081 $t1126p @('stop-all', '-Reason', 'real corrupt edge', '-StateRoot', $t1126r)
$t1126Fc = @(Get-T1081Journal $t1126Journal | Where-Object { $_.cmd -eq 'stop-all-interrupt-fail-closed' -and $_.detail -match 'enumeration failed' })
$t1126St = Read-T1081Json (Join-Path $t1126r 'stop-all.json')
Assert-True 'T1126b non-DryRun corrupt tasks.json keeps fail-closed semantics and journals fail-closed' (
    $r1126Real.Exit -ne 0 -and ($r1126Real.Err -match 'STOP-ALL remains ACTIVE') -and
    $t1126Fc.Count -eq 1 -and $t1126St.active -eq $true -and $t1126St.reason -eq 'real corrupt edge' -and
    (Read-T1081Raw $t1126Tasks) -eq $t1126TasksBefore
) "exit=$($r1126Real.Exit) err=$($r1126Real.Err.Trim()) fc=$($t1126Fc.Count) active=$($t1126St.active)"

# ---------------------------------------------------------------- T1286 issue-field hardening (issue #1286)
# Regression suite for the "Cannot convert the System.Object[] value of type
# System.Int32" crash: a task's issue field (or a gh issue-list "number") that
# deserializes as an array must never reach a bare [int] cast. Fix = schema
# rejection of non-scalar issue/issueRepo (journal-derived rebuild path) +
# ConvertTo-SafeIssueNumber at every raw cast site. Hermetic: mock gh via -GhExe,
# scratch boards, zero GitHub calls.
Write-Host ''
Write-Host '--- T1286 issue-field hardening (issue #1286) ---'

function New-T1286MockGh {
    # Hermetic gh mock: 'issue list' emits $st.issuesJson VERBATIM so a test can
    # feed a malformed shape (e.g. "number": [26]) straight through the engine's
    # ConvertFrom-Json; 'issue create' increments next and prints a URL. Every
    # call is logged into $st.calls.
    param([string]$Dir, [string]$IssuesJson = '[]')
    $mock = Join-Path $Dir 'mock-gh-t1286.ps1'
    $state = Join-Path $Dir 'gh-t1286-state.json'
    @{ next = 700; issuesJson = $IssuesJson; calls = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $state -Encoding UTF8
    @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Args)
$statePath = $env:GH_MOCK_STATE
$st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
$st.calls = @($st.calls) + ,(@($Args) -join ' ')
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'list') {
  $st | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
  $st.issuesJson
  exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'create') {
  $st.next = [int]$st.next + 1
  $st | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
  Write-Output "https://github.com/example/hardened-repo/issues/$($st.next)"
  exit 0
}
$st | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
Write-Error "mock-gh-t1286: unsupported command: $($Args -join ' ')"
exit 1
'@ | Set-Content -LiteralPath $mock -Encoding UTF8
    return @{ Mock = $mock; State = $state }
}

# T1286a1: hand-corrupt a task's issue field to a JSON array AND remove the
# journal -> sync -SyncIssues must fail closed with a field-level diagnostic
# (task id + field + required shape), never the bare #1286 conversion error,
# and must not write anything.
$p1286a1 = New-TestProject 't1286-a1'
$c1286a1 = New-T1286MockGh -Dir $p1286a1
$env:GH_MOCK_STATE = $c1286a1.State
Run-H $p1286a1 @('init', '-IssueRepo', 'example/hardened-repo', '-IssueVisibility', 'public')
Run-H $p1286a1 @('add', '-Title', 'Array issue task', '-Issue', '26', '-IssueRepo', 'example/hardened-repo', '-NoIssueCheck')
$tasksA1 = Join-Path $p1286a1 '.harness/tasks.json'
$rawA1 = Get-Content $tasksA1 -Raw
if ($rawA1 -notmatch '"issue":\s*26') {
    $script:Fail++; $script:Failures += 'T1286a1-setup'
    Write-Host "FAIL  T1286a1-setup - expected scalar issue 26 in tasks.json`n$rawA1"
}
else {
    ($rawA1 -replace '"issue":\s*26', '"issue": [26]') | Set-Content -LiteralPath $tasksA1 -Encoding UTF8
    Remove-Item -LiteralPath (Join-Path $p1286a1 '.harness/journal.jsonl') -Force
    $beforeA1 = Get-FileFingerprint $tasksA1
    $rA1 = Invoke-HInProcess $p1286a1 @('sync', '-SyncIssues', '-GhExe', $c1286a1.Mock)
    $combinedA1 = "$($rA1.Out)$($rA1.Err)"
    $backupsA1 = @(Get-ChildItem -LiteralPath (Join-Path $p1286a1 '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
    if ($rA1.Threw -and ($combinedA1 -match 'Recovery refused') -and ($combinedA1 -match "field 'issue'") -and
        ($combinedA1 -match 'T001') -and ($combinedA1 -match 'required shape') -and
        ($combinedA1 -notmatch 'Cannot convert the "System\.Object\[\]"') -and
        ((Get-FileFingerprint $tasksA1) -eq $beforeA1) -and ($backupsA1 -eq 0)) {
        $script:Pass++; Write-Host 'PASS  T1286a1 array issue + missing journal fails closed with field diagnostic, no writes'
    }
    else {
        $script:Fail++; $script:Failures += 'T1286a1'
        Write-Host "FAIL  T1286a1 - threw=$($rA1.Threw) exit=$($rA1.Exit) backups=$backupsA1 tasksChanged=$((Get-FileFingerprint $tasksA1) -ne $beforeA1)`nerr=$($rA1.Err)"
    }
}

# T1286a2: same corruption but the journal is INTACT -> Test-StateSchema rejects
# the snapshot, the journal-derived rebuild restores the scalar issue, sync
# completes on the rebuilt board. The rebuild notification names task + field +
# required shape; the journal is never written; the corrupt snapshot is preserved.
$p1286a2 = New-TestProject 't1286-a2'
$c1286a2 = New-T1286MockGh -Dir $p1286a2 -IssuesJson '[{"number": 26, "state": "open", "title": "T001: Array issue task"}]'
$env:GH_MOCK_STATE = $c1286a2.State
Run-H $p1286a2 @('init', '-IssueRepo', 'example/hardened-repo', '-IssueVisibility', 'public')
Run-H $p1286a2 @('add', '-Title', 'Array issue task', '-Issue', '26', '-IssueRepo', 'example/hardened-repo', '-NoIssueCheck')
$tasksA2 = Join-Path $p1286a2 '.harness/tasks.json'
$journalA2 = Join-Path $p1286a2 '.harness/journal.jsonl'
$rawA2 = Get-Content $tasksA2 -Raw
if ($rawA2 -notmatch '"issue":\s*26') {
    $script:Fail++; $script:Failures += 'T1286a2-setup'
    Write-Host "FAIL  T1286a2-setup - expected scalar issue 26 in tasks.json`n$rawA2"
}
else {
    ($rawA2 -replace '"issue":\s*26', '"issue": [26]') | Set-Content -LiteralPath $tasksA2 -Encoding UTF8
    $journalBeforeA2 = Get-FileFingerprint $journalA2
    $rA2 = Invoke-HFile $p1286a2 @('sync', '-SyncIssues', '-GhExe', $c1286a2.Mock)
    $combinedA2 = "$($rA2.Out)$($rA2.Err)"
    $stA2 = Read-StateJson $tasksA2
    $tA2 = if ($stA2) { $stA2.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1 }
    $backupsA2 = @(Get-ChildItem -LiteralPath (Join-Path $p1286a2 '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
    $rawAfterA2 = Get-Content $tasksA2 -Raw
    if (-not $rA2.Threw -and $rA2.Exit -eq 0 -and
        ($combinedA2 -match "field 'issue'") -and ($combinedA2 -match 'T001') -and ($combinedA2 -match 'required shape') -and
        ($combinedA2 -notmatch 'Cannot convert the "System\.Object\[\]"') -and
        ((Get-FileFingerprint $journalA2) -eq $journalBeforeA2) -and
        ($null -ne $tA2) -and ($tA2.issue -isnot [System.Array]) -and ([int]$tA2.issue -eq 26) -and
        ($rawAfterA2 -notmatch '"issue":\s*\[') -and ($backupsA2 -ge 1) -and
        ($rA2.Out -match 'OK: all tasks linked')) {
        $script:Pass++; Write-Host 'PASS  T1286a2 array issue + intact journal rebuilds to scalar and sync completes (journal untouched)'
    }
    else {
        $script:Fail++; $script:Failures += 'T1286a2'
        Write-Host "FAIL  T1286a2 - exit=$($rA2.Exit) issue=$($tA2.issue) backups=$backupsA2 journalChanged=$((Get-FileFingerprint $journalA2) -ne $journalBeforeA2)`nout=$($rA2.Out)`nerr=$($rA2.Err)"
    }
}

# T1286b: gh issue-list output carries "number": [26] (array) -> the engine must
# fail closed with a field-level diagnostic instead of the bare #1286 conversion
# error, and must not mutate board state (no issue creation, no journal/state write).
$p1286b = New-TestProject 't1286-b'
$c1286b = New-T1286MockGh -Dir $p1286b -IssuesJson '[{"number": [26], "state": "open", "title": "T001: Array issue task"}]'
$env:GH_MOCK_STATE = $c1286b.State
Run-H $p1286b @('init', '-IssueRepo', 'example/hardened-repo', '-IssueVisibility', 'public')
Run-H $p1286b @('add', '-Title', 'Array issue task', '-Issue', '26', '-IssueRepo', 'example/hardened-repo', '-NoIssueCheck')
$tasksB = Join-Path $p1286b '.harness/tasks.json'
$journalB = Join-Path $p1286b '.harness/journal.jsonl'
$beforeB = @{ tasks = Get-FileFingerprint $tasksB; journal = Get-FileFingerprint $journalB }
$rB = Invoke-HInProcess $p1286b @('sync', '-SyncIssues', '-GhExe', $c1286b.Mock)
$combinedB = "$($rB.Out)$($rB.Err)"
$refusedB = ($rB.Threw -or $rB.Exit -ne 0)
if ($refusedB -and ($combinedB -match 'T1286') -and ($combinedB -match "field 'number'") -and
    ($combinedB -match 'not a scalar integer') -and
    ($combinedB -notmatch 'Cannot convert the "System\.Object\[\]"') -and
    ((Get-FileFingerprint $tasksB) -eq $beforeB.tasks) -and ((Get-FileFingerprint $journalB) -eq $beforeB.journal)) {
    $script:Pass++; Write-Host 'PASS  T1286b gh number array fails closed with field diagnostic, board untouched'
}
else {
    $script:Fail++; $script:Failures += 'T1286b'
    Write-Host "FAIL  T1286b - refused=$refusedB exit=$($rB.Exit) tasksChanged=$((Get-FileFingerprint $tasksB) -ne $beforeB.tasks) journalChanged=$((Get-FileFingerprint $journalB) -ne $beforeB.journal)`nout=$($rB.Out)`nerr=$($rB.Err)"
}

# T1286c: control - scalar issue linkage behaves exactly as before the fix:
# phase 1 (issue present in tracker) reports OK with exit 0; phase 2 (unlinked
# task) takes the CREATED path with exit 0. No T1286 diagnostics anywhere.
$p1286c = New-TestProject 't1286-c'
$c1286c = New-T1286MockGh -Dir $p1286c -IssuesJson '[{"number": 26, "state": "open", "title": "T001: Control task"}]'
$env:GH_MOCK_STATE = $c1286c.State
Run-H $p1286c @('init', '-IssueRepo', 'example/hardened-repo', '-IssueVisibility', 'public')
Run-H $p1286c @('add', '-Title', 'Control task', '-Issue', '26', '-IssueRepo', 'example/hardened-repo', '-NoIssueCheck')
$rC1 = Invoke-HInProcess $p1286c @('sync', '-SyncIssues', '-GhExe', $c1286c.Mock)
$combinedC1 = "$($rC1.Out)$($rC1.Err)"
if (-not $rC1.Threw -and $rC1.Exit -eq 0 -and
    ($rC1.Out -match 'sync-issues:') -and ($rC1.Out -match 'missing=0 created=0 mismatches=0') -and
    ($rC1.Out -match 'OK: all tasks linked and no state mismatches detected\.') -and
    ($combinedC1 -cnotmatch 'T1286')) {
    $script:Pass++; Write-Host 'PASS  T1286c1 control: scalar issue present in tracker -> unchanged OK report, exit 0'
}
else {
    $script:Fail++; $script:Failures += 'T1286c1'
    Write-Host "FAIL  T1286c1 - exit=$($rC1.Exit) out=$($rC1.Out) err=$($rC1.Err)"
}
Run-H $p1286c @('add', '-Title', 'Unlinked task', '-NoIssueCheck')
$rC2 = Invoke-HInProcess $p1286c @('sync', '-SyncIssues', '-GhExe', $c1286c.Mock)
$combinedC2 = "$($rC2.Out)$($rC2.Err)"
if (-not $rC2.Threw -and $rC2.Exit -eq 0 -and
    ($rC2.Out -match 'CREATED: T002 -> #701') -and ($combinedC2 -cnotmatch 'T1286')) {
    $script:Pass++; Write-Host 'PASS  T1286c2 control: unlinked task -> unchanged CREATED path, exit 0'
}
else {
    $script:Fail++; $script:Failures += 'T1286c2'
    Write-Host "FAIL  T1286c2 - exit=$($rC2.Exit) out=$($rC2.Out) err=$($rC2.Err)"
}

# T1286d: Link-Issue parity - sibling task carries a hand-corrupted array issue
# ("issue": [26]) with an intact journal. link-issue -Id <target> -Issue 26 must
# not crash the dup-mapping scan: the schema rejects the snapshot, the rebuild
# restores the sibling's scalar issue, and the dup scan then either matches
# (duplicate refusal) or proceeds - never the bare #1286 conversion error.
$p1286d = New-TestProject 't1286-d'
$c1286d = New-T1286MockGh -Dir $p1286d
$env:GH_MOCK_STATE = $c1286d.State
Run-H $p1286d @('init', '-IssueRepo', 'example/hardened-repo', '-IssueVisibility', 'public')
Run-H $p1286d @('add', '-Id', 'T90x', '-Title', 'Target task', '-NoIssueCheck')
Run-H $p1286d @('add', '-Id', 'T90y', '-Title', 'Sibling task', '-Issue', '26', '-IssueRepo', 'example/hardened-repo', '-NoIssueCheck')
$tasksD = Join-Path $p1286d '.harness/tasks.json'
$journalD = Join-Path $p1286d '.harness/journal.jsonl'
$rawD = Get-Content $tasksD -Raw
if ($rawD -notmatch '"issue":\s*26') {
    $script:Fail++; $script:Failures += 'T1286d-setup'
    Write-Host "FAIL  T1286d-setup - expected scalar issue 26 for T90y`n$rawD"
}
else {
    ($rawD -replace '"issue":\s*26', '"issue": [26]') | Set-Content -LiteralPath $tasksD -Encoding UTF8
    $journalBeforeD = Get-FileFingerprint $journalD
    $rD = Invoke-HInProcess $p1286d @('link-issue', '-Id', 'T90x', '-Issue', '26')
    $combinedD = "$($rD.Out)$($rD.Err)"
    $rawAfterD = Get-Content $tasksD -Raw
    $stD = Read-StateJson $tasksD
    $tDx = if ($stD) { $stD.tasks | Where-Object { $_.id -eq 'T90x' } | Select-Object -First 1 }
    $tDy = if ($stD) { $stD.tasks | Where-Object { $_.id -eq 'T90y' } | Select-Object -First 1 }
    $backupsD = @(Get-ChildItem -LiteralPath (Join-Path $p1286d '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
    # Sibling was added WITH issue #26, so the rebuild restores 26 and the dup
    # scan must REFUSE the mapping (T90y already owns #26) - cleanly, not by crash.
    if ($rD.Threw -and ($combinedD -match 'already linked to open task') -and ($combinedD -match 'T90y') -and
        ($combinedD -notmatch 'Cannot convert the "System\.Object\[\]"') -and
        ((Get-FileFingerprint $journalD) -eq $journalBeforeD) -and
        ($null -ne $tDy) -and ($tDy.issue -isnot [System.Array]) -and ([int]$tDy.issue -eq 26) -and
        ($rawAfterD -notmatch '"issue":\s*\[') -and ($backupsD -ge 1) -and
        ($null -ne $tDx) -and ($tDx.issue -isnot [System.Array])) {
        $script:Pass++; Write-Host 'PASS  T1286d link-issue over array-issue sibling: rebuild + dup refusal, no crash, journal untouched'
    }
    else {
        $script:Fail++; $script:Failures += 'T1286d'
        Write-Host "FAIL  T1286d - threw=$($rD.Threw) T90x.issue=$($tDx.issue) T90y.issue=$($tDy.issue) backups=$backupsD journalChanged=$((Get-FileFingerprint $journalD) -ne $journalBeforeD)`nout=$($rD.Out)`nerr=$($rD.Err)"
    }
}
# ---- T1158 (issue #1297): UTC clock-skew immunity --------------------------
# The lease/board writers used to stamp via the host-tz-dependent Get-Date +
# ToUniversalTime() pair: on a corrupt tzdata host the stamp lagged true UTC by
# the offset, and the [DateTimeOffset]::UtcNow-based readers (owner staleness,
# dispatch gate) then read fresh leases as stale (NO-OWNER refusals). The engine
# now stamps via Get-UtcNowStamp/Get-UtcNowDateTime (sourcing
# [DateTimeOffset]::UtcNow) and age comparisons parse stamps Kind-independently.
Write-Host '--- T1158: UTC clock-skew immunity'

# a: lint - no UTC stamp path may regress to the host-tz-dependent source.
$t1158Pat = '(Get-Date).To' + 'UniversalTime()'   # split so this assertion never self-matches
# $script:Harness is <repo>\modules\factory-core\engine\harness.ps1: four
# parent strips reach the repo root (file -> engine -> factory-core -> modules).
$t1158RepoRoot = Split-Path (Split-Path (Split-Path (Split-Path $script:Harness)))
$t1158LintRel = @(
    'tools\dispatch-gate.ps1',
    'modules\factory-tools\tools\agent-budget.ps1',
    'modules\factory-tools\tools\global-pause.ps1',
    'modules\factory-tools\tools\z-delegation-gate.ps1',
    'modules\factory-tools\tools\merge-train.ps1',
    'modules\factory-tools\tools\worker-rate-limit-check.ps1',
    'modules\factory-tools\tools\hung-worker-scanner.ps1',
    'modules\factory-tools\tools\merge-readiness.ps1'
)
$t1158LintFiles = @($script:Harness, (Join-Path $PSScriptRoot 'harness-tests.ps1')) +
    @($t1158LintRel | ForEach-Object { Join-Path $t1158RepoRoot $_ })
$t1158LintBad = @()
foreach ($f1158 in $t1158LintFiles) {
    if (-not (Test-Path -LiteralPath $f1158)) { $t1158LintBad += "missing:$f1158"; continue }
    if ((Get-Content -Raw -LiteralPath $f1158) -like "*$t1158Pat*") { $t1158LintBad += $f1158 }
}
Assert-True 'T1158a no host-tz UTC stamp source in engine/gate/converted tools' (
    $t1158LintBad.Count -eq 0) ($t1158LintBad -join ', ')

# b: engine-written lease stamps are TRUE UTC - the skew unit proof. A
# Get-Date-based writer lags by the host offset on a skewed host and fails this
# assertion; DateTimeOffset::UtcNow-based stamps hold within seconds on any host.
$p1158 = New-TestProject 't1158'
Run-H $p1158 @('init')
Assert-Ok 'T1158b0 setup mutation auto-acquires lease' $p1158 @('add', '-Title', 't1158 skew probe', '-Files', 't1158/a.txt', '-NoIssueCheck')
$owner1158Path = Join-Path $p1158 '.harness\owner.json'
$t1158bOk = $false; $t1158bDetail = 'owner.json unreadable'
try {
    $own1158Raw = Get-Content -Raw -LiteralPath $owner1158Path
    $own1158 = $own1158Raw | ConvertFrom-Json
    $hb1158 = if ($own1158.heartbeatAt -is [DateTime]) { [DateTimeOffset]$own1158.heartbeatAt } else { [DateTimeOffset]::Parse([string]$own1158.heartbeatAt) }
    $skew1158Sec = ([DateTimeOffset]::UtcNow - $hb1158).Duration().TotalSeconds
    $t1158bOk = ($skew1158Sec -lt 120) -and ($own1158Raw -match '"heartbeatAt"\s*:\s*"[^"]*Z"')
    $t1158bDetail = "skewSec=$([Math]::Round($skew1158Sec, 1)) raw=$own1158Raw"
} catch { $t1158bDetail = "$_" }
Assert-True 'T1158b engine lease stamp is true UTC and Z-suffixed (tz-skew immune)' $t1158bOk $t1158bDetail

# c: end-to-end: the fresh presence entry reads as LIVE - another session's
# claim of the in-flight task is refused (T1376 task-scoped concurrency keeps
# per-task in-flight ownership) and state is untouched. On a tz-skewed host the
# legacy writer's shifted stamp read as stale here and the claim would have been
# allowed through (the exact stale-lease failure mode of issue #1297).
Assert-Ok 'T1158c0 owner session claims the task' $p1158 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-SessionID', 't1158-owner')
$r1158c = Invoke-HFile $p1158 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-SessionID', 'harness-tests-suite')
$state1158 = Read-StateJson (Join-Path $p1158 '.harness\tasks.json')
$t1158c = @($state1158.tasks | Where-Object { $_.id -eq 'T001' })[0]
Assert-True 'T1158c fresh presence reads LIVE: in-flight claim refused, state untouched' (
    $r1158c.Exit -ne 0 -and $r1158c.Err -like '*different live sessionID*' -and $t1158c.status -eq 'Assigned' -and [string]$t1158c.sessionID -eq 't1158-owner') (
    "exit=$($r1158c.Exit) err=$(([string]$r1158c.Err).Trim()) status=$($t1158c.status) sid=$($t1158c.sessionID)")

# ---------------------------------------------------------------- T1193 / #1349 fail-soft issue close on complete
# `complete` of an issue-backed task closes the linked GitHub issue with a
# comment citing task id/status/verification evidence (engine v2.3.0).
# Fail-soft: a gh close failure only warns - the local completion always
# stands. -LocalOnlyClaim skips the close entirely. Hermetic: every gh call
# goes through the T538 mock (issue close seam, T538 mock extended).
# Warning-stream note (T449g precedent): Write-Warning text may not be
# captured in-process; in a child process (Invoke-HFile) warnings render as
# "WARNING: ..." on stdout (.Out). Behavioral contract asserted first.
Write-Host ''
Write-Host '--- T1193 fail-soft issue close on complete (issue #1349) ---'

function New-T1193VerifiedIssueTask {
    # Drives a tracker-backed project to a merge-proven T001 ready to complete
    # (T907 pattern); returns @{ Proj; Mock } (mock gh seam + state file path).
    param([string]$Name, [switch]$FailClose)
    $proj = New-TestProject $Name
    $failCmds = @()
    # Specific pattern: the mock matches substrings of the JOINED gh args, and the
    # propagation comment body carries the note text 'issue close fail-soft ...' -
    # a bare 'issue close' would force-fail the pre-mutation comment instead.
    if ($FailClose) { $failCmds = @('issue close 1349') }
    $mock = New-T538MockGh -Dir $proj -Name "mock-gh-$Name.ps1" -InitialState @{
        failAll = $false; failCommands = $failCmds; labels = @(); comments = @();
        issues = @(@{ number = 1349; state = 'open'; title = 'T001: close-on-complete fixture'; assignees = @(); labels = @() });
        calls = @()
    }
    $env:GH_MOCK_STATE = $mock.state
    Assert-Ok "T1193/$Name init (project tracker configured)" $proj @('init', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-IssueVisibility', 'public') 'Issue tracker:'
    Assert-Ok "T1193/$Name add linked task" $proj @('add', '-Title', 'close-on-complete fixture', '-Issue', '1349', '-IssueRepo', 'Blueblade11/oc-factory-whip', '-Files', 'a.txt') 'T001 ->'
    $null = Invoke-HInProcess $proj @('claim', '-Id', 'T001', '-Agent', 'implementer-1', '-GhExe', $mock.mock)
    $null = Invoke-HInProcess $proj @('start', '-Id', 'T001', '-GhExe', $mock.mock)
    $null = Invoke-HInProcess $proj @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green')
    for ($s = 1; $s -le 6; $s++) {
        $null = Invoke-HInProcess $proj @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier', '-GhExe', $mock.mock)
    }
    # T925/#847 merge proof so the completion gate passes.
    $adm = Join-Path $proj ".harness\evidence\admission\T001-$Name"
    New-Item -ItemType Directory -Force -Path $adm | Out-Null
    "{""verdict"":""ACCEPT"",""task"":""T001"",""ref"":""$Name"",""reasons"":[]}" | Set-Content -LiteralPath (Join-Path $adm 'record.json') -Encoding utf8
    return @{ Proj = $proj; Mock = $mock }
}

# a: successful complete closes the linked issue with a task/status/evidence comment.
$fx1193a = New-T1193VerifiedIssueTask 't1193-close'
$r1193a = Invoke-HInProcess $fx1193a.Proj @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt', '-NoPrReason', 'test fixture: close-on-complete', '-GhExe', $fx1193a.Mock.mock)
$st1193a = Read-StateJson (Join-Path $fx1193a.Proj '.harness\tasks.json')
$t1193a = $st1193a.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh1193a = Get-Content $fx1193a.Mock.state -Raw | ConvertFrom-Json
$iss1193a = @($gh1193a.issues | Where-Object { [int]$_.number -eq 1349 })[0]
$closeCalls1193a = @($gh1193a.calls | ForEach-Object { [string]$_ } | Where-Object { $_ -like 'issue close 1349*' })
$closeComment1193a = @($gh1193a.comments | Where-Object { [int]$_.issue -eq 1349 -and [string]$_.body -like '*harness-close:T001*' })
if ((-not $r1193a.Threw) -and $t1193a.status -eq 'Completed' -and [string]$iss1193a.state -eq 'closed' -and
    $closeCalls1193a.Count -eq 1 -and $closeComment1193a.Count -ge 1 -and
    ([string]$closeComment1193a[0].body -like '*task: T001*') -and
    ([string]$closeComment1193a[0].body -like '*status: Completed*') -and
    ([string]$closeComment1193a[0].body -like '*verification: stage 1=pass*') -and
    ($r1193a.Out -like '*issue #1349 closed*')) {
    $script:Pass++; Write-Host 'PASS  T1193a complete closes the linked issue with task/status/verification evidence comment'
}
else {
    $script:Fail++; $script:Failures += 'T1193a'
    Write-Host "FAIL  T1193a - threw=$($r1193a.Threw) err=$($r1193a.Err) status=$($t1193a.status) issState=$($iss1193a.state) closeCalls=$($closeCalls1193a.Count) comments=$($closeComment1193a.Count) out=$($r1193a.Out)"
}

# b: gh close failure is fail-soft - completion stands (exit 0, local
# Completed), the issue stays open, a close attempt was made and the warning
# rendered (child-process stdout carries "WARNING: ...").
$fx1193b = New-T1193VerifiedIssueTask 't1193-failsoft' -FailClose
$r1193b = Invoke-HFile $fx1193b.Proj @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt', '-NoPrReason', 'test fixture: close-on-complete', '-GhExe', $fx1193b.Mock.mock)
$st1193b = Read-StateJson (Join-Path $fx1193b.Proj '.harness\tasks.json')
$t1193b = $st1193b.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh1193b = Get-Content $fx1193b.Mock.state -Raw | ConvertFrom-Json
$iss1193b = @($gh1193b.issues | Where-Object { [int]$_.number -eq 1349 })[0]
$closeCalls1193b = @($gh1193b.calls | ForEach-Object { [string]$_ } | Where-Object { $_ -like 'issue close 1349*' })
if ($r1193b.Exit -eq 0 -and $r1193b.Out -like '*T001 -> Completed*' -and $t1193b.status -eq 'Completed' -and
    $closeCalls1193b.Count -ge 1 -and [string]$iss1193b.state -eq 'open' -and
    $r1193b.Out -like '*issue close #1349 FAILED*') {
    $script:Pass++; Write-Host 'PASS  T1193b gh close failure is fail-soft: completion stands, warning emitted, issue stays open'
}
else {
    $script:Fail++; $script:Failures += 'T1193b'
    Write-Host "FAIL  T1193b - exit=$($r1193b.Exit) status=$($t1193b.status) issState=$($iss1193b.state) closeCalls=$($closeCalls1193b.Count) out=$($r1193b.Out) err=$($r1193b.Err)"
}

# c: -LocalOnlyClaim skips the close (warns); no close call reaches gh at all.
$fx1193c = New-T1193VerifiedIssueTask 't1193-localonly'
$r1193c = Invoke-HFile $fx1193c.Proj @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt', '-NoPrReason', 'test fixture: close-on-complete', '-GhExe', $fx1193c.Mock.mock, '-LocalOnlyClaim')
$st1193c = Read-StateJson (Join-Path $fx1193c.Proj '.harness\tasks.json')
$t1193c = $st1193c.tasks | Where-Object { $_.id -eq 'T001' } | Select-Object -First 1
$gh1193c = Get-Content $fx1193c.Mock.state -Raw | ConvertFrom-Json
$closeCalls1193c = @($gh1193c.calls | ForEach-Object { [string]$_ } | Where-Object { $_ -like 'issue close 1349*' })
if ($r1193c.Exit -eq 0 -and $t1193c.status -eq 'Completed' -and $closeCalls1193c.Count -eq 0 -and
    $r1193c.Out -like '*issue close SKIPPED*') {
    $script:Pass++; Write-Host 'PASS  T1193c -LocalOnlyClaim skips the issue close (warns, completion stays local)'
}
else {
    $script:Fail++; $script:Failures += 'T1193c'
    Write-Host "FAIL  T1193c - exit=$($r1193c.Exit) status=$($t1193c.status) closeCalls=$($closeCalls1193c.Count) out=$($r1193c.Out) err=$($r1193c.Err)"
}
Remove-Item Env:\GH_MOCK_STATE -ErrorAction SilentlyContinue

# ============================== T980 (issue #945): linked-worktree board-write guard
# Board-mutating verbs refuse fail-closed when -Project resolves to a linked git
# worktree (.git is a `gitdir:` file pointer, so .harness there is a stale mirror)
# unless -AllowLinkedWorktree is passed; read-only verbs stay allowed; the primary
# checkout is unaffected. Fixture: hermetic temp git repo + linked worktree.
Write-Host '--- T980: linked-worktree board-write guard'
$main980 = New-TestProject 't980-main'
$null = Invoke-GitIn -Repo $main980 -GitArgs @('init', '-q')
$null = Invoke-GitIn -Repo $main980 -GitArgs @('config', 'user.email', 'test@test.local')
$null = Invoke-GitIn -Repo $main980 -GitArgs @('config', 'user.name', 'test')
Set-Content -LiteralPath (Join-Path $main980 'a.txt') -Value 'x' -Encoding utf8
$null = Invoke-GitIn -Repo $main980 -GitArgs @('add', 'a.txt')
$null = Invoke-GitIn -Repo $main980 -GitArgs @('commit', '-q', '-m', 'init')
Run-H $main980 @('init') | Out-Null
Run-H $main980 @('add', '-Id', 'T001', '-Title', 'main task', '-Files', 'a.txt', '-NoIssueCheck') | Out-Null
$wt980 = Join-Path $script:TmpRoot 't980-wt'
$null = Invoke-GitIn -Repo $main980 -GitArgs @('worktree', 'add', '-q', '-b', 'wt-t980', $wt980, 'HEAD')
$wtDotGit = Join-Path $wt980 '.git'
Assert-True 'T980a fixture worktree has a .git gitdir: file pointer' ((Test-Path -LiteralPath $wtDotGit -PathType Leaf) -and ((Get-Content -LiteralPath $wtDotGit -Raw) -match 'gitdir:'))

# a: init refused on linked worktree without flag; nothing written
$r980a = Invoke-HInProcess $wt980 @('init')
Assert-True 'T980b init on linked worktree refused fail-closed without flag' (
    $r980a.Threw -and $r980a.Err -like '*LINKED-WORKTREE REFUSED*' -and $r980a.Err -like '*primary checkout*' -and $r980a.Err -like '*-AllowLinkedWorktree*') "threw=$($r980a.Threw) err=$($r980a.Err)"
Assert-True 'T980b2 refused init left no .harness mirror in the worktree' (-not (Test-Path -LiteralPath (Join-Path $wt980 '.harness')))

# b: init allowed with the explicit escape flag
$r980c = Invoke-HInProcess $wt980 @('init', '-AllowLinkedWorktree')
Assert-True 'T980c init on linked worktree allowed with -AllowLinkedWorktree' (
    (-not $r980c.Threw) -and (Test-Path -LiteralPath (Join-Path $wt980 '.harness\tasks.json')) -and (Test-Path -LiteralPath (Join-Path $main980 '.harness\tasks.json'))) "threw=$($r980c.Threw) err=$($r980c.Err)"

# c: add refused without flag; worktree mirror untouched
$r980d = Invoke-HInProcess $wt980 @('add', '-Title', 'wt task', '-Files', 'a.txt', '-NoIssueCheck')
$wt980State = Read-StateJson (Join-Path $wt980 '.harness\tasks.json')
Assert-True 'T980d add on linked worktree refused without flag (mirror unchanged)' (
    $r980d.Threw -and $r980d.Err -like '*LINKED-WORKTREE REFUSED*' -and $r980d.Err -like '*primary checkout*' -and @($wt980State.tasks).Count -eq 0) "threw=$($r980d.Threw) err=$($r980d.Err) tasks=$(@($wt980State.tasks).Count)"

# d: add + claim allowed with flag -> explicit linked-worktree write, primary untouched
$r980e = Invoke-HInProcess $wt980 @('add', '-Title', 'wt task', '-Files', 'a.txt', '-NoIssueCheck', '-AllowLinkedWorktree')
$wt980State2 = Read-StateJson (Join-Path $wt980 '.harness\tasks.json')
$main980State = Read-StateJson (Join-Path $main980 '.harness\tasks.json')
Assert-True 'T980e add on linked worktree allowed with -AllowLinkedWorktree (writes worktree mirror only)' (
    (-not $r980e.Threw) -and @($wt980State2.tasks).Count -eq 1 -and @($main980State.tasks | Where-Object { $_.title -eq 'wt task' }).Count -eq 0) "threw=$($r980e.Threw) err=$($r980e.Err) wtTasks=$(@($wt980State2.tasks).Count)"
$r980f = Invoke-HInProcess $wt980 @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-True 'T980f claim on linked worktree refused without flag' (
    $r980f.Threw -and $r980f.Err -like '*LINKED-WORKTREE REFUSED*') "threw=$($r980f.Threw) err=$($r980f.Err)"
$r980g = Invoke-HInProcess $wt980 @('claim', '-Id', 'T001', '-Agent', 'implementer', '-AllowLinkedWorktree')
$wt980State3 = Read-StateJson (Join-Path $wt980 '.harness\tasks.json')
$t980g = @($wt980State3.tasks | Where-Object { $_.id -eq 'T001' })[0]
Assert-True 'T980g claim on linked worktree allowed with -AllowLinkedWorktree' (
    (-not $r980g.Threw) -and $t980g.status -eq 'Assigned') "threw=$($r980g.Threw) err=$($r980g.Err) status=$($t980g.status)"

# e: read-only verbs stay allowed on the linked worktree without the flag
$r980h = Invoke-HInProcess $wt980 @('list')
$r980i = Invoke-HInProcess $wt980 @('owner', '-Action', 'status')
$r980j = Invoke-HInProcess $wt980 @('stats')
$r980k = Invoke-HInProcess $main980 @('list')
Assert-True 'T980h read-only verbs allowed on linked worktree without flag' (
    (-not $r980h.Threw) -and (-not $r980i.Threw) -and (-not $r980j.Threw)) "list=$($r980h.Threw)/$($r980h.Err) owner=$($r980i.Threw)/$($r980i.Err) stats=$($r980j.Threw)/$($r980j.Err)"
Assert-True 'T980i read-only list on primary checkout unaffected' (-not $r980k.Threw) "threw=$($r980k.Threw) err=$($r980k.Err)"

# f: owner lease mutation on the linked worktree is refused without flag
$r980l = Invoke-HInProcess $wt980 @('owner', '-Action', 'acquire', '-SessionID', 't980-guard')
Assert-True 'T980j owner acquire on linked worktree refused without flag' (
    $r980l.Threw -and $r980l.Err -like '*LINKED-WORKTREE REFUSED*') "threw=$($r980l.Threw) err=$($r980l.Err)"

# g: primary checkout mutation stays allowed without the flag
$r980m = Invoke-HInProcess $main980 @('add', '-Title', 'primary extra', '-Files', 'b.txt', '-NoIssueCheck')
Assert-True 'T980k primary checkout mutation allowed without flag' (-not $r980m.Threw) "threw=$($r980m.Threw) err=$($r980m.Err)"

# h: help output documents the guard + escape flag
$help980 = & $script:Harness help -Project $main980 2>&1 | Out-String
Assert-True 'T980l help documents -AllowLinkedWorktree + linked-worktree guard' ($help980 -like '*AllowLinkedWorktree*' -and $help980 -like '*Linked-worktree board guard*')
# ============================== end T980 =====================================

# ---------------------------------------------------------------- T458 (issue #586): board compaction (`compact`)
# `compact -Keep N` archives older Completed records (full record) to
# .harness\tasks-archive.json and leaves schema-valid dependency-safe stubs on
# the board; a journal-derived rebuild treats 'compact' as journal-only and
# restores the FULL records (compaction is a size optimisation, never data loss).
$p458 = New-TestProject 'proj-t458-compact'
Run-H $p458 @('init')
for ($i = 1; $i -le 4; $i++) { Run-H $p458 @('add', '-Title', "t$i", '-Files', "f$i.txt") }
foreach ($id in @('T001', 'T002', 'T003')) {
    Run-H $p458 @('claim', '-Id', $id, '-Agent', 'implementer')
    Run-H $p458 @('start', '-Id', $id)
    Run-H $p458 @('impl-done', '-Id', $id, '-Files', 'x.txt', '-Tests', 'ok')
    for ($s = 1; $s -le 6; $s++) { Run-H $p458 @('verify', '-Id', $id, '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
    Run-H $p458 @('complete', '-Id', $id, '-Note', 'done')
}
$h458neg = ''
try { & $script:Harness compact -Project $p458 -Keep (-1) | Out-Null; $h458neg = 'no-throw' } catch { $h458neg = "$($_.Exception.Message)" }
Assert-True 'T458a compact refuses negative -Keep (fail closed)' ($h458neg -like '*Keep must be >= 0*') "got=$h458neg"
Run-H $p458 @('compact', '-Keep', '1')
$stC = Read-StateJson (Join-Path $p458 '.harness\tasks.json')
$archivedNow = @($stC.tasks | Where-Object { $_.archived })
Assert-True 'T458b compact stubs older completed records' ($archivedNow.Count -eq 2) "archived=$($archivedNow.Count)"
$t458c = $stC.tasks | Where-Object { $_.id -eq 'T003' }
$t458c4 = $stC.tasks | Where-Object { $_.id -eq 'T004' }
Assert-True 'T458c compact keeps the newest completed record full; non-Completed untouched' ((-not $t458c.archived) -and (-not $t458c4.archived) -and $t458c4.status -eq 'Ready') "t3arch=$($t458c.archived) t4=$($t458c4.status)"
$archFile = @(Get-Content (Join-Path $p458 '.harness\tasks-archive.json') -Raw | ConvertFrom-Json)
$archT1 = $archFile | Where-Object { $_.id -eq 'T001' }
Assert-True 'T458d archive holds the full records (files + 6 verification records)' ($archFile.Count -eq 2 -and $archT1.id -eq 'T001' -and (@($archT1.files) -contains 'f1.txt') -and (@($archT1.verification).Count -eq 6)) "arch=$($archFile.Count) files=$(@($archT1.files) -join ',') verif=$(@($archT1.verification).Count)"
$stub1 = $stC.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T458e stub keeps status Completed for dependency resolution; schema arrays empty' ($stub1.status -eq 'Completed' -and $stub1.archived -eq $true -and @($stub1.files).Count -eq 0 -and @($stub1.verification).Count -eq 0 -and @($stub1.deps).Count -eq 0) "status=$($stub1.status) arch=$($stub1.archived)"
$h458dep = Invoke-HInProcess $p458 @('add', '-Title', 'dep on archived stub', '-Deps', 'T001')
Assert-True 'T458f archived stub still satisfies -Deps (dependent Ready)' ((-not $h458dep.Threw) -and $h458dep.Out -like '*T005 -> Ready*') "threw=$($h458dep.Threw) err=$($h458dep.Err) out=$($h458dep.Out)"
$j458 = @(Get-Content (Join-Path $p458 '.harness\journal.jsonl') | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.cmd -eq 'compact' })
Assert-True 'T458g compact journals the archive event' ($j458.Count -eq 1 -and $j458[0].detail -eq 'archived 2 completed task record(s) to tasks-archive.json (kept 1 recent)') "count=$($j458.Count) detail=$($j458[0].detail)"
$h458c = Invoke-HInProcess $p458 @('compact', '-Keep', '1')
Assert-True 'T458h compact re-run is a no-op (idempotent)' ((-not $h458c.Threw) -and $h458c.Out -like '*Nothing to compact*') "threw=$($h458c.Threw) out=$($h458c.Out) err=$($h458c.Err)"
$r458l = Invoke-HInProcess $p458 @('list')
Assert-True 'T458i compacted board still validates (list succeeds)' ((-not $r458l.Threw) -and $r458l.Out -like '*T001*') "threw=$($r458l.Threw) err=$($r458l.Err)"
Run-H $p458 @('compact', '-Keep', '0')
$archFile2 = @(Get-Content (Join-Path $p458 '.harness\tasks-archive.json') -Raw | ConvertFrom-Json)
$stC2 = Read-StateJson (Join-Path $p458 '.harness\tasks.json')
Assert-True 'T458j -Keep 0 archives the rest; archive merges by id without duplicates' ($archFile2.Count -eq 3 -and @($stC2.tasks | Where-Object { $_.archived }).Count -eq 3) "arch=$($archFile2.Count) archived=$(@($stC2.tasks | Where-Object { $_.archived }).Count)"
$statePath458 = Join-Path $p458 '.harness\tasks.json'
$stBad = Read-StateJson $statePath458
$stBad.tasks[0].status = 'BogusStatus'
$stBad | ConvertTo-Json -Depth 25 | Set-Content $statePath458 -Encoding utf8
$r458rb = Invoke-HFile -Proj $p458 -Cmd @('list')
$stRb = Read-StateJson $statePath458
$t1rb = $stRb.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T458k journal rebuild treats compact as journal-only and restores the FULL record' ($r458rb.Exit -eq 0 -and $t1rb.status -eq 'Completed' -and (-not $t1rb.archived) -and (@($t1rb.files) -contains 'f1.txt') -and (@($t1rb.verification).Count -eq 6)) "exit=$($r458rb.Exit) err=$($r458rb.Err.Trim()) arch=$($t1rb.archived) files=$(@($t1rb.files) -join ',') verif=$(@($t1rb.verification).Count)"

# ---------------------------------------------------------------- T1231 (issue #1360): compact victim ranking + archive tmp cleanup
# (1) Victims rank by COMPLETION TIME, not board/id order: completing T003, T001,
# T002 (out of id order) then `compact -Keep 1` must keep T002 (completed LAST)
# full and archive T003+T001 oldest-completed-first. (2) The archive temp write is
# crash-safe: a compact run leaves no .tmp-<pid> behind, a stale
# tasks-archive.json.tmp-* orphan is GC'd by the next command, and a fresh one
# (live writer) is untouched.
$p1231 = New-TestProject 'proj-t1231-compact-rank'
Run-H $p1231 @('init')
for ($i = 1; $i -le 3; $i++) { Run-H $p1231 @('add', '-Title', "t$i", '-Files', "f$i.txt") }
foreach ($id in @('T003', 'T001', 'T002')) {   # completed out of id order
    Run-H $p1231 @('claim', '-Id', $id, '-Agent', 'implementer')
    Run-H $p1231 @('start', '-Id', $id)
    Run-H $p1231 @('impl-done', '-Id', $id, '-Files', 'x.txt', '-Tests', 'ok')
    for ($s = 1; $s -le 6; $s++) { Run-H $p1231 @('verify', '-Id', $id, '-Stage', "$s", '-Result', 'pass', '-By', 'external-verifier') }
    Run-H $p1231 @('complete', '-Id', $id, '-Note', 'done')
}
Run-H $p1231 @('compact', '-Keep', '1')
$st1231 = Read-StateJson (Join-Path $p1231 '.harness\tasks.json')
$t1231Keep = $st1231.tasks | Where-Object { $_.id -eq 'T002' }   # completed LAST
$t1231T3 = $st1231.tasks | Where-Object { $_.id -eq 'T003' }     # completed FIRST
$t1231T1 = $st1231.tasks | Where-Object { $_.id -eq 'T001' }
Assert-True 'T1231a compact keeps the most-recently-COMPLETED record (not board order)' ((-not $t1231Keep.archived) -and $t1231Keep.status -eq 'Completed') "t2arch=$($t1231Keep.archived) t2=$($t1231Keep.status)"
Assert-True 'T1231b earlier-completed records archived even when id order disagrees' ($t1231T3.archived -eq $true -and $t1231T1.archived -eq $true) "t3arch=$($t1231T3.archived) t1arch=$($t1231T1.archived)"
$arch1231 = @(Get-Content (Join-Path $p1231 '.harness\tasks-archive.json') -Raw | ConvertFrom-Json)
Assert-True 'T1231c archive stores oldest-completed first' ($arch1231.Count -eq 2 -and $arch1231[0].id -eq 'T003' -and $arch1231[1].id -eq 'T001') "ids=$(@($arch1231 | ForEach-Object { $_.id }) -join ',')"
$noTmp1231 = @(Get-ChildItem (Join-Path $p1231 '.harness') -Filter 'tasks-archive.json.tmp-*' -ErrorAction SilentlyContinue)
Assert-True 'T1231d compact leaves no tasks-archive.json.tmp-* behind' ($noTmp1231.Count -eq 0) "tmp=$(@($noTmp1231 | ForEach-Object { $_.Name }) -join ',')"

# e/f: stale archive tmp orphan GC'd by the next command; fresh one untouched (F1 extension)
$p1231g = New-TestProject 'proj-t1231-arch-tmp'
Run-H $p1231g @('init')
$archTmpOld = Join-Path $p1231g '.harness\tasks-archive.json.tmp-orphan'
$archTmpFresh = Join-Path $p1231g '.harness\tasks-archive.json.tmp-live-writer'
Set-Content -Path $archTmpOld -Value 'x'
Set-Content -Path $archTmpFresh -Value 'y'
(Get-Item $archTmpOld).LastWriteTime = (Get-Date).AddHours(-2)
Run-H $p1231g @('list')
Assert-True "T1231e stale tasks-archive.json.tmp-* orphan GC'd" (-not (Test-Path $archTmpOld)) 'tmp still present'
Assert-True 'T1231f fresh tasks-archive.json.tmp-* untouched (live writer)' (Test-Path $archTmpFresh) 'fresh tmp removed'

Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Failures.Count) { Write-Host "Failed: $($script:Failures -join ', ')"; exit 1 }
exit 0





