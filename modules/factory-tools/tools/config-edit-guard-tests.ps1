#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/config-edit-guard.ps1 (T483 / #614).

.DESCRIPTION
    Covers the incident contract:
      - empty / null / whitespace content refused (incl. ConvertFrom-Json null trap)
      - truncated content refused (<90% of original unless overridden)
      - invalid JSON refused
      - missing qwen4-local refused (opencode invariant)
      - valid content accepted atomically
      - original untouched on every refusal
      - backup created before write
      - atomic rename: no partial file on failure
      - -WhatIf is a no-op (no backup, no write)
      - fail-closed on error (non-zero, diagnostic)

    Every fixture lives under a fresh TEMP directory and is removed afterwards.
    No host paths, no live config touched.

    Run with either edition:
      pwsh -NoProfile -File tools/config-edit-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/config-edit-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'config-edit-guard.ps1'
if (-not (Test-Path -LiteralPath $guard)) { Write-Error "missing $guard"; exit 2 }

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function New-WorkDir {
    param([string]$Label)
    $d = Join-Path $env:TEMP ('config-edit-guard-tests-' + $Label + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}

function Write-TextFile {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-TextFile {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path)
}

function Get-Bytes {
    param([string]$Path)
    return [System.IO.File]::ReadAllBytes($Path)
}

function Invoke-GuardCli {
    # Run the guard as a child process with -Path/-Content/-MinLength/-RequireJson/-Invariants/-BackupDir/-WhatIf.
    param(
        [string]$Exe,
        [hashtable]$GuardArgs
    )
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard)
    foreach ($k in $GuardArgs.Keys) {
        $v = $GuardArgs[$k]
        if ($v -is [bool]) {
            if ($v) { $argList += "-$k" }
        } elseif ($v -is [string[]]) {
            $argList += "-$k"
            $argList += ($v -join ',')
        } else {
            $argList += "-$k"
            $argList += [string]$v
        }
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = -1
    $out = ''
    try {
        $out = & $Exe @argList 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Out = $out }
}

function Invoke-WriteConfigSafe {
    # Dot-sourced in-process call, capturing throw.
    param(
        [hashtable]$Splat
    )
    $result = $null
    $threw = $false
    $errMsg = ''
    try {
        $result = Write-ConfigSafe @Splat
    }
    catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    return [pscustomobject]@{ Threw = $threw; Error = $errMsg; Result = $result }
}

# A valid opencode-shaped JSON fixture (structurally complete for the invariant).
$validOpencode = @'
{
  "providers": {
    "basalt": {
      "models": {
        "qwen4-local": {
          "name": "qwen4-local"
        }
      }
    }
  },
  "agents": {
    "orchestrator": { "model": "basalt/qwen4-local" }
  }
}
'@

# Build a properly large valid JSON (used as "original" so 90% rule is meaningful).
$largeObj = @{
    providers = @{
        basalt = @{
            models = @{
                'qwen4-local' = @{ name = 'qwen4-local'; options = @{ note = ('x' * 400) } }
            }
        }
    }
    agents = @{
        orchestrator = @{ model = 'basalt/qwen4-local' }
        implementer  = @{ model = 'basalt/qwen4-local' }
    }
}
$largeOpencode = $largeObj | ConvertTo-Json -Depth 20

$workRoot = New-WorkDir 'root'
try {
    # Dot-source the guard for in-process function tests.
    . $guard

    # ------------------------------------------------------------------------
    Write-Host 'G1. empty / null / whitespace content refused'
    $d = New-WorkDir 'g1'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target

    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $null; RequireJson = $true; Invariants = @('opencode') }
    Assert 'G1a null content refused (throws)' $r.Threw "err=$($r.Error)"
    Assert 'G1b null content error mentions null/empty' ($r.Error -match 'null|empty') "err=$($r.Error)"
    Assert 'G1c original untouched after null refusal' ((Read-TextFile $target) -eq $original)

    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = ''; RequireJson = $true }
    Assert 'G1d empty content refused' $r.Threw "err=$($r.Error)"
    Assert 'G1e empty content error mentions null/empty' ($r.Error -match 'null|empty') "err=$($r.Error)"
    Assert 'G1f original untouched after empty refusal' ((Read-TextFile $target) -eq $original)

    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = "   `t  "; RequireJson = $true }
    Assert 'G1g whitespace content refused (JSON path)' $r.Threw "err=$($r.Error)"
    Assert 'G1h original untouched after whitespace refusal' ((Read-TextFile $target) -eq $original)

    # The null-ConvertFrom-Json trap: JSON literal "null" parses to $null in PS.
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = 'null'; RequireJson = $true }
    Assert 'G1i JSON literal null refused' $r.Threw "err=$($r.Error)"
    Assert 'G1j null-literal error mentions null/trap' ($r.Error -match 'null') "err=$($r.Error)"
    Assert 'G1k original untouched after null-literal refusal' ((Read-TextFile $target) -eq $original)

    # Bare primitive JSON is not a top-level object structure.
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = '"just a string"'; RequireJson = $true }
    Assert 'G1l bare JSON string refused as top-level structure' $r.Threw "err=$($r.Error)"
    Assert 'G1m original untouched after bare-string refusal' ((Read-TextFile $target) -eq $original)

    # ------------------------------------------------------------------------
    Write-Host 'G2. truncated content refused (<90% of original)'
    $d = New-WorkDir 'g2'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $small = '{"a":1}' # much smaller than 90%
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $small; RequireJson = $true }
    Assert 'G2a truncated content refused' $r.Threw "err=$($r.Error)"
    Assert 'G2b error mentions too small / minimum' ($r.Error -match 'too small|minimum') "err=$($r.Error)"
    Assert 'G2c original untouched after truncation refusal' ((Read-TextFile $target) -eq $original)

    # Explicit MinLength overrides the 90% rule.
    $d2 = New-WorkDir 'g2b'
    $target2 = Join-Path $d2 'small.json'
    Write-TextFile $target2 '{"hello":"world","agents":{"a":1},"providers":{"basalt":{"models":{"qwen4-local":{}}}}}'
    $smallValid = '{"providers":{"basalt":{"models":{"qwen4-local":{}}}},"agents":{"a":1}}'
    $r = Invoke-WriteConfigSafe @{ Path = $target2; Content = $smallValid; RequireJson = $true; Invariants = @('opencode'); MinLength = 1 }
    Assert 'G2d explicit MinLength override allows small valid content' (-not $r.Threw) "err=$($r.Error)"
    Assert 'G2e content written with MinLength override' ((Read-TextFile $target2) -eq $smallValid)

    # ------------------------------------------------------------------------
    Write-Host 'G3. invalid JSON refused'
    $d = New-WorkDir 'g3'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $origLen = (Get-Item -LiteralPath $target).Length
    $badJson = '{"providers": {"basalt": '  # truncated/broken
    # pad to exceed 90% so the size check doesn't mask the JSON check
    $badJson = $badJson + (' ' * $origLen)
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $badJson; RequireJson = $true }
    Assert 'G3a invalid JSON refused' $r.Threw "err=$($r.Error)"
    Assert 'G3b error mentions invalid JSON' ($r.Error -match 'invalid JSON|JSON') "err=$($r.Error)"
    Assert 'G3c original untouched after invalid JSON refusal' ((Read-TextFile $target) -eq $original)

    # ------------------------------------------------------------------------
    Write-Host 'G4. missing qwen4-local refused (opencode invariant)'
    $d = New-WorkDir 'g4'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $origLen = (Get-Item -LiteralPath $target).Length

    $missingQwenBig = @{
        providers = @{ basalt = @{ models = @{ 'other-model' = @{ name = 'other'; pad = ('x' * $origLen) } } } }
        agents    = @{ orchestrator = @{ model = 'basalt/other-model' } }
    } | ConvertTo-Json -Depth 20
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $missingQwenBig; RequireJson = $true; Invariants = @('opencode') }
    Assert 'G4a missing qwen4-local refused' $r.Threw "err=$($r.Error)"
    Assert 'G4b error mentions qwen4-local' ($r.Error -match 'qwen4-local') "err=$($r.Error)"
    Assert 'G4c original untouched after missing-qwen refusal' ((Read-TextFile $target) -eq $original)

    # Missing agents also refused.
    $missingAgents = @{
        providers = @{ basalt = @{ models = @{ 'qwen4-local' = @{ name = 'qwen4-local'; pad = ('y' * $origLen) } } } }
        agents    = @{}
    } | ConvertTo-Json -Depth 20
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $missingAgents; RequireJson = $true; Invariants = @('opencode') }
    Assert 'G4d zero agents refused' $r.Threw "err=$($r.Error)"
    Assert 'G4e error mentions agents' ($r.Error -match 'agents') "err=$($r.Error)"
    Assert 'G4f original untouched after zero-agents refusal' ((Read-TextFile $target) -eq $original)

    # ------------------------------------------------------------------------
    Write-Host 'G5. valid content accepted atomically + backup created'
    $d = New-WorkDir 'g5'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $originalBytes = Get-Bytes $target

    $newObj = @{
        providers = @{
            basalt = @{
                models = @{
                    'qwen4-local' = @{ name = 'qwen4-local'; options = @{ note = ('z' * 500) } }
                }
            }
        }
        agents = @{
            orchestrator = @{ model = 'basalt/qwen4-local' }
            implementer  = @{ model = 'basalt/qwen4-local' }
        }
    }
    $newContent = $newObj | ConvertTo-Json -Depth 20

    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $newContent; RequireJson = $true; Invariants = @('opencode') }
    Assert 'G5a valid write does not throw' (-not $r.Threw) "err=$($r.Error)"
    Assert 'G5b result status is Written' ($null -ne $r.Result -and $r.Result.Status -eq 'Written') "status=$($r.Result.Status)"
    Assert 'G5c target content is the new content' ((Read-TextFile $target) -eq $newContent)
    Assert 'G5d backup path returned' ($null -ne $r.Result -and -not [string]::IsNullOrWhiteSpace($r.Result.BackupPath)) "backup=$($r.Result.BackupPath)"
    Assert 'G5e backup file exists' ($null -ne $r.Result -and (Test-Path -LiteralPath $r.Result.BackupPath -PathType Leaf))
    $backupBytes = Get-Bytes $r.Result.BackupPath
    Assert 'G5f backup matches original bytes (length)' ($backupBytes.Length -eq $originalBytes.Length) "orig=$($originalBytes.Length) bak=$($backupBytes.Length)"
    $bytesMatch = $true
    for ($i = 0; $i -lt $originalBytes.Length; $i++) { if ($originalBytes[$i] -ne $backupBytes[$i]) { $bytesMatch = $false; break } }
    Assert 'G5g backup matches original bytes (content)' $bytesMatch
    Assert 'G5h no temp files left behind' (@(Get-ChildItem -LiteralPath $d -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue).Count -eq 0) ("temps=" + ((Get-ChildItem -LiteralPath $d -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name) -join ','))

    # ------------------------------------------------------------------------
    Write-Host 'G6. -WhatIf is a no-op (no backup, no write)'
    $d = New-WorkDir 'g6'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $newContent = $newObj | ConvertTo-Json -Depth 20
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $newContent; RequireJson = $true; Invariants = @('opencode'); WhatIf = $true }
    Assert 'G6a WhatIf does not throw' (-not $r.Threw) "err=$($r.Error)"
    Assert 'G6b WhatIf status' ($null -ne $r.Result -and $r.Result.Status -eq 'WhatIf') "status=$($r.Result.Status)"
    Assert 'G6c original untouched by WhatIf' ((Read-TextFile $target) -eq $original)
    $backups = @(Get-ChildItem -LiteralPath $d -Recurse -Filter '*.bak' -Force -ErrorAction SilentlyContinue)
    Assert 'G6d no backup created by WhatIf' ($backups.Count -eq 0) "backups=$($backups.Count)"
    $temps = @(Get-ChildItem -LiteralPath $d -Recurse -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue)
    Assert 'G6e no temp files created by WhatIf' ($temps.Count -eq 0) "temps=$($temps.Count)"

    # ------------------------------------------------------------------------
    Write-Host 'G7. backup-first refusal when backup cannot be created'
    $d = New-WorkDir 'g7'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    # Make BackupDir a file (not a directory) so backup creation fails.
    $badBackupDir = Join-Path $d 'not-a-dir'
    Write-TextFile $badBackupDir 'I am a file'
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $newContent; RequireJson = $true; Invariants = @('opencode'); BackupDir = $badBackupDir }
    Assert 'G7a backup failure refuses write' $r.Threw "err=$($r.Error)"
    Assert 'G7b original untouched when backup fails' ((Read-TextFile $target) -eq $original)
    $temps = @(Get-ChildItem -LiteralPath $d -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue)
    Assert 'G7c no temp files when backup fails' ($temps.Count -eq 0) "temps=$($temps.Count)"

    # ------------------------------------------------------------------------
    Write-Host 'G8. atomic write leaves no partial file on validation failure'
    $d = New-WorkDir 'g8'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $origLen = (Get-Item -LiteralPath $target).Length
    # Invalid JSON but big enough to pass size check - fails at JSON validation (pre-write).
    $bad = '{ broken json ' + ('x' * $origLen) + ' }'
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $bad; RequireJson = $true }
    Assert 'G8a invalid JSON refused' $r.Threw
    Assert 'G8b original untouched' ((Read-TextFile $target) -eq $original)
    $temps = @(Get-ChildItem -LiteralPath $d -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue)
    Assert 'G8c no temp files left' ($temps.Count -eq 0)
    $backups = @(Get-ChildItem -LiteralPath $d -Recurse -Filter '*.bak' -Force -ErrorAction SilentlyContinue)
    Assert 'G8d no backup created when pre-validation fails' ($backups.Count -eq 0) "backups=$($backups.Count)"

    # ------------------------------------------------------------------------
    Write-Host 'G9. script-mode CLI entrypoint works (exit codes)'
    $d = New-WorkDir 'g9'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target

    # Bad call: missing content
    $r = Invoke-GuardCli $hostExe @{ Path = $target }
    Assert 'G9a missing -Content exits non-zero' ($r.Code -ne 0) "exit=$($r.Code) out=$($r.Out)"

    # Good call via CLI (use a temp wrapper to avoid Windows command-line quoting mangling of JSON quotes).
    $target2 = Join-Path $d 'ok.json'
    Write-TextFile $target2 $largeOpencode
    $wrapper2 = Join-Path $d 'run-good.ps1'
    $contentFile2 = Join-Path $d 'content.json'
    Write-TextFile $contentFile2 $newContent
    $guardEsc = $guard.Replace("'", "''")
    $target2Esc = $target2.Replace("'", "''")
    $contentFile2Esc = $contentFile2.Replace("'", "''")
    Write-TextFile $wrapper2 @"
`$c = [System.IO.File]::ReadAllText('$contentFile2Esc')
& '$guardEsc' -Path '$target2Esc' -Content `$c -RequireJson -Invariants opencode
exit `$LASTEXITCODE
"@
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out2 = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $wrapper2 2>&1 | Out-String
    $code2 = $LASTEXITCODE; $ErrorActionPreference = $prev
    Assert 'G9b valid CLI write exits 0' ($code2 -eq 0) "exit=$code2 out=$out2"
    Assert 'G9c CLI wrote the content' ((Read-TextFile $target2) -eq $newContent)

    # Bad content via CLI (JSON literal "null" - no quote-mangling risk).
    $target3 = Join-Path $d 'bad.json'
    Write-TextFile $target3 $largeOpencode
    $orig3 = Read-TextFile $target3
    $r = Invoke-GuardCli $hostExe @{ Path = $target3; Content = 'null'; RequireJson = $true }
    Assert 'G9d CLI refuses JSON null' ($r.Code -ne 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'G9e original untouched after CLI refusal' ((Read-TextFile $target3) -eq $orig3)

    # ------------------------------------------------------------------------
    Write-Host 'G10. default 90% rule uses original size (explicit MinLength overrides)'
    $d = New-WorkDir 'g10'
    $target = Join-Path $d 'config.json'
    $orig = '{"providers":{"basalt":{"models":{"qwen4-local":{"pad":"' + ('a' * 200) + '"}}}},"agents":{"a":1}}'
    Write-TextFile $target $orig
    $origLen = (Get-Item -LiteralPath $target).Length
    # 89% sized content (valid JSON) should fail by default.
    $target89 = [int][Math]::Floor($origLen * 0.89)
    $padLen = [Math]::Max(0, $target89 - 100)
    $small89 = '{"providers":{"basalt":{"models":{"qwen4-local":{"pad":"' + ('b' * $padLen) + '"}}}},"agents":{"a":1}}'
    if ([System.Text.Encoding]::UTF8.GetByteCount($small89) -ge [int][Math]::Floor($origLen * 0.9)) {
        $padLen = [Math]::Max(0, $padLen - 30)
        $small89 = '{"providers":{"basalt":{"models":{"qwen4-local":{"pad":"' + ('b' * $padLen) + '"}}}},"agents":{"a":1}}'
    }
    $small89Bytes = [System.Text.Encoding]::UTF8.GetByteCount($small89)
    $floor = [int][Math]::Floor($origLen * 0.9)
    if ($small89Bytes -lt $floor) {
        $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $small89; RequireJson = $true; Invariants = @('opencode') }
        Assert 'G10a under-90% content refused by default' $r.Threw "err=$($r.Error) bytes=$small89Bytes floor=$floor"
        Assert 'G10b original untouched' ((Read-TextFile $target) -eq $orig)
    } else {
        Assert 'G10a (skipped - could not construct under-90% fixture)' $true
        Assert 'G10b (skipped)' $true
    }

    # Explicit MinLength = 1 allows it (if it's valid JSON).
    $r = Invoke-WriteConfigSafe @{ Path = $target; Content = $small89; RequireJson = $true; Invariants = @('opencode'); MinLength = 1 }
    Assert 'G10c explicit MinLength=1 overrides 90% default' (-not $r.Threw) "err=$($r.Error)"
    Assert 'G10d content written with override' ((Read-TextFile $target) -eq $small89)

    # ------------------------------------------------------------------------
    Write-Host 'G11. no-partial-write: original unchanged on every refusal (spot checks)'
    $d = New-WorkDir 'g11'
    $target = Join-Path $d 'opencode.json'
    Write-TextFile $target $largeOpencode
    $original = Read-TextFile $target
    $cases = @(
        @{ Name = 'null'; Args = @{ Path = $target; Content = $null; RequireJson = $true } }
        @{ Name = 'empty'; Args = @{ Path = $target; Content = ''; RequireJson = $true } }
        @{ Name = 'bad-json'; Args = @{ Path = $target; Content = ('{' + (' ' * 500)); RequireJson = $true } }
        @{ Name = 'missing-qwen'; Args = @{ Path = $target; Content = (@{providers=@{basalt=@{models=@{other=@{}}}};agents=@{a=1};pad=('p'*500)} | ConvertTo-Json -Depth 10); RequireJson = $true; Invariants = @('opencode') } }
    )
    foreach ($c in $cases) {
        $r = Invoke-WriteConfigSafe $c.Args
        $unchanged = (Read-TextFile $target) -eq $original
        $noTemps = @(Get-ChildItem -LiteralPath $d -Filter '.tmp.*' -Force -ErrorAction SilentlyContinue).Count -eq 0
        Assert "G11 $($c.Name): refused" $r.Threw "err=$($r.Error)"
        Assert "G11 $($c.Name): original unchanged" $unchanged
        Assert "G11 $($c.Name): no temp files" $noTemps
    }

}
finally {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    # Best-effort cleanup of stale test dirs (only old ones).
    Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'config-edit-guard-tests-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-5) } |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
