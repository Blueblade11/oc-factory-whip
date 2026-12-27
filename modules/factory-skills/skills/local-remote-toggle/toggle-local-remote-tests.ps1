<#
.SYNOPSIS
    Offline test suite for toggle-local-remote.ps1.

.DESCRIPTION
    Exercises every mode and every fail-closed rail against HERMETIC fixtures.
    Every invocation passes an explicit -ConfigPath <temp fixture>; the suite
    refuses to run against a path outside its own temp work directory (T13), so
    a live OpenCode config is never read or written. Model identifiers are
    fictional and come from a temp host adapter, never from a real host stack.

    Coverage:
      T01 Remote -> Local      both managed fields flip, one backup, other content identical
      T02 Local -> Remote      both managed fields flip, one backup
      T03 Toggle               Remote -> Local and Local -> Remote
      T04 Status               read-only report, never writes, never backs up,
                               default mode is Status, mixed state reported,
                               without an adapter reports Unmanaged + raw values
      T05 Idempotence          same mode twice = no write, no extra backup
      T06 Malformed config     fails closed (exit 1, no write) for write and status
      T07 Unexpected values    operator pin, mixed managed values, missing field,
                               toggle in an unknown state => exit 1, no write
      T08 Byte preservation    only the two managed lines differ; CRLF and UTF-8
                               BOM preserved; nested "model" keys untouched
      T09 No server control    the implementation contains no server-control code
      T10 Duplicate key        ambiguous managed key => fails closed
      T11 Write error          config locked against replacement => exit 1,
                               config unchanged, no temp file left behind
      T12 Default backup dir   predictable timestamped directory beside the config
      T13 Suite safety         every invocation is confined to the temp work dir
      T14 No adapter           write modes exit 1 with no write; Status reports
                               Unmanaged without writing; an explicit missing
                               adapter path fails even for Status
      T15 Adapter discovery    beside-config default, environment override,
                               explicit -AdapterPath wins over the environment
      T16 Invalid adapter      malformed JSON, missing field, empty model and
                               equal models => exit 1, no write, no backup
      T17 Shipped identity     no real provider/model/user-path strings in any
                               shipped file of this skill

    Run with either host:
      pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'toggle-local-remote.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

# Fictional model IDs: this shipped suite never names a real host stack.
$remoteModel = 'example-remote/model-a'
$localModel = 'example-local/model-b'

