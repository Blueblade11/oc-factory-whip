<#
.SYNOPSIS
    Offline tests for tools/worktree-guard.ps1 (T464, #589).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'worktree-guard.ps1'
$script:Pass=0; $script:Fail=0
function Assert { param([string]$Name,[bool]$Condition,[string]$Detail='')
  if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" } else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Guard {
    param([string[]]$GArgs)
    $params=@{}; $i=0
    while ($i -lt $GArgs.Count) {
        $t=$GArgs[$i]
        if ($t -match '^-(.+)$') {
            $k=$Matches[1]
            if (($i+1) -lt $GArgs.Count -and $GArgs[$i+1] -notmatch '^-') { $params[$k]=$GArgs[$i+1]; $i+=2 } else { $params[$k]=$true; $i+=1 }
        } else { $i+=1 }
    }
    $raw = & $scriptPath @params 2>&1 | Out-String
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json=$null }
    return @{ exit=$code; raw=$raw; json=$json }
}

$work = Join-Path $env:TEMP ('wtg-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    # create a git repo worktree
    $repo = Join-Path $work 'repo'
    New-Item -ItemType Directory -Force -Path $repo | Out-Null
    & git -C $repo init -q 2>&1 | Out-Null
    & git -C $repo config user.email 't@t.com' 2>&1 | Out-Null
    & git -C $repo config user.name 't' 2>&1 | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'f.txt') -Value 'x'
    & git -C $repo add f.txt 2>&1 | Out-Null
    & git -C $repo commit -q -m init 2>&1 | Out-Null
    & git -C $repo checkout -q -b feature/x 2>&1 | Out-Null

    # T1 exists + branch match
    $r = Invoke-Guard @('-Path',$repo,'-ExpectedBranch','feature/x')
    Assert 'T1 exists+match exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T1 stale_resume false' ($r.json.stale_resume -eq $false)

    # T2 branch mismatch
    $r = Invoke-Guard @('-Path',$repo,'-ExpectedBranch','main')
    Assert 'T2 mismatch exit 1' ($r.exit -eq 1) "exit=$($r.exit)"
    Assert 'T2 branch_matches false' ($r.json.branch_matches -eq $false)

    # T3 missing path
    $missing = Join-Path $work 'nope'
    $r = Invoke-Guard @('-Path',$missing)
    Assert 'T3 missing exit 1' ($r.exit -eq 1) "exit=$($r.exit)"
    Assert 'T3 stale_resume true' ($r.json.stale_resume -eq $true)

    # T4 no expected branch accepts any
    $r = Invoke-Guard @('-Path',$repo)
    Assert 'T4 no expected exit 0' ($r.exit -eq 0) "exit=$($r.exit)"

    # T5 not a git dir
    $nongit = Join-Path $work 'nongit'; New-Item -ItemType Directory -Force -Path $nongit | Out-Null
    $r = Invoke-Guard @('-Path',$nongit)
    Assert 'T5 nongit exit 1' ($r.exit -eq 1) "exit=$($r.exit)"
    Assert 'T5 is_git false' ($r.json.is_git -eq $false)
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }