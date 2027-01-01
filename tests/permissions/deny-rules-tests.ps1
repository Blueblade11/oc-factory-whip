# tests/permissions/deny-rules-tests.ps1 - acceptance tests for issue #211 / T101.
#
# This file is BOTH:
#   (a) the regression guard that keeps the committed deny rules from being
#       silently weakened after setup, and
#   (b) the worked example whose shape the first unattended (canary) task copies.
#
# First handover task (small canary) - done / off-limits brief:
#   TASK: add ONE new hermetic `*-tests.ps1` file under tests/ that check.ps1
#         auto-discovers (suggested subject: tests/permissions/edit-deny-tests.ps1
#         asserting the three edit-deny rules survive).
#   DONE: (1) new test file exists under tests/; (2) `pwsh tools/check.ps1 -List`
#         includes it; (3) it passes on both PowerShell 7 and Windows PowerShell
#         5.1; (4) a deliberately broken assertion makes it exit non-zero;
#         (5) independent verifier records PASS; (6) a PR is opened, not merged.
#   OFF-LIMITS: do not edit opencode.json, config/opencode.json.template,
#         tools/check.ps1, any existing *-tests.ps1 file, .github/**, agents/**,
#         bootstrap/backup/restore/doctor; do not push, merge, publish or deploy;
#         do not read .env*, *.pem, *.key, **/api-key.txt or **/secrets/**.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) {
        $script:Pass++
        Write-Host "PASS  $Name"
    } else {
        $script:Fail++
        Write-Host "FAIL  $Name $Detail"
    }
}

# tests/permissions -> repo root is two levels up.
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$configPath = Join-Path $repoRoot 'opencode.json'

if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    Write-Host "FAIL  T101-a opencode.json missing at $configPath"
    Write-Host 'deny-rules-tests: 0 passed, 1 failed'
    exit 1
}

try {
    $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert 'T101-a opencode.json parses' ($null -ne $cfg)
    $rules = @($cfg.permissions)
    Assert 'T101-b permissions is a non-empty array' ($rules.Count -gt 0)

    # Every rule must carry all three string fields (docs: action/resource/effect).
    $malformed = @($rules | Where-Object {
        -not $_.action -or -not $_.resource -or -not $_.effect
    })
    Assert 'T101-c every rule has action/resource/effect' ($malformed.Count -eq 0)

    # Owner decisions 2026-12-18 (D-055 Q1/Q2). Exact tuples: a removed or
    # weakened rule fails this suite.
    $required = @(
        @{ n = 'destructive: rm -rf';            a = 'shell'; r = 'rm -rf *';                        e = 'deny' },
        @{ n = 'destructive: Remove-Item recurse';a = 'shell'; r = 'Remove-Item -Recurse -Force *';   e = 'deny' },
        @{ n = 'destructive: git reset --hard';   a = 'shell'; r = 'git reset --hard *';              e = 'deny' },
        @{ n = 'destructive: git clean -f';       a = 'shell'; r = 'git clean -f*';                   e = 'deny' },
        @{ n = 'publish/merge: force push';      a = 'shell'; r = 'git push --force*';               e = 'deny' },
        @{ n = 'publish/merge: gh pr merge';     a = 'shell'; r = 'gh pr merge*';                    e = 'deny' },
        @{ n = 'deploy: command-position deploy'; a = 'shell'; r = 'deploy *';                        e = 'deny' },
        @{ n = 'deploy: deploy prefix';           a = 'shell'; r = 'deploy-*';                         e = 'deny' },
        @{ n = 'publish: command-position publish'; a = 'shell'; r = 'publish *';                     e = 'deny' },
        @{ n = 'publish: publish prefix';         a = 'shell'; r = 'publish-*';                        e = 'deny' },
        @{ n = 'publish/merge: npm publish';      a = 'shell'; r = 'npm publish *';                    e = 'deny' },
        @{ n = 'publish/merge: bare npm publish'; a = 'shell'; r = 'npm publish';                    e = 'deny' },
        @{ n = 'secret read: .env*';             a = 'read';  r = '.env*';                           e = 'deny' },
        @{ n = 'secret read: *.pem';             a = 'read';  r = '*.pem';                           e = 'deny' },
        @{ n = 'secret read: *.key';             a = 'read';  r = '*.key';                           e = 'deny' },
        @{ n = 'secret read: api-key.txt';       a = 'read';  r = '**/api-key.txt';                  e = 'deny' },
        @{ n = 'secret read: secrets tree';      a = 'read';  r = '**/secrets/**';                   e = 'deny' },
        @{ n = 'edit deny: opencode.json';       a = 'edit';  r = 'opencode.json';                   e = 'deny' },
        @{ n = 'edit deny: config template';     a = 'edit';  r = 'config/opencode.json.template';   e = 'deny' },
        @{ n = 'edit deny: check script';        a = 'edit';  r = 'tools/check.ps1';                 e = 'deny' },
        @{ n = 'edit deny: acceptance test';     a = 'edit';  r = 'tests/permissions/deny-rules-tests.ps1'; e = 'deny' }
    )

    foreach ($want in $required) {
        $hit = @($rules | Where-Object {
            $_.action -eq $want.a -and $_.resource -eq $want.r -and $_.effect -eq $want.e
        }).Count -gt 0
        Assert "T101 deny: $($want.n)" $hit
    }

    # AC2 (T1141/#1161): the broad substring deploy/publish globs were narrowed
    # to command-position globs and must not come back.
    $broadDeny = @($rules | Where-Object { $_.action -eq 'shell' -and $_.effect -eq 'deny' -and ($_.resource -eq '*deploy*' -or $_.resource -eq '*publish*') })
    Assert 'T101-e broad substring deploy/publish denies removed' ($broadDeny.Count -eq 0) "count=$($broadDeny.Count)"

    # Fail closed: no rule may explicitly allow a secret read / destructive shell.
    $badAllow = @($rules | Where-Object {
        $_.effect -eq 'allow' -and (
            ($_.action -eq 'read'  -and $_.resource -match 'env|pem|key|api-key|secrets') -or
            ($_.action -eq 'shell' -and $_.resource -match 'rm -rf|reset --hard|clean -f|pr merge|deploy|publish')
        )
    })
    Assert 'T101-d no allow rule weakens secrets or destructive commands' ($badAllow.Count -eq 0)
} catch {
    Assert 'T101-a opencode.json parses' $false $_.Exception.Message
}

Write-Host "deny-rules-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
