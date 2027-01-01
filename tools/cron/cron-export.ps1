#Requires -Version 5.1
<#
.SYNOPSIS
    Export Linux cron definitions (systemd units or a crontab managed block) from
    config/cron-registry.json (T1175).

.DESCRIPTION
    Deterministic, 0-model-token exporter. Reads the registry and emits, per
    eligible entry, either systemd oneshot service+timer units or crontab lines.
    Writes a manifest.json (emitted[], skipped[{name,reason}]) into -OutDir.

    Eligibility:
      - status absent or "active" -> emit; else skip (paused: <reason> / status=<v>)
      - command containing a Windows path fragment ([A-Za-z]:\, pythonw.exe,
        AppData) -> skip non-portable
      - referenced script missing under RepoRoot -> skip missing-script
      - non-convertible cron -> skip calendar-unsupported / tz-conversion-ambiguous

    -Install opts into the host (systemd default; crontab is the alternative).
    Installing both formats is refused.
#>
[CmdletBinding()]
param(
    [ValidateSet('systemd', 'cron', 'all')]
    [string]$Format = 'systemd',
    [string]$RepoRoot = '',
    [string]$Registry = '',
    [string]$OutDir = '',
    [int]$TzOffsetMinutes = 0,
    [switch]$Install,
    [switch]$TzOffsetProvided
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) ''))
}
if ([string]::IsNullOrWhiteSpace($Registry)) {
    $Registry = Join-Path $RepoRoot 'config\cron-registry.json'
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $RepoRoot '.harness\cron-export'
}
# Default TzOffsetMinutes = host UTC offset (only meaningful for cron/all).
$hostOffsetDefaulted = $false
if (-not $PSBoundParameters.ContainsKey('TzOffsetMinutes')) {
    try {
        $hostOffsetDefaulted = $true
        $TzOffsetMinutes = [int][System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes
    }
    catch { $TzOffsetMinutes = 0 }
}

if (-not (Test-Path -LiteralPath $Registry -PathType Leaf)) {
    Write-Host "cron-export: ERROR - registry not found: $Registry"
    exit 2
}
$reg = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json
if (-not $reg.crons) { Write-Host 'cron-export: ERROR - registry has no crons'; exit 2 }

if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}

# ---------- helpers ----------

function ConvertTo-SystemdDow {
    param([string]$Token)
    # Token may be *, range, list, step. Convert numeric dow to names.
    $map = @{ '0'='Sun'; '7'='Sun'; '1'='Mon'; '2'='Tue'; '3'='Wed'; '4'='Thu'; '5'='Fri'; '6'='Sat' }
    if ($Token -eq '*') { return '*' }
    # split by comma
    $parts = $Token -split ','
    $out = @()
    foreach ($p in $parts) {
        $p = $p.Trim()
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        # step
        $step = ''
        if ($p -match '/(\d+)$') { $step = '/' + $Matches[1]; $p = $p -replace '/\d+$', '' }
        if ($p -eq '*') { $out += ('*' + $step); continue }
        if ($p -match '^(\d+)-(\d+)$') {
            $a = $Matches[1]; $b = $Matches[2]
            $na = if ($map.ContainsKey($a)) { $map[$a] } else { $a }
            $nb = if ($map.ContainsKey($b)) { $map[$b] } else { $b }
            $out += ($na + '..' + $nb + $step)
        }
        elseif ($p -match '^(\d+)$') {
            $n = $Matches[1]
            $nn = if ($map.ContainsKey($n)) { $map[$n] } else { $n }
            $out += ($nn + $step)
        }
        else {
            # already names or unknown; replace - with ..
            $out += ($p -replace '-', '..') + $step
        }
    }
    return ($out -join ',')
}

function Convert-CronFieldRange {
    param([string]$Token, [int]$Pad = 0)
    # minute/hour/dom/month: replace '-' range with '..'
    if ($Token -eq '*') { return '*' }
    $parts = $Token -split ','
    $out = @()
    foreach ($p in $parts) {
        $p = $p.Trim()
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $step = ''
        if ($p -match '/(\d+)$') { $step = '/' + $Matches[1]; $p = $p -replace '/\d+$', '' }
        if ($p -eq '*') { $out += ('*' + $step); continue }
        if ($p -match '^(\d+)-(\d+)$') {
            $a = $Matches[1]; $b = $Matches[2]
            if ($Pad -gt 0) { $a = $a.PadLeft($Pad, '0'); $b = $b.PadLeft($Pad, '0') }
            $out += ($a + '..' + $b + $step)
        }
        elseif ($p -match '^(\d+)$') {
            $v = $Matches[1]
            if ($Pad -gt 0) { $v = $v.PadLeft($Pad, '0') }
            $out += ($v + $step)
        }
        else {
            $out += ($p + $step)
        }
    }
    return ($out -join ',')
}

function Convert-CronToSystemd {
    param([string]$CronExpr)
    $fields = @($CronExpr -split '\s+')
    if ($fields.Count -ne 5) { return $null }
    $minF = $fields[0]; $hourF = $fields[1]; $domF = $fields[2]; $monF = $fields[3]; $dowF = $fields[4]
    $domRestricted = ($domF -ne '*')
    $dowRestricted = ($dowF -ne '*')
    if ($domRestricted -and $dowRestricted) { return $null }
    $minT = Convert-CronFieldRange -Token $minF -Pad 2
    $hourT = Convert-CronFieldRange -Token $hourF -Pad 2
    $monT = Convert-CronFieldRange -Token $monF
    $domT = Convert-CronFieldRange -Token $domF
    $dowT = ConvertTo-SystemdDow -Token $dowF
    $datePart = '*' + '-' + $monT + '-' + $domT
    $timePart = $hourT + ':' + $minT + ':00'
    if ($dowRestricted) {
        return ($dowT + ' ' + $datePart + ' ' + $timePart)
    }
    return ($datePart + ' ' + $timePart)
}

function Parse-CronFieldSet {
    param([string]$Field, [int]$Min, [int]$Max)
    # returns sorted int[] or $null on failure
    $set = New-Object 'System.Collections.Generic.SortedSet[int]'
    $parts = $Field -split ','
    foreach ($part in $parts) {
        $part = $part.Trim()
        if ([string]::IsNullOrWhiteSpace($part)) { return $null }
        $step = 1
        if ($part -match '/(\d+)$') { $step = [int]$Matches[1]; $part = $part -replace '/\d+$', '' }
        if ($step -lt 1) { return $null }
        if ($part -eq '*') {
            $start = $Min; $end = $Max
        }
        elseif ($part -match '^(\d+)-(\d+)$') {
            $start = [int]$Matches[1]; $end = [int]$Matches[2]
        }
        elseif ($part -match '^(\d+)$') {
            $start = [int]$Matches[1]; $end = [int]$Matches[1]
        }
        else { return $null }
        if ($start -lt $Min -or $end -gt $Max -or $start -gt $end) { return $null }
        $v = $start
        while ($v -le $end) {
            [void]$set.Add($v)
            $v += $step
        }
    }
    if ($set.Count -eq 0) { return $null }
    return @($set)
}

function Format-IntSet {
    param([int[]]$Set, [int]$Max)
    if ($null -eq $Set -or $Set.Count -eq 0) { return '*' }
    $sorted = @($Set | Sort-Object -Unique)
    if ($sorted.Count -eq ($Max + 1)) {
        # full range
        $full = $true
        for ($i = 0; $i -le $Max; $i++) { if ($sorted -notcontains $i) { $full = $false; break } }
        if ($full) { return '*' }
    }
    # collapse contiguous runs
    $runs = @()
    $cur = @($sorted[0])
    for ($i = 1; $i -lt $sorted.Count; $i++) {
        if ($sorted[$i] -eq $sorted[$i-1] + 1) {
            $cur += $sorted[$i]
        }
        else {
            $runs += ,@($cur)
            $cur = @($sorted[$i])
        }
    }
    $runs += ,@($cur)
    $tokens = @()
    foreach ($run in $runs) {
        if ($run.Count -eq 1) { $tokens += [string]$run[0] }
        elseif ($run.Count -eq 2) { $tokens += ($run[0].ToString() + ',' + $run[1].ToString()) }
        else { $tokens += ($run[0].ToString() + '-' + $run[$run.Count-1].ToString()) }
    }
    return ($tokens -join ',')
}

function Shift-DowSet {
    param([int[]]$Set, [int]$Delta)
    $out = @()
    foreach ($d in $Set) {
        $dd = (($d % 7) + $Delta) % 7
        if ($dd -lt 0) { $dd += 7 }
        $out += $dd
    }
    return @($out | Sort-Object -Unique)
}

