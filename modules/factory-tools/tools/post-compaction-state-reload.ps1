param(
    [string]$ProjectRoot = (Get-Location).Path,
    [string]$AgentsPath = '',
    [switch]$Silent
)
# READ-ONLY gate: this script performs NO file writes; it only reads AGENTS.md/tasks.json and validates.
$ErrorActionPreference = 'Stop'
if ($AgentsPath -ne '') {
    $agents = $AgentsPath
} else {
    $projectAgents = Join-Path $ProjectRoot 'AGENTS.md'
    if (Test-Path $projectAgents) {
        $agents = $projectAgents
    } else {
        $agents = Join-Path (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode') 'AGENTS.md'
    }
}
$usedFallback = ($agents -ne (Join-Path $ProjectRoot 'AGENTS.md'))
$tasks  = Join-Path (Join-Path $ProjectRoot '.harness') 'tasks.json'
$required = @('stop-all','G7','human-auth','publish gate','publish','fail closed')
$fail = @()
if (-not (Test-Path $agents)) { $fail += "AGENTS.md missing: $agents" }
else {
    $content = Get-Content -Raw -Path $agents
    foreach ($r in $required) {
        if ($content -notmatch [regex]::Escape($r)) { $fail += "AGENTS.md missing hard rule: $r" }
    }
}
if (-not (Test-Path $tasks)) { $fail += "tasks.json missing: $tasks" }
else {
    try {
        $j = Get-Content -Raw -Path $tasks | ConvertFrom-Json
        if (-not ($j.PSObject.Properties.Name -contains 'tasks')) { $fail += "tasks.json has no tasks property" }
    } catch { $fail += "tasks.json parse error: $($_.Exception.Message)" }
}
if ($fail.Count -gt 0) {
    foreach ($f in $fail) { Write-Host "FAIL: $f" }
    exit 1
}
if (-not $Silent) {
    Write-Host "AGENTS.md used: $agents"
    Write-Host "post-compaction-state-reload: PASS"
}
exit 0