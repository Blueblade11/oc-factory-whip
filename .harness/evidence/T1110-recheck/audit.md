# T1110 (#1086) independent second-angle drift-guard recheck

- **Base:** `origin/main` @ `9086dfc1`
- **Scope:** verify the already-merged T1110 policy/config drift guard (PR #1179, commit `71037f03`) still covers D-233/D-234/D-237/D-242/D-247 and was not made stale by the later routing/lift changes (#1135 vercel-1214 lift, #1153 peak target).
- **Verdict: PASS** - every regression class in issue #1086 has a present, non-stale, deterministic assertion; no minimal addition was required (no duplicate of T1106/#1082 hy4-flash guard).

## Assertion coverage on current origin/main

| Decision / fact | Shipped-tree assertions + mutation proofs (module `modules/factory-tools/tools/worker-model-allocation-tests.ps1`) |
|---|---|
| D-233 qwen4 15:1 limits | `Get-ModelLimitPolicyViolations` + lines 1093/1095 (262144/245760/16384 on `basalt/qwen4-*`, input=output*15, in+out=context); mutations lines 1122 (old input 262144) and 1126 (old output 65536) caught. Golden baseline limits derive from `config/profiles/legacy-basalt.json` and are pinned equal by `tests/profiles/profile-render-tests.ps1` D1. |
| D-237 no cloud context caps | lines 1106 (legacy-basalt), 1116 (both templates), 1130 mutation (cloud `deepseek` cap detected); local basalt limits remain checked. |
| D-234 llama-local opt-in only | lines 1149 (`gpu_local` flags), 1150 (no llama in FREE/CHEAP), 1154 (no llama-swap auto-start), 1193/1196 (default depth1/depth2 chains exclude llama-local), 1198 (`-AllowLocalGpu` opt-in includes), 1214 mutation (clearing `gpu_local` leaks llama into default chain). |
| D-242 registry-driven chains | lines 1192/1193/1196 (lead + depth1/depth2 chains from shipped registry), 1221 mutation (removing `lead` falls back to FREE rotation, not hardcoded). |
| D-247 obsolete qwen4-workers + ZDR amendment | lines 1134/1135 (quarantined, reason cites D-247/OBSOLETE/2026-12-30), 1137 (absent from every bucket), 1140/1142 (role pool), 1144 (non-ZDR never flagged), 1194 (absent from selector chain/candidates), 1207 mutation (re-added entry quarantined out). |
| Registry/doc agreement | lines 1158/1159 (worker-models README lead + no qwen4-workers), 1161/1162 (allocation doc role pool + qwen4-local/llama-local). |

## Recent-change checks

- **#1135 vercel-1214 lift:** T1110/T576 exact chains (lines 683/724/1193/1196/1198) include `vercel/deepseek/deepseek-v4.1-flash-1214#none`; T1129 assertions (lines 1229-1232, 1278-1294) pin the lifted policy (`budget_exempt_models` = vercel-1214 only, `commandcode/...-flash-fast` still restricted, vercel bypasses peak gate). No stale assertion.
- **#1153 peak target:** repo switcher default is `vercel/deepseek/deepseek-v4.1-flash-1214` (`set-time-routed-model.ps1:143`); `tools/model-schedule-peak-target-drift-check-tests.ps1` T09 (lines 144/156/159) pins the repo peak target and off-peak default, plus T01-T08 drift/PASS cases. No stale assertion.

## Exercised (outputs redirected; summaries)

- `modules/factory-tools/tools/worker-model-allocation-tests.ps1` -> `PASS=441 FAIL=0`
- `tools/model-drift-guard-tests.ps1` -> `pass=30 fail=0`
- `tools/model-schedule-peak-target-drift-check-tests.ps1` -> `23 passed, 0 failed`
- `modules/factory-tools/tools/model-schedule/set-time-routed-model-tests.ps1` -> `68 passed, 0 failed`
- `tests/profiles/profile-render-tests.ps1` -> `78 passed, 0 failed`
- `tools/role-model-pool-tests.ps1` -> `68 passed, 0 failed`
- `tools/root-module-drift-guard.ps1` -> `OK (0 errors)`
- `tools/factory-modules.ps1 verify` -> `PASS: 9 module(s) verified`
- `tools/syntax-guard-tests.ps1` -> `86 passed, 0 failed`

## Residual observations (non-blocking, outside T1110 decision-fact guard)

No T1110 assertion is missing for the five decision facts; recorded for the documenter (prose drift only, authoritative config/tests are green):

- `docs/workflow/worker-model-allocation.md` peak/paid-routing prose ("DeepSeek is never used during peak", restricted-defaults list naming `vercel/...-1214`) predates the temporary #1135 lift/vercel bypass; shipped `paid-routing-policy.json` + T1129 are authoritative.
- `docs/workflow/agent-orchestration-policy.md:59,62` still says `llama-local/qwen3.5-4b` is in no dispatch chain and lists `hy4-flash#none` in the role pool, while the registry ships GPU-local opt-in llama-local and `role-model-pool.json` removed hy4-flash (T1106/T1110 registry + selector assertions are authoritative).

No action taken here: T1110 scope is the deterministic decision-fact drift guard; these are global workflow-doc edits owned by the documenter.
