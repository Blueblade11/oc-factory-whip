# Hermetic self-tests for the comparison-dashboard-offer skill (T498 / #629).
# PS5.1 + PS7 compatible. No network, no filesystem writes outside temp, no live config edits.
$ErrorActionPreference = 'Stop'

$skillPath = Join-Path $PSScriptRoot 'SKILL.md'
$passed = 0
$failed = 0

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { $script:passed++; Write-Output "  PASS  $Name" }
    else { $script:failed++; Write-Output "  FAIL  $Name" }
}

if (-not (Test-Path -LiteralPath $skillPath)) {
    Write-Output '  FAIL  SKILL.md exists'
    Write-Output 'Results: 0 passed, 1 failed'
    exit 1
}

$text = [System.IO.File]::ReadAllText($skillPath)
$lines = $text -split "`r?`n"
$frontStart = -1
$frontEnd = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Trim() -eq '---') {
        if ($frontStart -lt 0) { $frontStart = $i } else { $frontEnd = $i; break }
    }
}
$front = if ($frontStart -ge 0 -and $frontEnd -gt $frontStart) { ($lines[($frontStart + 1)..($frontEnd - 1)] -join "`n") } else { '' }
$body = if ($frontEnd -ge 0) { ($lines[($frontEnd + 1)..($lines.Count - 1)] -join "`n") } else { '' }

Assert-True 'YAML frontmatter delimited' ($frontStart -eq 0 -and $frontEnd -gt 0)
Assert-True 'frontmatter declares name' ($front -match '(?m)^name:\s*comparison-dashboard-offer\s*$')
Assert-True 'frontmatter declares non-empty description' ($front -match '(?m)^description:\s*\S+')
Assert-True 'description triggers on comparisons' ($front -match '(?i)compar')
Assert-True 'description mentions assets' ($front -match '(?i)assets')
Assert-True 'body defines skip guard for specified deliverable' ($body -match '(?i)already-specified deliverable|already specified')
Assert-True 'body offers HTML dashboard with Python/JS backend' ($body -match '(?i)HTML dashboard with a Python/JS backend')
Assert-True 'body includes no-dashboard option' ($body -match '(?i)No - plain comparison')
Assert-True 'body forbids side effects before answer' ($body -match '(?i)No filesystem or network side effects')
Assert-True 'body never assumes yes' ($body -match '(?i)Never assume')
Assert-True 'body requires light mode' ($body -match '(?i)Light mode')
Assert-True 'body requires aggressive zoom' ($body -match '(?i)Aggressive zoom')
Assert-True 'body covers When NOT to trigger' ($body -match '(?i)When NOT to trigger')

if ($failed -eq 0) { Write-Output "Results: $passed passed, 0 failed"; exit 0 }
Write-Output "Results: $passed passed, $failed failed"
exit 1
