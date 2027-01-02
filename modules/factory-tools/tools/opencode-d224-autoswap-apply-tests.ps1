<#
.SYNOPSIS
    Hermetic tests for tools/opencode-d224-autoswap-apply.ps1 (T1090 / #1066).

.DESCRIPTION
    Every invocation targets TEMP fixture directories; the default installed
    vendor path (~/.config/opencode/orchestration/vendor/opencode-d224-autoswap)
    is never written. If it exists its file digests are snapshotted before and
    after the suite and asserted unchanged.

    Coverage:
      A01 apply to empty temp target -> created, then verify PASS
      A02 apply again -> already-current (no-op)
      A03 verify detects changed / missing / extra files
      A04 apply repairs changed / missing / extra files and prunes stale dirs
      A05 source sanity: missing required file or wrong package name fails
      A06 nested fixture source with custom -SourcePath/-VendorPath
      A07 default -SourcePath resolves to the repo vendor directory
      A08 read-only: verify leaves target bytes untouched
      A09 usage errors exit 2 (bad command, unknown switch, missing value,
          source==vendor, missing source, -Help)
      A10 output: RESULT_JSON line; -Json pure JSON stdout + human stderr
      A11 node test suite for the vendored plugin passes (skipped if node absent)

    Run with either edition:
      pwsh tools/opencode-d224-autoswap-apply-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/opencode-d224-autoswap-apply-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$tool = Join-Path $PSScriptRoot 'opencode-d224-autoswap-apply.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "apply tool not found: $tool" }
$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$repoRoot = $PSScriptRoot
for ($d = 0; $d -lt 4; $d++) {
    if (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration')) { break }
    $parent = Split-Path -Parent $repoRoot
    if ([string]::IsNullOrEmpty($parent) -or $parent -eq $repoRoot) { break }
    $repoRoot = $parent
}
$repoSource = Join-Path $repoRoot 'orchestration\vendor\opencode-d224-autoswap'

$work = Join-Path $env:TEMP ('opencode-d224-autoswap-apply-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-TreeDigest {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return '' }
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    $parts = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($rootFull.Length).Replace('\', '/')
        $parts += ($rel + '=' + (Get-Sha256 $f.FullName))
    }
    return ($parts -join ';')
}

$liveVendor = Join-Path $HOME '.config/opencode/orchestration/vendor/opencode-d224-autoswap'
if ([string]::IsNullOrEmpty($HOME)) { $liveVendor = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/opencode/orchestration/vendor/opencode-d224-autoswap' }
$liveBefore = $null
if (Test-Path -LiteralPath $liveVendor -PathType Container) { $liveBefore = Get-TreeDigest $liveVendor }

$script:seq = 0
function Invoke-Tool {
    param([string[]]$ToolArgs = @(), [switch]$Json)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool)
    if ($Json) { $argList += '-Json' }
    if ($ToolArgs.Count -gt 0) { $argList += $ToolArgs }
    $script:seq++
    $errPath = Join-Path $work ("stderr-{0:D2}.txt" -f $script:seq)
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    $exitCode = $LASTEXITCODE
    $stderr = ''
    if (Test-Path -LiteralPath $errPath) { $stderr = [System.IO.File]::ReadAllText($errPath) }
    $jsonObj = $null
    $jsonText = ''
    if ($Json) { $jsonText = $stdout.Trim() }
    else {
        $line = ($stdout -split "`r?`n") | Where-Object { $_ -like 'RESULT_JSON=*' } | Select-Object -First 1
        if ($line) { $jsonText = $line.Substring('RESULT_JSON='.Length) }
    }
    if (-not [string]::IsNullOrWhiteSpace($jsonText)) {
        try { $jsonObj = $jsonText | ConvertFrom-Json -ErrorAction Stop } catch { $jsonObj = $null }
    }
    return @{ Code = $exitCode; Output = $stdout; Stderr = $stderr; Json = $jsonObj; JsonText = $jsonText }
}

function New-FixtureSource {
    param([string]$Name, [hashtable]$Files)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($rel in $Files.Keys) {
        $full = Join-Path $dir ($rel.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
        $parent = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        [System.IO.File]::WriteAllText($full, [string]$Files[$rel], $utf8)
    }
    return $dir
}

Write-Host '=== A01 apply to an empty target creates the vendor copy ==='
$target1 = Join-Path $work 'target1'
$r1 = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $repoSource, '-VendorPath', $target1)
Assert 'A01a exit 0' ($r1.Code -eq 0) ("code=$($r1.Code) reason=$($r1.Json.reason) err=$($r1.Stderr)")
Assert 'A01b state=created' ($r1.Json.state -eq 'created') ("state=$($r1.Json.state)")
Assert 'A01c verdict PASS' ($r1.Json.verdict -eq 'PASS')
Assert 'A01d files copied' (@($r1.Json.copied).Count -gt 0 -and (Test-Path -LiteralPath (Join-Path $target1 'src\setup.js') -PathType Leaf))
Assert 'A01e tree digest matches source' ((Get-TreeDigest $target1) -eq (Get-TreeDigest $repoSource))

$r2v = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $target1)
Assert 'A01f verify PASS after apply' (($r2v.Code -eq 0) -and ($r2v.Json.state -eq 'current')) ("code=$($r2v.Code) state=$($r2v.Json.state)")

Write-Host '=== A02 apply again is an idempotent no-op ==='
$r2 = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $repoSource, '-VendorPath', $target1)
Assert 'A02a exit 0' ($r2.Code -eq 0)
Assert 'A02b state=already-current' ($r2.Json.state -eq 'already-current') ("state=$($r2.Json.state)")
Assert 'A02c nothing copied or removed' (@($r2.Json.copied).Count -eq 0 -and @($r2.Json.removed).Count -eq 0)

