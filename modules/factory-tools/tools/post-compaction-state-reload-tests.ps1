$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'post-compaction-state-reload.ps1'
# OS-agnostic temp sandbox (no hardcoded drive letters: CI runners only have C:/D:).
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("pcsr-fixture-" + [guid]::NewGuid().ToString('N'))
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $tmp '.harness') -Force | Out-Null
$agentsContent = "stop-all G7 human-auth publish gate publish fail closed"
$agentsContent | Set-Content -Path (Join-Path $tmp 'AGENTS.md')
'{"tasks":[]}' | Set-Content -Path (Join-Path $tmp '.harness/tasks.json')

# project-root path
& pwsh -File $script -ProjectRoot $tmp -Silent; if ($LASTEXITCODE -ne 0) { throw "expected pass (project root)" }

# fallback path: no project AGENTS.md, use USERPROFILE (sandboxed temp home;
# BOTH USERPROFILE and HOME are redirected so no host profile is consulted)
Remove-Item (Join-Path $tmp 'AGENTS.md') -ErrorAction SilentlyContinue
$realUserProfile = $env:USERPROFILE
$realHome = $env:HOME
$sandboxHome = Join-Path ([System.IO.Path]::GetTempPath()) ("pcsr-home-" + [guid]::NewGuid().ToString('N'))
$env:USERPROFILE = $sandboxHome
$env:HOME = $sandboxHome
try {
  $fallbackDir = Join-Path $sandboxHome '.config\opencode'
  # FAIL-CLOSED guard: the sandbox must never resolve to a real host config
  # directory. On Windows the system temp dir lives under the user profile
  # (C:\Users\<user>\AppData\Local\Temp), so compare against the real
  # .config / .config\opencode roots rather than the whole profile prefix.
  $realConfigRoots = @()
  if (-not [string]::IsNullOrWhiteSpace($realUserProfile)) { $realConfigRoots += (Join-Path $realUserProfile '.config') }
  if (-not [string]::IsNullOrWhiteSpace($realHome)) { $realConfigRoots += (Join-Path $realHome '.config') }
  $tempRoot = [System.IO.Path]::GetTempPath()
  if (-not $sandboxHome.StartsWith($tempRoot, [System.StringComparison]::OrdinalIgnoreCase)) { throw "FAIL-CLOSED: sandbox not under system temp" }
  foreach ($root in $realConfigRoots) {
    if ($fallbackDir.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or $fallbackDir.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) { throw "FAIL-CLOSED: target under real user config" }
  }
  New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null
  $agentsContent | Set-Content -Path (Join-Path $fallbackDir 'AGENTS.md')
  $target = Join-Path $fallbackDir 'AGENTS.md'
  foreach ($root in $realConfigRoots) {
    if ($target.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or $target.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) { throw "FAIL-CLOSED: target under real user config" }
  }
  & pwsh -File $script -ProjectRoot $tmp -Silent; if ($LASTEXITCODE -ne 0) { throw "expected pass (fallback)" }
} finally {
  $env:USERPROFILE = $realUserProfile
  if ($null -eq $realHome) { Remove-Item Env:\HOME -ErrorAction SilentlyContinue } else { $env:HOME = $realHome }
  if (Test-Path $sandboxHome) { Remove-Item $sandboxHome -Recurse -Force }
}

# explicit -AgentsPath
$customAgents = Join-Path $tmp 'custom-agents.md'
$agentsContent | Set-Content -Path $customAgents
& pwsh -File $script -ProjectRoot $tmp -AgentsPath $customAgents -Silent; if ($LASTEXITCODE -ne 0) { throw "expected pass (explicit)" }

# missing rule -> exit 1
$agentsContent | Set-Content -Path (Join-Path $tmp 'AGENTS.md')
"no rules here" | Set-Content -Path (Join-Path $tmp 'AGENTS.md')
& pwsh -File $script -ProjectRoot $tmp -Silent; if ($LASTEXITCODE -eq 0) { throw "expected fail on missing rule" }

# missing tasks -> exit 1
$agentsContent | Set-Content -Path (Join-Path $tmp 'AGENTS.md')
Remove-Item (Join-Path $tmp '.harness/tasks.json')
& pwsh -File $script -ProjectRoot $tmp -Silent; if ($LASTEXITCODE -eq 0) { throw "expected fail on missing tasks" }

Write-Host "ALL TESTS PASSED"
Remove-Item $tmp -Recurse -Force
exit 0
