# Compatibility shim (Factory module split, T068) + bounded report rendering
# (T511, issue #667): the canonical engine lives in the module tree; this
# forwards with the identical invocation contract (same arguments, same output,
# same exit code). For `report` it additionally applies deterministic bounded
# views (active + last N completed; last K milestones) with a pointer to
# `harness.ps1 list/next/report`. Dot-sourcing is preserved for callers that
# load the script for its functions. A terminating error is never masked as
# success: it is written through and the shim exits non-zero.
$target = Join-Path $PSScriptRoot '..\..\modules\factory-core\engine\harness.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$keepCompleted = 20
$keepMilestones = 20
$forward = @()
for ($i = 0; $i -lt $args.Count; $i++) {
    $tok = "$($args[$i])"
    if ($tok -eq '-KeepCompleted' -and ($i + 1) -lt $args.Count) {
        $keepCompleted = [int]$args[++$i]; continue
    }
    if ($tok -like '-KeepCompleted:*') { $keepCompleted = [int]$tok.Substring(15); continue }
    if ($tok -eq '-KeepMilestones' -and ($i + 1) -lt $args.Count) {
        $keepMilestones = [int]$args[++$i]; continue
    }
    if ($tok -like '-KeepMilestones:*') { $keepMilestones = [int]$tok.Substring(16); continue }
    $forward += $args[$i]
}

function Invoke-T511BoundedReport {
    param([string]$ProjectPath, [int]$KeepCompleted, [int]$KeepMilestones)
    $hDir = Join-Path $ProjectPath '.harness'
    $boardPath = Join-Path $hDir 'tasks.json'
    if (-not (Test-Path -LiteralPath $boardPath -PathType Leaf)) { return }
    $board = [System.IO.File]::ReadAllText($boardPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $allTasks = @($board.tasks)
    $done = @($allTasks | Where-Object { $_.status -eq 'Completed' })
    $activeIds = @($allTasks | Where-Object { $_.status -ne 'Completed' } | ForEach-Object { [string]$_.id })
    $doneIds = @($done | ForEach-Object { [string]$_.id })
    $keepDone = @()
    if ($KeepCompleted -gt 0 -and $doneIds.Count -gt 0) {
        $start = [Math]::Max(0, $doneIds.Count - $KeepCompleted)
        for ($j = $start; $j -lt $doneIds.Count; $j++) { $keepDone += $doneIds[$j] }
    }
    $keepIds = @($activeIds + $keepDone)
    $pointer = '> Full history: harness.ps1 list/next/report (canonical .harness/tasks.json); older entries archived under .harness/archive/.'

    $tasksPath = Join-Path $hDir 'TASKS.md'
    if (Test-Path -LiteralPath $tasksPath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($tasksPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $inSection = $false
        $sectionKeep = $true
        foreach ($line in $lines) {
            if ($line -match '^> Full history: harness\.ps1 list/next/report' -or $line -match '^> Bounded view: ') { continue }
            if ($line -match '^_Generated: ') {
                [void]$out.AppendLine($pointer)
                [void]$out.AppendLine("> Bounded view: all active plus last $KeepCompleted of $($doneIds.Count) completed.")
                [void]$out.AppendLine('')
            }
            if ($line -match '^\| ([A-Za-z0-9][A-Za-z0-9._-]*) \|') {
                $rid = $Matches[1]
                if ($keepIds -contains $rid) { [void]$out.AppendLine($line) }
                continue
            }
            if ($line -match '^## ([A-Za-z0-9][A-Za-z0-9._-]*) - ') {
                $sid = $Matches[1]
                $sectionKeep = ($keepIds -contains $sid)
                $inSection = $true
            }
            if (-not $inSection -or $sectionKeep) { [void]$out.AppendLine($line) }
        }
        $newText = $out.ToString()
        if (-not $newText.Contains('harness.ps1 list/next/report')) {
            $newText = ("$pointer`n" + $newText)
        }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($tasksPath, $newText, $utf8NoBom)
        }
    }

    $delivPath = Join-Path $hDir 'DELIVERABLES.md'
    if (Test-Path -LiteralPath $delivPath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($delivPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $blockKeep = $true
        foreach ($line in $lines) {
            if ($line -match '^> Full history: harness\.ps1 list/next/report' -or $line -match '^> Bounded view: ') { continue }
            if ($line -match '^_Generated: ') {
                [void]$out.AppendLine($pointer)
                [void]$out.AppendLine("> Bounded view: last $KeepCompleted of $($doneIds.Count) verified deliverables.")
                [void]$out.AppendLine('')
            }
            if ($line -match '^## ([A-Za-z0-9][A-Za-z0-9._-]*) - ') {
                $blockKeep = ($keepDone -contains $Matches[1])
            }
            elseif ($line -match '^## Outstanding work') { $blockKeep = $true }
            if ($blockKeep) { [void]$out.AppendLine($line) }
        }
        if ((-not $ptrInserted) -and (-not $out.ToString().Contains('harness.ps1 list/next/report'))) {
            $newText = ("$pointer`n" + $out.ToString())
        }
        else { $newText = $out.ToString() }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($delivPath, $newText, $utf8NoBom)
        }
    }

    $statePath = Join-Path $hDir 'PROJECT_STATE.md'
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $inMilestones = $false
        $milestones = @()
        $milestoneIdx = @()
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^## Completed milestones') { $inMilestones = $true }
            elseif ($inMilestones -and $line -match '^## ') { $inMilestones = $false }
            if ($inMilestones -and $line -match '^- \*\*([A-Za-z0-9][A-Za-z0-9._-]*)\*\*') {
                $milestones += $line
                $milestoneIdx += $i
            }
        }
        $keepStart = 0
        if ($KeepMilestones -ge 0 -and $milestones.Count -gt $KeepMilestones) {
            $keepStart = $milestones.Count - $KeepMilestones
        }
        $dropped = $keepStart
        $ptrLine = "> $dropped older completed milestones omitted (of $($milestones.Count)); full history: harness.ps1 list/next/report; older milestones in .harness/archive/milestones-<year>.md and .harness/archive/PROJECT_STATE-*.md."
        $inMilestones = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^## Completed milestones') {
                $inMilestones = $true
                [void]$out.AppendLine($line)
                if ($dropped -gt 0) {
                    [void]$out.AppendLine($ptrLine)
                    [void]$out.AppendLine('')
                }
                continue
            }
            if ($line -match '^> \d+ older completed milestones omitted') { continue }
            if ($inMilestones -and $line -match '^## ') { $inMilestones = $false }
            if ($inMilestones -and $milestoneIdx -contains $i) {
                $mi = [Array]::IndexOf($milestoneIdx, $i)
                if ($mi -lt $keepStart) { continue }
            }
            [void]$out.AppendLine($line)
        }
        if (-not $raw.Contains('harness.ps1 list/next/report')) {
            $newText = ("$pointer`n" + $out.ToString())
        }
        else { $newText = $out.ToString() }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($statePath, $newText, $utf8NoBom)
        }
    }
}

