#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/syntax-guard.ps1 (T369/SG-2 / #456; expands the
    initial T368/SG-1 suite from #455).

.DESCRIPTION
    S1-S7 coverage:
      S1  bad single file -> exit 1, error includes file:line:col; multi-error
          file reports every error; usage/input errors -> exit 2
      S2  good single file -> exit 0 (plain, empty, BOM and .psd1 data files)
      S3  full-tree catches one bad file among good files; excluded dirs and
          non-PowerShell extensions are ignored; ordinal-deterministic order;
          non-recursive root; custom -Exclude
      S4  Test-PsParse result shape and Assert-PsParseAfterWrite reads back and
          throws on parse error / missing file
      S5  single-file check stays fast: CLI bounded relative to host launch
          plus in-process sub-quadratic scaling proof (T1170)
      S6  cross-edition PS5.1/PS7 parse+CLI agreement (same exit code and same
          error line:col for good, bad and [switch], fixtures)
      S7  exact [switch], interpolation defect regression (plus the fixed and
          valid-switch controls, so the fixture is genuinely the defect)

    Every fixture is written under a fresh TEMP directory and removed
    afterwards; nothing outside TEMP is touched.

    Run with either edition:
      pwsh -NoProfile -File tools/syntax-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/syntax-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'syntax-guard.ps1'
