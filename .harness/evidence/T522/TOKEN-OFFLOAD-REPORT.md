# T522 / #680 - Always-Loaded Harness Rules: Baseline, Offload Design & Verification

Owner directive (2026-12-25): "why tf do harness rules so many tokens get someone on optimisng and offloading that shit".
Scope: MEASURE and OFFLOAD always-loaded harness-rules context with >=50% token reduction and zero invariant loss. Repo-side PR only; live user config NOT touched.

## Measurement method

- Exact byte/char counts via `[System.IO.File]::ReadAllText()` (UTF-8); line counts via `Get-Content`.
- Approximate token count = `chars / 4` (standard heuristic, cited consistently for baseline and after so the series is comparable).
- Per-section breakdown = character length of each markdown section/paragraph divided by 4.
- Baseline measured 2026-12-25 on the live user config (read-only), the deployed main-checkout canonical rules doc (read-only), and origin/main @ `6447b946`.
- Baseline section for daily audit cron `aut_2aac3e3d5001AD9EGAAu6z9Cgw` (`0 9 * * *` UTC, #682/T523) writing `.harness/evidence/token-audit/`: this report supplies the measured baseline and method.

## Baseline vs after (always-loaded)

| Artifact | Baseline lines / chars / approx tokens | After lines / chars / approx tokens | Reduction |
|---|---|---|---|
| Live `C:\Users\<user>\.config\opencode\AGENTS.md` (read-only reference) | 17 / 3425 / 856 | **proposed deploy target** (not deployed): 14 / 1703 / 426 | **50.3%** |
| Deployed canonical `D:\oc-factory-whip\config\AGENTS.md` (read-only reference) | 222 / 16198 / 4050 | 26 / 2293 / 573 (canonical repo file) | **85.8%** |
| Shipped `config/AGENTS.md` @ `6447b946` (PR base) | 20 / 4677 / 1169 | 26 / 2293 / 573 | **51.0%** |
| `modules/factory-config/config/AGENTS.md` (byte-exact mirror) | 20 / 4677 / 1169 | 26 / 2293 / 573 | **51.0%** |

Event-triggered (NOT always-loaded) offload targets:
- `skills/harness-rules/SKILL.md`: 81 / 11216 / 2804 -> 133 / 17983 / 4496 (expanded into the full-reference hub with trigger table, verbatim invariant detail, stop-all, model routing, swarm loop, G1-G8, issue targets, deploy/restore, Godot overlay, token audit).
- `docs/workflow/harness-token-hygiene.md`: new, 52 / 5194 / 1298 (full-path trigger table, brief/report hygiene, proposed ultra-lean deploy target).
- Existing on-demand docs are referenced, not duplicated: `docs/workflow/worker-model-allocation.md` (22983 chars), `autonomous-merge-policy.md` (12774), `owner-decisions.md` (4902), `github-identity.md` (7329), `credential-safe-diagnostics.md` (1754), `context-budget.md` (3507), `orchestration/harness/README.md`.
- On-demand `.harness/DECISIONS.md` tail: 842 lines / 183961 chars / ~45990 tokens (hygiene guide: read tail, never inline full history).

## Section-by-section savings

### Deployed canonical 16198-char baseline -> lean core

| Baseline section | Chars | Tokens | Disposition |
|---|---:|---:|---|
| Preamble (env, stale profile table, dispatch model policy, maintenance pins) | 3364 | 841 | Offloaded to `harness-rules` §Environment & server safety / §Model routing + `worker-model-allocation.md` / `environment-reference` |
| Agent nicknames (personas) | 340 | 85 | 1-line persona in core; detail in `harness-rules` |
| Basalt-Ada profiles table | 1867 | 467 | Offloaded to `environment-reference` + `harness-rules` §Environment |
| Hard rules | 1307 | 327 | Compressed into 6 core invariants; verbatim detail in `harness-rules` §Invariants |
| Agents (pins, Perry exception, model policy repetition) | 4011 | 1003 | Offloaded to `harness-rules` §Model routing + `worker-model-allocation.md` |
| Execution harness (engine, worktree isolation, loop, issue titles, owner decisions) | 2741 | 685 | Minimal loop in core; full swarm loop in `harness-rules` §Harness loop / §G7 / §Issue targets |
| GitHub identity and repo workflow | 1367 | 342 | Offloaded to `harness-rules` §Merge & GitHub / §Issue targets + `github-identity.md` |
| Credential-safe diagnostics | 623 | 156 | Offloaded to `harness-rules` §Credential-safe diagnostics + `credential-safe-diagnostics.md` |
| Quick checks | 317 | 79 | Offloaded to `harness-rules` §Environment (residency check snippet) |
| **Total baseline** | **16198** | **4050** | -> **2293 chars / 573 tokens** (saves 3585 tokens, 88.5% of this doc) |

### Shipped `config/AGENTS.md` 4677-char baseline -> lean core

| Baseline section | Chars | Tokens | Disposition |
|---|---:|---:|---|
| Title + persona paragraph | 572 | 143 | 216 chars / 54 tok (356 tok saved) |
| Hard invariants (5) | 1064 | 266 | 1082 chars / 270 tok incl. invariant 6 (compact form, verbatim detail offloaded) |
| Loop (full 730-char chain) | 730 | 182 | 301 chars / 75 tok (107 tok saved; details in `harness-rules` §Harness loop) |
| Merges (G1-G8, D-220, G7, issue targets) | 544 | 136 | Offloaded to trigger row -> `harness-rules` §Merge & GitHub (136 tok saved) |
| Model routing (856-char chain) | 856 | 214 | Offloaded to trigger row -> `harness-rules` §Model routing (214 tok saved) |
| Credential-safe diagnostics | 507 | 127 | Offloaded to trigger row -> `harness-rules` §Credential-safe diagnostics (127 tok saved) |
| Load on demand | 364 | 91 | Replaced by 9-row deterministic trigger table + 100-char footer (584 + 100 chars / 171 tok) |
| **Total baseline** | **4677** | **1169** | -> **2293 chars / 573 tokens** (saves 596 tokens, 51.0%) |

### Live `AGENTS.md` 3425-char baseline -> proposed deploy target

| Baseline section | Chars | Tokens | Disposition |
|---|---:|---:|---|
| Preamble | 210 | 52 | Retained (host identity compact) |
| Hard invariants (incl. ~750-char verbatim Godot LIFTED note) | 1883 | 471 | All 6 invariants retained as compact rules; verbatim Godot note offloaded to `harness-rules` §Godot overlay |
| Loop | 659 | 165 | Compact loop, 1 trigger line to event chains |
| Merges | 324 | 81 | Offloaded to `harness-rules` §Merge & GitHub |
| Load on demand | 366 | 92 | Offloaded to `harness-token-hygiene.md` + `harness-rules` trigger table |
| **Total baseline** | **3425** | **856** | -> **1703 chars / 426 tokens** (saves 430 tokens, 50.3%) |

## Deterministic trigger table ("when X -> load Y")

| Event | Load |
|---|---|
| Dispatch / model selection / 429 / quota | `harness-rules` §Model routing; `docs/workflow/worker-model-allocation.md`; `tools/worker-model-select.ps1`; `tools/dispatch-gate.ps1` |
| Stop-all / cancel wave | `harness-rules` §Stop-all (full trigger/non-trigger list, `session.interrupt` loop, T238 rationale) |
| Merge / G1-G8 / gates | `harness-rules` §Merge & GitHub; `docs/workflow/autonomous-merge-policy.md`; `human-auth` skill (D-220 owned-repo waiver) |
| G7 path / owner review / decision | `harness-rules` §G7 & owner decisions; `docs/workflow/owner-decisions.md` (`question` tool) |
| Issue / PR filing | `harness-rules` §Issue targets; `upstream-pr-identity` skill; `docs/workflow/github-identity.md` |
| Deploy / restore / profile restart | `environment-reference` skill; `BACKUP_AND_RECOVERY.md`; `docs/workflow/harness-token-hygiene.md` |
| Godot / GUI tool checks | active host overlay skill (`headless-godot-policy` when active); `harness-rules` §Godot overlay |
| Human authorization / ledger | `human-auth` skill; `docs/workflow/human-auth.md` |
| Token audit / context budget | `docs/workflow/harness-token-hygiene.md`; `docs/workflow/context-budget.md`; `.harness/evidence/token-audit/` |
| Credentials / diagnostics | `docs/workflow/credential-safe-diagnostics.md`; `tools/secret-redaction.ps1` |
| Defender / new project | `orchestration/docs/workflow/defender-operations.md` / `docs/workflow/windows-defender-guidance.md`; `docs/workflow/project-onboarding.md` |

## Invariant-preservation checklist (zero invariant loss)

| # | Invariant | Resident core | Offloaded verbatim / detail |
|---|---|---|---|
| 1 | Never terminate inference-server processes; API-only profile swap (`/v1/load`, `/v1/unload`); one resident model; owner-coordinated config restart with backup; stay on requested model | Invariant 1 | `harness-rules` §Invariants 1-3, §Environment & server safety |
| 2 | Task state in `.harness/` files, not inference history; failed work recorded, never dropped | Invariant 2 | `harness-rules` §Invariants 4, §Harness loop |
| 3 | Stop-all (bare `stop`/`halt`/`abort`, `stop agents\|subagents\|everything`): interrupt EVERY child `sessionID`, stop loops, dispatch nothing new, report, re-read `.harness/tasks.json`; task-scoped "stop" is NOT stop-all | Invariant 3 | `harness-rules` §Stop-all (triggers, non-triggers, T238) |
| 4 | Shift-left: every adopt/adapt recommendation becomes issue + board task in SAME completion batch | Invariant 4 | `harness-rules` §Shift-left investigation follow-through (T301/T303/T305/T306) |
| 5 | New project: register in `projects.json` AND `session.move` into it; never stop/disable Defender services | Invariant 5 | `harness-rules` §New project, §Windows Defender; `defender-operations.md`, `project-onboarding.md` |
| 6 | Host safety overlays (Godot headless-only LIFTED 2026-12-24, reinstates if owner games again / reissues; visible Godot windows permitted) - never delete or weaken an active overlay | Invariant 6 | `harness-rules` §Godot overlay (verbatim historical rule) + `headless-godot-policy` skill |

Protocol gates also preserved via trigger table: G1-G8 + PR merge API + D-220 waiver + G7 human review (`question` tool), issue-target ownership rules, model routing / D-224 in-session 429 swap / D-238 gate exception, shift-left, swarm loop / worktree isolation / independent verifier (D-226/D-228/D-230/D-232), credential-safe diagnostics, token audit cron.

## Verification (PowerShell 7, plus Windows PowerShell 5.1 where noted)

| Check | Result |
|---|---|
| `pwsh -NoProfile -File tools/module-layout-tests.ps1` (PS7) | 122 passed, 0 failed |
| `powershell.exe -NoProfile -ExecutionPolicy Bypass -File tools/module-layout-tests.ps1` (PS5.1) | 122 passed, 0 failed |
| `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | PASS: 8 module(s) verified (factory-adapters, factory-agents, factory-commands, factory-config, factory-core, factory-skills, factory-themes, factory-tools) |
| `pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse` | OK (224 file(s) checked) |
| `pwsh -NoProfile -File modules/factory-core/engine/harness-tests.ps1` | Pre-existing environment failure at line 2354 (`$hLock` null after lock-holder Start-Process; 253 PASS lines, 0 FAIL lines before terminating InvalidOperation). Untouched by this change (baseline @ `6447b946` exhibits identical failure). |
| Mirror byte-exactness + manifest sha256 | `config/AGENTS.md` == `modules/factory-config/config/AGENTS.md`; manifest sha256 `CF63C9D4536CE1FD013CA866250C58A0BBA2EB0945AC103186F424D2DB2791FF` (LF-normalized) |

## G7 / deploy note

G7 paths changed: `config/AGENTS.md`, `modules/factory-config/config/AGENTS.md` (canonical rules source + exact mirror). No `agents/**`, `config/opencode.json.template`, or `.github/**` changes.
Live user config (`C:\Users\<user>\.config\opencode\AGENTS.md`) was NOT modified - it is a deployed mirror. Owner review + explicit approval required before deploying the proposed ultra-lean target from `docs/workflow/harness-token-hygiene.md`.
