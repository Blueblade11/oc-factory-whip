#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/rules-token-audit.ps1 (T523 / #682).

.DESCRIPTION
    Builds fixture projects + fixture live AGENTS.md files under TEMP. No repo
    files are written, no live user config is touched, no network/gh/model calls
    are invoked.

    Covers:
    - A. baseline report: dated file, char/token measurements, always-loaded
         totals, event chunk sizes, offload candidates per T522 trigger table
         (long event sections listed, pointers/hard invariants not listed),
         read-only, script has no model/network/automation hooks
    - B. -DryRun writes nothing and creates no output directory
    - C. threshold breaches raise flags + exit 1
    - D. trend vs previous report: >10% growth flag names the growing section,
         new/changed sections flagged, offload candidate marked new/grown,
         unchanged day exits 0 OK; section recovery/trend delta zero
    - E. -Offset date selection (json date) and -Date precedence/validation
    - F. missing live AGENTS.md is skipped (totals exclude it)
    - G. invalid -Project / -Date exit 2 without writes

    Run with either edition:
      pwsh -NoProfile -File tools/rules-token-audit-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/rules-token-audit-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$audit = Join-Path $scriptDir 'rules-token-audit.ps1'
if (-not (Test-Path -LiteralPath $audit -PathType Leaf)) {
    Write-Error "rules-token-audit.ps1 not found: $audit"
    exit 2
}
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('rules-token-audit-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Get-FileText { param([string]$Path) return [System.IO.File]::ReadAllText($Path) }
function Get-FileHashText {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hash = $sha.ComputeHash($bytes)
    return [System.BitConverter]::ToString($hash)
}
function Get-ExpectedTokens {
    param([string]$Text)
    return [int][math]::Round($Text.Length / 4.0)
}

$defaultConfig = @"
# Fixture project AGENTS guide

**Hard invariants (never break):**
1. Fixture invariant stays resident.

**Triggers (when X -> load Y; HR = harness-rules skill):**
- dispatch -> HR model routing
- stop-all -> HR Stop-all
"@

$defaultSkill = @"
# Harness Operating Rules (fixture index)

Event index only; load one chunk on trigger.

| Event | Load chunk |
|---|---|
| Stop-all | events/stop-all.md |
| Deploy | events/deploy-restore.md |
"@

$defaultChunks = @{
    'stop-all.md'     = ("# Stop-all`n`n" + ('Run the full stop-all interrupt loop carefully. ' * 8))
    'deploy-restore.md' = ("# Deploy & restore`n`n" + ('Restore from backup and restart profile with owner coordination. ' * 5))
}

function New-Fixture {
    param(
        [string]$Name,
        [string]$LiveText = '',
        [string]$ConfigText = $defaultConfig,
        [string]$SkillText = $defaultSkill,
        [hashtable]$Chunks = $defaultChunks
    )
    $root = Join-Path $work $Name
    Write-File (Join-Path $root 'config\AGENTS.md') $ConfigText
    Write-File (Join-Path $root 'skills\harness-rules\SKILL.md') $SkillText
    foreach ($k in $Chunks.Keys) {
        Write-File (Join-Path $root ('skills\harness-rules\events\' + $k)) $Chunks[$k]
    }
    $live = Join-Path $work ($Name + '-live-AGENTS.md')
    if (-not [string]::IsNullOrEmpty($LiveText)) { Write-File $live $LiveText }
    return [pscustomobject]@{
        Root   = $root
        Live   = $live
        OutDir = (Join-Path $root '.harness\evidence\token-audit')
    }
}

function Invoke-Audit {
    param([object]$Fixture, [string]$Date = '2026-12-26', [string[]]$ExtraArgs = @())
    $argList = @('-NoProfile', '-File', $audit, '-Project', $Fixture.Root, '-LiveAgents', $Fixture.Live)
    if (-not [string]::IsNullOrEmpty($Date)) { $argList += @('-Date', $Date) }
    $argList += $ExtraArgs
    $out = (& $hostExe @argList 2>&1 | Out-String -Width 4096)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}

function Get-ReportSnapshot {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $txt = Get-FileText $Path
    $startMarker = '<!-- token-audit-data-start -->'
    $endMarker = '<!-- token-audit-data-end -->'
    $s = $txt.IndexOf($startMarker); $e = $txt.IndexOf($endMarker)
    if ($s -lt 0 -or $e -le $s) { return $null }
    $inner = $txt.Substring($s + $startMarker.Length, $e - $s - $startMarker.Length)
    $m = [regex]::Match($inner, '(?s)```json\s*(.*?)\s*```')
    if (-not $m.Success) { return $null }
    return ($m.Groups[1].Value | ConvertFrom-Json)
}

function Get-FlagKinds {
    param($Snapshot)
    if ($null -eq $Snapshot -or $null -eq $Snapshot.flags) { return @() }
    return @($Snapshot.flags | ForEach-Object { [string]$_.kind })
}
function Get-FlagMessages {
    param($Snapshot)
    if ($null -eq $Snapshot -or $null -eq $Snapshot.flags) { return @() }
    return @($Snapshot.flags | ForEach-Object { [string]$_.message })
}
function Get-Artifact {
    param($Snapshot, [string]$Id)
    return @($Snapshot.artifacts | Where-Object { $_.id -eq $Id } | Select-Object -First 1)
}

function Get-NormalizedReportPath {
    # Normalize path spelling/trailing separators/short-path differences before
    # comparing report paths; runner temp paths differ from local paths.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        return $full.TrimEnd('\', '/')
    }
    catch {
        try { return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/') }
        catch { return $Path.TrimEnd('\', '/') }
    }
}

function Test-SameReportPath {
    param([string]$Actual, [string]$Expected)
    $a = Get-NormalizedReportPath -Path $Actual
    $e = Get-NormalizedReportPath -Path $Expected
    if ([string]::IsNullOrWhiteSpace($a) -or [string]::IsNullOrWhiteSpace($e)) { return $false }
    return [string]::Equals($a, $e, [System.StringComparison]::OrdinalIgnoreCase)
}

$longInvariant = ('Never break invariant one; this long resident line mentions dispatch, merge, deploy, credential diagnostics and owner review but must never be listed as an offload candidate because hard invariants stay resident. ' * 2)
$longHumanAuth = ('**Human authorization ledger:** ' + ('Detailed human authorization ledger procedure with owner approval chain and single-use ledger checks. ' * 7))
$longStopAll = ('**Stop-all procedure:** ' + ('Cancel the wave by interrupting every child session id and stopping background loops before reporting. ' * 7))
$baselineLive = "# Live fixture AGENTS`n`nPersona fixture.`n`n**Hard invariants (never break):**`n1. $longInvariant`n`n$longHumanAuth`n`n$longStopAll`n`n**Pointer line:** dispatch -> load chunk (short).`n"

$expectedAlways = 0

try {
    # =====================================================================
    Write-Host 'A. Baseline report, measurements, offload candidates, read-only'
    # =====================================================================
    $fxA = New-Fixture -Name 'baseline' -LiveText $baselineLive
    $liveHashBefore = Get-FileHashText $fxA.Live
    $configPathA = Join-Path $fxA.Root 'config\AGENTS.md'
    $configHashBefore = Get-FileHashText $configPathA

    $rA = Invoke-Audit -Fixture $fxA -Date '2026-12-26'
    $reportA = Join-Path $fxA.OutDir '2026-12-26.md'

    Assert 'A1 baseline run exits 0' ($rA.Code -eq 0) "exit=$($rA.Code) out=$($rA.Output)"
    Assert 'A2 dated report written at default path' (Test-Path -LiteralPath $reportA -PathType Leaf) $reportA
    Assert 'A3 summary line reports BASELINE' ($rA.Output -match '\[BASELINE\]') $rA.Output

    $snapA = Get-ReportSnapshot $reportA
    Assert 'A4 report contains machine-readable snapshot' ($null -ne $snapA)
    Assert 'A5 verdict BASELINE' ($null -ne $snapA -and $snapA.verdict -eq 'BASELINE')
    Assert 'A6 no flags on baseline' (@((Get-FlagKinds $snapA)).Count -eq 0)

    $liveArt = Get-Artifact $snapA 'live-agents'
    $repoArt = Get-Artifact $snapA 'repo-agents'
    $skillArt = Get-Artifact $snapA 'harness-rules-skill'
    $liveChars = (Get-FileText $fxA.Live).Length
    $configChars = (Get-FileText $configPathA).Length
    $skillChars = (Get-FileText (Join-Path $fxA.Root 'skills\harness-rules\SKILL.md')).Length
    Assert 'A7 live-agents chars/tokens measured' ($liveArt.chars -eq $liveChars -and $liveArt.tokens -eq (Get-ExpectedTokens $baselineLive)) "chars=$($liveArt.chars)/$liveChars tokens=$($liveArt.tokens)"
    Assert 'A8 repo-agents chars/tokens measured' ($repoArt.chars -eq $configChars -and $repoArt.tokens -eq (Get-ExpectedTokens (Get-FileText $configPathA)))
    Assert 'A9 harness-rules SKILL index measured' ($skillArt.chars -eq $skillChars -and $skillArt.tokens -eq (Get-ExpectedTokens (Get-FileText (Join-Path $fxA.Root 'skills\harness-rules\SKILL.md'))))
    $expAlwaysT = (Get-ExpectedTokens $baselineLive) + (Get-ExpectedTokens (Get-FileText $configPathA)) + (Get-ExpectedTokens (Get-FileText (Join-Path $fxA.Root 'skills\harness-rules\SKILL.md')))
    Assert 'A10 always-loaded total = live + repo + skill index' ($snapA.totals.always_loaded_tokens -eq $expAlwaysT) "got=$($snapA.totals.always_loaded_tokens) exp=$expAlwaysT"

    $chunkStop = Get-Artifact $snapA 'event-chunk-stop-all'
    $chunkDeploy = Get-Artifact $snapA 'event-chunk-deploy-restore'
    Assert 'A11 event chunks measured with tokens' ($null -ne $chunkStop -and $chunkStop.tokens -eq (Get-ExpectedTokens $defaultChunks['stop-all.md']) -and $null -ne $chunkDeploy)
    Assert 'A12 event chunk total summed' ($snapA.totals.event_chunks_tokens -eq ((Get-ExpectedTokens $defaultChunks['stop-all.md']) + (Get-ExpectedTokens $defaultChunks['deploy-restore.md'])))
    Assert 'A13 method chars/4 documented in report' ((Get-FileText $reportA) -match 'round\(chars / 4\)')

    # Offload candidates
    $cands = @($snapA.offload_candidates)
    $candSections = @($cands | ForEach-Object { [string]$_.section })
    $humanCand = @($cands | Where-Object { $_.section -eq 'Human authorization ledger' })
    $stopCand = @($cands | Where-Object { $_.section -eq 'Stop-all procedure' })
    Assert 'A14 long human-auth section listed as offload candidate' ($humanCand.Count -eq 1 -and $humanCand[0].target -match 'human-auth')
    Assert 'A15 long stop-all section listed as offload candidate' ($stopCand.Count -eq 1 -and $stopCand[0].target -match 'events/stop-all\.md')
    Assert 'A16 hard-invariant section NOT listed' (@($cands | Where-Object { $_.section -match 'Hard invariants' }).Count -eq 0)
    Assert 'A17 short pointer section NOT listed' (@($cands | Where-Object { $_.section -match 'Pointer line' }).Count -eq 0)
    Assert 'A18 trigger-table section NOT listed' (@($cands | Where-Object { $_.section -match 'Triggers' }).Count -eq 0)
    Assert 'A19 offload candidate advisory note present' ((Get-FileText $reportA) -match 'G7 owner review; never edit live config')

    # Read-only: no writes to live/config/skill
    Assert 'A20 live AGENTS byte-for-byte unchanged' ((Get-FileHashText $fxA.Live) -eq $liveHashBefore)
    Assert 'A21 repo config AGENTS byte-for-byte unchanged' ((Get-FileHashText $configPathA) -eq $configHashBefore)
    Assert 'A22 only dated report file created in OutDir' (@(Get-ChildItem -LiteralPath $fxA.OutDir -File | ForEach-Object { $_.Name }) -join ',' -eq '2026-12-26.md')

    # Static safety: no model/network/automation hooks in the audit script
    $scriptText = Get-FileText $audit
    Assert 'A23 script has no network/model/automation invocations' (-not ($scriptText -match 'Invoke-RestMethod|Invoke-WebRequest|Start-Process|tools\.automation|Invoke-Expression|\bcurl\b|\bwget\b|New-Object.*OpenAI'))
    Assert 'A24 script writes only the report (single WriteAllText)' (([regex]::Matches($scriptText, 'WriteAllText')).Count -eq 1)
    Assert 'A25 script documents no live-config writes' ($scriptText -match 'no live-config writes')

    # =====================================================================
    Write-Host 'B. DryRun writes nothing'
    # =====================================================================
    $fxB = New-Fixture -Name 'dryrun' -LiveText $baselineLive
    $liveHashB = Get-FileHashText $fxB.Live
    $rB = Invoke-Audit -Fixture $fxB -Date '2026-12-26' -ExtraArgs @('-DryRun')
    Assert 'B1 DryRun exits 0 on clean baseline' ($rB.Code -eq 0) "exit=$($rB.Code)"
    Assert 'B2 DryRun prints dry-run notice' ($rB.Output -match 'dry-run: no report written') $rB.Output
    Assert 'B3 DryRun creates no output directory/file' (-not (Test-Path -LiteralPath $fxB.OutDir)) $fxB.OutDir
    Assert 'B4 DryRun leaves live AGENTS unchanged' ((Get-FileHashText $fxB.Live) -eq $liveHashB)

    # =====================================================================
    Write-Host 'C. Threshold breaches flag and exit 1'
    # =====================================================================
    $fxC = New-Fixture -Name 'threshold' -LiveText $baselineLive
    $rC = Invoke-Audit -Fixture $fxC -Date '2026-12-27' -ExtraArgs @('-MaxAgentsBytes', '100', '-MaxSkillIndexBytes', '10', '-MaxEventChunkTokens', '20', '-MaxAlwaysLoadedTokens', '50')
    $reportC = Join-Path $fxC.OutDir '2026-12-27.md'
    $snapC = Get-ReportSnapshot $reportC
    $kindsC = Get-FlagKinds $snapC
    $msgsC = Get-FlagMessages $snapC
    $scopeC = @($snapC.flags | ForEach-Object { [string]$_.scope })
    Assert 'C1 threshold run exits 1' ($rC.Code -eq 1) "exit=$($rC.Code)"
    Assert 'C2 verdict FLAGGED' ($snapC.verdict -eq 'FLAGGED')
    Assert 'C3 threshold flag kind present' ($kindsC -contains 'threshold')
    Assert 'C4 live-agents threshold flagged' ($scopeC -contains 'live-agents' -and (@($msgsC | Where-Object { $_ -match 'live-agents.*bytes' }).Count -ge 1))
    Assert 'C5 skill-index threshold flagged' ($scopeC -contains 'harness-rules-skill')
    Assert 'C6 event-chunk threshold flagged' (@($scopeC | Where-Object { $_ -match '^event-chunk-' }).Count -ge 1)
    Assert 'C7 always-loaded total threshold flagged' ($scopeC -contains 'total')
    Assert 'C8 report shows THRESHOLD status' ((Get-FileText $reportC) -match 'THRESHOLD')

    # =====================================================================
    Write-Host 'D. Trend vs previous report: >10% growth names section, candidate marked new/grown'
    # =====================================================================
    $day1Live = "# Live AGENTS`n`n**Hard invariants (never break):**`n1. Fixture invariant.`n`n**Notes:** short note.`n"
    $fxD = New-Fixture -Name 'growth' -LiveText $day1Live
    $rD1 = Invoke-Audit -Fixture $fxD -Date '2026-12-20'
    $reportD1 = Join-Path $fxD.OutDir '2026-12-20.md'
    $snapD1 = Get-ReportSnapshot $reportD1
    Assert 'D1 day1 baseline exits 0' ($rD1.Code -eq 0) "exit=$($rD1.Code) out=$($rD1.Output)"
    Assert 'D2 day1 verdict BASELINE' ($snapD1.verdict -eq 'BASELINE')

    $deploySection = ('**Deploy and restore procedure:** ' + ('Detailed deploy and restore runbook with backup steps, profile restart guidance and owner coordination. ' * 12))
    $notesSection = ('**Notes:** ' + ('Expanded notes paragraph with enough additional characters to count as section growth above the minimum threshold. ' * 2))
    $day2Live = "# Live AGENTS`n`n**Hard invariants (never break):**`n1. Fixture invariant.`n`n$notesSection`n`n$deploySection`n"
    Write-File $fxD.Live $day2Live
    $rD2 = Invoke-Audit -Fixture $fxD -Date '2026-12-21'
    $reportD2 = Join-Path $fxD.OutDir '2026-12-21.md'
    $snapD2 = Get-ReportSnapshot $reportD2
    $kindsD2 = Get-FlagKinds $snapD2
    $msgsD2 = Get-FlagMessages $snapD2
    $allMsgD2 = $msgsD2 -join ' || '
    Assert 'D3 day2 growth exits 1' ($rD2.Code -eq 1) "exit=$($rD2.Code) out=$($rD2.Output)"
    Assert 'D4 day2 verdict FLAGGED' ($snapD2.verdict -eq 'FLAGGED')
    Assert 'D5 total growth flag present' ($kindsD2 -contains 'growth')
    Assert 'D6 growth flag names the growing new section' ($allMsgD2 -match 'Deploy and restore procedure') $allMsgD2
    Assert 'D7 total growth message includes previous token count' ($allMsgD2 -match 'tokens')
    Assert 'D8 new section flagged section-added with its name' ($kindsD2 -contains 'section-added' -and (@($msgsD2 | Where-Object { $_ -match 'section-added|newly added' -and $_ -match 'Deploy and restore procedure' }).Count -ge 1))
    Assert 'D9 grown existing section flagged section-growth with its name' ($kindsD2 -contains 'section-growth' -and (@($msgsD2 | Where-Object { $_ -match 'section "Notes"' -or ($_ -match 'grew' -and $_ -match 'Notes') }).Count -ge 1)) $allMsgD2
    Assert 'D10 trend previous_report points at day1 report' (Test-SameReportPath -Actual $snapD2.previous_report -Expected $reportD1) "prev=$($snapD2.previous_report) exp=$reportD1"
    Assert 'D11 report states trend vs previous date' ((Get-FileText $reportD2) -match 'Trend vs previous report `2026-12-20`')
    $deployCand = @($snapD2.offload_candidates | Where-Object { $_.section -eq 'Deploy and restore procedure' })
    Assert 'D12 new deploy section listed as offload candidate' ($deployCand.Count -eq 1 -and $deployCand[0].target -match 'events/deploy-restore\.md')
    Assert 'D13 new deploy candidate marked new/grown with delta' ($deployCand[0].new_or_grown -eq $true -and $deployCand[0].delta_tokens -eq $deployCand[0].tokens)
    Assert 'D14 artifact-level growth flag present' ($kindsD2 -contains 'artifact-growth')

    # Day 3 unchanged: trend vs day 2, no flags, exit 0
    $rD3 = Invoke-Audit -Fixture $fxD -Date '2026-12-22'
    $reportD3 = Join-Path $fxD.OutDir '2026-12-22.md'
    $snapD3 = Get-ReportSnapshot $reportD3
    Assert 'D15 unchanged day3 exits 0' ($rD3.Code -eq 0) "exit=$($rD3.Code) out=$($rD3.Output)"
    Assert 'D16 unchanged day3 verdict OK' ($snapD3.verdict -eq 'OK')
    Assert 'D17 unchanged day3 no flags' (@((Get-FlagKinds $snapD3)).Count -eq 0)
    Assert 'D18 day3 compares against most recent earlier report (day2)' (Test-SameReportPath -Actual $snapD3.previous_report -Expected $reportD2) "prev=$($snapD3.previous_report) exp=$reportD2"
    $liveArtD3 = Get-Artifact $snapD3 'live-agents'
    $liveArtD2 = Get-Artifact $snapD2 'live-agents'
    Assert 'D19 day3 token total equals day2 (zero delta)' ($liveArtD3.tokens -eq $liveArtD2.tokens)

    # =====================================================================
    Write-Host 'E. Date / Offset parameter behavior'
    # =====================================================================
    $fxE = New-Fixture -Name 'offset' -LiveText $day1Live
    $argOffset = @('-NoProfile', '-File', $audit, '-Project', $fxE.Root, '-LiveAgents', $fxE.Live, '-Offset', '-1', '-DryRun', '-Json')
    $outOffset = (& $hostExe @argOffset 2>&1 | Out-String)
    $snapOffset = $null
    try { $snapOffset = $outOffset | ConvertFrom-Json } catch { }
    $expectedYesterday = (Get-Date).ToUniversalTime().Date.AddDays(-1).ToString('yyyy-MM-dd')
    Assert 'E1 -Offset -1 selects yesterday UTC date' ($null -ne $snapOffset -and $snapOffset.date -eq $expectedYesterday) "got=$($snapOffset.date) exp=$expectedYesterday"
    Assert 'E2 -Offset with -Date precedence: -Date wins' ((Invoke-Audit -Fixture $fxE -Date '2026-01-02').Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $fxE.OutDir '2026-01-02.md')))

    # =====================================================================
    Write-Host 'F. Missing live AGENTS.md skipped gracefully'
    # =====================================================================
    $fxF = New-Fixture -Name 'nolive' -LiveText ''
    $rF = Invoke-Audit -Fixture $fxF -Date '2026-12-26'
    $reportF = Join-Path $fxF.OutDir '2026-12-26.md'
    $snapF = Get-ReportSnapshot $reportF
    Assert 'F1 missing live AGENTS exits 0' ($rF.Code -eq 0) "exit=$($rF.Code) out=$($rF.Output)"
    $liveArtF = Get-Artifact $snapF 'live-agents'
    Assert 'F2 live-agents marked absent with 0 tokens' ($liveArtF.exists -eq $false -and $liveArtF.tokens -eq 0)
    $expNoLive = (Get-ExpectedTokens (Get-FileText (Join-Path $fxF.Root 'config\AGENTS.md'))) + (Get-ExpectedTokens (Get-FileText (Join-Path $fxF.Root 'skills\harness-rules\SKILL.md')))
    Assert 'F3 totals exclude absent live file' ($snapF.totals.always_loaded_tokens -eq $expNoLive) "got=$($snapF.totals.always_loaded_tokens) exp=$expNoLive"

    # =====================================================================
    Write-Host 'G. Invalid inputs exit 2 without writes'
    # =====================================================================
    $badProj = Join-Path $work 'does-not-exist'
    $outG1 = (& $hostExe -NoProfile -File $audit -Project $badProj -Date '2026-12-26' 2>&1 | Out-String)
    Assert 'G1 missing -Project exits 2' ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE out=$outG1"
    $outG2 = (& $hostExe -NoProfile -File $audit -Project $fxA.Root -LiveAgents $fxA.Live -Date 'bogus-date' 2>&1 | Out-String)
    Assert 'G2 invalid -Date exits 2' ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE out=$outG2"
    Assert 'G3 invalid date created no bogus report' (-not (Test-Path -LiteralPath (Join-Path $fxA.OutDir 'bogus-date.md')) -and @(Get-ChildItem -LiteralPath $fxA.OutDir -File).Count -eq 1)

    # =====================================================================
    Write-Host 'H. Advisory -> actionable ledger emission (T1020/#992)'
    # =====================================================================
    $ledgerScript = Join-Path $scriptDir 'advisory-ledger.ps1'
    $guardScript = Join-Path $scriptDir 'advisory-action-guard.ps1'
    $fxH = New-Fixture -Name 'advisory' -LiveText $baselineLive
    $ledgerH = Join-Path $fxH.Root '.harness\state\advisory-ledger.json'
    $flagArgs = @('-MaxAgentsBytes', '100', '-MaxSkillIndexBytes', '10', '-MaxEventChunkTokens', '20', '-MaxAlwaysLoadedTokens', '50')

    # DryRun flagged: exit 1 but no ledger written (side-effect-free).
    $rH0 = Invoke-Audit -Fixture $fxH -Date '2026-12-28' -ExtraArgs ($flagArgs + @('-DryRun'))
    Assert 'H1 flagged DryRun exits 1' ($rH0.Code -eq 1) "exit=$($rH0.Code) out=$($rH0.Output)"
    Assert 'H2 DryRun writes no advisory ledger' (-not (Test-Path -LiteralPath $ledgerH)) $ledgerH

    # Non-dry flagged run: one open advisory per flag, deduped, exit 1 preserved.
    $rH = Invoke-Audit -Fixture $fxH -Date '2026-12-28' -ExtraArgs $flagArgs
    $snapH = Get-ReportSnapshot (Join-Path $fxH.OutDir '2026-12-28.md')
    $flagCountH = @($snapH.flags).Count
    Assert 'H3 flagged run still exits 1' ($rH.Code -eq 1 -and $flagCountH -ge 1) "exit=$($rH.Code) flags=$flagCountH out=$($rH.Output)"
    Assert 'H4 ledger file written under .harness/state' (Test-Path -LiteralPath $ledgerH -PathType Leaf) $ledgerH
    $docH = (Get-FileText $ledgerH) | ConvertFrom-Json
    $entriesH = @($docH.entries)
    Assert 'H5 one open entry per flag' ($entriesH.Count -eq $flagCountH) "entries=$($entriesH.Count) flags=$flagCountH"
    Assert 'H6 entries tool=rules-token-audit status=open' (@($entriesH | Where-Object { [string]$_.tool -eq 'rules-token-audit' -and [string]$_.status -eq 'open' }).Count -eq $flagCountH)
    Assert 'H7 entry payload_hash is 64-hex sha256 and ts set' (@($entriesH | Where-Object { ([string]$_.payload_hash) -match '^[0-9a-f]{64}$' -and -not [string]::IsNullOrWhiteSpace([string]$_.ts) }).Count -eq $flagCountH)
    Assert 'H8 stdout reports recorded advisory ids' ($rH.Output -match 'advisory: rules-token-audit::[0-9a-f]{12} \(recorded\)') $rH.Output

    # Rerun same flags: idempotent dedupe, no duplicate open entries.
    $rH2 = Invoke-Audit -Fixture $fxH -Date '2026-12-28' -ExtraArgs $flagArgs
    $docH2 = (Get-FileText $ledgerH) | ConvertFrom-Json
    Assert 'H9 rerun keeps same entry count (dedupe)' (@($docH2.entries).Count -eq $entriesH.Count) "count=$(@($docH2.entries).Count) exp=$($entriesH.Count)"
    Assert 'H10 rerun reports dedupe verdicts' ($rH2.Code -eq 1 -and $rH2.Output -match 'advisory: rules-token-audit::[0-9a-f]{12} \(dedupe\)') $rH2.Output

    # Emitted records are consumable by the T1140 guard (fresh PASS, overdue FAIL).
    $gFresh = (& $hostExe -NoProfile -File $guardScript -Root $fxH.Root -Json 2>&1 | Out-String)
    $codeFresh = $LASTEXITCODE
    $parsedFresh = $null; try { $parsedFresh = $gFresh | ConvertFrom-Json } catch { $parsedFresh = $null }
    Assert 'H11 guard sees fresh emitted advisories as PASS' ($codeFresh -eq 0 -and $null -ne $parsedFresh -and [string]$parsedFresh.status -eq 'PASS' -and [int]$parsedFresh.open -eq $entriesH.Count) "exit=$codeFresh out=$gFresh"
    $future = (Get-Date).ToUniversalTime().AddHours(48).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $gOverdue = (& $hostExe -NoProfile -File $guardScript -Root $fxH.Root -Now $future -Json 2>&1 | Out-String)
    $codeOverdue = $LASTEXITCODE
    $parsedOverdue = $null; try { $parsedOverdue = $gOverdue | ConvertFrom-Json } catch { $parsedOverdue = $null }
    Assert 'H12 guard flags emitted advisories past TTL' ($codeOverdue -eq 1 -and $null -ne $parsedOverdue -and [int]$parsedOverdue.overdue.Count -eq $entriesH.Count) "exit=$codeOverdue out=$gOverdue"

    # Close path: resolve one with ActionRef, rest with NoActionReason; guard clears.
    $first = $true
    foreach ($e in $entriesH) {
        if ($first) {
            $null = & $ledgerScript -Verb resolve -Root $fxH.Root -Id ([string]$e.id) -ActionRef '#992'
            $first = $false
        }
        else {
            $null = & $ledgerScript -Verb resolve -Root $fxH.Root -Id ([string]$e.id) -NoActionReason 'fixture no-action'
        }
    }
    $gClosed = (& $hostExe -NoProfile -File $guardScript -Root $fxH.Root -Now $future -Json 2>&1 | Out-String)
    $codeClosed = $LASTEXITCODE
    Assert 'H13 resolving emitted advisories clears the overdue guard' ($codeClosed -eq 0) "exit=$codeClosed out=$gClosed"
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "rules-token-audit-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
