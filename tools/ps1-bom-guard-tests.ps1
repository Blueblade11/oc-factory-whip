#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/ps1-bom-guard.ps1 (T1142 / #996).

.DESCRIPTION
    Coverage:
      T01 clean UTF-8-BOM .ps1 -> no findings
      T02 missing BOM (S10) -> exact file:1:1 + WriteAllBytes one-line fix,
          CLI exit 1 output
      T03 missing BOM + non-ASCII -> S10 + S10-NONASCII at exact line:col
      T04 UTF-8 BOM + non-ASCII in PS5.1-run script -> NONASCII at line:col
      T05 PS7-only script with BOM + non-ASCII -> clean
      T06 UTF-16 BOM -> BOM-WRONG with UTF8Encoding($true) fix
      T07 UTF-8 BOM + invalid UTF-8 payload -> BOM-INVALID-UTF8
      T08 -Paths selection: files, dirs, non-.ps1 ignored, ordinal determinism
      T09 -Fix: backup created, BOM prepended, payload preserved, rerun clean
      T10 -Fix -DryRun: would-fix action, no writes, findings remain
      T11 manifest digest mismatch: exact replacement line (module source path)
      T12 manifest digest mismatch matched via dest path
      T13 BOM prepend changes LF-normalized digest -> mismatch -> replace line -> clean
      T14 -Staged selects git staged files only
      T15 usage/IO errors exit 2
      T16 -Json output is parseable and complete
      T17 repo-root walk excludes .git and finds only bad .ps1
      T18 Write-Ps1Utf8BomFile / Add-Ps1Utf8Bom helper contract
      T19 -Fix re-encodes UTF-16 BOM as UTF-8 with BOM + backup

    Every fixture lives under a fresh TEMP directory and is removed afterwards.
    Run with either edition:
      pwsh -NoProfile -File tools/ps1-bom-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/ps1-bom-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param([string]$GuardPath = '')
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $GuardPath) { $GuardPath = Join-Path $scriptDir 'ps1-bom-guard.ps1' }
if (-not (Test-Path -LiteralPath $GuardPath -PathType Leaf)) { throw "guard not found: $GuardPath" }
$hostExe = (Get-Process -Id $PID).Path

. $GuardPath

$script:Passed = 0
$script:Failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:Passed++; Write-Output "  PASS  $name" }
    else { $script:Failed++; Write-Output "  FAIL  $name $detail" }
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$emdash = [string][char]0x2014
$work = Join-Path $env:TEMP ('ps1-bom-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function Write-RawFixture {
    param([string]$Path, [byte[]]$Bytes)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
    return $Path
}

function Write-TextFixture {
    param([string]$Path, [string]$Text, [bool]$Bom = $false)
    $enc = $utf8NoBom
    if ($Bom) { $enc = $utf8Bom }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
    return $Path
}

function Invoke-Cli {
    param([string[]]$Extra)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $GuardPath) + $Extra
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $hostExe @argList 2>&1 | Out-String }
    finally { $ErrorActionPreference = $saved }
    return @{ Exit = $LASTEXITCODE; Out = $out }
}

function Invoke-TestGit {
    param([string]$Repo, [string[]]$GitArgs)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $o = & git -C $Repo @GitArgs 2>&1 | Out-String }
    finally { $ErrorActionPreference = $saved }
    return $o
}

function Get-BytesEqual {
    param([byte[]]$A, [byte[]]$B)
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) { if ($A[$i] -ne $B[$i]) { return $false } }
    return $true
}