function Format-DowSet {
    param([int[]]$Set)
    if ($null -eq $Set -or $Set.Count -eq 0) { return '*' }
    $sorted = @($Set | Sort-Object -Unique)
    if ($sorted.Count -eq 7) { return '*' }
    $runs = @()
    $cur = @($sorted[0])
    for ($i = 1; $i -lt $sorted.Count; $i++) {
        if ($sorted[$i] -eq $sorted[$i-1] + 1) { $cur += $sorted[$i] }
        else { $runs += ,@($cur); $cur = @($sorted[$i]) }
    }
    $runs += ,@($cur)
    $tokens = @()
    foreach ($run in $runs) {
        if ($run.Count -eq 1) { $tokens += [string]$run[0] }
        elseif ($run.Count -eq 2) { $tokens += ($run[0].ToString() + ',' + $run[1].ToString()) }
        else { $tokens += ($run[0].ToString() + '-' + $run[$run.Count-1].ToString()) }
    }
    return ($tokens -join ',')
}

function Convert-CronToCrontabLines {
    # returns array of crontab schedule strings (without command) or $null if ambiguous/invalid
    param([string]$CronExpr, [int]$OffsetMinutes)
    $fields = @($CronExpr -split '\s+')
    if ($fields.Count -ne 5) { return $null }
    $minF = $fields[0]; $hourF = $fields[1]; $domF = $fields[2]; $monF = $fields[3]; $dowF = $fields[4]

    $minSet = Parse-CronFieldSet -Field $minF -Min 0 -Max 59
    $hourSet = Parse-CronFieldSet -Field $hourF -Min 0 -Max 23
    if ($null -eq $minSet -or $null -eq $hourSet) { return $null }

    $domRestricted = ($domF -ne '*')
    $dowRestricted = ($dowF -ne '*')
    $monRestricted = ($monF -ne '*')

    # parse dow set
    $dowSet = $null
    if ($dowF -ne '*') {
        $dowSet = Parse-CronFieldSet -Field $dowF -Min 0 -Max 7
        if ($null -eq $dowSet) { return $null }
        # normalize 7 -> 0
        $norm = @()
        foreach ($d in $dowSet) { if ($d -eq 7) { $norm += 0 } else { $norm += $d } }
        $dowSet = @($norm | Sort-Object -Unique)
    }

    # enumerate (m,h) and shift
    $groups = @{}  # dayDelta -> @{ mins=@(); hours=@() }
    foreach ($m in $minSet) {
        foreach ($h in $hourSet) {
            $total = $h * 60 + $m + $OffsetMinutes
            $dayDelta = [Math]::Floor($total / 1440.0)
            if ($total -lt 0) { $dayDelta = -1 }  # floor for negatives
            # proper floor
            $dayDelta = [int][Math]::Floor($total / 1440.0)
            $local = $total - ($dayDelta * 1440)
            if ($local -lt 0) { $local += 1440; $dayDelta -= 1 }
            $lm = $local % 60
            $lh = [int][Math]::Floor($local / 60)
            $key = [string]$dayDelta
            if (-not $groups.ContainsKey($key)) { $groups[$key] = @{ mins = @(); hours = @() } }
            $groups[$key].mins += $lm
            $groups[$key].hours += $lh
        }
    }

    # If dow unrestricted, collapse all groups into one (dayDelta doesn't matter for matching)
    $lines = @()
    if (-not $dowRestricted) {
        $allMins = @(); $allHours = @()
        foreach ($g in $groups.Values) { $allMins += $g.mins; $allHours += $g.hours }
        $allMins = @($allMins | Sort-Object -Unique)
        $allHours = @($allHours | Sort-Object -Unique)
        $mOut = Format-IntSet -Set $allMins -Max 59
        $hOut = Format-IntSet -Set $allHours -Max 23
        # preserve original minute/hour if no shift? Already formatted; if full range -> *
        $lines += ($mOut + ' ' + $hOut + ' ' + $domF + ' ' + $monF + ' ' + $dowF)
        return $lines
    }

    # dow restricted
    # ambiguous check: if dom or month restricted and any dayDelta != 0 -> skip
    $hasShift = $false
    foreach ($key in $groups.Keys) { if ([int]$key -ne 0) { $hasShift = $true } }
    if ($hasShift -and ($domRestricted -or $monRestricted)) {
        return $null  # tz-conversion-ambiguous
    }

    foreach ($key in ($groups.Keys | Sort-Object)) {
        $dayDelta = [int]$key
        $g = $groups[$key]
        $mins = @($g.mins | Sort-Object -Unique)
        $hours = @($g.hours | Sort-Object -Unique)
        $mOut = Format-IntSet -Set $mins -Max 59
        $hOut = Format-IntSet -Set $hours -Max 23
        # shift dow
        $shiftedDow = Shift-DowSet -Set $dowSet -Delta $dayDelta
        # if dayDelta 0, keep original formatting? Format set.
        $dowOut = Format-DowSet -Set $shiftedDow
        # if no shift, maybe preserve original dow field string? Use formatted; for 1-5 -> 1-5? Format-DowSet on {1,2,3,4,5} -> "1-5". Good.
        $lines += ($mOut + ' ' + $hOut + ' ' + $domF + ' ' + $monF + ' ' + $dowOut)
    }
    return $lines
}

