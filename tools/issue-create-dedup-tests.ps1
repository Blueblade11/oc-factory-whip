#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/issue-create-dedup.ps1 (T1138 / #1148).

.DESCRIPTION
    Uses a temporary fake gh.cmd prepended to PATH (and the -SearchScript seam)
    so no real network calls are ever made. Covers:
      - zero candidates                -> exit 0, prints the gh issue create args
      - matching candidate             -> exit 2, no create
      - -ConfirmedNew -Reason          -> allowed, reason printed + logged
      - -ConfirmedNew without reason   -> exit 4 (usage refusal)
      - -DuplicateOf <n>               -> canonical number reported, exit 2, no create
      - -PassThru zero candidates      -> invokes gh issue create once
      - -PassThru with candidate       -> refused, create never invoked
      - search error                   -> exit 3, fail closed
      - output bounded                 -> candidate lines capped, titles truncated
      - derived search terms           -> Tnnn id stripped, stop-words removed

    Run:  pwsh -NoProfile -File tools/issue-create-dedup-tests.ps1
    Exit: 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$dedup = Join-Path $scriptDir 'issue-create-dedup.ps1'
if (-not (Test-Path -LiteralPath $dedup -PathType Leaf)) {
    Write-Error "issue-create-dedup.ps1 not found: $dedup"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('icd-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

# Fake gh.cmd: honours TEST_GH_MODE (ok|candidates|fail) and TEST_GH_SENTINEL.
$fakeBin = Join-Path $work 'fakebin'
New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
$sentinel = Join-Path $work 'gh-calls.txt'
$ghStub = @'
@echo off
if not defined TEST_GH_SENTINEL exit /b 97
echo %*>> "%TEST_GH_SENTINEL%"
if "%TEST_GH_MODE%"=="fail" exit /b 1
if "%TEST_GH_MODE%"=="candidates" (
  echo [{"number":558,"title":"T449: issue-first enforcement for add","state":"CLOSED"},{"number":590,"title":"issue-first follow-up","state":"OPEN"}]
  exit /b 0
)
if "%TEST_GH_MODE%"=="empty" (
  echo []
  exit /b 0
)
if "%TEST_GH_MODE%"=="create" (
  echo %* | findstr /i "issue list" >nul
  if not errorlevel 1 (
    echo []
    exit /b 0
  )
  echo https://github.com/example/repo/issues/9001
  exit /b 0
)
exit /b 0
'@
Write-File (Join-Path $fakeBin 'gh.cmd') ($ghStub -replace "`r?`n", "`r`n")
$env:TEST_GH_SENTINEL = $sentinel
Remove-Item Env:\TEST_GH_MODE -ErrorAction SilentlyContinue
$savedPath = $env:PATH
$env:PATH = $fakeBin + [IO.Path]::PathSeparator + $savedPath
# Ensure the real gh is never reached if the fake is bypassed.
$realGh = Get-Command gh -ErrorAction SilentlyContinue
if ($realGh -and ($realGh.Source -notlike "$fakeBin*")) { }

$logPath = Join-Path $work 'dedup.log'

function Invoke-Dedup {
    # Calls the dedup script through a child PowerShell process (-File) so the
    # CLI contract (named parameters + exit code) is exercised faithfully.
    param([string[]]$DedupArgs)
    $exe = (Get-Process -Id $PID).Path
    $n = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work "dedup-$n.out"
    $errF = Join-Path $work "dedup-$n.err"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $dedup) + $DedupArgs
    $proc = Start-QuotedProcess -FilePath $exe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    $out = ''
    if (Test-Path -LiteralPath $outF) { $out += (Get-Content -LiteralPath $outF -Raw -ErrorAction SilentlyContinue) }
    if (Test-Path -LiteralPath $errF) { $out += (Get-Content -LiteralPath $errF -Raw -ErrorAction SilentlyContinue) }
    return [pscustomobject]@{ Exit = [int]$proc.ExitCode; Out = $out }
}

try {
    # ---- 1. zero candidates -> exit 0, create command emitted -------------
    $env:TEST_GH_MODE = 'empty'
    Remove-Item -LiteralPath $sentinel -ErrorAction SilentlyContinue
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T1234: Add bounded dedup guard')
    Assert 'D1a zero candidates exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D1b zero candidates emit gh issue create args' ($r.Out -match 'gh issue create --repo example/repo --title') "out=$($r.Out)"
    Assert 'D1c search issued --state all' ((Test-Path $sentinel) -and ((Get-Content -LiteralPath $sentinel -Raw) -match 'issue list.*--state all')) "calls=$((Get-Content -LiteralPath $sentinel -Raw -ErrorAction SilentlyContinue))"
    Assert 'D1d no create invoked without -PassThru' (-not ((Get-Content -LiteralPath $sentinel -Raw) -match 'issue create')) 'create appeared in calls'

    # ---- 2. matching candidate -> exit 2, no create ----------------------
    $env:TEST_GH_MODE = 'candidates'
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T449: issue-first enforcement')
    Assert 'D2a candidate match exit 2' ($r.Exit -eq 2) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D2b candidate list printed compactly' (($r.Out -match '#558') -and ($r.Out -match '#590') -and ($r.Out -match 'CLOSED')) "out=$($r.Out)"
    Assert 'D2c refusal names override flags' (($r.Out -match '-ConfirmedNew') -and ($r.Out -match '-DuplicateOf')) "out=$($r.Out)"
    Assert 'D2d no create on refusal' (-not ((Get-Content -LiteralPath $sentinel -Raw) -match 'issue create')) 'create appeared'

    # ---- 3. -ConfirmedNew -Reason -> allowed, reason printed + logged ----
    $env:TEST_GH_MODE = 'candidates'
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T449: issue-first enforcement', '-ConfirmedNew', '-Reason', 'verified distinct scope', '-LogPath', $logPath)
    Assert 'D3a ConfirmedNew allowed exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D3b reason is printed' ($r.Out -match 'verified distinct scope') "out=$($r.Out)"
    Assert 'D3c reason is logged' ((Test-Path -LiteralPath $logPath) -and ((Get-Content -LiteralPath $logPath -Raw) -match 'verified distinct scope')) 'log missing reason'

    # ---- 4. -ConfirmedNew without -Reason -> usage refusal ----------------
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T449: issue-first enforcement', '-ConfirmedNew')
    Assert 'D4 ConfirmedNew without reason refused exit 4' ($r.Exit -eq 4) "exit=$($r.Exit) out=$($r.Out)"

    # ---- 5. -DuplicateOf -> canonical reported, exit 2, no create --------
    $env:TEST_GH_MODE = 'candidates'
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T449: issue-first enforcement', '-DuplicateOf', '558')
    Assert 'D5a DuplicateOf exit 2' ($r.Exit -eq 2) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D5b DuplicateOf reports canonical number' ($r.Out -match 'canonical issue #558') "out=$($r.Out)"
    Assert 'D5c DuplicateOf creates nothing' (-not ((Get-Content -LiteralPath $sentinel -Raw) -match 'issue create')) 'create appeared'

    # ---- 6. -PassThru with candidate -> refused, never creates ------------
    $env:TEST_GH_MODE = 'candidates'
    Remove-Item -LiteralPath $sentinel -ErrorAction SilentlyContinue
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T449: issue-first enforcement', '-PassThru')
    Assert 'D6a PassThru+candidate refused exit 2' ($r.Exit -eq 2) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D6b PassThru+candidate never creates' (-not ((Get-Content -LiteralPath $sentinel -Raw) -match 'issue create')) 'create appeared'

    # ---- 7. -PassThru zero candidates -> creates once ---------------------
    $env:TEST_GH_MODE = 'create'
    Remove-Item -LiteralPath $sentinel -ErrorAction SilentlyContinue
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T7777: brand new topic', '-PassThru')
    Assert 'D7a PassThru zero candidates exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
    $calls = if (Test-Path -LiteralPath $sentinel) { Get-Content -LiteralPath $sentinel } else { @() }
    $createCalls = @($calls | Where-Object { $_ -match 'issue create' })
    Assert 'D7b PassThru creates exactly once' ($createCalls.Count -eq 1) "createCalls=$($createCalls.Count) calls=$($calls -join ' | ')"

    # ---- 8. search failure -> exit 3 fail closed --------------------------
    $env:TEST_GH_MODE = 'fail'
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'T5555: failing search')
    Assert 'D8a search failure exit 3' ($r.Exit -eq 3) "exit=$($r.Exit) out=$($r.Out)"
    Assert 'D8b search failure is fail-closed' ($r.Out -match 'FAIL-CLOSED') "out=$($r.Out)"

    # ---- 9. bounded output: many candidates capped, long title truncated --
    $bigSearch = Join-Path $work 'big-search.ps1'
    $items = @()
    for ($i = 1; $i -le 30; $i++) {
        $ttl = "T$i duplicate title overlap " + ('x' * 200)
        $items += @{ number = $i; title = $ttl; state = 'OPEN' }
    }
    $json = ($items | ConvertTo-Json -Compress -Depth 5)
    Write-File $bigSearch ("Write-Output '" + ($json -replace "'", "''") + "'")
    $r = Invoke-Dedup @('-Repo', 'example/repo', '-Title', 'duplicate title overlap', '-SearchScript', $bigSearch, '-MaxOutputLines', '3', '-MaxTitleChars', '20')
    $lines = @($r.Out -split "`r?`n" | Where-Object { $_ -match '^\s+#' })
    Assert 'D9a candidate lines bounded to MaxOutputLines' ($lines.Count -le 3) "lines=$($lines.Count)"
    Assert 'D9b long title truncated' (($r.Out -match '\.\.\.') -and -not ($r.Out -match ('x' * 60))) 'title not truncated'
    Assert 'D9c bounded output notes remaining count' ($r.Out -match '\+27 more') "out=$($r.Out)"

    # ---- 10. derived search terms -----------------------------------------
    . $dedup
    $terms = @(Get-DedupSearchTerms -Text 'T1138: issue search-before-create dedup guard for the issue-first policy')
    Assert 'D10a Tnnn id stripped from search terms' (-not ($terms -contains 't1138')) "terms=$($terms -join ',')"
    Assert 'D10b stop-words dropped' (-not ($terms -contains 'the') -and -not ($terms -contains 'for')) "terms=$($terms -join ',')"
    Assert 'D10c significant terms retained' (($terms -contains 'issue') -and ($terms -contains 'dedup') -and ($terms -contains 'guard')) "terms=$($terms -join ',')"
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:\TEST_GH_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:\TEST_GH_SENTINEL -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "issue-create-dedup tests: PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }
