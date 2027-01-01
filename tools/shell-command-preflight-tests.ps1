#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/shell-command-preflight.ps1 (T1141 / #1161).

.DESCRIPTION
    Covers every opaque scanner class, every project shell deny glob,
    sub-command splitting, ASCII-only rewrite hints, sanctioned replacement
    hints, bounded output (-MaxFindings), -CommandFile mode and exit codes
    (0 clean, 1 violation, 2 usage/IO). No network, no inference.

    Run: pwsh -NoProfile -File tools/shell-command-preflight-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function Assert {
    param(
        [string]$Name,
        [bool]$Condition,
        [string]$Detail = ''
    )
    if ($Condition) {
        $script:Pass++
        Write-Host "PASS  $Name"
    }
    else {
        $script:Fail++
        Write-Host "FAIL  $Name $Detail"
    }
}

$script:ToolPath = Join-Path $PSScriptRoot 'shell-command-preflight.ps1'
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:ProjectConfigPath = Join-Path $script:RepoRoot 'opencode.json'

if (-not (Test-Path -LiteralPath $script:ToolPath -PathType Leaf)) {
    Write-Host "FAIL  T1141-0 tool missing at $script:ToolPath"
    Write-Host 'shell-command-preflight-tests: 0 passed, 1 failed'
    exit 1
}

# Dot-source the guard to reuse its functions in-process.
. $script:ToolPath