$work = Join-Path $env:TEMP ('local-remote-toggle-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# --------------------------------------------------------------- fixtures -----

# Single-quoted here-string: no $ expansion, so it mirrors a real config shape.
$fixtureTemplate = @'
{
  "$schema": "https://opencode.ai/config.json",
  "default_agent": "orchestrator",
  "model": "__TOP__",
  "providers": {
    "example": {
      "name": "Example Local",
      "models": {
        "model-b": { "name": "Example Model B" }
      }
    }
  },
  "agents": {
    "build": {
      "steps": 500,
      "model": "example-managed/build-model"
    },
    "orchestrator": {
      "model": "__ORCH__"
    },
    "plan": {
      "steps": 500,
      "model": "example-managed/plan-model"
    }
  },
  "mcp": {
    "demo": { "type": "local", "command": ["node", "server.js"] }
  }
}
'@

function New-TestConfig {
    param(
        [string]$Name,
        [string]$Top = $remoteModel,
        [string]$Orch = $remoteModel,
        [string]$Raw,
        [switch]$Bom,
        [switch]$Crlf,
        [string]$Dir = $work
    )
    $p = Join-Path $Dir $Name
    # Unbound [string] params are $null on Windows PowerShell 5.1 but '' on
    # recent pwsh 7 - use IsNullOrEmpty so both behave identically.
    if (-not [string]::IsNullOrEmpty($Raw)) { $text = $Raw }
    else { $text = $fixtureTemplate.Replace('__TOP__', $Top).Replace('__ORCH__', $Orch) }
    $text = $text.Replace("`r`n", "`n")
    if ($Crlf) { $text = $text.Replace("`n", "`r`n") }
    $enc = New-Object System.Text.UTF8Encoding([bool]$Bom)
    [System.IO.File]::WriteAllText($p, $text, $enc)
    return $p
}

function New-TestAdapter {
    param(
        [string]$Name,
        [string]$Remote = $remoteModel,
        [string]$Local = $localModel,
        [string]$Raw,
        [string]$Dir = $work
    )
    $p = Join-Path $Dir $Name
    if (-not [string]::IsNullOrEmpty($Raw)) { $text = $Raw }
    else {
        $text = "{`n  `"remoteModel`": `"$Remote`",`n  `"localModel`": `"$Local`"`n}"
    }
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Get-FileHashText { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function Get-BackupFiles {
    param([string]$Dir)
    if ([string]::IsNullOrEmpty($Dir) -or -not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue)
}

function Invoke-Toggle {
    # Runs the tool against a fixture; every config must live under $work.
    # Returns @{ Exit; Output }.
    param([string]$ConfigPath, [string]$BackupDir, [hashtable]$Extra = @{}, [string]$AdapterPath = '')
    $full = [System.IO.Path]::GetFullPath($ConfigPath)
    $workFull = [System.IO.Path]::GetFullPath($work).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($workFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "refusing to run against a config outside the test work dir: $ConfigPath"
    }
    $splat = @{ ConfigPath = $ConfigPath }
    if (-not [string]::IsNullOrEmpty($BackupDir)) { $splat['BackupDir'] = $BackupDir }
    if (-not [string]::IsNullOrEmpty($AdapterPath)) { $splat['AdapterPath'] = $AdapterPath }
    foreach ($k in $Extra.Keys) { $splat[$k] = $Extra[$k] }
    $out = & $scriptPath @splat 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Output = $out }
}

function Get-Values {
    param([string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    return @{ Top = [string]$j.model; Orch = [string]$j.agents.orchestrator.model }
}

function Get-StrippedJson {
    # Parsed config with the two managed fields removed (independent guard check).
    param([string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $j.PSObject.Properties.Remove('model')
    $j.agents.orchestrator.PSObject.Properties.Remove('model')
    return ($j | ConvertTo-Json -Depth 100)
}

try {
    # ---- T01: Remote -> Local ------------------------------------------------
    Write-Host 'T01 Remote -> Local: both fields flip, exactly one backup, other content intact'
    $ad = New-TestAdapter 'adapter-t01.json'
    $cfg = New-TestConfig 't01.json' -Top $remoteModel -Orch $remoteModel
    $beforeText = [System.IO.File]::ReadAllText($cfg)
    $beforeStripped = Get-StrippedJson $cfg
    $bk = Join-Path $work 'bk-t01'
    $r = Invoke-Toggle $cfg $bk @{ Mode = 'Local' } $ad
    $v = Get-Values $cfg
    Assert 'T01 exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Output)"
    Assert 'T01 model = local' ($v.Top -eq $localModel) "got '$($v.Top)'"
    Assert 'T01 agents.orchestrator.model = local' ($v.Orch -eq $localModel) "got '$($v.Orch)'"
    Assert 'T01 output reports before/after values and the backup path' (
        ($r.Output -match [regex]::Escape($remoteModel)) -and
        ($r.Output -match [regex]::Escape($localModel)) -and
        ($r.Output -match 'backup\s*:')) $r.Output
    $backups = Get-BackupFiles $bk
    Assert 'T01 exactly one backup file' (@($backups).Count -eq 1) "count=$(@($backups).Count)"
    Assert 'T01 backup holds the pre-change config byte-for-byte' (
        (@($backups).Count -eq 1) -and ([System.IO.File]::ReadAllText($backups[0].FullName) -ceq $beforeText))
    Assert 'T01 every other JSON field is unchanged' ((Get-StrippedJson $cfg) -ceq $beforeStripped)

    # ---- T02: Local -> Remote ------------------------------------------------
    Write-Host 'T02 Local -> Remote: both fields flip, exactly one backup'
    $ad = New-TestAdapter 'adapter-t02.json'
    $cfg = New-TestConfig 't02.json' -Top $localModel -Orch $localModel
    $beforeStripped = Get-StrippedJson $cfg
    $bk = Join-Path $work 'bk-t02'
    $r = Invoke-Toggle $cfg $bk @{ Mode = 'Remote' } $ad
    $v = Get-Values $cfg
    Assert 'T02 exit 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Output)"
    Assert 'T02 both fields = remote' (($v.Top -eq $remoteModel) -and ($v.Orch -eq $remoteModel)) "top=$($v.Top) orch=$($v.Orch)"
    Assert 'T02 exactly one backup file' ((Get-BackupFiles $bk).Count -eq 1) "count=$((Get-BackupFiles $bk).Count)"
    Assert 'T02 every other JSON field is unchanged' ((Get-StrippedJson $cfg) -ceq $beforeStripped)

    # ---- T03: Toggle both directions ----------------------------------------
    Write-Host 'T03 Toggle: Remote -> Local -> Remote'
    $ad = New-TestAdapter 'adapter-t03.json'
    $cfg = New-TestConfig 't03.json' -Top $remoteModel -Orch $remoteModel
    $bk = Join-Path $work 'bk-t03'
    $r1 = Invoke-Toggle $cfg $bk @{ Mode = 'Toggle' } $ad
    $v1 = Get-Values $cfg
    $r2 = Invoke-Toggle $cfg $bk @{ Mode = 'Toggle' } $ad
    $v2 = Get-Values $cfg
    Assert 'T03 toggle 1 (Remote -> Local)' (($r1.Exit -eq 0) -and ($v1.Top -eq $localModel) -and ($v1.Orch -eq $localModel)) "exit=$($r1.Exit) top=$($v1.Top) orch=$($v1.Orch)"
    Assert 'T03 toggle 2 (Local -> Remote)' (($r2.Exit -eq 0) -and ($v2.Top -eq $remoteModel) -and ($v2.Orch -eq $remoteModel)) "exit=$($r2.Exit) top=$($v2.Top) orch=$($v2.Orch)"
    Assert 'T03 two toggles = two backups' ((Get-BackupFiles $bk).Count -eq 2) "count=$((Get-BackupFiles $bk).Count)"

    # ---- T04: Status is read-only ------------------------------------------
    Write-Host 'T04 Status: reports mode/values, never writes, never backs up'
    $ad = New-TestAdapter 'adapter-t04.json'
    $cfg = New-TestConfig 't04.json' -Top $remoteModel -Orch $remoteModel
    $h0 = Get-FileHashText $cfg
    $bk = Join-Path $work 'bk-t04'
    $r = Invoke-Toggle $cfg $bk @{ Mode = 'Status' } $ad
    Assert 'T04 exit 0' ($r.Exit -eq 0) "exit=$($r.Exit)"
    Assert 'T04 reports Remote and both values' (
        ($r.Output -match 'mode\s*:\s*Remote') -and ($r.Output -match 'agents\.orchestrator\.model\s*:\s*' + [regex]::Escape($remoteModel))) $r.Output
    Assert 'T04 no write (hash unchanged)' ((Get-FileHashText $cfg) -eq $h0)
    Assert 'T04 no backup even though -BackupDir was passed' (-not (Test-Path -LiteralPath $bk))
    $cfg = New-TestConfig 't04-local.json' -Top $localModel -Orch $localModel
    $r = Invoke-Toggle $cfg $null @{} $ad
    Assert 'T04 default mode is Status (read-only) and reports Local' (
        ($r.Exit -eq 0) -and ($r.Output -match 'mode\s*:\s*Local') -and ($r.Output -match [regex]::Escape($localModel))) $r.Output
    $cfg = New-TestConfig 't04-mixed.json' -Top $remoteModel -Orch $localModel
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' } $ad
    Assert 'T04 mixed state is reported as Mixed, still read-only' (
        ($r.Exit -eq 0) -and ($r.Output -match 'mode\s*:\s*Mixed') -and ((Get-FileHashText $cfg) -eq $h0)) $r.Output
    $cfg = New-TestConfig 't04-unmanaged.json' -Top $remoteModel -Orch $remoteModel
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' }
    Assert 'T04 without an adapter Status reports Unmanaged + raw values, read-only' (
        ($r.Exit -eq 0) -and ($r.Output -match 'mode\s*:\s*Unmanaged') -and
        ($r.Output -match [regex]::Escape($remoteModel)) -and
        ($r.Output -match 'host adapter not installed') -and ((Get-FileHashText $cfg) -eq $h0)) $r.Output

    # ---- T05: Idempotence ---------------------------------------------------
    Write-Host 'T05 Idempotence: same mode twice = no-op, no extra backup'
    $ad = New-TestAdapter 'adapter-t05.json'
    $cfg = New-TestConfig 't05.json' -Top $localModel -Orch $localModel
    $bk = Join-Path $work 'bk-t05'
    $r1 = Invoke-Toggle $cfg $bk @{ Mode = 'Local' } $ad
    $h1 = Get-FileHashText $cfg
    $r2 = Invoke-Toggle $cfg $bk @{ Mode = 'Local' } $ad
    Assert 'T05 first run on an already-Local config: exit 0, no backup' (($r1.Exit -eq 0) -and ((Get-BackupFiles $bk).Count -eq 0)) "exit=$($r1.Exit)"
    Assert 'T05 second run: exit 0, hash unchanged, no backup' (
        ($r2.Exit -eq 0) -and ((Get-FileHashText $cfg) -eq $h1) -and ((Get-BackupFiles $bk).Count -eq 0)) "exit=$($r2.Exit)"
    $null = Invoke-Toggle $cfg $bk @{ Mode = 'Remote' } $ad
    $null = Invoke-Toggle $cfg $bk @{ Mode = 'Remote' } $ad
    Assert 'T05 applying Remote twice creates exactly one backup' ((Get-BackupFiles $bk).Count -eq 1) "count=$((Get-BackupFiles $bk).Count)"

    # ---- T06: Malformed config fails closed ---------------------------------
    Write-Host 'T06 Malformed config: fails closed, no write'
    $ad = New-TestAdapter 'adapter-t06.json'
    $cfg = New-TestConfig 't06.json' -Raw '{ this is not json'
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t06') @{ Mode = 'Local' } $ad
    Assert 'T06 write mode: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' } $ad
    Assert 'T06 status: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"

    # ---- T07: Unexpected current values fail closed -------------------------
    Write-Host 'T07 Unexpected current values: fails closed, no write'
    $ad = New-TestAdapter 'adapter-t07.json'
    $cfg = New-TestConfig 't07-pin.json' -Top 'operator/custom' -Orch 'operator/custom'
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t07') @{ Mode = 'Local' } $ad
    Assert 'T07 operator pin: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Toggle' } $ad
    Assert 'T07 operator pin + Toggle: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"
    $cfg = New-TestConfig 't07-mixed.json' -Top $remoteModel -Orch $localModel
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Remote' } $ad
    Assert 'T07 mixed managed values: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"
    $cfg = New-TestConfig 't07-missing.json' -Raw ('{ "model": "' + $remoteModel + '", "agents": { "orchestrator": { } } }')
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Local' } $ad
    Assert 'T07 missing agents.orchestrator.model: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"

    # ---- T08: Byte preservation --------------------------------------------
    Write-Host 'T08 Byte preservation: only the two managed lines differ; CRLF, BOM and nested model keys intact'
    $ad = New-TestAdapter 'adapter-t08.json'
    $cfg = New-TestConfig 't08.json' -Top $remoteModel -Orch $remoteModel -Crlf
    $beforeLines = [System.IO.File]::ReadAllLines($cfg)
    $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t08') @{ Mode = 'Local' } $ad
    $afterLines = [System.IO.File]::ReadAllLines($cfg)
    $diff = @(Compare-Object $beforeLines $afterLines)
    $added = @($diff | Where-Object { $_.SideIndicator -eq '=>' } | ForEach-Object { $_.InputObject })
    $removed = @($diff | Where-Object { $_.SideIndicator -eq '<=' } | ForEach-Object { $_.InputObject })
    Assert 'T08 exit 0' ($r.Exit -eq 0) "exit=$($r.Exit)"
    Assert 'T08 line count unchanged' ($beforeLines.Count -eq $afterLines.Count) "$($beforeLines.Count) vs $($afterLines.Count)"
    Assert 'T08 exactly two lines changed' (($added.Count -eq 2) -and ($removed.Count -eq 2)) "added=$($added.Count) removed=$($removed.Count)"
    Assert 'T08 both changed lines carry the local model' (
        @($added | Where-Object { $_ -match ('"model"\s*:\s*"' + [regex]::Escape($localModel) + '"') }).Count -eq 2) "added=$($added -join ' | ')"
    $raw = [System.IO.File]::ReadAllText($cfg)
    Assert 'T08 CRLF line endings preserved' (-not [regex]::IsMatch($raw, "(?<!`r)`n"))
    $cfg = New-TestConfig 't08-bom.json' -Top $remoteModel -Orch $remoteModel -Bom
    $null = Invoke-Toggle $cfg (Join-Path $work 'bk-t08-bom') @{ Mode = 'Local' } $ad
    $bytes = [System.IO.File]::ReadAllBytes($cfg)
    Assert 'T08 UTF-8 BOM preserved' (
        ($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF))
    $rawNested = @'
{
  "model": "__REMOTE__",
  "providers": { "x": { "model": "nested/provider-do-not-touch" } },
  "agents": {
    "build": { "model": "nested/agent-do-not-touch" },
    "orchestrator": { "model": "__REMOTE__" }
  }
}
'@
    $rawNested = $rawNested.Replace('__REMOTE__', $remoteModel)
    $cfg = New-TestConfig 't08-nested.json' -Raw $rawNested
    $null = Invoke-Toggle $cfg (Join-Path $work 'bk-t08-nested') @{ Mode = 'Local' } $ad
    $j = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json
    Assert 'T08 nested provider/agent model keys untouched' (
        ($j.providers.x.model -eq 'nested/provider-do-not-touch') -and ($j.agents.build.model -eq 'nested/agent-do-not-touch')) "provider=$($j.providers.x.model) build=$($j.agents.build.model)"
    Assert 'T08 managed fields flipped in the nested fixture' (
        ($j.model -eq $localModel) -and ($j.agents.orchestrator.model -eq $localModel))

    # ---- T09: No server-control code ---------------------------------------
    Write-Host 'T09 Static safety: no server-control code path in the implementation'
    $codeLines = @(Get-Content -LiteralPath $scriptPath | Where-Object { $_ -notmatch '^\s*#' })
    $serverControl = '(/v1/(load|unload))|(Stop-Process)|(Start-Process)|(Stop-Service)|(Start-Service)|(Restart-Service)|(taskkill)'
    $hits = @($codeLines | Select-String -Pattern $serverControl)
    Assert 'T09 no server-control code path' ($hits.Count -eq 0) "hits=$($hits.Count)"

    # ---- T10: Duplicate managed key fails closed ----------------------------
    Write-Host 'T10 Duplicate managed key: fails closed, no write'
    $ad = New-TestAdapter 'adapter-t10.json'
    $dupRaw = '{ "model": "__REMOTE__", "model": "__REMOTE__", "agents": { "orchestrator": { "model": "__REMOTE__" } } }'
    $cfg = New-TestConfig 't10.json' -Raw $dupRaw.Replace('__REMOTE__', $remoteModel)
    $h0 = Get-FileHashText $cfg
    $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t10') @{ Mode = 'Local' } $ad
    Assert 'T10 duplicate top-level model: exit 1, no write' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"

    # ---- T11: Write error leaves the config untouched -----------------------
    Write-Host 'T11 Write error (config locked against replacement): exit 1, config unchanged, no temp file'
    $ad = New-TestAdapter 'adapter-t11.json'
    $cfg = New-TestConfig 't11.json' -Top $remoteModel -Orch $remoteModel
    $h0 = Get-FileHashText $cfg
    $tmpFile = "$cfg.local-remote-$PID.tmp"
    $lock = [System.IO.File]::Open($cfg, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try { $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t11') @{ Mode = 'Local' } $ad }
    finally { $lock.Dispose() }
    Assert 'T11 exit 1, config unchanged' (($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0)) "exit=$($r.Exit)"
    Assert 'T11 no temp file left behind' (-not (Test-Path -LiteralPath $tmpFile))

    # ---- T12: Default backup directory --------------------------------------
    Write-Host 'T12 Default backup dir: predictable timestamped directory beside the config'
    $ad = New-TestAdapter 'adapter-t12.json'
    $cfg = New-TestConfig 't12.json' -Top $remoteModel -Orch $remoteModel
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Local' } $ad
    $defaultBk = Join-Path (Split-Path -Parent $cfg) 'backups\local-remote-toggle'
    $bkFiles = @(Get-BackupFiles $defaultBk)
    Assert 'T12 exit 0 and one backup in <config dir>\backups\local-remote-toggle' (
        ($r.Exit -eq 0) -and ($bkFiles.Count -eq 1)) "exit=$($r.Exit) count=$($bkFiles.Count)"
    Assert 'T12 backup directory name is a UTC timestamp' (
        ($bkFiles.Count -eq 1) -and ((Split-Path -Leaf (Split-Path -Parent $bkFiles[0].FullName)) -match '^\d{8}-\d{6}-\d{3}')) "dir=$($bkFiles[0].Directory.Name)"
    Assert 'T12 backup keeps the original file name' (
        ($bkFiles.Count -eq 1) -and ($bkFiles[0].Name -eq 't12.json')) "name=$($bkFiles[0].Name)"

    # ---- T13: Suite safety -------------------------------------------------
    Write-Host 'T13 Suite safety: every invocation is confined to the temp work dir'
    $blocked = $false
    try { $null = Invoke-Toggle (Join-Path $env:TEMP 'outside-work.json') $null @{} }
    catch { $blocked = $true }
    Assert 'T13 suite guard rejects a config outside the work dir' $blocked

    # ---- T14: No adapter installed -----------------------------------------
    Write-Host 'T14 No adapter: write modes refuse, Status stays read-only and reports Unmanaged'
    $cfg = New-TestConfig 't14.json' -Top $remoteModel -Orch $remoteModel
    $h0 = Get-FileHashText $cfg
    $bk = Join-Path $work 'bk-t14'
    $r = Invoke-Toggle $cfg $bk @{ Mode = 'Local' }
    Assert 'T14 write mode without an adapter: exit 1, no write, no backup' (
        ($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0) -and ((Get-BackupFiles $bk).Count -eq 0)) "exit=$($r.Exit)"
    Assert 'T14 error names the adapter mechanism' (
        ($r.Output -match 'host adapter') -and ($r.Output -match 'AdapterPath')) $r.Output
    $r = Invoke-Toggle $cfg $null @{}
    Assert 'T14 Status without an adapter: exit 0, Unmanaged, raw values, no write' (
        ($r.Exit -eq 0) -and ($r.Output -match 'mode\s*:\s*Unmanaged') -and
        ($r.Output -match [regex]::Escape($remoteModel)) -and ((Get-FileHashText $cfg) -eq $h0)) $r.Output
    $missing = Join-Path $work 'missing-adapter.json'
    $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' } $missing
    Assert 'T14 explicit missing adapter path: exit 1 even for Status' ($r.Exit -eq 1) "exit=$($r.Exit)"

    # ---- T15: Adapter discovery -------------------------------------------
    Write-Host 'T15 Adapter discovery: beside-config default, environment override, explicit path wins'
    $t15 = Join-Path $work 't15'
    New-Item -ItemType Directory -Force -Path $t15 | Out-Null
    $cfg = New-TestConfig 't15-default.json' -Top $remoteModel -Orch $remoteModel -Dir $t15
    $adBeside = New-TestAdapter 'local-remote-toggle.json' -Dir $t15
    $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t15a') @{ Mode = 'Local' }
    Assert 'T15 beside-config local-remote-toggle.json is discovered' (
        ($r.Exit -eq 0) -and ((Get-Values $cfg).Top -eq $localModel)) "exit=$($r.Exit) out=$($r.Output)"
    $cfg = New-TestConfig 't15-env.json' -Top $remoteModel -Orch $remoteModel
    $adEnv = New-TestAdapter 'adapter-env.json'
    $oldEnv = $env:OPENCODE_LOCAL_REMOTE_ADAPTER
    try {
        $env:OPENCODE_LOCAL_REMOTE_ADAPTER = $adEnv
        $r = Invoke-Toggle $cfg (Join-Path $work 'bk-t15b') @{ Mode = 'Local' }
    }
    finally {
        if ($null -eq $oldEnv) { Remove-Item Env:OPENCODE_LOCAL_REMOTE_ADAPTER -ErrorAction SilentlyContinue }
        else { $env:OPENCODE_LOCAL_REMOTE_ADAPTER = $oldEnv }
    }
    Assert 'T15 environment adapter is discovered' (
        ($r.Exit -eq 0) -and ((Get-Values $cfg).Top -eq $localModel)) "exit=$($r.Exit) out=$($r.Output)"
    $cfg = New-TestConfig 't15-explicit.json' -Top $remoteModel -Orch $remoteModel
    $adEnv2 = New-TestAdapter 'adapter-env2.json' -Remote 'env-remote/model-x' -Local 'env-local/model-y'
    $adExplicit = New-TestAdapter 'adapter-explicit.json'
    try {
        $env:OPENCODE_LOCAL_REMOTE_ADAPTER = $adEnv2
        $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' } $adExplicit
    }
    finally {
        if ($null -eq $oldEnv) { Remove-Item Env:OPENCODE_LOCAL_REMOTE_ADAPTER -ErrorAction SilentlyContinue }
        else { $env:OPENCODE_LOCAL_REMOTE_ADAPTER = $oldEnv }
    }
    Assert 'T15 explicit -AdapterPath wins over the environment variable' (
        ($r.Exit -eq 0) -and ($r.Output -match [regex]::Escape($adExplicit)) -and
        ($r.Output -notmatch [regex]::Escape($adEnv2))) $r.Output

    # ---- T16: Invalid adapter fails closed ---------------------------------
    Write-Host 'T16 Invalid adapter: malformed, incomplete or ambiguous adapters fail closed'
    $invalidAdapters = @(
        @{ Name = 'malformed'; Raw = '{ not json' },
        @{ Name = 'missing-local'; Raw = '{ "remoteModel": "example-remote/model-a" }' },
        @{ Name = 'empty-model'; Raw = '{ "remoteModel": "example-remote/model-a", "localModel": "" }' },
        @{ Name = 'equal-models'; Raw = '{ "remoteModel": "same/model", "localModel": "same/model" }' }
    )
    foreach ($case in $invalidAdapters) {
        $cfg = New-TestConfig ('t16-' + $case.Name + '.json') -Top $remoteModel -Orch $remoteModel
        $h0 = Get-FileHashText $cfg
        $adBad = New-TestAdapter ('t16-' + $case.Name + '-adapter.json') -Raw $case.Raw
        $bk = Join-Path $work ('bk-t16-' + $case.Name)
        $r = Invoke-Toggle $cfg $bk @{ Mode = 'Local' } $adBad
        Assert ('T16 invalid adapter (' + $case.Name + '): exit 1, no write, no backup') (
            ($r.Exit -eq 1) -and ((Get-FileHashText $cfg) -eq $h0) -and ((Get-BackupFiles $bk).Count -eq 0)) "exit=$($r.Exit) out=$($r.Output)"
        $r = Invoke-Toggle $cfg $null @{ Mode = 'Status' } $adBad
        Assert ('T16 invalid adapter (' + $case.Name + ') fails Status too') ($r.Exit -eq 1) "exit=$($r.Exit)"
    }

    # ---- T17: Shipped files carry no host identity -------------------------
    Write-Host 'T17 Shipped identity: no real provider/model/user-path strings in this skill'
    # Fragments are assembled at runtime so this file never contains the
    # forbidden strings it scans for.
    $fragmentPairs = @(
        @('ba', 'salt'),
        @('q', 'wen'),
        @('open', 'code-go'),
        @('hy4', '-flash'),
        @('C:', '\Users'),
        @('127.0.', '1'),
        @(':', '8080'),
        @('api', '-key'),
        @('deep', 'seek'),
        @('llama', '-local')
    )
    $forbidden = @($fragmentPairs | ForEach-Object { $_ -join '' })
    # T501 / #646: SKILL.md documents this repo's canonical default, an
    # unmanaged-pin example and drift recovery. Assemble the allowed model IDs
    # from the fragments above so this test file stays identity-free too.
    # Code and fixtures remain strictly host-agnostic.
    $canonical = @(
        (('command' + 'code') + '/' + ($fragmentPairs[8] -join '') + '/' + ($fragmentPairs[8] -join '') + '-v4.1-flash'),
        (($fragmentPairs[0] -join '') + '/' + (($fragmentPairs[1] -join '') + '4-local')),
        (($fragmentPairs[9] -join '') + '/' + (($fragmentPairs[1] -join '') + '3.5-9b'))
    )
    $identityHits = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $PSScriptRoot -File)) {
        $text = [System.IO.File]::ReadAllText($file.FullName)
        if ($file.Name -eq 'SKILL.md') {
            foreach ($allowed in $canonical) { $text = $text.Replace($allowed, '') }
        }
        foreach ($needle in $forbidden) {
            if ($text.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $identityHits += ($file.Name + ':' + $needle)
            }
        }
    }
    Assert 'T17 no host identity in shipped skill code (canonical default allowed in SKILL.md only)' ($identityHits.Count -eq 0) ($identityHits -join '; ')
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
}
if ($script:fail -gt 0) { exit 1 }
exit 0