function Get-ReferencedScript {
    param([string]$Shell)
    $tokens = @($Shell -split '\s+')
    if ($tokens.Count -eq 0) { return '' }
    $first = $tokens[0].Trim('"', "'")
    $execs = @('python', 'python3', 'pythonw', 'pwsh', 'powershell', 'node', 'bash', 'sh')
    if ($execs -contains $first.ToLowerInvariant()) {
        if ($tokens.Count -ge 2) { return $tokens[1].Trim('"', "'") }
        return ''
    }
    return $first
}

function Get-NonPortableFragment {
    param([string]$Shell)
    if ($Shell -match '[A-Za-z]:\\') { return $Matches[0] }
    if ($Shell -match 'pythonw\.exe') { return 'pythonw.exe' }
    if ($Shell -match 'AppData') { return 'AppData' }
    return ''
}

# ---------- main ----------

$doSystemd = ($Format -eq 'systemd' -or $Format -eq 'all')
$doCron = ($Format -eq 'cron' -or $Format -eq 'all')

$emitted = @()
$skipped = @()
$systemdEntries = @()   # names emitted for systemd
$cronLinesAll = @()     # accumulated crontab lines (with command)

foreach ($entry in $reg.crons) {
    $name = [string]$entry.name
    $status = ''
    if ($entry.PSObject.Properties.Name -contains 'status') { $status = [string]$entry.status }
    $pausedReason = ''
    if ($entry.PSObject.Properties.Name -contains 'pausedReason') { $pausedReason = [string]$entry.pausedReason }
    $shell = [string]$entry.shell
    $cronExpr = [string]$entry.cron
    $timeoutSec = 300
    if ($entry.PSObject.Properties.Name -contains 'timeoutSec') { $timeoutSec = [int]$entry.timeoutSec }

    # status eligibility
    $skipReason = ''
    if (-not [string]::IsNullOrWhiteSpace($status) -and $status -ne 'active') {
        if ($status -eq 'paused' -and -not [string]::IsNullOrWhiteSpace($pausedReason)) {
            $skipReason = "paused: $pausedReason"
        }
        else {
            $skipReason = "status=$status"
        }
    }
    if ($skipReason) {
        $skipped += [ordered]@{ name = $name; reason = $skipReason }
        continue
    }

    # non-portable
    $frag = Get-NonPortableFragment -Shell $shell
    if ($frag) {
        $skipped += [ordered]@{ name = $name; reason = "non-portable: $frag" }
        continue
    }

    # missing script
    $scriptPath = Get-ReferencedScript -Shell $shell
    if ($scriptPath) {
        $full = Join-Path $RepoRoot $scriptPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            $skipped += [ordered]@{ name = $name; reason = "missing-script: $scriptPath" }
            continue
        }
    }

    # Now format-specific conversion
    $sysOk = $false
    $cronOk = $false
    $sysSkip = ''
    $cronSkip = ''

    if ($doSystemd) {
        $onCal = Convert-CronToSystemd -CronExpr $cronExpr
        if ($null -eq $onCal) {
            $sysSkip = "calendar-unsupported: $cronExpr"
        }
        else {
            $sysOk = $true
        }
    }
    if ($doCron) {
        $clines = Convert-CronToCrontabLines -CronExpr $cronExpr -OffsetMinutes $TzOffsetMinutes
        if ($null -eq $clines) {
            # determine reason: ambiguous vs unsupported
            # try parse sets; if parse failed -> calendar-unsupported, else ambiguous
            $fields = @($cronExpr -split '\s+')
            $ms = $null
            if ($fields.Count -eq 5) { $ms = Parse-CronFieldSet -Field $fields[0] -Min 0 -Max 59 }
            if ($null -eq $ms) { $cronSkip = "calendar-unsupported: $cronExpr" }
            else { $cronSkip = "tz-conversion-ambiguous" }
        }
        else {
            $cronOk = $true
        }
    }

    $anyEmitted = $false
    if ($doSystemd -and $sysOk) {
        $onCal = Convert-CronToSystemd -CronExpr $cronExpr
        $servicePath = Join-Path $OutDir ("oc-factory-$name.service")
        $timerPath = Join-Path $OutDir ("oc-factory-$name.timer")
        $serviceContent = @"
[Unit]
Description=oc-factory $name

[Service]
Type=oneshot
WorkingDirectory=$RepoRoot
ExecStart=/usr/bin/env pwsh -NoProfile -NonInteractive -File $RepoRoot/tools/cron/cron-run.ps1 -Name $name
TimeoutStartSec=$($timeoutSec + 60)
"@
        $timerContent = @"
[Unit]
Description=oc-factory $name timer

[Timer]
OnCalendar=$onCal UTC
Persistent=true
AccuracySec=1s
Unit=oc-factory-$name.service

[Install]
WantedBy=timers.target
"@
        [System.IO.File]::WriteAllText($servicePath, $serviceContent, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText($timerPath, $timerContent, (New-Object System.Text.UTF8Encoding($false)))
        $systemdEntries += $name
        $anyEmitted = $true
    }
    if ($doCron -and $cronOk) {
        $clines = Convert-CronToCrontabLines -CronExpr $cronExpr -OffsetMinutes $TzOffsetMinutes
        foreach ($cl in $clines) {
            $cronLinesAll += "$cl /usr/bin/env pwsh -NoProfile -NonInteractive -File $RepoRoot/tools/cron/cron-run.ps1 -Name $name"
        }
        $anyEmitted = $true
    }

    if ($anyEmitted) {
        $emitted += $name
    }
    else {
        # choose skip reason
        $reason = if ($sysSkip) { $sysSkip } elseif ($cronSkip) { $cronSkip } else { "calendar-unsupported: $cronExpr" }
        $skipped += [ordered]@{ name = $name; reason = $reason }
    }
}