$reportCmd = $false
$projectPath = (Get-Location).Path
for ($i = 0; $i -lt $forward.Count; $i++) {
    $tok = "$($forward[$i])"
    if ($i -eq 0 -and -not $tok.StartsWith('-')) {
        # Command token is first positional argument, e.g. 'report'.
        if ($forward.Count -gt 1 -and "$($forward[1])".StartsWith('-')) { $reportCmd = ($tok -eq 'report') }
        else { $reportCmd = ($tok -eq 'report') }
    }
    if (($tok -eq '-Project' -or $tok -like '-Project:*') -and $i -gt 0) {
        if ($tok -eq '-Project' -and ($i + 1) -lt $forward.Count) {
            $projectPath = "$($forward[$i + 1])"; $i++
        }
        elseif ($tok -like '-Project:*') { $projectPath = $tok.Substring(9) }
    }
}

# PowerShell special-cases splatting `$args` as an argument-token list
# (honouring named parameters); splatting a normal array binds positionally.
$args = $forward
if ($MyInvocation.InvocationName -eq '.') {
    . $target @args
}
else {
    try {
        $before = $LASTEXITCODE
        & $target @args
        $failed = ($LASTEXITCODE -ne $before)
        if (-not $failed -and $reportCmd -and $keepCompleted -ge 0 -and $keepMilestones -ge 0) {
            Invoke-T511BoundedReport -ProjectPath $projectPath -KeepCompleted $keepCompleted -KeepMilestones $keepMilestones
        }
        if ($failed) { exit $LASTEXITCODE }
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 1
    }
}