Write-Host '=== A03 verify detects changed / missing / extra files ==='
$targetD = Join-Path $work 'target-drift'
$null = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $repoSource, '-VendorPath', $targetD)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $targetD 'src\setup.js'), "tampered`n", $utf8NoBom)
$r3a = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $targetD)
Assert 'A03a changed fails verify' (($r3a.Code -eq 1) -and ($r3a.Json.verdict -eq 'FAIL') -and (@($r3a.Json.changed) -contains 'src/setup.js')) ("code=$($r3a.Code) changed=$(@($r3a.Json.changed) -join ',')")
Remove-Item -LiteralPath (Join-Path $targetD 'src\setup.js') -Force
Remove-Item -LiteralPath (Join-Path $targetD 'index.js') -Force
[System.IO.File]::WriteAllText((Join-Path $targetD 'stale.txt'), 'stale', $utf8NoBom)
$r3b = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $targetD)
Assert 'A03b missing + extra fail verify' (($r3b.Code -eq 1) -and (@($r3b.Json.missing) -contains 'src/setup.js') -and (@($r3b.Json.extra) -contains 'stale.txt')) ("missing=$(@($r3b.Json.missing) -join ',') extra=$(@($r3b.Json.extra) -join ',')")

Write-Host '=== A04 apply repairs drift and prunes stale dirs ==='
New-Item -ItemType Directory -Force -Path (Join-Path $targetD 'obsolete\deep') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $targetD 'obsolete\deep\gone.txt'), 'gone', $utf8NoBom)
$r4 = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $repoSource, '-VendorPath', $targetD)
Assert 'A04a exit 0' ($r4.Code -eq 0) ("code=$($r4.Code) reason=$($r4.Json.reason)")
Assert 'A04b state=updated' ($r4.Json.state -eq 'updated') ("state=$($r4.Json.state)")
Assert 'A04c stale file removed' (@($r4.Json.removed) -contains 'stale.txt' -and @($r4.Json.removed) -contains 'obsolete/deep/gone.txt') ("removed=$(@($r4.Json.removed) -join ',')")
Assert 'A04d stale directories pruned' (-not (Test-Path -LiteralPath (Join-Path $targetD 'obsolete')))
Assert 'A04e tree matches source again' ((Get-TreeDigest $targetD) -eq (Get-TreeDigest $repoSource))
$r4v = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $targetD)
Assert 'A04f verify PASS after repair' ($r4v.Code -eq 0)