# Write crontab managed block file if cron format
if ($doCron -and $cronLinesAll.Count -gt 0) {
    $block = @()
    $block += '# >>> oc-factory-whip managed block >>>'
    foreach ($l in $cronLinesAll) { $block += $l }
    $block += '# <<< oc-factory-whip managed block <<<'
    $blockText = ($block -join "`n") + "`n"
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'crontab'), $blockText, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'oc-factory.crontab'), $blockText, (New-Object System.Text.UTF8Encoding($false)))
}

# Write manifest
$manifest = [ordered]@{
    format = $Format
    repoRoot = $RepoRoot
    registry = $Registry
    tzOffsetMinutes = $TzOffsetMinutes
    emitted = @($emitted)
    skipped = @($skipped)
}
$manifestPath = Join-Path $OutDir 'manifest.json'
$manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

# ---------- Install ----------
if ($Install) {
    if ($Format -eq 'all') {
        Write-Host 'cron-export: ERROR - -Install requires -Format systemd or cron (not all)'
        exit 2
    }
    $homeDir = if ($env:HOME) { $env:HOME } else { $env:USERPROFILE }
    if ($Format -eq 'systemd') {
        $systemctl = Get-Command systemctl -ErrorAction SilentlyContinue
        if (-not $systemctl) {
            Write-Host 'cron-export: ERROR - systemctl not found (non-Linux or not installed)'
            exit 2
        }
        # probe usability
        $probe = & $systemctl.Source --user show-environment 2>&1
        $probeCode = $LASTEXITCODE
        if ($probeCode -ne 0) {
            Write-Host 'cron-export: ERROR - systemctl --user unusable (non-Linux or no user session)'
            exit 2
        }
        $unitDir = Join-Path $homeDir '.config/systemd/user'
        if (-not (Test-Path -LiteralPath $unitDir -PathType Container)) {
            New-Item -ItemType Directory -Path $unitDir -Force | Out-Null
        }
        $emittedSet = @{}
        foreach ($n in $emitted) { $emittedSet["oc-factory-$n.timer"] = $true; $emittedSet["oc-factory-$n.service"] = $true }

        # stale removal
        $staleTimers = @(Get-ChildItem -LiteralPath $unitDir -Filter 'oc-factory-*.timer' -ErrorAction SilentlyContinue)
        foreach ($f in $staleTimers) {
            if (-not $emittedSet.ContainsKey($f.Name)) {
                $unitName = $f.BaseName
                try { & $systemctl.Source --user disable --now "$unitName.timer" 2>&1 | Out-Null } catch { }
                $sp = Join-Path $unitDir ($unitName + '.service')
                if (Test-Path -LiteralPath $sp) { Remove-Item -LiteralPath $sp -Force -ErrorAction SilentlyContinue }
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        # stale services without timers
        $staleServices = @(Get-ChildItem -LiteralPath $unitDir -Filter 'oc-factory-*.service' -ErrorAction SilentlyContinue)
        foreach ($f in $staleServices) {
            if (-not $emittedSet.ContainsKey($f.Name)) {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            }
        }

        # write units from OutDir
        foreach ($n in $emitted) {
            foreach ($ext in @('.service', '.timer')) {
                $src = Join-Path $OutDir ("oc-factory-$n$ext")
                $dst = Join-Path $unitDir ("oc-factory-$n$ext")
                if (Test-Path -LiteralPath $src -PathType Leaf) {
                    Copy-Item -LiteralPath $src -Destination $dst -Force
                }
            }
        }

        # daemon-reload
        & $systemctl.Source --user daemon-reload 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Host 'cron-export: ERROR - systemctl --user daemon-reload failed'
            exit 2
        }
        # enable + restart timers
        foreach ($n in $emitted) {
            $t = "oc-factory-$n.timer"
            & $systemctl.Source --user enable --now $t 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-Host "cron-export: ERROR - failed to enable $t"
                exit 2
            }
            & $systemctl.Source --user restart $t 2>&1 | Out-Null
        }
        # linger warning
        $loginctl = Get-Command loginctl -ErrorAction SilentlyContinue
        if ($loginctl) {
            $lingerOut = & $loginctl.Source show-user $env:USERNAME -p Linger 2>&1
            if ($lingerOut -notmatch 'Linger=yes') {
                Write-Host 'cron-export: WARN - loginctl Linger != yes; timers may not run when logged out. Run: sudo loginctl enable-linger "$USER"'
            }
        }
        Write-Host "cron-export: installed $($emitted.Count) systemd timer(s)"
    }
    elseif ($Format -eq 'cron') {
        # refuse if any oc-factory timer installed
        $unitDir = Join-Path $homeDir '.config/systemd/user'
        $hasTimer = $false
        if (Test-Path -LiteralPath $unitDir -PathType Container) {
            if (@(Get-ChildItem -LiteralPath $unitDir -Filter 'oc-factory-*.timer' -ErrorAction SilentlyContinue).Count -gt 0) { $hasTimer = $true }
        }
        if ($hasTimer) {
            Write-Host 'cron-export: ERROR - oc-factory systemd timers are installed; remove them before installing crontab format'
            exit 2
        }
        $crontabCmd = Get-Command crontab -ErrorAction SilentlyContinue
        if (-not $crontabCmd) {
            Write-Host 'cron-export: ERROR - crontab not found'
            exit 2
        }
        # read existing
        $existing = ''
        try {
            $existing = (& $crontabCmd.Source -l 2>&1) -join "`n"
            if ($LASTEXITCODE -ne 0) { $existing = '' }
        }
        catch { $existing = '' }
        # remove managed block
        $markerStart = '# >>> oc-factory-whip managed block >>>'
        $markerEnd = '# <<< oc-factory-whip managed block <<<'
        $lines = @($existing -split "`n")
        $filtered = @()
        $inBlock = $false
        foreach ($ln in $lines) {
            if ($ln.Trim() -eq $markerStart) { $inBlock = $true; continue }
            if ($ln.Trim() -eq $markerEnd) { $inBlock = $false; continue }
            if ($inBlock) { continue }
            $filtered += $ln
        }
        # append new block
        $blockFile = Join-Path $OutDir 'crontab'
        $blockText = if (Test-Path -LiteralPath $blockFile -PathType Leaf) { [System.IO.File]::ReadAllText($blockFile) } else { '' }
        $newContent = (($filtered -join "`n").TrimEnd("`n")) + "`n" + $blockText
        # pipe to crontab -
        $newContent | & $crontabCmd.Source -
        if ($LASTEXITCODE -ne 0) {
            Write-Host 'cron-export: ERROR - crontab install failed'
            exit 2
        }
        Write-Host "cron-export: installed crontab managed block ($($emitted.Count) entries)"
    }
}

exit 0