try {
    $r = Join-Path $work 'repo'

    # ---- T01 clean BOM .ps1 -------------------------------------------------
    $good = Write-TextFixture (Join-Path $r 'tools/good.ps1') "Write-Output 'ok'`n" $true
    $f = @(Test-Ps1BomFile -File $good -RepoRoot $r)
    Assert 'T01 clean BOM .ps1 has no findings' ($f.Count -eq 0) ((@($f | ForEach-Object { $_.Rule })) -join ',')

    # ---- T02 missing BOM (S10) ----------------------------------------------
    $p = Write-TextFixture (Join-Path $r 'tools/nobom.ps1') "Write-Output 'ok'`n" $false
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    $s10 = @($f | Where-Object { $_.Rule -eq 'S10' })
    Assert 'T02 S10 reported once' ($s10.Count -eq 1) ((@($f | ForEach-Object { $_.Rule })) -join ',')
    Assert 'T02 S10 at line 1 col 1' ($s10[0].Line -eq 1 -and $s10[0].Column -eq 1)
    Assert 'T02 display path is repo-relative' ($s10[0].File -eq 'tools/nobom.ps1') "got=$($s10[0].File)"
    Assert 'T02 fix is the WriteAllBytes one-liner' ($s10[0].Fix -match '\[System\.IO\.File\]::WriteAllBytes\(\$p,\(\[byte\[\]\]\(239,187,191\)\+\[System\.IO\.File\]::ReadAllBytes\(\$p\)\)\)') "fix=$($s10[0].Fix)"
    $res = Invoke-Cli @('-RepoRoot', $r, '-Paths', 'tools/nobom.ps1')
    Assert 'T02 CLI exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    Assert 'T02 CLI prints file:line S10' ($res.Out -match 'tools/nobom\.ps1:1:1: S10:') "out=$($res.Out)"
    Assert 'T02 CLI prints fix line' ($res.Out -match 'fix: \$p = ') "out=$($res.Out)"

    # ---- T03 missing BOM + non-ASCII ----------------------------------------
    $p = Write-TextFixture (Join-Path $r 'tools/nonascii-nobom.ps1') ("# line one`n# dash $emdash here`n") $false
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    $na = @($f | Where-Object { $_.Rule -eq 'S10-NONASCII' })
    Assert 'T03 S10 + S10-NONASCII reported' (@($f | Where-Object { $_.Rule -eq 'S10' }).Count -eq 1 -and $na.Count -eq 1) ((@($f | ForEach-Object { $_.Rule })) -join ',')
    Assert 'T03 S10 message names non-ASCII char count' ($na.Count -eq 1 -and @($f | Where-Object { $_.Rule -eq 'S10' })[0].Message -match '1 non-ASCII') "msg=$(@($f | Where-Object { $_.Rule -eq 'S10' })[0].Message)"
    Assert 'T03 S10-NONASCII exact line 2 col 8' ($na[0].Line -eq 2 -and $na[0].Column -eq 8) "line=$($na[0].Line) col=$($na[0].Column)"

    # ---- T04 BOM + non-ASCII in PS5.1-run script ----------------------------
    $p = Write-TextFixture (Join-Path $r 'tools/nonascii-bom.ps1') ("# dash $emdash`n") $true
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    $na = @($f | Where-Object { $_.Rule -eq 'NONASCII' })
    Assert 'T04 NONASCII reported at line 1 col 8' ($na.Count -eq 1 -and $na[0].Line -eq 1 -and $na[0].Column -eq 8) "count=$($na.Count) line=$($na[0].Line) col=$($na[0].Column)"
    Assert 'T04 no S10 finding' (@($f | Where-Object { $_.Rule -eq 'S10' }).Count -eq 0)
    Assert 'T04 NONASCII fix names UTF8Encoding true' ($na[0].Fix -match '\[System\.Text\.UTF8Encoding\]::new\(\$true\)') "fix=$($na[0].Fix)"

    # ---- T05 PS7-only script with BOM + non-ASCII ---------------------------
    $p = Write-TextFixture (Join-Path $r 'tools/ps7-unicode.ps1') ("#Requires -Version 7.0`n# dash $emdash`n") $true
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    Assert 'T05 PS7 script non-ASCII allowed' ($f.Count -eq 0) ((@($f | ForEach-Object { $_.Rule })) -join ',')

    # ---- T06 UTF-16 BOM -----------------------------------------------------
    $u16 = New-Object System.Text.UnicodeEncoding($false, $true)
    $p = Join-Path $r 'tools/utf16.ps1'
    [System.IO.File]::WriteAllText($p, "Write-Output 'u'`n", $u16)
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    $bw = @($f | Where-Object { $_.Rule -eq 'BOM-WRONG' })
    Assert 'T06 BOM-WRONG reported' ($bw.Count -eq 1) ((@($f | ForEach-Object { $_.Rule })) -join ',')
    Assert 'T06 message names UTF-16 LE' ($bw[0].Message -match 'UTF-16 LE') "msg=$($bw[0].Message)"
    Assert 'T06 fix uses UTF8Encoding true' ($bw[0].Fix -match '\[System\.Text\.UTF8Encoding\]::new\(\$true\)') "fix=$($bw[0].Fix)"

    # ---- T07 UTF-8 BOM + invalid UTF-8 payload ------------------------------
    $pre = [byte[]](0xEF, 0xBB, 0xBF)
    $mid = [System.Text.Encoding]::ASCII.GetBytes("# ok`n# bad ")
    $suf = [System.Text.Encoding]::ASCII.GetBytes("`n")
    $badBytes = New-Object byte[] ($pre.Length + $mid.Length + 1 + $suf.Length)
    [System.Array]::Copy($pre, 0, $badBytes, 0, $pre.Length)
    [System.Array]::Copy($mid, 0, $badBytes, $pre.Length, $mid.Length)
    $badBytes[$pre.Length + $mid.Length] = 0xFF
    [System.Array]::Copy($suf, 0, $badBytes, $pre.Length + $mid.Length + 1, $suf.Length)
    $p = Write-RawFixture (Join-Path $r 'tools/badutf8.ps1') $badBytes
    $f = @(Test-Ps1BomFile -File $p -RepoRoot $r)
    Assert 'T07 BOM-INVALID-UTF8 reported' (@($f | Where-Object { $_.Rule -eq 'BOM-INVALID-UTF8' }).Count -eq 1) ((@($f | ForEach-Object { $_.Rule })) -join ',')
    Assert 'T07 no S10 when BOM present' (@($f | Where-Object { $_.Rule -eq 'S10' }).Count -eq 0)

    # ---- T08 -Paths selection / determinism ---------------------------------
    $subGood = Write-TextFixture (Join-Path $r 'sub/a.ps1') "Write-Output 'a'`n" $true
    $subBad = Write-TextFixture (Join-Path $r 'sub/b.ps1') "Write-Output 'b'`n" $false
    $subTxt = Write-TextFixture (Join-Path $r 'sub/note.txt') "x`n" $false
    $x = Invoke-Ps1BomGuard -RepoRoot $r -Paths @('sub/a.ps1', 'sub/note.txt')
    Assert 'T08 non-.ps1 ignored, clean file checked' ($x.Ok -and $x.Checked -eq 1 -and @($x.Findings).Count -eq 0) "checked=$($x.Checked)"
    $x2 = Invoke-Ps1BomGuard -RepoRoot $r -Paths @('sub')
    Assert 'T08 directory expands to .ps1 only' ($x2.Checked -eq 2 -and @($x2.Findings).Count -eq 1) "checked=$($x2.Checked) findings=$(@($x2.Findings).Count)"
    Assert 'T08 finding points at sub/b.ps1' (@($x2.Findings)[0].File -eq 'sub/b.ps1') "got=$(@($x2.Findings)[0].File)"
    $x3 = Invoke-Ps1BomGuard -RepoRoot $r -Paths @('sub/b.ps1', 'sub/a.ps1')
    Assert 'T08 ordinal-sorted file order is input-order independent' (($x2.Files -join ',') -eq ($x3.Files -join ',') -and ($x3.Files -join ',') -eq 'sub/a.ps1,sub/b.ps1') "files=$($x3.Files -join ',')"

    # ---- T09 -Fix ------------------------------------------------------------
    $fixRoot = Join-Path $work 'fixrepo'
    $fixFile = Write-TextFixture (Join-Path $fixRoot 'tools/fix.ps1') "Write-Output 'fix'`n" $false
    $origBytes = [System.IO.File]::ReadAllBytes($fixFile)
    $origHash = (Get-FileHash -LiteralPath $fixFile -Algorithm SHA256).Hash
    $x = Invoke-Ps1BomGuard -RepoRoot $fixRoot -Paths @('tools/fix.ps1') -Fix
    $newBytes = [System.IO.File]::ReadAllBytes($fixFile)
    $bak = $fixFile + '.bomguard.bak'
    Assert 'T09 fix run returns Ok' ($x.Ok) ((@($x.Findings) | ForEach-Object { $_.Rule }) -join ',')
    Assert 'T09 BOM prepended' ($newBytes.Length -eq ($origBytes.Length + 3) -and $newBytes[0] -eq 0xEF -and $newBytes[1] -eq 0xBB -and $newBytes[2] -eq 0xBF)
    $payload = New-Object byte[] $origBytes.Length
    [System.Array]::Copy($newBytes, 3, $payload, 0, $origBytes.Length)
    Assert 'T09 payload bytes unchanged' (Get-BytesEqual -A $payload -B $origBytes)
    Assert 'T09 backup exists' (Test-Path -LiteralPath $bak -PathType Leaf) "missing $bak"
    Assert 'T09 backup equals original bytes' ((Test-Path -LiteralPath $bak -PathType Leaf) -and (Get-FileHash -LiteralPath $bak -Algorithm SHA256).Hash -eq $origHash)
    Assert 'T09 action reports fixed' ((@($x.Actions) -join ' ') -match 'fixed: tools/fix\.ps1: prepended UTF-8 BOM') "actions=$(@($x.Actions) -join ' ')"
    $xAfter = Invoke-Ps1BomGuard -RepoRoot $fixRoot -Paths @('tools/fix.ps1')
    Assert 'T09 rerun is clean' ($xAfter.Ok -and @($xAfter.Findings).Count -eq 0)

    # ---- T10 -Fix -DryRun ----------------------------------------------------
    $dryRoot = Join-Path $work 'dryrepo'
    $dryFile = Write-TextFixture (Join-Path $dryRoot 'tools/dry.ps1') "Write-Output 'dry'`n" $false
    $x = Invoke-Ps1BomGuard -RepoRoot $dryRoot -Paths @('tools/dry.ps1') -Fix -DryRun
    Assert 'T10 dry-run keeps finding (not Ok)' (-not $x.Ok -and @($x.Findings).Count -eq 1)
    Assert 'T10 dry-run reports would-fix' ((@($x.Actions) -join ' ') -match 'would-fix: tools/dry\.ps1: prepend UTF-8 BOM') "actions=$(@($x.Actions) -join ' ')"
    Assert 'T10 dry-run writes no backup' (-not (Test-Path -LiteralPath ($dryFile + '.bomguard.bak')))
    $dryBytes = [System.IO.File]::ReadAllBytes($dryFile)
    Assert 'T10 dry-run leaves bytes unchanged' ($dryBytes[0] -ne 0xEF)

    # ---- T11 manifest digest mismatch (module source path) ------------------
    $mr = Join-Path $work 'modrepo'
    $modSrc = Write-TextFixture (Join-Path $mr 'modules/foo/tools/a.ps1') "Write-Output 'a'`n" $true
    $rootCopy = Write-TextFixture (Join-Path $mr 'tools/a.ps1') "Write-Output 'a'`n" $true
    $realHash = Get-Ps1BomLfSha256 -Path $modSrc
    $fakeHash = '0' * 64
    $indent = '                      '
    $manifestText = @(
        '{',
        '    "name":  "foo",',
        '    "version":  "1.0.0",',
        '    "files":  [',
        '                  {',
        $indent + '"src":  "tools/a.ps1",',
        $indent + '"dest":  "tools/a.ps1",',
        ($indent + '"sha256":  "' + $fakeHash + '"')
        '                  }',
        '              ]',
        '}'
    ) -join "`n"
    $modManifest = Join-Path $mr 'modules/foo/manifest.json'
    [System.IO.File]::WriteAllText($modManifest, $manifestText, $utf8NoBom)
    $mm = @(Test-Ps1BomManifestDigests -RepoRoot $mr -Paths @($modSrc))
    Assert 'T11 mismatch detected' ($mm.Count -eq 1) "count=$($mm.Count)"
    Assert 'T11 new hash is LF-normalized sha256' ($mm.Count -eq 1 -and $mm[0].NewSha256 -eq $realHash) "new=$($mm[0].NewSha256) real=$realHash"
    $expectedLine = $indent + '"sha256":  "' + $realHash + '"'
    Assert 'T11 replacement line is exact' ($mm.Count -eq 1 -and $mm[0].ReplacementLine -eq $expectedLine) "line=[$($mm[0].ReplacementLine)]"
    Assert 'T11 old hash recorded uppercase' ($mm.Count -eq 1 -and $mm[0].OldSha256 -eq $fakeHash)
    Assert 'T11 manifest display path' ($mm.Count -eq 1 -and $mm[0].Manifest -eq 'modules/foo/manifest.json') "got=$($mm[0].Manifest)"
    $res = Invoke-Cli @('-RepoRoot', $mr, '-Paths', 'tools/a.ps1', '-CheckManifestDigests')
    Assert 'T11 CLI manifest mismatch exit 1' ($res.Exit -eq 1) "exit=$($res.Exit) out=$($res.Out)"
    Assert 'T11 CLI prints replacement line' ($res.Out -match [regex]::Escape('replacement line: ' + $expectedLine)) "out=$($res.Out)"

    # ---- T12 manifest digest mismatch matched via dest path -----------------
    $mmDest = @(Test-Ps1BomManifestDigests -RepoRoot $mr -Paths @($rootCopy))
    Assert 'T12 root dest path maps to module source entry' ($mmDest.Count -eq 1 -and $mmDest[0].NewSha256 -eq $realHash) "count=$($mmDest.Count)"

    # ---- T13 BOM prepend changes digest -> mismatch -> replacement -> clean --
    $br = Join-Path $work 'bomdigest'
    $src2 = Write-TextFixture (Join-Path $br 'modules/foo/tools/b.ps1') "Write-Output 'b'`n" $false
    $hashNoBom = Get-Ps1BomLfSha256 -Path $src2
    $manifest2 = @(
        '{',
        '    "name":  "foo",',
        '    "version":  "1.0.0",',
        '    "files":  [',
        '                  {',
        $indent + '"src":  "tools/b.ps1",',
        $indent + '"dest":  "tools/b.ps1",',
        ($indent + '"sha256":  "' + $hashNoBom + '"')
        '                  }',
        '              ]',
        '}'
    ) -join "`n"
    $manifest2Path = Join-Path $br 'modules/foo/manifest.json'
    [System.IO.File]::WriteAllText($manifest2Path, $manifest2, $utf8NoBom)
    $before13 = @(Test-Ps1BomManifestDigests -RepoRoot $br -Paths @($src2))
    Assert 'T13 manifest clean before BOM' ($before13.Count -eq 0) "count=$($before13.Count)"
    $x13 = Invoke-Ps1BomGuard -RepoRoot $br -Paths @('modules/foo/tools/b.ps1') -Fix -CheckManifestDigests
    $after13 = @(Test-Ps1BomManifestDigests -RepoRoot $br -Paths @($src2))
    Assert 'T13 BOM fix applied but manifest mismatch reported' (-not $x13.Ok -and @($x13.Findings).Count -eq 0 -and $after13.Count -eq 1 -and @($x13.ManifestMismatches).Count -eq 1) "findings=$(@($x13.Findings).Count) mismatches=$($after13.Count)"
    Assert 'T13 new digest differs from pre-BOM digest' ($after13.Count -eq 1 -and $after13[0].NewSha256 -ne $hashNoBom -and $after13[0].OldSha256 -eq $hashNoBom)
    $fixedLines = @()
    foreach ($ln in @(Get-Content -LiteralPath $manifest2Path)) {
        if ($ln -match '"sha256"') { $fixedLines += $after13[0].ReplacementLine } else { $fixedLines += $ln }
    }
    [System.IO.File]::WriteAllText($manifest2Path, (($fixedLines -join "`n") + "`n"), $utf8NoBom)
    $final13 = @(Test-Ps1BomManifestDigests -RepoRoot $br -Paths @($src2))
    Assert 'T13 manifest clean after applying replacement line' ($final13.Count -eq 0) "count=$($final13.Count)"

    # ---- T14 -Staged ---------------------------------------------------------
    $gr = Join-Path $work 'gitrepo'
    New-Item -ItemType Directory -Path (Join-Path $gr 'tools') -Force | Out-Null
    [void](Invoke-TestGit -Repo $gr -GitArgs @('init', '-q'))
    [void](Invoke-TestGit -Repo $gr -GitArgs @('config', 'user.email', 't@example.com'))
    [void](Invoke-TestGit -Repo $gr -GitArgs @('config', 'user.name', 't'))
    $stagedFile = Write-TextFixture (Join-Path $gr 'tools/staged.ps1') "Write-Output 's'`n" $false
    $unstagedFile = Write-TextFixture (Join-Path $gr 'tools/unstaged.ps1') "Write-Output 'u'`n" $false
    [void](Invoke-TestGit -Repo $gr -GitArgs @('add', 'tools/staged.ps1'))
    $x14 = Invoke-Ps1BomGuard -RepoRoot $gr -Staged
    Assert 'T14 staged scan sees only staged .ps1' ($x14.Checked -eq 1 -and @($x14.Findings).Count -eq 1 -and @($x14.Findings)[0].File -eq 'tools/staged.ps1') "checked=$($x14.Checked) findings=$(@($x14.Findings).Count)"
    $res14 = Invoke-Cli @('-RepoRoot', $gr, '-Staged')
    Assert 'T14 CLI -Staged exit 1' ($res14.Exit -eq 1) "exit=$($res14.Exit) out=$($res14.Out)"

    # ---- T15 usage / IO errors exit 2 ---------------------------------------
    $res15a = Invoke-Cli @('-RepoRoot', (Join-Path $work 'does-not-exist'))
    Assert 'T15 missing repo root exits 2' ($res15a.Exit -eq 2) "exit=$($res15a.Exit)"
    $res15b = Invoke-Cli @('-RepoRoot', $gr, '-BaseRef', 'no-such-ref-xyz')
    Assert 'T15 bad BaseRef exits 2' ($res15b.Exit -eq 2) "exit=$($res15b.Exit) out=$($res15b.Out)"

    # ---- T16 -Json ------------------------------------------------------------
    $res16 = Invoke-Cli @('-RepoRoot', $r, '-Paths', 'tools/nobom.ps1', '-Json')
    Assert 'T16 JSON mode exits 1 on finding' ($res16.Exit -eq 1) "exit=$($res16.Exit)"
    $obj = $null
    try { $obj = $res16.Out.Trim() | ConvertFrom-Json } catch { $obj = $null }
    Assert 'T16 JSON parses' ($null -ne $obj) "out=$($res16.Out)"
    Assert 'T16 JSON fields complete' ($null -ne $obj -and $obj.Ok -eq $false -and $obj.Checked -eq 1 -and @($obj.Findings).Count -eq 1 -and @($obj.Findings)[0].Rule -eq 'S10' -and $null -ne $obj.ManifestMismatches) "out=$($res16.Out)"

    # ---- T17 repo-root walk ---------------------------------------------------
    $wr = Join-Path $work 'walkrepo'
    [void](Write-TextFixture (Join-Path $wr 'tools/w_good.ps1') "Write-Output 'g'`n" $true)
    [void](Write-TextFixture (Join-Path $wr 'tools/w_bad.ps1') "Write-Output 'b'`n" $false)
    [void](Write-TextFixture (Join-Path $wr '.git/ignored.ps1') "Write-Output 'i'`n" $false)
    [void](Write-TextFixture (Join-Path $wr 'node_modules/pkg/x.ps1') "Write-Output 'n'`n" $false)
    $x17 = Invoke-Ps1BomGuard -RepoRoot $wr
    Assert 'T17 walk excludes .git/node_modules and finds only bad' ($x17.Checked -eq 2 -and @($x17.Findings).Count -eq 1 -and @($x17.Findings)[0].File -eq 'tools/w_bad.ps1') "checked=$($x17.Checked) findings=$(@($x17.Findings).Count)"

    # ---- T18 BOM-safe writer helpers -----------------------------------------
    $h = Join-Path $work 'helper.ps1'
    Write-Ps1Utf8BomFile -File $h -Text "Write-Output 'h'`n"
    $hb = [System.IO.File]::ReadAllBytes($h)
    Assert 'T18 Write-Ps1Utf8BomFile writes BOM' ($hb.Length -gt 3 -and $hb[0] -eq 0xEF -and $hb[1] -eq 0xBB -and $hb[2] -eq 0xBF)
    Assert 'T18 Add-Ps1Utf8Bom returns false when BOM present' ((Add-Ps1Utf8Bom -File $h) -eq $false)
    $h2 = Join-Path $work 'helper2.ps1'
    [System.IO.File]::WriteAllText($h2, "x`n", $utf8NoBom)
    Assert 'T18 Add-Ps1Utf8Bom returns true and prepends' ((Add-Ps1Utf8Bom -File $h2) -eq $true)
    $h2b = [System.IO.File]::ReadAllBytes($h2)
    Assert 'T18 prepended bytes exact' ($h2b.Length -eq 5 -and $h2b[0] -eq 0xEF -and $h2b[1] -eq 0xBB -and $h2b[2] -eq 0xBF)

    # ---- T19 -Fix re-encodes UTF-16 BOM --------------------------------------
    $uRoot = Join-Path $work 'utf16fix'
    $uFile = Join-Path $uRoot 'tools/u.ps1'
    New-Item -ItemType Directory -Path (Split-Path -Parent $uFile) -Force | Out-Null
    [System.IO.File]::WriteAllText($uFile, "Write-Output 'u'`n", $u16)
    $x19 = Invoke-Ps1BomGuard -RepoRoot $uRoot -Paths @('tools/u.ps1') -Fix
    $ub = [System.IO.File]::ReadAllBytes($uFile)
    Assert 'T19 UTF-16 re-encoded to UTF-8 BOM' ($x19.Ok -and $ub[0] -eq 0xEF -and $ub[1] -eq 0xBB -and $ub[2] -eq 0xBF) ((@($x19.Findings) | ForEach-Object { $_.Rule }) -join ',')
    Assert 'T19 re-encoded text preserved' ([System.IO.File]::ReadAllText($uFile) -eq "Write-Output 'u'`n")
    Assert 'T19 backup exists for UTF-16 fix' (Test-Path -LiteralPath ($uFile + '.bomguard.bak') -PathType Leaf)
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output "Results: $script:Passed passed, $script:Failed failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
