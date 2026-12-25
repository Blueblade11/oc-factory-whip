#Requires -Version 5.1
<#
.SYNOPSIS
    Build reproducible starter git repositories for the T571/T572 benchmark.

.DESCRIPTION
    Hermetic: writes only under -OutDir (default: a fresh temp directory).
    Each category gets an identical, deterministic single-commit starter repo
    whose final change set is unambiguous (two tracked files, no new files).
    No network, no live .harness state, no config edits.
#>
[CmdletBinding()]
param(
    [string]$OutDir = '',
    [ValidateSet('all', 'bugfix', 'feature')][string]$Category = 'all'
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $env:TEMP ('instruction-bench-fixtures-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

$utf8 = New-Object System.Text.UTF8Encoding($false)
function Invoke-BenchGit {
    param([string]$Repo, [string[]]$GitArgs)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& git -C $Repo @GitArgs 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed (exit $LASTEXITCODE): $out" }
        return $out
    }
    finally { $ErrorActionPreference = $old }
}
function Write-StarterFile {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, ($Text -replace "`r`n", "`n"), $utf8)
}

$calc = @'
"""Tiny calculator fixture for the diff-inspection benchmark."""

def divide(a, b):
    return a / b


def total(values):
    return sum(values)
'@

$tests = @'
import unittest
from src.calc import divide, total


class CalcTests(unittest.TestCase):
    def test_divide(self):
        self.assertEqual(divide(6, 3), 2)

    def test_total(self):
        self.assertEqual(total([1, 2, 3]), 6)


if __name__ == '__main__':
    unittest.main()
'@

$readme = @'
# Benchmark calculator fixture

Run tests with: python -m unittest discover -s tests
'@

$categories = @()
if ($Category -eq 'all') { $categories = @('bugfix', 'feature') } else { $categories = @($Category) }

$oldEnv = @{}
foreach ($k in @('GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_AUTHOR_DATE', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL', 'GIT_COMMITTER_DATE')) {
    $oldEnv[$k] = [Environment]::GetEnvironmentVariable($k)
}

$results = @()
try {
    $env:GIT_AUTHOR_NAME = 'Bench Fixture'
    $env:GIT_AUTHOR_EMAIL = 'bench@example.invalid'
    $env:GIT_AUTHOR_DATE = '2026-01-01T00:00:00Z'
    $env:GIT_COMMITTER_NAME = 'Bench Fixture'
    $env:GIT_COMMITTER_EMAIL = 'bench@example.invalid'
    $env:GIT_COMMITTER_DATE = '2026-01-01T00:00:00Z'

    foreach ($cat in $categories) {
        $repo = Join-Path $OutDir $cat
        if (Test-Path -LiteralPath $repo) { Remove-Item -LiteralPath $repo -Recurse -Force }
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        Write-StarterFile (Join-Path $repo 'src\calc.py') $calc
        Write-StarterFile (Join-Path $repo 'tests\test_calc.py') $tests
        Write-StarterFile (Join-Path $repo 'README.md') $readme

        [void](Invoke-BenchGit -Repo $repo -GitArgs @('init', '-q', '-b', 'main'))
        [void](Invoke-BenchGit -Repo $repo -GitArgs @('config', 'core.autocrlf', 'false'))
        [void](Invoke-BenchGit -Repo $repo -GitArgs @('add', 'src/calc.py', 'tests/test_calc.py', 'README.md'))
        [void](Invoke-BenchGit -Repo $repo -GitArgs @('commit', '-q', '-m', 'benchmark starter state'))
        $commit = Invoke-BenchGit -Repo $repo -GitArgs @('rev-parse', 'HEAD')
        $tree = Invoke-BenchGit -Repo $repo -GitArgs @('rev-parse', 'HEAD^{tree}')
        $results += [pscustomobject]@{
            category = $cat
            path = $repo
            starter_commit = $commit
            starter_tree = $tree
            expected_changed_files = @('src/calc.py', 'tests/test_calc.py')
        }
    }
}
finally {
    foreach ($k in $oldEnv.Keys) {
        if ($null -eq $oldEnv[$k]) { [Environment]::SetEnvironmentVariable($k, $null) }
        else { [Environment]::SetEnvironmentVariable($k, $oldEnv[$k]) }
    }
}

$results | ConvertTo-Json -Depth 8
