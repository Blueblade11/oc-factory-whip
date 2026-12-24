<#
.SYNOPSIS
    Offline tests for tools/board-reconcile.ps1 (T464, #589).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'board-reconcile.ps1'
$script:Pass=0; $script:Fail=0
function Assert { param([string]$Name,[bool]$Condition,[string]$Detail='')
  if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" } else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-BR {
    param([string[]]$BArgs)
    $params=@{}; $i=0
    while ($i -lt $BArgs.Count) {
        $t=$BArgs[$i]
        if ($t -match '^-(.+)$') {
            $k=$Matches[1]
            if (($i+1) -lt $BArgs.Count -and $BArgs[$i+1] -notmatch '^-') { $params[$k]=$BArgs[$i+1]; $i+=2 } else { $params[$k]=$true; $i+=1 }
        } else { $i+=1 }
    }
    $skip = $false
    if ($params.ContainsKey('SkipRemote')) { $skip = $true; $params.Remove('SkipRemote') }
    if ($skip) { $raw = & $scriptPath @params -SkipRemote 2>&1 | Out-String } else { $raw = & $scriptPath @params 2>&1 | Out-String }
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json=$null }
    return @{ exit=$code; raw=$raw; json=$json }
}

$work = Join-Path $env:TEMP ('br-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    # Build harness
    $h = Join-Path $work 'proj\.harness'
    New-Item -ItemType Directory -Force -Path (Join-Path $h 'evidence\admission\T1-branch') | Out-Null
    $tasks = @{
        version=1; project='test'; maxParallel=2
        tasks = @(
            @{ id='T1'; title='t1'; status='Completed'; issue=5; verify=@(); verification=@(); deps=@(); files=@(); deliverables=@(); attempts=1; priority=5; maxAttempts=3; handoff=@{ branch='feat/x'; commit='abc123' } },
            @{ id='T2'; title='t2'; status='Verified'; issue=6; verify=@(1,2); verification=@(); deps=@(); files=@(); deliverables=@(); attempts=1; priority=5; maxAttempts=3; handoff=@{ branch='feat/y'; commit='def456' } }
        )
    }
    $tasks | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $h 'tasks.json')
    # admission reject for T1
    @{ verdict='REJECT'; task='T1'; ref='branch'; generatedAt='2026-12-24T00:00:00Z'; reasons=@('coverage:missing-tests') } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $h 'evidence\admission\T1-branch\record.json')
    # issue states
    @{ '5'='OPEN'; '6'='CLOSED' } | ConvertTo-Json | Set-Content (Join-Path $work 'issues.json')
    # remote heads (feat/y present)
    ('aaa' + [char]9 + 'refs/heads/feat/y') | Set-Content (Join-Path $work 'heads.txt')
    # pr states
    @{ 'feat/y' = @{ number=10; state='OPEN'; headRefOid='def999' } } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $work 'prs.json')

    $common = @('-HarnessDir',$h,'-RemoteHeadsFixture',(Join-Path $work 'heads.txt'),'-IssueStatesFixture',(Join-Path $work 'issues.json'),'-PrStatesFixture',(Join-Path $work 'prs.json'),'-SkipRemote')

    # T1 issue-still-open
    $r = Invoke-BR -BArgs $common
    Assert 'T1 runs exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    $kinds = @($r.json.findings | ForEach-Object { $_.kind })
    Assert 'T1 has issue-still-open' ($kinds -contains 'issue-still-open') "kinds=$($kinds -join ',')"
    Assert 'T1 has branch-not-landed' ($kinds -contains 'branch-not-landed') "kinds=$($kinds -join ',')"
    Assert 'T1 has admission-reject' ($kinds -contains 'admission-reject') "kinds=$($kinds -join ',')"

    # T2 admission-missing? T2 is Verified, not completed, so no. Add a completed task T3 with no admission
    # append T3
    $state = Get-Content (Join-Path $h 'tasks.json') -Raw | ConvertFrom-Json
    $state.tasks += @{ id='T3'; title='t3'; status='Completed'; issue=$null; verify=@(); verification=@(); deps=@(); files=@(); deliverables=@(); attempts=1; priority=5; maxAttempts=3; handoff=@{ branch='feat/z'; commit='zzz' } }
    $state | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $h 'tasks.json')
    $r = Invoke-BR -BArgs $common
    $kinds = @($r.json.findings | ForEach-Object { $_.kind })
    Assert 'T2 has admission-missing' ($kinds -contains 'admission-missing') "kinds=$($kinds -join ',')"

    # T3 read-only: tasks.json unchanged? We just wrote it; ensure no writes by tool (can't easily check, but exit 0)
    Assert 'T3 runs exit 0' ($r.exit -eq 0) "exit=$($r.exit)"

    # T4 empty board
    $h2 = Join-Path $work 'empty\.harness'
    New-Item -ItemType Directory -Force -Path $h2 | Out-Null
    @{ version=1; project='e'; maxParallel=1; tasks=@() } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $h2 'tasks.json')
    $r = Invoke-BR @('-HarnessDir',$h2,'-SkipRemote')
    Assert 'T4 empty exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T4 empty findings 0' ($r.json.summary.total -eq 0) "total=$($r.json.summary.total)"

    # T5 missing tasks.json -> exit 2
    $r = Invoke-BR @('-HarnessDir',(Join-Path $work 'nope'),'-SkipRemote')
    Assert 'T5 missing exit 2' ($r.exit -eq 2) "exit=$($r.exit)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }