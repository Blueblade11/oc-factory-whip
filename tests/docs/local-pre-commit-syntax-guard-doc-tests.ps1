<#
.SYNOPSIS
    Static documentation test for the optional local pre-commit syntax guard
    (T372 / #459, SG-5 of T365 / #451).

.DESCRIPTION
    Guards docs/workflow/local-pre-commit-syntax-guard.md and its cross-link in
    docs/workflow/git-hygiene.md. The doc must:
      - document an opt-in, clone-local .git/hooks/pre-commit hook;
      - invoke the full-tree guard (tools/syntax-guard.ps1 -Root . -Recurse);
      - keep the hook outside version control (no .github hook is committed, G7);
      - keep the documented exit codes and the --no-verify bypass.

    Static and deterministic: reads Markdown plus the syntax-guard CLI header
    only; never installs a hook, never writes to .git.

    Run with either edition:
      pwsh tests/docs/local-pre-commit-syntax-guard-doc-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/docs/local-pre-commit-syntax-guard-doc-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$workflowDir = Join-Path (Join-Path $repoRoot 'docs') 'workflow'
$docPath = Join-Path $workflowDir 'local-pre-commit-syntax-guard.md'
$hygienePath = Join-Path $workflowDir 'git-hygiene.md'
$guardPath = Join-Path (Join-Path $repoRoot 'tools') 'syntax-guard.ps1'

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-FencedBlocks {
    param([string]$Text, [string]$InfoString)
    $blocks = @()
    $pattern = '(?ms)^```' + [regex]::Escape($InfoString) + '\s*\r?\n(.*?)^```\s*$'
    foreach ($m in [regex]::Matches($Text, $pattern)) {
        $blocks += $m.Groups[1].Value.Trim()
    }
    return @($blocks)
}

try {
    Assert 'doc exists' (Test-Path -LiteralPath $docPath) $docPath
    Assert 'git-hygiene doc exists' (Test-Path -LiteralPath $hygienePath) $hygienePath
    Assert 'syntax-guard tool exists' (Test-Path -LiteralPath $guardPath) $guardPath

    $text = ''
    if (Test-Path -LiteralPath $docPath) { $text = Get-Content -LiteralPath $docPath -Raw }
    $hygiene = ''
    if (Test-Path -LiteralPath $hygienePath) { $hygiene = Get-Content -LiteralPath $hygienePath -Raw }
    $guard = ''
    if (Test-Path -LiteralPath $guardPath) { $guard = Get-Content -LiteralPath $guardPath -Raw }

    # Hook is clone-local and extensionless sh, placed in the git hooks dir.
    Assert 'names the local hook path' ($text -match '\.git/hooks/pre-commit')
    Assert 'explains worktree hook location' ($text -match 'git rev-parse --git-common-dir')
    Assert 'offers core.hooksPath alternative' ($text -match 'core\.hooksPath')
    Assert 'hook is opt-in / local-only' (($text -match '(?i)optional, local-only') -and ($text -match '(?i)opt-in'))

    # Hook invocations must call the full-tree guard with PowerShell 7 (and a 5.1 fallback).
    $shBlocks = @(Get-FencedBlocks -Text $text -InfoString 'sh')
    $hookBodies = @($shBlocks | Where-Object { $_ -match '(?m)^\s*exec\s' })
    Assert 'hook sh blocks present' ($hookBodies.Count -ge 2) ("count=" + $hookBodies.Count)
    $pwshHook = @($hookBodies | Where-Object { $_ -match 'exec pwsh -NoProfile -File tools/syntax-guard\.ps1 -Root \. -Recurse' })
    Assert 'pwsh hook runs full-tree guard' ($pwshHook.Count -ge 1)
    $winPsHook = @($hookBodies | Where-Object { $_ -match 'exec powershell\.exe -NoProfile -ExecutionPolicy Bypass -File tools/syntax-guard\.ps1 -Root \. -Recurse' })
    Assert 'windows powershell fallback runs full-tree guard' ($winPsHook.Count -ge 1)
    foreach ($body in $hookBodies) {
        $execLines = @($body -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' -and $_ -match '\S' })
        Assert 'hook body starts with exec' ($body -match '(?m)^\s*exec\s')
        Assert 'hook block is a single exec line' ($execLines.Count -eq 1) ("lines=" + $execLines.Count)
    }

    # Documented full-tree command must stay in sync with the guard CLI contract.
    $psBlocks = @(Get-FencedBlocks -Text $text -InfoString 'powershell')
    $flatPs = ($psBlocks -join "`n")
    Assert 'documents full-tree guard command' ($flatPs -match 'tools/syntax-guard\.ps1 -Root \. -Recurse')
    Assert 'syntax-guard CLI accepts -Root and -Recurse' (($guard -match '\[string\]\$Root') -and ($guard -match '\[switch\]\$Recurse'))
    Assert 'documents syntax-guard test suite' ($flatPs -match 'tools/syntax-guard-tests\.ps1')
    Assert 'syntax-guard test suite exists' (Test-Path -LiteralPath (Join-Path (Join-Path $repoRoot 'tools') 'syntax-guard-tests.ps1'))

    # Exit-code contract and one-off bypass.
    Assert 'documents exit codes header' ($text -match '(?i)exit codes:')
    Assert 'documents exit 0 = clean' ($text -match '`0` = all clean')
    Assert 'documents exit 1 = parse/content errors' ($text -match '`1` = one or more')
    Assert 'documents exit 2 = usage/input error' ($text -match '`2` = usage/input error')
    Assert 'documents --no-verify bypass' ($text -match 'git commit --no-verify')
    Assert 'states bypass does not exempt CI' ($text -match '(?i)does not exempt')

    # Layering against the other gates.
    Assert 'references impl-done layer' ($text -match 'harness\.ps1 impl-done')
    Assert 'references CI preflight layer' ($text -match 'ci\.yml')
    Assert 'references per-write read-back layer' ($text -match 'Assert-PsParseAfterWrite')

    # G7: no hook committed under .github.
    Assert 'doc states nothing is installed or committed under .github' (($text -match '(?i)Nothing\s+in this change installs a hook') -and ($text -match '(?i)adds files under `\.github`'))
    $githubHooks = Join-Path (Join-Path $repoRoot '.github') 'hooks'
    Assert 'no tracked .github/hooks directory' (-not (Test-Path -LiteralPath $githubHooks)) $githubHooks
    Assert 'doc never tells the reader to commit a hook' (($text -notmatch '(?i)git add [^\r\n]*hooks/pre-commit') -and ($text -notmatch '(?i)commit [^\r\n]*\.git/hooks'))

    # Cross-link from git-hygiene.md.
    Assert 'git-hygiene links the doc' ($hygiene -match '\[`docs/workflow/local-pre-commit-syntax-guard\.md`\]\(local-pre-commit-syntax-guard\.md\)')
    Assert 'git-hygiene names the task id' ($hygiene -match 'T372/#459')
    Assert 'git-hygiene states no hook is installed' ($hygiene -match '(?i)No hook is installed')
}
finally {
    Write-Host ''
    Write-Host ("PASS={0} FAIL={1}" -f $script:pass, $script:fail)
}
if ($script:fail -gt 0) { exit 1 }
exit 0
