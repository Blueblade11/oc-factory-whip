# T1184 - open PR triage queue

- Repo: `Blueblade11/oc-factory-whip`
- Snapshot captured (UTC): `2026-12-31T14:17:48Z`
- `main` at capture: `20a28d3d78e25eecc7d60d234a7cef4893069686`
- Open PRs: **38**
- Required check on `main`: `selftest` (strict branch protection: branches must be up to date)

## Summary

| Next action | PRs |
|---|---|
| fix red suite | 10 |
| update branch -> wait CI | 28 |

## Queue (sorted by PR number)

| PR | Branch / title | Head SHA | selftest @ head | mergeStateStatus | mergeable | Conflict | Next action | Detail |
|---|---|---|---|---|---|---|---|---|
| #1150 | `worktree-implementer-xlcyef` - T1130(#1133): archive older PROJECT_STATE blockers + docs-lin... | `d5c528298dfb8fd2329aaaccdbf91f3327e4e47b` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@605s |
| #1156 | `worktree-implementer-3a7d3b` - T1137(#1035): refresh root README + zero-inference README dri... | `081f6b8f843d379f36774980aaa197c9516e544c` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1157 | `worktree-implementer-sf64zv` - T1138(#1148): deterministic issue+history search before creat... | `faf94276cc9b8be0b0bf1979cdbba9351caecf4d` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1158 | `worktree-implementer-adfw74` - T1139(#1151): de-flake T-17a/T-17a2 concurrent-claim selftest... | `637f4cda4f1ddb7ef17fe8e29533b8ea9cea6e97` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@606s |
| #1165 | `worktree-implementer-jgdsls` - T1141(#1161): deterministic shell-command preflight guard + o... | `de31700d23b3c0ed8688eff11faa9b8988541100` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1166 | `worktree-implementer-hctac3` - T372(#459): document optional local pre-commit syntax guard | `17661ea3fa68f27d8f05972015ba62f0756dce20` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@607s |
| #1167 | `worktree-implementer-h2ib58` - T387(#477): acyclic requires-graph + canonical single-ownersh... | `f626fb890d05daabf573f05dd8d126699142566e` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1168 | `worktree-implementer-fcyrpt` - T986(#953): pre-push PII/secret diff scanner + hook + CI mirror | `f670718d7ebde2358a93a553846a929d0070f746` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1169 | `worktree-implementer-khufga` - T980(#945): fail-closed board-write guard for linked git work... | `6ceee99263dfe660ee5bbda327a34098990051e6` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@606s |
| #1170 | `worktree-implementer-hhc58k` - T458(#586): port compact verb to canonical factory-core engine | `7fe3154fb6a4fb0fd1de6a65f787e60151ce9db6` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@607s |
| #1171 | `worktree-implementer-7ajwyn` - T580(#764): non-blocking local-preprocess + bounded-report ve... | `2ba47cccdaa3d06ca583e7ce0c252b88f4ba00c3` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@606s |
| #1172 | `worktree-general-gy588p` - Swarm throughput: continuous queue + merge-queue helper | `a77e25157b1a71e58a0a7ee648ec6e5d31ca5e15` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1174 | `worktree-implementer-3e2m67` - T1109(#1085): correct D-236/D-238/D-234 decision label drift ... | `d21cd2825965ad895550bcc6b8ebe460543754e1` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1175 | `worktree-implementer-t9fsv8` - T405(#497): optional read-only process/session enrichment in ... | `d94376431fa607e1b7bd9da746bb2df2815f3a64` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1177 | `worktree-implementer-tfn2qq` - T360(#441): retarget host-specific test fixtures to host prof... | `bb8dc0d644ce717663fccddf95f5ee3d95e4c0ba` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1178 | `worktree-implementer-lti3f0` - T1115(#1098): fail-closed per-agent model-pin guard + owner-a... | `434d7475b84e45d7484397a55329e4b779f30100` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Dispatch suites (PowerShell 7)=failure@16s, Targeted tool suites=failure@82s |
| #1181 | `worktree-implementer-fff1lv` - T1114(#1097): shared paid-spend ledger lib + lock/drop dedupe... | `1c686c12d90ea52270d0f0b7bbca4e0b649275b7` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Targeted tool suites=failure@1589s |
| #1182 | `worktree-implementer-z2wzqv` - T1108(#1084): wire ZDR/high-privacy + role-pool enforcement i... | `b434101d094cf076d1f264fabba1d7954ae621ab` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1183 | `worktree-implementer-f4kwde` - T1116(#1099): fail-closed dispatch-time model-ref validation ... | `a906202c68b37fb44a8632e0ec12644afa02f827` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Targeted tool suites=failure@1360s |
| #1184 | `worktree-implementer-v3bi5w` - T1006: lease quiescence predicate + consented atomic handoff | `8eac1028293bcaf6beffc0a49cb4ee8577eb4455` | completed/failure | BEHIND | MERGEABLE | no | fix red suite | red: Self-tests (PowerShell 7)=cancelled@604s |
| #1186 | `worktree-implementer-cklojp` - T1112(#1088): D-241 human-auth preamble lint + D-246 local-on... | `bc46214e282a0d00071e2c46d6f22613cbfcfad7` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1189 | `worktree-implementer-cd07ov` - T1136(#1146): direct S11 ASCII regression assertions for G7-e... | `44b8920e1b36a3bd173cc7f42c185dc37be0bd5f` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1191 | `worktree-implementer-78yqu4` - T1112(#1088) D-240 handoff: validated patch for tools/check.p... | `e945291d84042f4861549927c00295d3ad752832` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1192 | `worktree-general-mnm6eo` - Shift-left: deterministic idle-capacity guard + drain protocol | `4f3c706cd4eb81ec9ec6e28f1901ebb90ff6375d` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1193 | `worktree-implementer-lq9gyw` - T1084(#861): mechanical G7 changed-path routing in merge-read... | `b96a3dd7225a7724242e97e5a0cfff8e48200891` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1194 | `worktree-implementer-11eid8` - T1118: Defender guard Set-MpPreference exclusion + AMSI-safe ... | `9506314c14935ee8c4fe38206c7534538d58faa1` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1196 | `worktree-implementer-djhwbx` - T1143(#1190): rate-normalized T390 rollback thresholds + defa... | `ad977bd2f2153a7709aec3b447573a1516cad7da` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1197 | `worktree-implementer-pejgzg` - T1092(#1068): Invoke-PdgBaseline resolve <OutDir>/pdg.config.... | `20d4f84f56aa735233020c58402b1396f4791d0a` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1200 | `worktree-implementer-0a2mx1` - T986(#953): regression tests for reasoned PII allowlist + sta... | `aee72b830da950a55c9b750fb2bacdd54ac6815d` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1203 | `worktree-implementer-53k5v2` - T1114(#1097): land shared paid-spend ledger lib + audit FIXED... | `72ca3e7dcd77c0a9e1f1e403747a2e0c6bcdad0c` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1209 | `worktree-implementer-psv8jg` - T1148: correct stale evidence line pointers in policy-registr... | `190cbeeb9531b44cf614f8efb03a7eb88b59a6e1` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1212 | `worktree-implementer-ia5nj0` - T458(#586): port compact verb to canonical factory-core engine | `578c6ea4e44aeddca726de283b5a554b3c16415b` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1213 | `worktree-general-9otqmg` - T1144(#1207): WSL2 self-hosted CI runners evaluation (NO-GO +... | `66b00e5d913f691373fed6ab90f11aa64cec537e` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1214 | `worktree-implementer-oa38wg` - T1156: prove swarm-idle-guard derives slots from MaxParallel=40 | `7eb5115645dde5fbe5568da9ca841d704232bd59` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1215 | `worktree-implementer-f8cx32` - T1157: contract test against hardcoded cap-20 dispatch ceilings | `450f76e57e1739cfbf4c0a4d5423fa3bc140d1cf` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1216 | `worktree-implementer-9m2hcw` - T1107(#1083): enforce D-249 local cap x2 without throttling r... | `76c83358079bc9139fb607b40fce8f8defaafb1e` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1218 | `worktree-implementer-hvh2r3` - T1181: deterministic exact-head selftest verifier (pr-head-se... | `92d1d8360974266fe8404d40059b53daa2f20a91` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |
| #1219 | `worktree-implementer-uncter` - T1178: deterministic zero-token CI preflight compliance guard | `71214e9a38b3dd3509be1025e37b3ad2231f4308` | completed/success | BEHIND | MERGEABLE | no | update branch -> wait CI | selftest green but branch behind main (strict required checks block merge) |

Verdicts are read from the exact head SHA check-runs (`name=selftest`, `head_sha=headRefOid`).
`update branch -> wait CI` is the BEHIND variant of the CI path: with strict required checks the
branch must be brought up to date with `main` before `selftest` can pass on the merge commit.
Red check durations (`@Ns`) come from check-run started_at/completed_at; "Self-tests (PowerShell 7)=cancelled@~605s"
is the 10-minute job timeout.