Write-Host '=== A05 source sanity fails closed ==='
$badSrc = New-FixtureSource 'bad-source' @{
    'package.json' = '{"name":"opencode-d224-autoswap"}'
    'index.js'     = "export default {}\n"
    'src/index.js' = "export default {}\n"
}
$badTarget = Join-Path $work 'bad-target'
$r5a = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $badSrc, '-VendorPath', $badTarget)
Assert 'A05a missing src/setup.js fails' (($r5a.Code -eq 1) -and ($r5a.Json.verdict -eq 'FAIL') -and ($r5a.Json.reason -match 'src/setup\.js')) ("code=$($r5a.Code) reason=$($r5a.Json.reason)")
Assert 'A05b no target created on failure' (-not (Test-Path -LiteralPath $badTarget))

$badName = New-FixtureSource 'bad-name' @{
    'package.json' = '{"name":"not-the-plugin"}'
    'index.js'     = "export default {}\n"
    'src/index.js' = "export default {}\n"
    'src/setup.js' = "export default {}\n"
}
$r5b = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $badName, '-VendorPath', $target1)
Assert 'A05c wrong package name fails' (($r5b.Code -eq 1) -and ($r5b.Json.reason -match "name is not 'opencode-d224-autoswap'")) ("code=$($r5b.Code) reason=$($r5b.Json.reason)")

$malformed = New-FixtureSource 'bad-json' @{
    'package.json' = '{not json'
    'index.js'     = "export default {}\n"
    'src/index.js' = "export default {}\n"
    'src/setup.js' = "export default {}\n"
}
$r5c = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $malformed, '-VendorPath', $target1)
Assert 'A05d malformed package.json fails' (($r5c.Code -eq 1) -and ($r5c.Json.reason -match 'malformed')) ("code=$($r5c.Code) reason=$($r5c.Json.reason)")

Write-Host '=== A06 nested fixture source with custom paths ==='
$nested = New-FixtureSource 'nested-source' @{
    'package.json'     = '{"name":"opencode-d224-autoswap","type":"module"}'
    'index.js'         = "export { default } from `"./src/index.js`"\n"
    'src/index.js'     = "import { setup } from `"./setup.js`"\nexport default { setup }\n"
    'src/setup.js'     = "export async function setup() { return () => {} }\n"
    'src/lib/util.js'  = "export const x = 1\n"
}
$nestedTarget = Join-Path $work 'nested-target\deep\vendor'
$r6 = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $nested, '-VendorPath', $nestedTarget)
Assert 'A06a nested apply created' (($r6.Code -eq 0) -and ($r6.Json.state -eq 'created') -and (Test-Path -LiteralPath (Join-Path $nestedTarget 'src\lib\util.js') -PathType Leaf)) ("code=$($r6.Code) state=$($r6.Json.state)")
$r6v = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $nested, '-VendorPath', $nestedTarget)
Assert 'A06b nested verify PASS' ($r6v.Code -eq 0)

Write-Host '=== A07 default source path resolves to the repo vendor dir ==='
$r7 = Invoke-Tool -ToolArgs @('verify', '-VendorPath', $target1)
Assert 'A07a sourcePath is repo vendor dir' ((($r7.Json.sourcePath) -ieq $repoSource)) ("sourcePath=$($r7.Json.sourcePath)")
Assert 'A07b default source verify PASS' ($r7.Code -eq 0) ("code=$($r7.Code) reason=$($r7.Json.reason)")

Write-Host '=== A08 verify is read-only ==='
$digestBefore = Get-TreeDigest $target1
$null = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $target1)
Assert 'A08a target tree unchanged after verify' ((Get-TreeDigest $target1) -eq $digestBefore)

