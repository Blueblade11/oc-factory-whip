[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$restoreScript = Join-Path $PSScriptRoot 'paid-routing-guard-lift-restore.ps1'
$guardScript = Join-Path $PSScriptRoot 'paid-routing-guard.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('prglr-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# Hermetic lifted policy (mirrors the TEMPORARY #1132 state).
$liftedPolicy = @'
{
  "schema_version": "1.0",
  "name": "paid-routing-policy",
  "description": "T920/#837: restrict expensive paid routes and cap paid spend. Consumed by worker-model-select.ps1 and paid-routing-guard.ps1.",
  "enforce_restricted_models": true,
  "enforce_budgets": true,
  "restricted_paid_models": [
    "commandcode/deepseek/deepseek-v4.1-flash-fast"
  ],
  "budget_exempt_models": [
    "vercel/deepseek/deepseek-v4.1-flash-1214"
  ],
  "restricted_model_patterns": [],
  "per_task_paid_budget_usd": 1.00,
  "per_session_paid_budget_usd": 3.00,
  "daily_paid_budget_usd": 5.00,
  "daily_cost_alert_usd": 5.0,
  "median_prompt_threshold": 150000,
  "notes": "Restricted routes from T916 audit R4 (issue #833/#837): vercel-1214 median prompt 144k $8.94/48h, commandcode-flash-fast median prompt 242k $3.44/48h. Budgets are conservative defaults; tune with evidence. TEMPORARY (owner directive 2026-12-31, #1132): vercel/deepseek/deepseek-v4.1-flash-1214 is lifted from restricted_paid_models and listed in budget_exempt_models (service-protection eligibility only). Restore the restricted guard when the UTC-day spend (daily_usd) is below daily_paid_budget_usd again: move the model back into restricted_paid_models and remove budget_exempt_models."
}
'@
$policyPath = Join-Path $work 'paid-routing-policy.json'
[System.IO.File]::WriteAllText($policyPath, $liftedPolicy)

# --- R01: -WhatIf reports the restore without touching the file ---
$before = [System.IO.File]::ReadAllText($policyPath)
$out = (& $restoreScript -PolicyPath $policyPath -WhatIf -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
$obj = $out | ConvertFrom-Json
Assert 'R01 -WhatIf exits 0' ($exit -eq 0) "exit=$exit out=$out"
Assert 'R01 -WhatIf reports would_change and not changed' ($obj.ok -eq $true -and $obj.what_if -eq $true -and $obj.would_change -eq $true -and $obj.changed -eq $false) "changed=$($obj.changed) would=$($obj.would_change)"
Assert 'R01 -WhatIf leaves the policy file untouched' ([System.IO.File]::ReadAllText($policyPath) -eq $before)
Assert 'R01 -WhatIf would move vercel-1214 into restricted and clear exempt' (@($obj.restricted_paid_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214' -and @($obj.budget_exempt_models).Count -eq 0) "restricted=$(@($obj.restricted_paid_models) -join ',') exempt=$(@($obj.budget_exempt_models) -join ',')"

# --- R02: real restore: restricted + exempt + notes + backup + atomic replace ---
$out = (& $restoreScript -PolicyPath $policyPath -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
$obj = $out | ConvertFrom-Json
Assert 'R02 restore exits 0' ($exit -eq 0) "exit=$exit out=$out"
Assert 'R02 restore reports changed=true (first run)' ($obj.ok -eq $true -and $obj.changed -eq $true -and $obj.already_restored -eq $false) "changed=$($obj.changed) already=$($obj.already_restored)"
$doc = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
$restrictedBases = @($doc.restricted_paid_models | ForEach-Object { ($_ -split '#')[0] })
Assert 'R02 vercel-1214 is back in restricted_paid_models (base id)' ($restrictedBases -contains 'vercel/deepseek/deepseek-v4.1-flash-1214') "restricted=$(@($doc.restricted_paid_models) -join ',')"
Assert 'R02 commandcode-flash-fast stays restricted' ($restrictedBases -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast') "restricted=$(@($doc.restricted_paid_models) -join ',')"
Assert 'R02 vercel-1214 is first in restricted_paid_models (canonical pre-lift order)' (@($doc.restricted_paid_models)[0] -eq 'vercel/deepseek/deepseek-v4.1-flash-1214') "restricted=$(@($doc.restricted_paid_models) -join ',')"
Assert 'R02 no duplicate restricted entries' (@($doc.restricted_paid_models).Count -eq @($restrictedBases | Select-Object -Unique).Count -and @($restrictedBases | Where-Object { $_ -eq 'vercel/deepseek/deepseek-v4.1-flash-1214' }).Count -eq 1) "restricted=$(@($doc.restricted_paid_models) -join ',')"
Assert 'R02 budget_exempt_models property removed (emptied)' (-not ($doc.PSObject.Properties.Name -contains 'budget_exempt_models')) "props=$($doc.PSObject.Properties.Name -join ',')"
Assert 'R02 notes record RESTORED (T1138, #1132) state' ([string]$doc.notes -match 'RESTORED \(T1138, #1132\)' -and [string]$doc.notes -match 'restricted_paid_models' -and [string]$doc.notes -match 'budget_exempt_models') "notes=$($doc.notes)"
Assert 'R02 notes are no longer TEMPORARY' (-not ([string]$doc.notes -match 'TEMPORARY \(owner directive 2026-12-31'))
Assert 'R02 notes keep the original T916 restricted-route rationale' ([string]$doc.notes -match 'T916 audit R4' -and [string]$doc.notes -match 'vercel-1214 median prompt 144k')
Assert 'R02 other policy fields preserved' ([double]$doc.daily_paid_budget_usd -eq 5.0 -and [double]$doc.per_task_paid_budget_usd -eq 1.0 -and [bool]$doc.enforce_restricted_models -eq $true -and [bool]$doc.enforce_budgets -eq $true)
$backup = [string]$obj.backup_path
Assert 'R02 backup written next to the policy with the lifted content' ($backup -and (Test-Path -LiteralPath $backup) -and ([System.IO.File]::ReadAllText($backup) -eq $before)) "backup=$backup"
Assert 'R02 policy JSON remains a JSON array for restricted_paid_models (not a scalar)' ([System.IO.File]::ReadAllText($policyPath) -match '"restricted_paid_models":\s*\[')
Assert 'R02 restored policy is valid JSON' ($null -ne ($doc))
# temp file cleaned up (atomic replace)
Assert 'R02 no temp files left behind' (@(Get-ChildItem -LiteralPath $work -Filter '*.tmp-*').Count -eq 0) "left=$((Get-ChildItem -LiteralPath $work -Filter '*.tmp-*' | ForEach-Object { $_.Name }) -join ',')"

# --- R03: idempotent second run ---
$after = [System.IO.File]::ReadAllText($policyPath)
$out = (& $restoreScript -PolicyPath $policyPath -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
$obj = $out | ConvertFrom-Json
Assert 'R03 second run exits 0' ($exit -eq 0) "exit=$exit out=$out"
Assert 'R03 second run reports already_restored and no change' ($obj.ok -eq $true -and $obj.changed -eq $false -and $obj.already_restored -eq $true) "changed=$($obj.changed) already=$($obj.already_restored)"
Assert 'R03 second run does not rewrite the policy' ([System.IO.File]::ReadAllText($policyPath) -eq $after)
Assert 'R03 second run does not create another backup' (@(Get-ChildItem -LiteralPath $work -Filter '*.bak-*').Count -eq 1) "backups=$((Get-ChildItem -LiteralPath $work -Filter '*.bak-*' | ForEach-Object { $_.Name }) -join ',')"
$restoredNotesAfterSecond = [string]((Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json).notes)
Assert 'R03 second run does not append the RESTORED note twice' (([regex]::Matches($restoredNotesAfterSecond, 'RESTORED \(T1138, #1132\)')).Count -eq 1 -and $obj.notes_restored -eq $true) "notes=$restoredNotesAfterSecond"

# --- R04: fail closed on a policy that does not carry the lift ---
$otherPolicy = @'
{
  "schema_version": "1.0",
  "name": "paid-routing-policy",
  "enforce_restricted_models": true,
  "enforce_budgets": true,
  "restricted_paid_models": [ "commandcode/deepseek/deepseek-v4.1-flash-fast" ],
  "restricted_model_patterns": [],
  "per_task_paid_budget_usd": 1.0,
  "per_session_paid_budget_usd": 3.0,
  "daily_paid_budget_usd": 5.0,
  "daily_cost_alert_usd": 5.0,
  "median_prompt_threshold": 150000,
  "notes": "no lift recorded"
}
'@
$otherPath = Join-Path $work 'other-policy.json'
[System.IO.File]::WriteAllText($otherPath, $otherPolicy)
$out = (& $restoreScript -PolicyPath $otherPath -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
$obj = $out | ConvertFrom-Json
Assert 'R04 policy not carrying the lift exits 1 (fail closed)' ($exit -eq 1 -and $obj.ok -eq $false) "exit=$exit out=$out"
Assert 'R04 fail-closed error names the missing lift' ([string]$obj.error -match 'does not carry the TEMPORARY lift') "error=$($obj.error)"
Assert 'R04 fail-closed leaves the policy untouched' ([System.IO.File]::ReadAllText($otherPath) -eq $otherPolicy)
Assert 'R04 fail-closed writes no backup' (@(Get-ChildItem -LiteralPath $work -Filter 'other-policy.json.bak-*').Count -eq 0)

# --- R05: missing policy file exits 1 ---
$out = (& $restoreScript -PolicyPath (Join-Path $work 'does-not-exist.json') -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
Assert 'R05 missing policy exits 1' ($exit -eq 1) "exit=$exit out=$out"

# --- R06: other exemptions are preserved when restoring a single model ---
$mixedPolicy = @'
{
  "schema_version": "1.0",
  "name": "paid-routing-policy",
  "enforce_restricted_models": true,
  "enforce_budgets": true,
  "restricted_paid_models": [ "commandcode/deepseek/deepseek-v4.1-flash-fast" ],
  "budget_exempt_models": [ "vercel/deepseek/deepseek-v4.1-flash-1214", "commandcode/other-exempt" ],
  "restricted_model_patterns": [],
  "per_task_paid_budget_usd": 1.0,
  "per_session_paid_budget_usd": 3.0,
  "daily_paid_budget_usd": 5.0,
  "daily_cost_alert_usd": 5.0,
  "median_prompt_threshold": 150000,
  "notes": "Restricted routes from T916 audit R4."
}
'@
$mixedPath = Join-Path $work 'mixed-policy.json'
[System.IO.File]::WriteAllText($mixedPath, $mixedPolicy)
$out = (& $restoreScript -PolicyPath $mixedPath -Json 2>&1 | Out-String).Trim()
$exit = $LASTEXITCODE
$obj = $out | ConvertFrom-Json
$mixedDoc = Get-Content -LiteralPath $mixedPath -Raw | ConvertFrom-Json
Assert 'R06 mixed policy restore exits 0 and changes' ($exit -eq 0 -and $obj.changed -eq $true) "exit=$exit out=$out"
Assert 'R06 mixed policy: vercel-1214 moved into restricted_paid_models' (@($mixedDoc.restricted_paid_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214' -and @($mixedDoc.restricted_paid_models) -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast') "restricted=$(@($mixedDoc.restricted_paid_models) -join ',')"
Assert 'R06 mixed policy: other exemption preserved, vercel-1214 removed' (@($mixedDoc.budget_exempt_models) -contains 'commandcode/other-exempt' -and -not (@($mixedDoc.budget_exempt_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "exempt=$(@($mixedDoc.budget_exempt_models) -join ',')"

# --- R07: restored policy re-blocks the vercel route in the guard (end-to-end) ---
# The restored policy file must make paid-routing-guard.ps1 block the model again.
$guardPolicyPath = Join-Path $work 'guard-restored-policy.json'
[System.IO.File]::WriteAllText($guardPolicyPath, $after)
$guardState = Join-Path $work 'guard-state.json'
$guardLedger = Join-Path $work 'guard-ledger.json'
$missingDb = Join-Path $work 'no-db.sqlite'
$guardOut = (& $guardScript -Mode guard -Model 'vercel/deepseek/deepseek-v4.1-flash-1214#none' -PolicyPath $guardPolicyPath -StatePath $guardState -DbPath $missingDb -LedgerPath $guardLedger -Json 2>&1 | Out-String).Trim()
$guardExit = $LASTEXITCODE
$guardObj = $guardOut | ConvertFrom-Json
Assert 'R07 restored policy blocks vercel-1214 route (exit 1, restricted_paid_route)' ($guardExit -eq 1 -and $guardObj.allowed -eq $false -and $guardObj.blocked_by -eq 'restricted_paid_route') "exit=$guardExit blocked=$($guardObj.blocked_by)"
Assert 'R07 restored policy reports vercel-1214 as a restricted match' ([string]$guardObj.restriction.match -eq 'vercel/deepseek/deepseek-v4.1-flash-1214' -and $guardObj.restriction.restricted -eq $true) "match=$($guardObj.restriction.match) restricted=$($guardObj.restriction.restricted)"

# --- R08: lifted policy allows the vercel route under budget (pre-restore baseline) ---
$liftedPolicyPath = Join-Path $work 'guard-lifted-policy.json'
[System.IO.File]::WriteAllText($liftedPolicyPath, $liftedPolicy)
$guardOut = (& $guardScript -Mode guard -Model 'vercel/deepseek/deepseek-v4.1-flash-1214#none' -PolicyPath $liftedPolicyPath -StatePath $guardState -DbPath $missingDb -LedgerPath $guardLedger -Json 2>&1 | Out-String).Trim()
$guardExit = $LASTEXITCODE
$guardObj = $guardOut | ConvertFrom-Json
Assert 'R08 lifted policy still allows vercel-1214 under budget (baseline)' ($guardExit -eq 0 -and $guardObj.allowed -eq $true -and $guardObj.restriction.restricted -eq $false) "exit=$guardExit allowed=$($guardObj.allowed) restricted=$($guardObj.restriction.restricted)"

# --- R09: shipped policy is currently the LIFTED (temporary) state ---
# Restore is owner-triggered later; this task must NOT have invoked it.
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$shippedPolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json'
$shipped = Get-Content -LiteralPath $shippedPolicyPath -Raw | ConvertFrom-Json
$shippedRestricted = @($shipped.restricted_paid_models)
$shippedExempt = @($shipped.budget_exempt_models)
Assert 'R09 shipped policy is still the temporary lifted state (vercel-1214 exempt, not restricted)' ((-not ($shippedRestricted -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) -and ($shippedExempt -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "restricted=$($shippedRestricted -join ',') exempt=$($shippedExempt -join ',')"
Assert 'R09 shipped policy notes still mark the lift TEMPORARY' ([string]$shipped.notes -match 'TEMPORARY \(owner directive 2026-12-31')
Assert 'R09 shipped policy notes do not yet carry the RESTORED marker' (-not ([string]$shipped.notes -match 'RESTORED \(T1138'))
$selectText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'worker-model-select.ps1'))
$guardText = [System.IO.File]::ReadAllText($guardScript)
# Guard mentions the helper in a header comment only; neither script invokes it.
Assert 'R09 restore helper is never invoked by the guard or selector (owner-triggered only)' (-not ($guardText -match '&[^\r\n]*paid-routing-guard-lift-restore') -and -not ($selectText -match 'paid-routing-guard-lift-restore'))

# cleanup
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host ("PASS={0} FAIL={1}" -f $pass, $fail)
if ($fail -gt 0) { exit 1 } else { exit 0 }