if (-not (Test-Path -LiteralPath $guard)) { Write-Error "missing $guard"; exit 2 }

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
$failDetails = New-Object System.Collections.Generic.List[object]
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; $script:failDetails.Add(@{ Name = $Name; Detail = $Detail }); Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Write-Fixture {
    # Write a text fixture. Default is UTF-8 with BOM (S10-compliant). Use -NoBom
    # for fixtures that intentionally test missing-BOM behavior.
    param([string]$Path, [string]$Content, [switch]$Bom, [switch]$NoBom)
    $useBom = $true
    if ($NoBom.IsPresent) { $useBom = $false }
    if ($Bom.IsPresent) { $useBom = $true }
    $enc = New-Object System.Text.UTF8Encoding($useBom)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Invoke-GuardCli {
    # Run the guard in a child process and capture exit code + merged output.
    # EAP is relaxed around the call: usage errors go to stderr and Windows
    # PowerShell 5.1 turns unredirected native stderr into a terminating error
    # under EAP Stop.
    param([string]$Exe, [string[]]$GuardArgs = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = -1
    try {
        $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File $guard @GuardArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Out = $out }
}

function Get-ErrorLocations {
    # "line:col" of every reported parse error, in output order.
    param([string]$Output)
    return @([regex]::Matches($Output, ':(\d+):(\d+):') | ForEach-Object { $_.Groups[1].Value + ':' + $_.Groups[2].Value })
}

$work = Join-Path $env:TEMP ('syntax-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$work = (Get-Item -LiteralPath $work).FullName

try {
    # ------------------------------------------------------------------------
    Write-Host 'S1. bad single file -> exit 1 with file:line:col; usage errors -> exit 2'
    $bad = Join-Path $work 'bad.ps1'
    Write-Fixture $bad "param(`n    [string]`$Name`n    if (`$true) { }`n)`n"
    $r = Invoke-GuardCli $hostExe @('-File', $bad)
    Assert 'S1a exits 1 on parse error' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S1b output includes file:line:col' ($r.Out -match ([regex]::Escape($bad) + ':\d+:\d+:')) "out=$($r.Out)"
    Assert 'S1c output includes FAIL summary' ($r.Out -match 'syntax-guard: FAIL') "out=$($r.Out)"

    $multi = Join-Path $work 'multi-error.ps1'
    Write-Fixture $multi "function A {`n    if (`$true) {`n}`nfunction B {`n    foreach (`$x in) {`n}`n"
    $r = Invoke-GuardCli $hostExe @('-File', $multi)
    Assert 'S1d multi-error file exits 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S1e multi-error file reports every error' (@(Get-ErrorLocations $r.Out).Count -ge 2) "out=$($r.Out)"
    Assert 'S1f multi-error summary counts one file' ($r.Out -match 'syntax-guard: FAIL \(1 file\(s\) with errors,') "out=$($r.Out)"

    $r = Invoke-GuardCli $hostExe @()
    Assert 'S1g no -File/-Root exits 2' ($r.Code -eq 2) "exit=$($r.Code)"
    $r = Invoke-GuardCli $hostExe @('-File', $bad, '-Root', $work)
    Assert 'S1h -File and -Root together exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    $missing = Join-Path $work 'nope.ps1'
    $r = Invoke-GuardCli $hostExe @('-File', $missing)
    Assert 'S1i missing file exits 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'S1j missing file message names the path' ($r.Out -match 'file not found') "out=$($r.Out)"
    $r = Invoke-GuardCli $hostExe @('-Root', (Join-Path $work 'no-such-dir'))
    Assert 'S1k missing root exits 2' ($r.Code -eq 2) "exit=$($r.Code)"

    # ------------------------------------------------------------------------
    Write-Host 'S2. good single file -> exit 0'
    $good = Join-Path $work 'good.ps1'
    Write-Fixture $good "#Requires -Version 5.1`nparam([string]`$Name = 'ok')`nWrite-Output `"hi `$Name`"`n"
    $r = Invoke-GuardCli $hostExe @('-File', $good)
    Assert 'S2a exits 0 on clean file' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S2b output includes OK summary' ($r.Out -match 'syntax-guard: OK \(1 file\(s\) checked\)') "out=$($r.Out)"

    $empty = Join-Path $work 'empty.ps1'
    Write-Fixture $empty ''
    $r = Invoke-GuardCli $hostExe @('-File', $empty)
    Assert 'S2c empty file exits 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $bom = Join-Path $work 'bom.ps1'
    Write-Fixture $bom "Write-Output 'bom'`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $bom)
    Assert 'S2d UTF-8 BOM file exits 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $data = Join-Path $work 'data.psd1'
    Write-Fixture $data "@{`n    ModuleVersion = '1.0.0'`n    FunctionsToExport = @('Get-A')`n}`n"
    $r = Invoke-GuardCli $hostExe @('-File', $data)
    Assert 'S2e .psd1 data file exits 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # ------------------------------------------------------------------------
    Write-Host 'S3. full-tree catches one bad file among good files'
    $tree = Join-Path $work 'tree'
    $sub = Join-Path $tree 'sub'
    $skipDir = Join-Path $tree 'node_modules'
    $harnessDir = Join-Path $tree '.harness'
    New-Item -ItemType Directory -Force -Path $sub | Out-Null
    New-Item -ItemType Directory -Force -Path $skipDir | Out-Null
    New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    Write-Fixture (Join-Path $tree 'a.ps1') "Write-Output 'a'`n"
    Write-Fixture (Join-Path $sub 'b.psm1') "function Get-B { 'b' }`n"
    Write-Fixture (Join-Path $sub 'bad.ps1') "function Broken {`n    if (`$true) {`n}`n"
    # Bad files that must NOT be reported: excluded directories, non-PS extension.
    Write-Fixture (Join-Path $skipDir 'ignored.ps1') "function {`n"
    Write-Fixture (Join-Path $harnessDir 'ignored.ps1') "function {`n"
    Write-Fixture (Join-Path $tree 'notes.txt') "function {`n"
    $r = Invoke-GuardCli $hostExe @('-Root', $tree, '-Recurse')
    Assert 'S3a exits 1 when tree contains bad file' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'S3b reports the bad file' ($r.Out -match [regex]::Escape((Join-Path $sub 'bad.ps1'))) "out=$($r.Out)"
    Assert 'S3c does not report excluded node_modules file' ($r.Out -notmatch [regex]::Escape((Join-Path $skipDir 'ignored.ps1'))) "out=$($r.Out)"
    Assert 'S3d does not report excluded .harness file' ($r.Out -notmatch [regex]::Escape((Join-Path $harnessDir 'ignored.ps1'))) "out=$($r.Out)"
    Assert 'S3e does not report non-PowerShell extension' ($r.Out -notmatch [regex]::Escape((Join-Path $tree 'notes.txt'))) "out=$($r.Out)"
    Assert 'S3f summary counts one file with errors' ($r.Out -match 'syntax-guard: FAIL \(1 file\(s\) with errors,') "out=$($r.Out)"

    # Deterministic ordinal order: 'A.ps1' < 'b.psm1' < 'c.ps1' (uppercase first).
    $tree2 = Join-Path $work 'tree-order'
    New-Item -ItemType Directory -Force -Path $tree2 | Out-Null
    Write-Fixture (Join-Path $tree2 'c.ps1') "function {`n"
    Write-Fixture (Join-Path $tree2 'A.ps1') "function {`n"
    Write-Fixture (Join-Path $tree2 'b.psm1') "function {`n"
    Write-Fixture (Join-Path $tree2 'ok.ps1') "Write-Output 'ok'`n"
    $r = Invoke-GuardCli $hostExe @('-Root', $tree2, '-Recurse')
    $order = @([regex]::Matches($r.Out, '(?m)^' + [regex]::Escape($tree2) + '\\([^\\:]+):\d+:\d+:') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    Assert 'S3g reported files are in ordinal order' (($order -join ',') -eq 'A.ps1,b.psm1,c.ps1') "order=$($order -join ',')"

    $r = Invoke-GuardCli $hostExe @('-Root', $tree)
    Assert 'S3h non-recursive root exits 0 (bad file is in sub/)' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S3i non-recursive root checks only top-level files' ($r.Out -match 'syntax-guard: OK \(1 file\(s\) checked\)') "out=$($r.Out)"

    $r = Invoke-GuardCli $hostExe @('-Root', $tree2, '-Recurse', '-Exclude', 'b.psm1')
    Assert 'S3j custom -Exclude file is not reported' ($r.Out -notmatch [regex]::Escape((Join-Path $tree2 'b.psm1'))) "out=$($r.Out)"
    Assert 'S3k custom -Exclude keeps the other bad files' ($r.Out -match 'syntax-guard: FAIL \(2 file\(s\) with errors,') "out=$($r.Out)"

    # ------------------------------------------------------------------------
    Write-Host 'S4. Test-PsParse shape + Assert-PsParseAfterWrite reads back and throws'
    . $guard
    $resGood = Test-PsParse -File $good
    Assert 'S4a Test-PsParse clean file Ok' ($resGood.Ok -eq $true)
    Assert 'S4b Test-PsParse clean file has zero errors' (@($resGood.Errors).Count -eq 0) "errors=$(@($resGood.Errors).Count)"
    Assert 'S4c Test-PsParse resolves the file path' ($resGood.File -eq (Resolve-Path -LiteralPath $good).Path) "file=$($resGood.File)"
    $resBad = Test-PsParse -File $bad
    Assert 'S4d Test-PsParse flags bad file' ($resBad.Ok -eq $false)
    $shapeOk = $true
    foreach ($e in @($resBad.Errors)) {
        if ($e.Line -le 0 -or [string]::IsNullOrWhiteSpace($e.Message)) { $shapeOk = $false }
    }
    Assert 'S4e errors carry line and message' ($shapeOk -and (@($resBad.Errors).Count -ge 1)) "errors=$(($resBad.Errors | ForEach-Object { $_.Line }) -join ',')"
    $readBack = Assert-PsParseAfterWrite -File $good
    Assert 'S4f Assert-PsParseAfterWrite returns Ok for clean file' ($null -ne $readBack -and $readBack.Ok -eq $true)
    $threw = $false
    $threwMsg = ''
    try {
        Assert-PsParseAfterWrite -File $bad | Out-Null
    }
    catch {
        $threw = $true
        $threwMsg = $_.Exception.Message
    }
    Assert 'S4g Assert-PsParseAfterWrite throws on parse error' $threw
    Assert 'S4h throw message includes file path' ($threwMsg -match [regex]::Escape($bad)) "msg=$threwMsg"
    Assert 'S4i throw message includes line detail' ($threwMsg -match ':\d+:\d+:') "msg=$threwMsg"
    $missingThrew = $false
    $missingMsg = ''
    try { Assert-PsParseAfterWrite -File (Join-Path $work 'nope.ps1') | Out-Null }
    catch { $missingThrew = $true; $missingMsg = $_.Exception.Message }
    Assert 'S4j Assert-PsParseAfterWrite throws on missing file' $missingThrew
    Assert 'S4k missing-file throw says not found' ($missingMsg -match 'not found') "msg=$missingMsg"

    # ------------------------------------------------------------------------
    Write-Host 'S5. single-file check stays fast (load-tolerant)'
    # T1170: the old fixed 2s CLI wall-clock ceiling flaked under CI load
    # (run 52946140640: elapsed=2.854s, dominated by PowerShell process cold
    # start). S5b is now load-relative: the guard CLI (best of 2 runs, so one
    # preempted run cannot flake it) must stay within a small multiple of a
    # cold host launch of an equivalent -File script measured in the same
    # window (before and after; the larger baseline wins), plus a fixed
    # computation allowance. Because load inflates both sides, a real slowdown
    # or hang still fails. Measured ratios: idle ~1.3-2.1x; with 14 spinner
    # processes host launch ~1.7-2.1s and guard CLI ~2.5-3.5s (ratio ~1.2-1.8x,
    # where the old 2s ceiling failed every sample); with 42 spinners ~4s launch
    # vs ~7-12s guard (ratio ~1.5-3.0x).
    $noop = Join-Path $work 'noop.ps1'
    Write-Fixture $noop "exit 0`n"
    function Measure-HostLaunchSeconds {
        $b = [System.Diagnostics.Stopwatch]::StartNew()
        & $hostExe -NoProfile -ExecutionPolicy Bypass -File $noop | Out-Null
        $b.Stop()
        return $b.Elapsed.TotalSeconds
    }
    $launchBefore = Measure-HostLaunchSeconds
    $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-GuardCli $hostExe @('-File', $good)
    $sw1.Stop()
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $r2 = Invoke-GuardCli $hostExe @('-File', $good)
    $sw2.Stop()
    $launchAfter = Measure-HostLaunchSeconds
    $cliSec = [Math]::Min($sw1.Elapsed.TotalSeconds, $sw2.Elapsed.TotalSeconds)
    $launchBaselineSec = [Math]::Max($launchBefore, $launchAfter)
    $cliAllowanceSec = ($launchBaselineSec * 4.0) + 2.0
    Assert 'S5a exits 0' (($r.Code -eq 0) -and ($r2.Code -eq 0)) "exit=$($r.Code)/$($r2.Code)"
    Assert 'S5b CLI stays within 4x host launch + 2s' ($cliSec -le $cliAllowanceSec) ("minElapsed={0:n3}s run1={1:n3}s run2={2:n3}s launchBefore={3:n3}s launchAfter={4:n3}s allowance={5:n3}s" -f $cliSec, $sw1.Elapsed.TotalSeconds, $sw2.Elapsed.TotalSeconds, $launchBefore, $launchAfter, $cliAllowanceSec)

    # S5c: structural proof of non-quadratic scaling instead of a wall-clock
    # bound. Parsing a 4800-line fixture (8x the 600-line fixture) must cost at
    # most 24x the best-of-5 in-process parse time of the 600-line fixture
    # (plus a 5ms floor): linear scaling measures ~5-10x, quadratic ~64x.
    $bigLines = @()
    for ($i = 0; $i -lt 600; $i++) { $bigLines += "function Get-Fixture$i { return $i }" }
    $big = Join-Path $work 'big.ps1'
    Write-Fixture $big (($bigLines -join "`n") + "`n")
    $biggerLines = @()
    for ($i = 0; $i -lt 4800; $i++) { $biggerLines += "function Get-Fixture$i { return $i }" }
    $bigger = Join-Path $work 'bigger.ps1'
    Write-Fixture $bigger (($biggerLines -join "`n") + "`n")
    [void](Test-PsParse -File $big)  # first-call/JIT warmup, not timed
    function Get-BestParseSeconds {
        param([string]$Path, [int]$Reps)
        $best = [double]::MaxValue
        $allOk = $true
        for ($rep = 0; $rep -lt $Reps; $rep++) {
            $t = [System.Diagnostics.Stopwatch]::StartNew()
            $res = Test-PsParse -File $Path
            $t.Stop()
            if (-not $res.Ok) { $allOk = $false }
            if ($t.Elapsed.TotalSeconds -lt $best) { $best = $t.Elapsed.TotalSeconds }
        }
        return [pscustomobject]@{ Ok = $allOk; Best = $best }
    }
    $smallParse = Get-BestParseSeconds -Path $big -Reps 5
    $scaledParse = Get-BestParseSeconds -Path $bigger -Reps 5
    $parseDenomSec = [Math]::Max($smallParse.Best, 0.005)
    $parseRatio = $scaledParse.Best / $parseDenomSec
    Assert 'S5c in-process parse scales sub-quadratically (4800 lines <= 24x 600 lines)' (($smallParse.Ok -eq $true) -and ($scaledParse.Ok -eq $true) -and ($parseRatio -le 24.0)) ("ok=$($smallParse.Ok)/$($scaledParse.Ok) t600={0:n4}s t4800={1:n4}s ratio={2:n1}" -f $smallParse.Best, $scaledParse.Best, $parseRatio)

    # ------------------------------------------------------------------------
    Write-Host 'S6. cross-edition PS5.1/PS7 agreement'
    $selfTokens = $null
    $selfErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($guard, [ref]$selfTokens, [ref]$selfErrors)
    Assert 'S6a guard parses in current edition' (@($selfErrors).Count -eq 0) ((@($selfErrors) | ForEach-Object { $_.Message }) -join '; ')
    $testTokens = $null
    $testErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$testTokens, [ref]$testErrors)
    Assert 'S6b test parses in current edition' (@($testErrors).Count -eq 0) ((@($testErrors) | ForEach-Object { $_.Message }) -join '; ')

    $otherHost = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    else {
        $c = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    if ($otherHost) {
        $defect = Join-Path $work 'switch-defect.ps1'
        $defectSource = @(
            '# broken script (regression fixture)'
            'param('
            '    [switch],'
            '    [int]$CpuPercent'
            ')'
            'Write-Output $CpuPercent'
        ) -join "`n"
        Write-Fixture $defect $defectSource
        foreach ($fx in @(
            @{ Name = 'good'; Path = $good },
            @{ Name = 'bad'; Path = $bad },
            @{ Name = '[switch], defect'; Path = $defect }
        )) {
            $cur = Invoke-GuardCli $hostExe @('-File', $fx.Path)
            $oth = Invoke-GuardCli $otherHost @('-File', $fx.Path)
            $same = ($cur.Code -eq $oth.Code) -and ((@(Get-ErrorLocations $cur.Out) -join ',') -eq (@(Get-ErrorLocations $oth.Out) -join ','))
            Assert "S6: $($fx.Name) edition agreement (exit + line:col)" $same ("cur=$($cur.Code)/" + (@(Get-ErrorLocations $cur.Out) -join ',') + " other=$($oth.Code)/" + (@(Get-ErrorLocations $oth.Out) -join ','))
        }
    }
    else {
        Write-Host '  SKIP  S6 other PowerShell edition (not installed)'
    }

    # ------------------------------------------------------------------------
    Write-Host 'S7. exact [switch], interpolation defect regression'
    # Exact defect shape: a param block with a stray [switch], token (missing
    # variable name) - the interpolation/authoring defect that produced broken
    # dispatch scripts. The guard must catch this before commit/impl-done.
    $defectCli = Join-Path $work 'switch-defect-cli.ps1'
    Write-Fixture $defectCli "param(`n    [switch],`n    [int]`$CpuPercent`n)`nWrite-Output `$CpuPercent`n"
    $parse = Test-PsParse -File $defectCli
    Assert 'S7a Test-PsParse flags [switch], defect' (-not $parse.Ok) "ok=$($parse.Ok) errors=$(@($parse.Errors).Count)"
    $defectLines = @($parse.Errors | ForEach-Object { $_.Line })
    Assert 'S7b error is located on the [switch], line' ($defectLines -contains 2) "lines=$($defectLines -join ',')"
    $s7Threw = $false
    try { Assert-PsParseAfterWrite -File $defectCli | Out-Null } catch { $s7Threw = $true }
    Assert 'S7c Assert-PsParseAfterWrite throws on [switch], defect' $s7Threw
    $r = Invoke-GuardCli $hostExe @('-File', $defectCli)
    Assert 'S7d CLI exits 1 on [switch], defect' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S7e CLI reports the defect at file:line:col' ($r.Out -match ([regex]::Escape($defectCli) + ':2:\d+:')) "out=$($r.Out)"

    # Controls: the same fixture with a name, and a normal switch parameter,
    # parse cleanly - so S7 fails only because of the exact defect.
    $fixed = Join-Path $work 'switch-fixed.ps1'
    Write-Fixture $fixed "param(`n    [switch]`$Flag,`n    [int]`$CpuPercent`n)`nWrite-Output `$CpuPercent`n"
    $fixedRes = Test-PsParse -File $fixed
    Assert 'S7f control: [switch]$Flag parses cleanly' ($fixedRes.Ok) "errors=$(@($fixedRes.Errors).Count)"
    $validSwitch = Join-Path $work 'switch-valid.ps1'
    Write-Fixture $validSwitch "param([switch]`$Force)`nif (`$Force) { Write-Output 'forced' }`n"
    $validRes = Test-PsParse -File $validSwitch
    Assert 'S7g control: valid [switch] parameter parses cleanly' ($validRes.Ok) "errors=$(@($validRes.Errors).Count)"

    # ------------------------------------------------------------------------
    Write-Host 'S8. S10 BOM rule (T517/#678)'
    $bomOk = Join-Path $work 'bom-ok.ps1'
    Write-Fixture $bomOk "Write-Output 'ok'`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $bomOk)
    Assert 'S8a .ps1 with UTF-8 BOM passes S10' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $noBom = Join-Path $work 'no-bom.ps1'
    Write-Fixture $noBom "Write-Output 'no bom'`n" -NoBom
    $r = Invoke-GuardCli $hostExe @('-File', $noBom)
    Assert 'S8b .ps1 without BOM fails S10' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S8c S10 failure message identifies rule and BOM' ($r.Out -match 'S10' -and $r.Out -match 'BOM') "out=$($r.Out)"
    Assert 'S8d S10 failure includes file:line:col' ($r.Out -match ([regex]::Escape($noBom) + ':\d+:\d+:')) "out=$($r.Out)"

    . $guard
    $bomRes = @(Test-SyntaxGuardBom -File $bomOk)
    Assert 'S8e Test-SyntaxGuardBom returns empty for BOM file' ($bomRes.Count -eq 0) "count=$($bomRes.Count)"
    $noBomRes = @(Test-SyntaxGuardBom -File $noBom)
    Assert 'S8f Test-SyntaxGuardBom returns S10 error for no-BOM file' ($noBomRes.Count -ge 1 -and $noBomRes[0].Rule -eq 'S10') "count=$($noBomRes.Count)"

    # G7 exemption: root tools/doctor.ps1 path shape is exempted from S10/S11 checks (content untouched by this task).
    $g7Root = Join-Path $work 'g7root'
    $g7Tools = Join-Path $g7Root 'tools'
    New-Item -ItemType Directory -Force -Path $g7Tools | Out-Null
    $g7Doctor = Join-Path $g7Tools 'doctor.ps1'
    Write-Fixture $g7Doctor "Write-Output 'no bom but g7 exempt'`n" -NoBom  # no BOM on purpose
    $r = Invoke-GuardCli $hostExe @('-Root', $g7Root, '-Recurse')
    # doctor.ps1 is the only file and is G7-exempt for S10/S11; parse still runs and should pass.
    Assert 'S8g G7 root tools/doctor.ps1 exempt from S10 (parse still enforced)' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # ------------------------------------------------------------------------
    Write-Host 'S9. S11 ASCII-only rule for PS5.1-run scripts (T517/#678)'
    $asciiOk = Join-Path $work 'ascii-ok.ps1'
    Write-Fixture $asciiOk "Write-Output 'hello-ascii'`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $asciiOk)
    Assert 'S9a ASCII-only PS5.1-run .ps1 passes S11' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $emdash = Join-Path $work 'emdash.ps1'
    # U+2014 em dash in a comment (written as UTF-8 with BOM).
    $emdashText = "# comment " + [string][char]0x2014 + " em dash`nWrite-Output 'x'`n"
    $encBom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($emdash, $emdashText, $encBom)
    $r = Invoke-GuardCli $hostExe @('-File', $emdash)
    Assert 'S9b em dash (U+2014) fails S11' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S9c S11 failure identifies rule and codepoint' ($r.Out -match 'S11' -and $r.Out -match 'U\+2014') "out=$($r.Out)"
    Assert 'S9d S11 failure includes file:line:col' ($r.Out -match ([regex]::Escape($emdash) + ':\d+:\d+:')) "out=$($r.Out)"

    $emoji = Join-Path $work 'emoji.ps1'
    # Emoji: U+1F600 (grinning face) is a surrogate pair in .NET char array; use string directly.
    $emojiText = "# " + [System.Char]::ConvertFromUtf32(0x1F600) + " face`nWrite-Output 'x'`n"
    [System.IO.File]::WriteAllText($emoji, $emojiText, $encBom)
    $r = Invoke-GuardCli $hostExe @('-File', $emoji)
    Assert 'S9e emoji fails S11' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S9f emoji failure identifies S11' ($r.Out -match 'S11') "out=$($r.Out)"

    # PS7-only script is exempt from S11 (not PS5.1-run).
    $ps7only = Join-Path $work 'ps7-only.ps1'
    $ps7Text = "#Requires -Version 7.0`n# " + [string][char]0x2014 + " em dash is ok in PS7-only script`nWrite-Output 'ok'`n"
    [System.IO.File]::WriteAllText($ps7only, $ps7Text, $encBom)
    $r = Invoke-GuardCli $hostExe @('-File', $ps7only)
    Assert 'S9g PS7-only script exempt from S11' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $asciiRes = @(Test-SyntaxGuardAscii -File $asciiOk)
    Assert 'S9h Test-SyntaxGuardAscii returns empty for ASCII file' ($asciiRes.Count -eq 0) "count=$($asciiRes.Count)"
    $emdashRes = @(Test-SyntaxGuardAscii -File $emdash)
    Assert 'S9i Test-SyntaxGuardAscii returns S11 error for em dash' ($emdashRes.Count -ge 1 -and $emdashRes[0].Rule -eq 'S11') "count=$($emdashRes.Count)"

    # ------------------------------------------------------------------------
    Write-Host 'S11. G7-exempt module sources still pass direct S11 ASCII check (T1136/#1146)'
    # Whole-tree guard skips S10/S11/S12 for G7-exempt paths via
    # Test-SyntaxGuardG7Exempt. The module side mirrors must still be ASCII-only
    # (PS5.1-run), so assert the direct S11 probe returns zero findings.
    $repoRoot = Split-Path -Parent $PSScriptRoot
    foreach ($g7Rel in @(
        'modules\factory-tools\tools\backup.ps1',
        'modules\factory-tools\tools\doctor.ps1',
        'modules\factory-tools\tools\restore.ps1'
    )) {
        $g7Path = Join-Path $repoRoot $g7Rel
        $g7Name = [System.IO.Path]::GetFileName($g7Rel)
        Assert "S11: $g7Name module source exists" (Test-Path -LiteralPath $g7Path) "path=$g7Path"
        if (-not (Test-Path -LiteralPath $g7Path)) { continue }
        Assert "S11: $g7Name is G7-exempt in the whole-tree guard" (Test-SyntaxGuardG7Exempt -File $g7Path -Root $repoRoot) "path=$g7Path"
        $g7Ascii = @(Test-SyntaxGuardAscii -File $g7Path)
        Assert "S11: $g7Name module source has zero S11 non-ASCII findings" ($g7Ascii.Count -eq 0) ("count=$($g7Ascii.Count) first=" + (@($g7Ascii | Select-Object -First 1 | ForEach-Object { "L$($_.Line):$($_.Text)" }) -join ''))
    }

    # ------------------------------------------------------------------------
    Write-Host 'S10. S12 mojibake regression rule (T544/#714)'
    $cleanMd = Join-Path $work 'clean.md'
    $cleanMdText = "# Clean doc`n`nThis is ASCII only.`n"
    $encNoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($cleanMd, $cleanMdText, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $cleanMd)
    Assert 'S10a clean ASCII .md passes S12' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $badMd = Join-Path $work 'mojibake.md'
    $sig = [string][char]0x0393 + [string][char]0x00F6 + [string][char]0x00BC + [string][char]0x252C + [string][char]0x2551
    $badMdText = "# Doc`n`n- dispatch -> HR " + $sig + "Model routing`n"
    [System.IO.File]::WriteAllText($badMd, $badMdText, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $badMd)
    Assert 'S10b .md with mojibake signature fails S12' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S10c S12 failure identifies rule and mojibake' ($r.Out -match 'S12' -and $r.Out -match 'mojibake') "out=$($r.Out)"
    Assert 'S10d S12 failure includes file:line:col' ($r.Out -match ([regex]::Escape($badMd) + ':\d+:\d+:')) "out=$($r.Out)"

    $badPs1 = Join-Path $work 'mojibake.ps1'
    $badPs1Text = "# comment with mojibake " + $sig + "`nWrite-Output 'x'`n"
    $encBomLocal = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($badPs1, $badPs1Text, $encBomLocal)
    $r = Invoke-GuardCli $hostExe @('-File', $badPs1)
    Assert 'S10e .ps1 with mojibake signature fails (S12)' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S10f .ps1 mojibake failure identifies S12' ($r.Out -match 'S12') "out=$($r.Out)"

    $badMd2 = Join-Path $work 'mojibake-cp1252.md'
    $aeuro = [string][char]0x00E2 + [string][char]0x20AC
    $badMd2Text = "# Bad`n`nText with " + $aeuro + " artifact`n"
    [System.IO.File]::WriteAllText($badMd2, $badMd2Text, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $badMd2)
    Assert 'S10g .md with CP1252 aeuro sequence fails S12' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"

    $badMd3 = Join-Path $work 'mojibake-Atilde.md'
    $atilde = [string][char]0x00C3
    $badMd3Text = "# Bad`n`n" + $atilde + " artifact`n"
    [System.IO.File]::WriteAllText($badMd3, $badMd3Text, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $badMd3)
    Assert 'S10h .md with Atilde (U+00C3) artifact fails S12' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"

    $badMd4 = Join-Path $work 'mojibake-Acirc.md'
    $acirc = [string][char]0x00C2
    $badMd4Text = "# Bad`n`n" + $acirc + " artifact`n"
    [System.IO.File]::WriteAllText($badMd4, $badMd4Text, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $badMd4)
    Assert 'S10i .md with Acirc (U+00C2) artifact fails S12' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"

    $cleanPs1 = Join-Path $work 'clean-ascii.ps1'
    Write-Fixture $cleanPs1 "Write-Output 'clean ascii'`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $cleanPs1)
    Assert 'S10j clean ASCII .ps1 passes S12' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    . $guard
    $mojiRes = @(Test-SyntaxGuardMojibake -File $badMd)
    Assert 'S10k Test-SyntaxGuardMojibake returns S12 error for mojibake .md' ($mojiRes.Count -ge 1 -and $mojiRes[0].Rule -eq 'S12') "count=$($mojiRes.Count)"
    $cleanRes = @(Test-SyntaxGuardMojibake -File $cleanMd)
    Assert 'S10l Test-SyntaxGuardMojibake returns empty for clean .md' ($cleanRes.Count -eq 0) "count=$($cleanRes.Count)"

    # T902/#804: section-sign mojibake signature U+252C U+00BA (box drawing + masculine ordinal).
    $badMd5 = Join-Path $work 'mojibake-section-sign.md'
    $sectionSig = [string][char]0x252C + [string][char]0x00BA
    $badMd5Text = "# Doc`n`n## " + $sectionSig + "Stop-all`n"
    [System.IO.File]::WriteAllText($badMd5, $badMd5Text, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $badMd5)
    Assert 'S10m .md with section-sign mojibake (U+252C U+00BA) fails S12' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S10n S12 failure names section-sign pattern' ($r.Out -match 'S12' -and $r.Out -match 'mojibake-section-sign-box-superscript') "out=$($r.Out)"

    $cleanSectionMd = Join-Path $work 'clean-section-sign.md'
    $sectionReal = [string][char]0x00A7
    $cleanSectionText = "# Doc`n`n## " + $sectionReal + "Stop-all`n"
    [System.IO.File]::WriteAllText($cleanSectionMd, $cleanSectionText, $encNoBom)
    $r = Invoke-GuardCli $hostExe @('-File', $cleanSectionMd)
    Assert 'S10o proper section sign U+00A7 passes S12' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $sectionRes = @(Test-SyntaxGuardMojibake -File $badMd5)
    Assert 'S10p Test-SyntaxGuardMojibake flags U+252C U+00BA as S12' ($sectionRes.Count -ge 1 -and $sectionRes[0].Rule -eq 'S12' -and $sectionRes[0].Text -eq 'mojibake-section-sign-box-superscript') "count=$($sectionRes.Count)"
    $sectionCleanRes = @(Test-SyntaxGuardMojibake -File $cleanSectionMd)
    Assert 'S10q Test-SyntaxGuardMojibake returns empty for proper section sign' ($sectionCleanRes.Count -eq 0) "count=$($sectionCleanRes.Count)"

    # ------------------------------------------------------------------------
    Write-Host 'S11. S13 raw Start-Process -ArgumentList rule (T1005/#973)'
    $rawSp = Join-Path $work 'raw-start-process.ps1'
    Write-Fixture $rawSp "Start-Process -FilePath 'pwsh' -ArgumentList @('-File', 'C:\A B\x.ps1')`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $rawSp)
    Assert 'S11a raw Start-Process -ArgumentList fails S13' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Out)"
    Assert 'S11b S13 failure identifies rule and helper' ($r.Out -match 'S13' -and $r.Out -match 'Start-QuotedProcess') "out=$($r.Out)"
    $quotedSp = Join-Path $work 'quoted-start-process.ps1'
    Write-Fixture $quotedSp "`$p = Start-QuotedProcess -FilePath 'pwsh' -ArgumentList @('-File', 'C:\A B\x.ps1')`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $quotedSp)
    Assert 'S11c Start-QuotedProcess passes S13' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    $helperSp = Join-Path $work 'process-quoting.ps1'
    Write-Fixture $helperSp "function Start-QuotedProcess { param([string]`$FilePath, [string[]]`$ArgumentList) Start-Process -FilePath `$FilePath -ArgumentList 'x' }`n" -Bom
    $helperRes = @(Test-SyntaxGuardStartProcessQuoting -File $helperSp)
    Assert 'S11d helper file itself is exempt from S13' ($helperRes.Count -eq 0) "count=$($helperRes.Count)"
    $plainSp = Join-Path $work 'plain-start-process.ps1'
    Write-Fixture $plainSp "Start-Process 'https://example.invalid/'`n" -Bom
    $r = Invoke-GuardCli $hostExe @('-File', $plainSp)
    Assert 'S11e Start-Process without -ArgumentList still passes S13' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    foreach ($d in $failDetails) { Write-Host ("DIAG {0}: {1}" -f $d.Name, $d.Detail) }
    exit 1
}
exit 0