Write-Host '=== A09 usage errors exit 2 ==='
$r9a = Invoke-Tool -ToolArgs @('bogus')
Assert 'A09a invalid command -> exit 2' ($r9a.Code -eq 2) ("code=$($r9a.Code)")
$r9b = Invoke-Tool -ToolArgs @('-BogusSwitch')
Assert 'A09b unknown switch -> exit 2' ($r9b.Code -eq 2) ("code=$($r9b.Code)")
$r9c = Invoke-Tool -ToolArgs @('-SourcePath')
Assert 'A09c missing value -> exit 2' ($r9c.Code -eq 2) ("code=$($r9c.Code)")
$r9d = Invoke-Tool -ToolArgs @('apply', '-SourcePath', $repoSource, '-VendorPath', $repoSource)
Assert 'A09d source == vendor -> exit 2' ($r9d.Code -eq 2) ("code=$($r9d.Code)")
$r9e = Invoke-Tool -ToolArgs @('verify', '-SourcePath', (Join-Path $work 'nope'), '-VendorPath', $target1)
Assert 'A09e missing source -> exit 2' ($r9e.Code -eq 2) ("code=$($r9e.Code)")
$r9f = Invoke-Tool -ToolArgs @('-Help')
Assert 'A09f -Help -> exit 2' ($r9f.Code -eq 2) ("code=$($r9f.Code)")
$r9g = Invoke-Tool -ToolArgs @('apply', 'verify')
Assert 'A09g two positional commands -> exit 2' ($r9g.Code -eq 2) ("code=$($r9g.Code)")

Write-Host '=== A10 output format ==='
Assert 'A10a non-Json emits RESULT_JSON line' ($r1.Output -match 'RESULT_JSON=\{') ("out=$($r1.Output)")
Assert 'A10b human line present' ($r1.Output -match '\[PASS\] opencode-d224-autoswap-apply')
$r10 = Invoke-Tool -ToolArgs @('verify', '-SourcePath', $repoSource, '-VendorPath', $target1) -Json
Assert 'A10c -Json stdout is pure JSON' ($null -ne $r10.Json -and $r10.JsonText.StartsWith('{') -and $r10.JsonText.EndsWith('}')) ("stdout=$($r10.Output)")
Assert 'A10d -Json human line goes to stderr' ($r10.Stderr -match '\[PASS\] opencode-d224-autoswap-apply') ("stderr=$($r10.Stderr)")
Assert 'A10e -Json exit 0' ($r10.Code -eq 0)

Write-Host '=== A11 node test suite for the vendored plugin ==='
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($null -eq $nodeCmd) {
    Write-Host '  SKIP  A11 node not found on PATH'
}
else {
    $testDir = Join-Path $repoRoot 'orchestration\vendor\opencode-d224-autoswap\test'
    # Pass the test files explicitly (T1170): the node LTS lines checked by CI
    # (v22/v24) do not expand a bare directory argument to --test - they resolve
    # it as a module path (MODULE_NOT_FOUND -> one ERR_TEST_FAILURE) - so
    # enumerate the *.test.js files instead. An empty list fails closed: never
    # fall back to node's default discovery, which would run unrelated repo
    # suites from the working directory.
    $testFiles = @(Get-ChildItem -LiteralPath $testDir -Filter '*.test.js' -File | Sort-Object -Property Name | ForEach-Object { $_.FullName })
    $nodeOut = ''
    $nodeCode = 1
    if ($testFiles.Count -gt 0) {
        $savedEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $nodeOut = & node --test @testFiles 2>&1 | Out-String }
        finally { $ErrorActionPreference = $savedEap }
        $nodeCode = $LASTEXITCODE
    }
    Assert 'A11a node --test exits 0' (($nodeCode -eq 0) -and ($testFiles.Count -gt 0)) ("code=$nodeCode files=$($testFiles.Count)")
    if ($nodeCode -ne 0) { Write-Host ($nodeOut -split "`r?`n" | Select-Object -Last 40 | Out-String) }
    else { $infoMark = [string][char]0x2139; $summary = (($nodeOut -split "`r?`n") | Where-Object { $_ -match ('^' + [regex]::Escape($infoMark) + ' (tests|pass|fail) ') } | Select-Object -First 3) -join ' '; Write-Host "  NOTE  node --test summary: $summary" }
}

Write-Host ''
if ($null -ne $liveBefore) {
    Assert 'LIVE installed vendor tree unchanged' ((Get-TreeDigest $liveVendor) -eq $liveBefore)
}
else {
    Write-Host '  SKIP  installed vendor path absent; live-untouched check not applicable'
}

try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }

Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