$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('shell-preflight-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $script:Work | Out-Null

function Invoke-Preflight {
    param([string[]]$GuardArguments)
    # Array splatting only binds positionals, so translate flat '-Name value'
    # pairs into a hashtable splat to exercise real named-parameter binding.
    $splat = @{}
    $i = 0
    while ($i -lt $GuardArguments.Count) {
        $key = [string]$GuardArguments[$i]
        if ($key.StartsWith('-')) {
            $name = $key.Substring(1)
            if (($i + 1) -lt $GuardArguments.Count) {
                $splat[$name] = $GuardArguments[$i + 1]
                $i += 2
                continue
            }
        }
        $i++
    }
    $raw = @(& $script:ToolPath @splat 2>&1)
    $exit = $LASTEXITCODE
    $lines = @()
    foreach ($item in $raw) { $lines += [string]$item }
    return @{ Code = [int]$exit; Output = ($lines -join "`n"); Lines = $lines }
}

function Test-AsciiOnly {
    param([AllowEmptyString()][string]$Text)
    foreach ($ch in $Text.ToCharArray()) {
        if ([int]$ch -gt 127) { return $false }
    }
    return $true
}

function Write-Utf8File {
    param([string]$Path, [AllowEmptyString()][string]$Content, [switch]$WithBom)
    $enc = New-Object System.Text.UTF8Encoding($WithBom.IsPresent)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Get-TempConfigPath {
    param([string]$Name, [string]$Json)
    $p = Join-Path $script:Work $Name
    Write-Utf8File -Path $p -Content $Json
    return $p
}

try {
    # ---------------------------------------------------------------
    # A. Project config deny rules.
    # ---------------------------------------------------------------
    $projectRules = @(Get-ShellDenyRules -ConfigFilePath $script:ProjectConfigPath)
    Assert 'T1141-A1 project opencode.json yields 12 shell deny rules' ($projectRules.Count -eq 12) "count=$($projectRules.Count)"

    $expectedResources = @(
        'rm -rf *',
        'Remove-Item -Recurse -Force *',
        'git reset --hard *',
        'git clean -f*',
        'git push --force*',
        'gh pr merge*',
        'deploy *',
        'deploy-*',
        'publish *',
        'publish-*',
        'npm publish *',
        'npm publish'
    )
    foreach ($res in $expectedResources) {
        $present = @($projectRules | Where-Object { $_.Resource -eq $res }).Count -eq 1
        Assert "T1141-A2 project rule present: $res" $present
    }

    # AC2 regression: the broad substring deploy/publish globs must stay gone.
    $broad = @($projectRules | Where-Object { $_.Resource -eq '*deploy*' -or $_.Resource -eq '*publish*' })
    Assert 'T1141-A2b broad substring deploy/publish globs removed' ($broad.Count -eq 0) "count=$($broad.Count)"

    $rxMerge = ConvertTo-ShellDenyRegex -Glob 'gh pr merge*'
    Assert 'T1141-A3 deny regex is case-insensitive' ($rxMerge.IsMatch('GH PR MERGE 12'))
    Assert 'T1141-A4 deny regex is anchored at start' (-not $rxMerge.IsMatch('Write-Output gh pr merge 12'))
    $rxDeploy = ConvertTo-ShellDenyRegex -Glob 'deploy *'
    Assert 'T1141-A5 command-position glob matches a deploy command' ($rxDeploy.IsMatch('DEPLOY --now'))
    Assert 'T1141-A5b command-position glob ignores deploy as data' (-not $rxDeploy.IsMatch('Write-Output deployed now'))
    $rxDeployDash = ConvertTo-ShellDenyRegex -Glob 'deploy-*'
    Assert 'T1141-A5c deploys prefix glob matches deploy-tool' ($rxDeployDash.IsMatch('deploy-tool.ps1'))
    $rxRm = ConvertTo-ShellDenyRegex -Glob 'rm -rf *'
    Assert 'T1141-A6 trailing star requires the trailing space' (-not $rxRm.IsMatch('rm -rf'))

    # ---------------------------------------------------------------
    # B. Benign controls.
    # ---------------------------------------------------------------
    $cleanCommands = @(
        'Get-ChildItem -LiteralPath tools',
        'Write-Output ''hello world''',
        'git status --short',
        'Get-ChildItem tools; Write-Output done',
        'Get-ChildItem tools | Out-String',
        'Get-ChildItem tools && Write-Output ok',
        '& { Get-ChildItem tools } | Select-Object -First 1',
        '& { for ($i = 0; $i -lt 3; $i++) { $i } } | ForEach-Object { $_ }',
        'gh api repos/Blueblade11/oc-factory-whip/pulls/12/merge -X PUT',
        '[System.IO.Directory]::Delete(''C:\tmp\scratch'', $true)',
        'Write-Output ''it''''s fine''; Write-Output "say `"hi`""',
        'Get-ChildItem tools # if (x) { y } | z',
        'if ($true) { Write-Output x }',
        'Write-Output (1 + 2)',
        'Select-String -Pattern ''Deploy'' -Path tools',
        'Write-Output ''deployed ok''',
        'Write-Output ''Publish test''',
        'npm run deploy'
    )
    $idx = 0
    foreach ($cmd in $cleanCommands) {
        $idx++
        $r = Invoke-Preflight @('-Command', $cmd)
        Assert "T1141-B$idx clean exit 0: $cmd" ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-B$idx clean output says OK" ($r.Output -match 'shell-command-preflight: OK')
    }

    # ---------------------------------------------------------------
    # C. Opaque character class (one test per code point).
    # ---------------------------------------------------------------
    $opaqueCodes = @(
        @{ N = 'en-dash'; C = 0x2013 },
        @{ N = 'em-dash'; C = 0x2014 },
        @{ N = 'horizontal-bar'; C = 0x2015 },
        @{ N = 'left-single-quote'; C = 0x2018 },
        @{ N = 'right-single-quote'; C = 0x2019 },
        @{ N = 'single-low9'; C = 0x201A },
        @{ N = 'single-high-rev9'; C = 0x201B },
        @{ N = 'left-double-quote'; C = 0x201C },
        @{ N = 'right-double-quote'; C = 0x201D },
        @{ N = 'double-low9'; C = 0x201E },
        @{ N = 'next-line'; C = 0x0085 },
        @{ N = 'bom'; C = 0xFEFF },
        @{ N = 'nul'; C = 0x0000 }
    )
    foreach ($t in $opaqueCodes) {
        $cmd = 'Write-Output a' + [string][char]$t.C + 'b'
        $r = Invoke-Preflight @('-Command', $cmd)
        $hex = ('U+{0:X4}' -f [int]$t.C)
        Assert "T1141-C $($t.N) exit 1" ($r.Code -eq 1) "exit=$($r.Code)"
        Assert "T1141-C $($t.N) reports opaque:non-ascii" ($r.Output -match '\[opaque:non-ascii\]') "out=$($r.Output)"
        Assert "T1141-C $($t.N) reports $hex" ($r.Output -match [regex]::Escape($hex)) "out=$($r.Output)"
        Assert "T1141-C $($t.N) has ASCII-only rewrite hint" ($r.Output -match 'ASCII-only rewrite') "out=$($r.Output)"
        Assert "T1141-C $($t.N) reports command:1:15 offset" ($r.Output -match 'command:1:15:') "out=$($r.Output)"
        Assert "T1141-C $($t.N) output is ASCII-only" (Test-AsciiOnly -Text $r.Output) "out=$($r.Output)"
    }

    # ---------------------------------------------------------------
    # D. Trailing chain/pipeline operators.
    # ---------------------------------------------------------------
    $trailing = @(
        @{ Cmd = 'Get-ChildItem tools |'; Op = '|' },
        @{ Cmd = 'Get-ChildItem tools ||'; Op = '||' },
        @{ Cmd = 'Get-ChildItem tools &&'; Op = '&&' }
    )
    foreach ($t in $trailing) {
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-D trailing '$($t.Op)' exit 1" ($r.Code -eq 1) "exit=$($r.Code)"
        Assert "T1141-D trailing '$($t.Op)' code trailing-operator" ($r.Output -match '\[opaque:trailing-operator\]') "out=$($r.Output)"
        Assert "T1141-D trailing '$($t.Op)' names the operator" ($r.Output -match ("operator '{0}'" -f [regex]::Escape($t.Op))) "out=$($r.Output)"
    }

    # ---------------------------------------------------------------
    # E. Bare for/foreach/if/while block pipelines.
    # ---------------------------------------------------------------
    $bareBlocks = @(
        @{ Cmd = 'for ($i = 0; $i -lt 3; $i++) { $i } | ForEach-Object { $_ }'; Kw = 'for' },
        @{ Cmd = 'if ($true) { 1 } | Out-String'; Kw = 'if' },
        @{ Cmd = 'while ($false) { 1 } | Out-String'; Kw = 'while' },
        @{ Cmd = 'foreach ($x in @(1,2)) { $x } | Out-String'; Kw = 'foreach' }
    )
    foreach ($t in $bareBlocks) {
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-E bare $($t.Kw) block pipe exit 1" ($r.Code -eq 1) "exit=$($r.Code)"
        Assert "T1141-E bare $($t.Kw) code bare-block-pipe" ($r.Output -match '\[opaque:bare-block-pipe\]') "out=$($r.Output)"
        Assert "T1141-E bare $($t.Kw) names keyword" ($r.Output -match ("bare '{0} \(\.\.\.\)" -f $t.Kw)) "out=$($r.Output)"
        Assert "T1141-E bare $($t.Kw) suggests & { } wrapper" ($r.Output -match '& \{') "out=$($r.Output)"
    }

    # ---------------------------------------------------------------
    # F. Nesting depth limit (32 allowed, 33 opaque).
    # ---------------------------------------------------------------
    $depth32 = ('(' * 32) + '1' + (')' * 32)
    $depth33 = ('(' * 33) + '1' + (')' * 33)
    $r = Invoke-Preflight @('-Command', $depth32)
    Assert 'T1141-F depth 32 is clean' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
    $r = Invoke-Preflight @('-Command', $depth33)
    Assert 'T1141-F depth 33 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-F depth 33 code nesting-depth' ($r.Output -match '\[opaque:nesting-depth\]') "out=$($r.Output)"
    Assert 'T1141-F depth 33 reports measured depth' ($r.Output -match 'nesting depth 33') "out=$($r.Output)"
    Assert 'T1141-F depth 33 offset at 33rd opener' ($r.Output -match 'command:1:33:') "out=$($r.Output)"

    # ---------------------------------------------------------------
    # G. Length limit (65536 allowed, 65537 opaque).
    # ---------------------------------------------------------------
    $lenOk = 'a' * 65536
    $lenBad = 'a' * 65537
    $r = Invoke-Preflight @('-Command', $lenOk)
    Assert 'T1141-G length 65536 is clean' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
    $r = Invoke-Preflight @('-Command', $lenBad)
    Assert 'T1141-G length 65537 exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-G length 65537 code length' ($r.Output -match '\[opaque:length\]') "out=$($r.Output)"
    Assert 'T1141-G length message names limit' ($r.Output -match '65536') "out=$($r.Output)"
    Assert 'T1141-G length hint suggests split/-CommandFile' ($r.Output -match 'split|-CommandFile') "out=$($r.Output)"

    # ---------------------------------------------------------------
    # H. Unterminated quotes / unmatched delimiters.
    # ---------------------------------------------------------------
    $unterminated = @(
        @{ Cmd = 'Write-Output ''oops'; Kind = 'single-quoted' },
        @{ Cmd = 'Write-Output "oops'; Kind = 'double-quoted' }
    )
    foreach ($t in $unterminated) {
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-H unterminated $($t.Kind) exit 1" ($r.Code -eq 1) "exit=$($r.Code)"
        Assert "T1141-H unterminated $($t.Kind) code" ($r.Output -match '\[opaque:unterminated-quote\]') "out=$($r.Output)"
        Assert "T1141-H unterminated $($t.Kind) message" ($r.Output -match ("unterminated {0} string" -f $t.Kind)) "out=$($r.Output)"
    }

    $unmatched = @(
        @{ Cmd = 'if ($true) { Write-Output x'; Label = 'open-brace' },
        @{ Cmd = 'Write-Output x }'; Label = 'close-brace' },
        @{ Cmd = '(Get-ChildItem tools'; Label = 'open-paren' },
        @{ Cmd = 'Get-ChildItem tools]'; Label = 'close-bracket' },
        @{ Cmd = 'Write-Output x'; Label = '' }
    )
    foreach ($t in $unmatched) {
        if ($t.Label -eq '') { continue }
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-H unmatched $($t.Label) exit 1" ($r.Code -eq 1) "exit=$($r.Code)"
        Assert "T1141-H unmatched $($t.Label) code" ($r.Output -match '\[opaque:unmatched-delimiter\]') "out=$($r.Output)"
    }

    # ---------------------------------------------------------------
    # I. Project deny globs, hints and sanctioned replacements.
    # ---------------------------------------------------------------
    $denyCases = @(
        @{ Cmd = 'rm -rf ./build'; Rule = 'rm -rf *'; Hint = '\[System\.IO\.Directory\]::Delete' },
        @{ Cmd = 'Remove-Item -Recurse -Force C:\tmp\x'; Rule = 'Remove-Item -Recurse -Force *'; Hint = '\[System\.IO\.Directory\]::Delete' },
        @{ Cmd = 'git reset --hard HEAD'; Rule = 'git reset --hard *'; Hint = 'not sanctioned' },
        @{ Cmd = 'git clean -fdx'; Rule = 'git clean -f*'; Hint = 'not sanctioned' },
        @{ Cmd = 'git push --force origin main'; Rule = 'git push --force*'; Hint = 'not sanctioned' },
        @{ Cmd = 'gh pr merge 1161 --squash'; Rule = 'gh pr merge*'; Hint = 'gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT' },
        @{ Cmd = 'deploy tool.ps1'; Rule = 'deploy *'; Hint = 'not sanctioned' },
        @{ Cmd = 'deploy-tool.ps1'; Rule = 'deploy-*'; Hint = 'not sanctioned' },
        @{ Cmd = 'publish --now'; Rule = 'publish *'; Hint = 'not sanctioned' },
        @{ Cmd = 'publish-npm'; Rule = 'publish-*'; Hint = 'not sanctioned' },
        @{ Cmd = 'npm publish --access public'; Rule = 'npm publish *'; Hint = 'not sanctioned' },
        @{ Cmd = 'npm publish'; Rule = 'npm publish'; Hint = 'not sanctioned' },
        @{ Cmd = 'GH PR MERGE 7'; Rule = 'gh pr merge*'; Hint = 'gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT' },
        @{ Cmd = 'REMOVE-ITEM -RECURSE -FORCE C:\x'; Rule = 'Remove-Item -Recurse -Force *'; Hint = '\[System\.IO\.Directory\]::Delete' }
    )
    $d = 0
    foreach ($t in $denyCases) {
        $d++
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-I$d deny exit 1: $($t.Cmd)" ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-I$d deny reports [deny:deny-rule]" ($r.Output -match '\[deny:deny-rule\]') "out=$($r.Output)"
        Assert "T1141-I$d deny names exact rule $($t.Rule)" ($r.Output -match ("matches deny glob '{0}'" -f [regex]::Escape($t.Rule))) "out=$($r.Output)"
        Assert "T1141-I$d deny hint matches $($t.Hint)" ($r.Output -match $t.Hint) "out=$($r.Output)"
    }

    # Sanctioned forms themselves are clean (no self-denial).
    $r = Invoke-Preflight @('-Command', 'gh api repos/Blueblade11/oc-factory-whip/pulls/12/merge -X PUT')
    Assert 'T1141-I-sanctioned merge API form is clean' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
    $r = Invoke-Preflight @('-Command', '[System.IO.Directory]::Delete(''C:\tmp\x'', $true)')
    Assert 'T1141-I-sanctioned Directory.Delete form is clean' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    # ---------------------------------------------------------------
    # J. Sub-command splitting on ';', '&', '|' and newlines.
    # ---------------------------------------------------------------
    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools; gh pr merge 5')
    Assert 'T1141-J semicolon sub-command exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-J semicolon offset command:1:22' ($r.Output -match 'command:1:22:') "out=$($r.Output)"
    Assert 'T1141-J semicolon reports the offending sub-command' ($r.Output -match "sub-command 'gh pr merge 5'") "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools | gh pr merge 5')
    Assert 'T1141-J pipe sub-command exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-J pipe offset command:1:23' ($r.Output -match 'command:1:23:') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Write-Output ok && rm -rf tmp')
    Assert 'T1141-J && sub-command exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-J && offset command:1:20' ($r.Output -match 'command:1:20:') "out=$($r.Output)"
    Assert 'T1141-J && names rm -rf rule' ($r.Output -match 'rm -rf \*') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools; Write-Output done')
    Assert 'T1141-J benign semicolon chain clean' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Write-Output gh pr merge 5')
    Assert 'T1141-J anchored glob ignores trailing text' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    $multi = "Get-ChildItem tools`nGet-ChildItem tools; gh pr merge 5"
    $r = Invoke-Preflight @('-Command', $multi)
    Assert 'T1141-J newline sub-command exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-J newline offset command:2:22' ($r.Output -match 'command:2:22:') "out=$($r.Output)"

    # ---------------------------------------------------------------
    # K. Bounded output (-MaxFindings).
    # ---------------------------------------------------------------
    $manyParts = @()
    for ($i = 0; $i -lt 20; $i++) { $manyParts += 'rm -rf x' }
    $many = $manyParts -join '; '
    $direct = Test-ShellCommandPreflight -Command $many -SourceLabel 'command' -Rules $projectRules -MaxFindings 5
    Assert 'T1141-K direct total is 20' ($direct.Total -eq 20) "total=$($direct.Total)"
    Assert 'T1141-K direct findings capped at 5' (@($direct.Findings).Count -eq 5) "count=$(@($direct.Findings).Count)"
    Assert 'T1141-K direct suppressed is 15' ($direct.Suppressed -eq 15) "suppressed=$($direct.Suppressed)"
    Assert 'T1141-K direct errors include suppression line' ((@($direct.Errors | Where-Object { $_ -match '15 more finding\(s\) suppressed' })).Count -eq 1)

    $r = Invoke-Preflight @('-Command', $many, '-MaxFindings', '5')
    $findingLines = @($r.Lines | Where-Object { $_ -match '^  command:' })
    Assert 'T1141-K CLI exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-K CLI finding lines bounded to 5' ($findingLines.Count -eq 5) "count=$($findingLines.Count)"
    Assert 'T1141-K CLI prints suppression line' ($r.Output -match '15 more finding\(s\) suppressed') "out=$($r.Output)"
    Assert 'T1141-K CLI total shown is 20' ($r.Output -match 'FAIL \(20 finding\(s\)') "out=$($r.Output)"

    # ---------------------------------------------------------------
    # L. -CommandFile mode.
    # ---------------------------------------------------------------
    $cleanFile = Join-Path $script:Work 'clean.txt'
    Write-Utf8File -Path $cleanFile -Content 'Get-ChildItem tools'
    $r = Invoke-Preflight @('-CommandFile', $cleanFile)
    Assert 'T1141-L clean file exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
    Assert 'T1141-L clean file output says OK' ($r.Output -match 'shell-command-preflight: OK')

    $badFile = Join-Path $script:Work 'bad.txt'
    $badContent = "Get-ChildItem tools`nRemove-Item -Recurse -Force C:\tmp\x"
    Write-Utf8File -Path $badFile -Content $badContent
    $r = Invoke-Preflight @('-CommandFile', $badFile)
    $escBad = [regex]::Escape($badFile)
    Assert 'T1141-L deny file exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-L deny file reports file:2:1 offset' ($r.Output -match ($escBad + ':2:1:')) "out=$($r.Output)"
    Assert 'T1141-L deny file names rule' ($r.Output -match 'Remove-Item -Recurse -Force \*') "out=$($r.Output)"

    $emFile = Join-Path $script:Work 'emdash.txt'
    Write-Utf8File -Path $emFile -Content ('Write-Output a' + [string][char]0x2014 + 'b')
    $r = Invoke-Preflight @('-CommandFile', $emFile)
    $escEm = [regex]::Escape($emFile)
    Assert 'T1141-L em-dash file exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-L em-dash file reports file:1:15 offset' ($r.Output -match ($escEm + ':1:15:')) "out=$($r.Output)"
    Assert 'T1141-L em-dash file has ASCII hint' ($r.Output -match 'ASCII-only rewrite') "out=$($r.Output)"

    $bomFile = Join-Path $script:Work 'bom.txt'
    Write-Utf8File -Path $bomFile -Content 'Get-ChildItem tools' -WithBom
    $r = Invoke-Preflight @('-CommandFile', $bomFile)
    $escBom = [regex]::Escape($bomFile)
    Assert 'T1141-L BOM file exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-L BOM file reports U+FEFF' ($r.Output -match 'U\+FEFF') "out=$($r.Output)"
    Assert 'T1141-L BOM file reports file:1:1 offset' ($r.Output -match ($escBom + ':1:1:')) "out=$($r.Output)"

    $lineFile = Join-Path $script:Work 'line2pipe.txt'
    Write-Utf8File -Path $lineFile -Content ("Get-ChildItem tools`nGet-ChildItem tools |")
    $r = Invoke-Preflight @('-CommandFile', $lineFile)
    $escLine = [regex]::Escape($lineFile)
    Assert 'T1141-L line-2 trailing pipe exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-L line-2 trailing pipe reports file:2:21' ($r.Output -match ($escLine + ':2:21:')) "out=$($r.Output)"

    # ---------------------------------------------------------------
    # M. Exit codes and usage errors.
    # ---------------------------------------------------------------
    $r = Invoke-Preflight @()
    Assert 'T1141-M no arguments exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M no arguments says usage error' ($r.Output -match 'usage error') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools', '-CommandFile', $cleanFile)
    Assert 'T1141-M both -Command and -CommandFile exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M both says usage error' ($r.Output -match 'usage error') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools', '-MaxFindings', '0')
    Assert 'T1141-M -MaxFindings 0 exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M -MaxFindings 0 says usage error' ($r.Output -match 'usage error') "out=$($r.Output)"

    $missingFile = Join-Path $script:Work 'no-such-command.txt'
    $r = Invoke-Preflight @('-CommandFile', $missingFile)
    Assert 'T1141-M missing CommandFile exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M missing CommandFile says IO error' ($r.Output -match 'IO error') "out=$($r.Output)"

    $missingCfg = Join-Path $script:Work 'no-such-config.json'
    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools', '-ConfigPath', $missingCfg)
    Assert 'T1141-M missing config exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M missing config says IO error' ($r.Output -match 'IO error') "out=$($r.Output)"

    $badCfg = Get-TempConfigPath -Name 'malformed.json' -Json '{ "permissions": [ '
    $r = Invoke-Preflight @('-Command', 'Get-ChildItem tools', '-ConfigPath', $badCfg)
    Assert 'T1141-M malformed config exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T1141-M malformed config says IO error' ($r.Output -match 'IO error') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', '')
    Assert 'T1141-M empty command is clean exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
    $r = Invoke-Preflight @('-Command', '   ')
    Assert 'T1141-M whitespace command is clean exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    # ---------------------------------------------------------------
    # N. Config-driven rules (fixture config; non-shell rules ignored).
    # ---------------------------------------------------------------
    $fixtureCfg = Get-TempConfigPath -Name 'fixture-config.json' -Json '{
  "permissions": [
    { "action": "shell", "resource": "foo *", "effect": "deny" },
    { "action": "shell", "resource": "foo", "effect": "allow" },
    { "action": "read", "resource": "*.secret", "effect": "deny" }
  ]
}'
    $r = Invoke-Preflight @('-Command', 'foo bar', '-ConfigPath', $fixtureCfg)
    Assert 'T1141-N fixture deny rule exit 1' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Output)"
    Assert 'T1141-N fixture deny rule named' ($r.Output -match "matches deny glob 'foo \*'") "out=$($r.Output)"
    Assert 'T1141-N fixture generic hint is not sanctioned' ($r.Output -match 'not sanctioned') "out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'foo', '-ConfigPath', $fixtureCfg)
    Assert 'T1141-N allow rule does not deny and glob is anchored' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    $r = Invoke-Preflight @('-Command', 'Get-Content a.secret', '-ConfigPath', $fixtureCfg)
    Assert 'T1141-N read deny rules are ignored for shell commands' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"

    # ---------------------------------------------------------------
    # O. Output is always ASCII-only, even for non-ASCII deny snippets.
    # ---------------------------------------------------------------
    $mixed = 'deploy --now ' + [string][char]0x2014
    $r = Invoke-Preflight @('-Command', $mixed)
    Assert 'T1141-O mixed opaque+deny exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T1141-O mixed output is ASCII-only' (Test-AsciiOnly -Text $r.Output) "out=$($r.Output)"
    Assert 'T1141-O mixed reports both classes' (($r.Output -match '\[opaque:non-ascii\]') -and ($r.Output -match '\[deny:deny-rule\]')) "out=$($r.Output)"
    Assert 'T1141-O mixed total is 2' ($r.Output -match 'FAIL \(2 finding') "out=$($r.Output)"

    # ---------------------------------------------------------------
    # P. Direct API result shape.
    # ---------------------------------------------------------------
    $res = Test-ShellCommandPreflight -Command 'Get-ChildItem tools' -SourceLabel 'command' -Rules $projectRules -MaxFindings 50
    Assert 'T1141-P direct clean Ok' ($res.Ok -eq $true)
    Assert 'T1141-P direct clean Total 0' ($res.Total -eq 0)
    Assert 'T1141-P direct clean Findings empty' (@($res.Findings).Count -eq 0)
    Assert 'T1141-P direct clean Errors empty' (@($res.Errors).Count -eq 0)

    $res = Test-ShellCommandPreflight -Command ('Write-Output a' + [string][char]0x2014 + 'b') -SourceLabel 'command' -Rules $projectRules -MaxFindings 50
    Assert 'T1141-P direct em-dash Ok false' ($res.Ok -eq $false)
    Assert 'T1141-P direct em-dash Total 1' ($res.Total -eq 1)
    $f = @($res.Findings)[0]
    Assert 'T1141-P direct em-dash finding shape' (($f.Kind -eq 'opaque') -and ($f.Code -eq 'non-ascii') -and ($f.Line -eq 1) -and ($f.Column -eq 15)) "kind=$($f.Kind) code=$($f.Code) line=$($f.Line) col=$($f.Column)"

    $res = Test-ShellCommandPreflight -Command 'gh pr merge 3' -SourceLabel 'command' -Rules $projectRules -MaxFindings 50
    Assert 'T1141-P direct deny Ok false' ($res.Ok -eq $false)
    $f = @($res.Findings)[0]
    Assert 'T1141-P direct deny finding shape' (($f.Kind -eq 'deny') -and ($f.Rule -eq 'gh pr merge*') -and ($f.SubCommand -eq 'gh pr merge 3') -and ($f.Kind -eq 'deny')) "kind=$($f.Kind) rule=$($f.Rule) sub=$($f.SubCommand)"

    # ---------------------------------------------------------------
    # Q. Bare block pipeline shapes: newline-separated ')' '{' '}' '|',
    #    trailing clauses, uppercase keyword, and the non-statement
    #    'ForEach-Object' / 'foreach' alias controls.
    # ---------------------------------------------------------------
    $blockShapes = @(
        @{ Label = 'newline before pipe'; Cmd = "for (`$i = 0; `$i -lt 3; `$i++) { `$i }`n| ForEach-Object { `$_ }"; Kw = 'for' },
        @{ Label = 'crlf before pipe'; Cmd = "for (`$i = 0; `$i -lt 3; `$i++) { `$i }`r`n| Out-Null"; Kw = 'for' },
        @{ Label = 'newline before brace'; Cmd = "for (`$i = 0; `$i -lt 3; `$i++)`n{`n  `$i`n} | Out-Null"; Kw = 'for' },
        @{ Label = 'else clause pipe'; Cmd = 'if ($true) { 1 } else { 2 } | Out-Null'; Kw = 'if' },
        @{ Label = 'elseif clause pipe'; Cmd = 'if ($false) { 1 } elseif ($true) { 2 } else { 3 } | Out-Null'; Kw = 'if' },
        @{ Label = 'uppercase keyword'; Cmd = 'IF ($true) { 1 } | Out-Null'; Kw = 'if' }
    )
    foreach ($t in $blockShapes) {
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-Q $($t.Label) exit 1" ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-Q $($t.Label) code bare-block-pipe" ($r.Output -match '\[opaque:bare-block-pipe\]') "out=$($r.Output)"
        Assert "T1141-Q $($t.Label) names keyword $($t.Kw)" ($r.Output -match ("bare '{0} \(\.\.\.\)" -f $t.Kw)) "out=$($r.Output)"
    }

    # 'ForEach-Object' and the 'foreach' pipeline alias are pipeline commands,
    # not statement blocks: they must stay clean.
    $pipelineBlocks = @(
        'Get-ChildItem tools | ForEach-Object { $_.Name } | Sort-Object',
        'Get-ChildItem tools | ForEach-Object { $_.Name }',
        '1..3 | foreach { $_ } | Out-Null'
    )
    $qIdx = 0
    foreach ($cmd in $pipelineBlocks) {
        $qIdx++
        $r = Invoke-Preflight @('-Command', $cmd)
        Assert "T1141-Q$qIdx pipeline command clean exit 0: $cmd" ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-Q$qIdx pipeline command has no bare-block-pipe finding" ($r.Output -notmatch 'bare-block-pipe') "out=$($r.Output)"
    }

    # ---------------------------------------------------------------
    # R. Residual T1141 recheck classes: switch/try/do-while statement
    #    blocks, bare block '&&'/'||' chains, and here-string bodies
    #    with apostrophes (no spurious unterminated-quote).
    # ---------------------------------------------------------------
    $blockForms = @(
        @{ Label = 'switch block pipe'; Cmd = 'switch ($x) { 1 { ''a'' } } | Out-String'; Kw = 'switch'; Op = '|' },
        @{ Label = 'switch -Regex block pipe'; Cmd = 'switch -Regex ($x) { ''a'' { 1 } } | Out-String'; Kw = 'switch'; Op = '|' },
        @{ Label = 'do-while block pipe'; Cmd = 'do { $i++ } while ($i -lt 3) | Out-Null'; Kw = 'do'; Op = '|' },
        @{ Label = 'do-while block &&'; Cmd = 'do { $i++ } while ($i -lt 3) && Write-Output done'; Kw = 'do'; Op = '&&' },
        @{ Label = 'do-while block ||'; Cmd = 'do { $i++ } while ($i -lt 3) || Write-Output fail'; Kw = 'do'; Op = '||' },
        @{ Label = 'try-catch block pipe'; Cmd = 'try { 1 } catch { 2 } | Out-Null'; Kw = 'try'; Op = '|' },
        @{ Label = 'try-finally block pipe'; Cmd = 'try { 1 } finally { 2 } | Out-Null'; Kw = 'try'; Op = '|' },
        @{ Label = 'try-catch-finally block pipe'; Cmd = 'try { 1 } catch { 2 } finally { 3 } | Out-Null'; Kw = 'try'; Op = '|' },
        @{ Label = 'try-catch typed block pipe'; Cmd = 'try { 1 } catch [System.Exception] { 2 } | Out-Null'; Kw = 'try'; Op = '|' },
        @{ Label = 'for block &&'; Cmd = 'for ($i = 0; $i -lt 3; $i++) { $i } && Write-Output done'; Kw = 'for'; Op = '&&' },
        @{ Label = 'for block ||'; Cmd = 'for ($i = 0; $i -lt 3; $i++) { $i } || Write-Output fail'; Kw = 'for'; Op = '||' },
        @{ Label = 'if block &&'; Cmd = 'if ($true) { 1 } && Write-Output done'; Kw = 'if'; Op = '&&' },
        @{ Label = 'while block ||'; Cmd = 'while ($false) { 1 } || Write-Output fail'; Kw = 'while'; Op = '||' },
        @{ Label = 'newline before &&'; Cmd = "while (`$false) { 1 }`n&& Write-Output done"; Kw = 'while'; Op = '&&' }
    )
    foreach ($t in $blockForms) {
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        $escOp = [regex]::Escape($t.Op)
        $classWord = 'pipeline'
        if ($t.Op -eq '&&' -or $t.Op -eq '||') { $classWord = 'chain' }
        Assert "T1141-R $($t.Label) exit 1" ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-R $($t.Label) code bare-block-pipe" ($r.Output -match '\[opaque:bare-block-pipe\]') "out=$($r.Output)"
        Assert "T1141-R $($t.Label) names keyword $($t.Kw)" ($r.Output -match ("bare '{0} " -f $t.Kw)) "out=$($r.Output)"
        Assert "T1141-R $($t.Label) names operator $($t.Op)" ($r.Output -match (" {0}' statement {1} cannot" -f $escOp, $classWord)) "out=$($r.Output)"
        Assert "T1141-R $($t.Label) suggests & { } wrapper" ($r.Output -match '& \{') "out=$($r.Output)"
    }

    # Statement blocks without a chain operator stay clean.
    $cleanBlocks = @(
        'switch ($x) { 1 { ''a'' } default { ''b'' } }',
        'try { 1 } catch { 2 }',
        'try { 1 } finally { 2 }',
        'do { $i++ } while ($i -lt 3)',
        '& { if ($true) { 1 } } && Write-Output done',
        '& { try { 1 } catch { 2 } } | Out-Null'
    )
    $rIdx = 0
    foreach ($cmd in $cleanBlocks) {
        $rIdx++
        $r = Invoke-Preflight @('-Command', $cmd)
        Assert "T1141-R$rIdx clean block exit 0: $cmd" ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-R$rIdx clean block has no bare-block-pipe finding" ($r.Output -notmatch 'bare-block-pipe') "out=$($r.Output)"
    }

    # Here-string bodies: odd apostrophes, quotes, braces and pipes inside the
    # body are literal text and must not trigger unterminated-quote or block findings.
    $hereCases = @(
        @{ Label = 'single-quoted here-string apostrophe'; Cmd = "`$body = @'`nit's fine`n'@`nWrite-Output `$body" },
        @{ Label = 'double-quoted here-string apostrophe+quotes'; Cmd = "`$body = @`"`nit's `"fine`"`n`"@`nWrite-Output `$body" },
        @{ Label = 'here-string braces pipes operators comment'; Cmd = "`$body = @'`nif (x) { it's | && # tricky }`n'@`nWrite-Output `$body" },
        @{ Label = 'inline here-string argument'; Cmd = "Write-Output @'`ndon't`n'@" },
        @{ Label = 'here-string crlf body'; Cmd = "`$body = @'`r`nit's fine`r`n'@`r`nWrite-Output `$body" }
    )
    $hIdx = 0
    foreach ($t in $hereCases) {
        $hIdx++
        $r = Invoke-Preflight @('-Command', $t.Cmd)
        Assert "T1141-R here-string $($t.Label) exit 0" ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Output)"
        Assert "T1141-R here-string $($t.Label) says OK" ($r.Output -match 'shell-command-preflight: OK') "out=$($r.Output)"
        Assert "T1141-R here-string $($t.Label) has no unterminated-quote" ($r.Output -notmatch 'unterminated-quote') "out=$($r.Output)"
    }

    $r = Invoke-Preflight @('-Command', "`$body = @'`nit's fine")
    Assert 'T1141-R unterminated here-string exit 1' ($r.Code -eq 1) "exit=$($r.Code) out=$($r.Output)"
    Assert 'T1141-R unterminated here-string code unterminated-quote' ($r.Output -match '\[opaque:unterminated-quote\]') "out=$($r.Output)"
    Assert 'T1141-R unterminated here-string names here-string' ($r.Output -match 'unterminated single-quoted here-string') "out=$($r.Output)"
    Assert 'T1141-R unterminated here-string offset command:1:9' ($r.Output -match 'command:1:9:') "out=$($r.Output)"
}
finally {
    if (Test-Path -LiteralPath $script:Work) {
        try { [System.IO.Directory]::Delete($script:Work, $true) } catch { }
    }
}

Write-Host "shell-command-preflight-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
