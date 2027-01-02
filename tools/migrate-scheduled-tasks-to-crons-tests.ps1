#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/migrate-scheduled-tasks-to-crons.ps1 snippet
    portability filtering (T1162 / #1304).

.DESCRIPTION
    Fixture registry with a mix of entries:
      - portable relative .ps1 shell  -> rendered in the create snippet
      - absolute-path shell           -> skipped, named reason
      - action:prompt / shell:null    -> skipped, named reason
      - shell:null without action     -> skipped, named reason
      - non-.ps1 launcher (python)    -> skipped, named reason (the snippet
        renders every entry as pwsh -File, so any other launcher would emit
        a malformed payload)
    Asserts the snippet contains ONLY the portable entry, every skipped entry
    is named with a reason, and the real repo registry produces no malformed
    payloads (every rendered command is a ${root}-rebased pwsh -File call and
    every registry entry is either rendered or listed as skipped).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ScriptPath = Join-Path $scriptDir 'migrate-scheduled-tasks-to-crons.ps1'
$RepoRoot = Split-Path -Parent $scriptDir

$passed = 0; $failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}

function Get-SnippetContext([string]$Out) {
    # Returns [pscustomobject] with SpecsBlock (raw JS array body), rendered
    # names, and the unescaped command values found in the snippet.
    $m = [regex]::Match($Out, '(?s)const specs = \[(.*?)\];')
    $block = if ($m.Success) { $m.Groups[1].Value } else { '' }
    $names = @([regex]::Matches($block, 'name: "([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    $cmds = @()
    foreach ($cm in [regex]::Matches($Out, 'command: "((?:[^"\\]|\\.)*)"')) {
        $cmds += $cm.Groups[1].Value.Replace('\"', '"')
    }
    return [pscustomobject]@{ Block = $block; Names = @($names); Commands = @($cmds) }
}

$work = Join-Path $env:TEMP ('migrate-crons-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
try {
    # ---- Fixture run: one portable + one absolute + prompt + null-shell + python
    $fixture = Join-Path $work 'cron-registry-fixture.json'
    $fixtureJson = @'
{
  "version": 1,
  "crons": [
    { "name": "fixture-portable", "id": null, "cron": "0 8 * * *", "shell": "tools/fixture-portable.ps1", "legacyTaskName": null },
    { "name": "fixture-absolute", "id": null, "cron": "*/5 * * * *", "shell": "C:\\factory\\.harness\\scripts\\fixture-absolute.ps1 -Quiet", "legacyTaskName": null },
    { "name": "fixture-prompt", "id": null, "cron": "0 9 * * *", "action": "prompt", "shell": null, "legacyTaskName": null },
    { "name": "fixture-nullshell", "id": null, "cron": "0 10 * * *", "shell": null, "legacyTaskName": null },
    { "name": "fixture-python", "id": null, "cron": "0 6 * * *", "shell": "python tools/fixture.py --json", "legacyTaskName": null }
  ]
}
'@
    [System.IO.File]::WriteAllText($fixture, $fixtureJson, (New-Object System.Text.UTF8Encoding($false)))
    $fakeRoot = Join-Path $work 'root'
    New-Item -ItemType Directory -Path $fakeRoot -Force | Out-Null

    $out = (& $exe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath -Registry $fixture -Root $fakeRoot -DryRun 2>&1 | Out-String)
    Assert 'F0 fixture -DryRun exits 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE out=$out"

    $fx = Get-SnippetContext $out
    Assert 'F1 snippet renders ONLY the portable entry' (
        ($fx.Names -contains 'fixture-portable') -and
        (-not ($fx.Names -contains 'fixture-absolute')) -and
        (-not ($fx.Names -contains 'fixture-prompt')) -and
        (-not ($fx.Names -contains 'fixture-nullshell')) -and
        (-not ($fx.Names -contains 'fixture-python'))) "names=$($fx.Names -join ',')"

    $fxCmd = if ($fx.Commands.Count -eq 1) { ($fx.Commands[0] -replace '\\+', '\') } else { '' }
    Assert 'F2 portable command is a ${root}-rebased pwsh -File call' (
        ($fx.Commands.Count -eq 1) -and
        ($fxCmd -match '^pwsh -NoProfile -File "\$\{root\}\\tools\\fixture-portable\.ps1"$') -and
        ($fxCmd -notmatch 'factory')) "cmds=$($fx.Commands -join ';')"

    $skippedLines = @([regex]::Matches($out, '(?m)^# skipped: (.*)$') | ForEach-Object { $_.Groups[1].Value })
    Assert 'F3 every non-portable entry is named on a skipped line' (
        @($skippedLines | Where-Object { $_ -match '^fixture-absolute' -and $_ -match 'absolute shell path' }).Count -eq 1 -and
        @($skippedLines | Where-Object { $_ -match '^fixture-prompt' -and $_ -match 'prompt/no-shell' }).Count -eq 1 -and
        @($skippedLines | Where-Object { $_ -match '^fixture-nullshell' -and $_ -match 'prompt/no-shell' }).Count -eq 1 -and
        @($skippedLines | Where-Object { $_ -match '^fixture-python' -and $_ -match 'not a relative \.ps1 script' }).Count -eq 1) "skipped=$($skippedLines -join ' | ')"

    Assert 'F4 portable entry is NOT listed as skipped' (-not (@($skippedLines) -match 'fixture-portable')) "skipped=$($skippedLines -join ' | ')"

    Assert 'F5 JSON result carries snippetSkipped with the four skips' (
        ($out -match '"snippetSkipped"') -and
        ([regex]::Matches($out, 'fixture-(?:absolute|prompt|nullshell|python) - ').Count -ge 4)) $out

    # ---- Real registry: safe behaviour, no malformed payloads
    $regPath = Join-Path $RepoRoot 'config/cron-registry.json'
    $reg = Get-Content -LiteralPath $regPath -Raw | ConvertFrom-Json
    $out2 = (& $exe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath -Registry $regPath -Root $RepoRoot -DryRun 2>&1 | Out-String)
    Assert 'R0 real-registry -DryRun exits 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"

    $rl = Get-SnippetContext $out2
    $okCoverage = $true
    foreach ($c in @($reg.crons)) {
        $n = [string]$c.name
        $inBlock = $rl.Names -contains $n
        $inSkip = @([regex]::Matches($out2, '(?m)^# skipped: ' + [regex]::Escape($n) + ' ')).Count -gt 0
        if (-not ($inBlock -or $inSkip)) { $okCoverage = $false }
    }
    Assert 'R1 every registry entry is rendered OR named on a skipped line' $okCoverage "names=$($rl.Names -join ',')"

    $okCmds = ($rl.Commands.Count -gt 0)
    foreach ($cmd in $rl.Commands) {
        if ([string]::IsNullOrWhiteSpace($cmd)) { $okCmds = $false; break }
        if (-not ($cmd.StartsWith('pwsh -NoProfile -File "${root}') -and ($cmd -match '\.ps1'))) { $okCmds = $false; break }
    }
    Assert 'R2 every rendered command is non-empty and a ${root}-rebased pwsh -File .ps1 call' $okCmds "cmds=$($rl.Commands -join ';')"

    Assert 'R3 python-launcher entry (token-spend-alert) is skipped, not mis-rendered' (
        (-not ($rl.Names -contains 'token-spend-alert')) -and
        ($out2 -match '(?m)^# skipped: token-spend-alert ')) $out2
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0