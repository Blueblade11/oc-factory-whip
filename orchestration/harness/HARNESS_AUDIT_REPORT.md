# HARNESS AUDIT REPORT — OpenCode Workload Harness
**Date:** 2026-12-14 · **Auditor:** Oscar (orchestrator) + independent verifier subagent
**Scope:** full audit of the workload harness — design inspection, live behavioural testing, defect fixing, final verification.
**Supersedes:** the 2026-12-13 pre-upgrade audit (archived at `docs/reports/HARNESS_AUDIT_REPORT-20261213-pre-upgrade.md`).
**Post-audit update (2026-12-14, admin reconciliation):** issue #2 (compaction P0) CLOSED — root cause fixed (output cap 32768→65536, verified W001/W006), reopen only on new failure signature; issue #1 (Vice) CLOSED — DO NOT PROCEED accepted (D-009); issue #8 (lightweight workers) CLOSED — findings accepted. This snapshot is otherwise historical; see OSCAR_STATUS.md and docs/DECISIONS.md D-008/D-009 for current state.

---

## A. Executive Summary

**The harness operates according to its intended design.** Verdict based on executed evidence, not configuration inspection:

- **75/75 engine self-tests pass on both PowerShell 5.1 and PowerShell 7** (independently re-run by a verifier subagent, exit 0 both editions).
- **Live lifecycle audit** in an isolated sandbox (`D:\harness-audit-sandbox`): all 10 required scenarios executed; 9 PASS outright, 1 (model unavailability) PASS via simulated health-gate testing with the real-server variant explicitly UNVERIFIED (terminating Basalt-Ada is prohibited by hard rules).
- **Delegated worker execution** was tested with a real implementer subagent: it claimed, started, implemented, tested and handed off T001 without self-verifying; the orchestrator independently re-ran its tests (4/4 PASS) and probed the acceptance criteria directly before completing the task.
- **Model routing verified live:** Basalt-Ada endpoint up, `swift-qwen4` resident, inference returns expected content; every agent resolves to `basalt/swift-qwen4`.
- **No new confirmed defects** were found in this audit round. The defects found earlier on 2026-12-14 (non-atomic state writes, no stale recovery, PS 5.1 incompatibilities incl. a hashtable sort-order bug making dispatch non-deterministic on 5.1) were fixed and retested in the same session (§G).

Remaining limitations are listed honestly in §H (simulated-only build/runtime stages, PID-reuse risk in reap, unresolved compaction root cause, one repo-drift file).

---

## B. Architecture and Directory Structure

Three-layer design (verified against actual files):

1. **Engine layer** — `orchestration/harness/harness.ps1`: deterministic single-file PowerShell task-board state machine. State per project in `<project>\.harness\` (`tasks.json` authority, append-only `journal.jsonl`, `evidence\`), plus engine-rendered `TASKS.md` / `PROJECT_STATE.md` / `DELIVERABLES.md`.
2. **Agent layer** — `agents/*.md` (orchestrator primary; implementer / verifier / documenter subagents; platform agents build/plan/general/explore). All on `basalt/swift-qwen4`.
3. **Operations layer** — `tools/` (bootstrap, doctor, backup, restore), `config/` (templates), `docs/` (decisions, reports, inventory), plus the retired multi-model stack preserved immutably under `orchestration/retired/`.

```
D:\opencode-harness\                      (canonical repo; live deploy = ~/.config/opencode)
├── orchestration\
│   ├── harness\
│   │   ├── harness.ps1                   engine: task board, lifecycle, gating, reap, health admission
│   │   ├── harness-tests.ps1             75 deterministic assertions (PS 5.1 + 7)
│   │   ├── README.md                     protocol + reliability features
│   │   ├── HARNESS_AUDIT_REPORT.md       this report
│   │   ├── templates\                    PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG seeds + task-brief
│   │   └── selftest-results\             recorded self-test runs
│   ├── README.md                         orchestration overview + retirement record
│   └── retired\                          immutable multi-model stack history (agents/scripts/registry)
├── agents\                               orchestrator, implementer, verifier, documenter (model-pinned)
├── config\
│   ├── AGENTS.md                         machine-local agent instructions (committed as documentation)
│   ├── opencode.json.template            portable config template (no secrets)
│   └── local\README.md                   placeholder table for machine-specific values
├── tools\
│   ├── bootstrap.ps1                     new-machine deployment (DryRun, never clobbers)
│   ├── doctor.ps1                        health/drift checks (-SelfTest, -CompareLive)
│   ├── backup.ps1 / restore.ps1          secret-safe state backup/restore (hash-idempotent)
├── docs\
│   ├── DECISIONS.md                      D-001..D-007 (append-only)
│   ├── SANDBOX_INVENTORY.md              D:\ sandbox inventory + executed cleanup record
│   ├── ISSUE_POLICY.md
│   ├── features\vice-orchestrator.md     deferred two-tier orchestration spec (issue #1, task V001)
│   └── reports\                          archived completion/audit reports (6 files)
├── .harness\                             this project's own task board (gitignored state)
├── README.md / ARCHITECTURE.md / INSTALLATION.md / MIGRATION.md /
│   BACKUP_AND_RECOVERY.md / DEPENDENCIES.md / SECURITY.md / CONTRIBUTING.md
└── .gitignore                            excludes state/secrets/models/worktrees
```

Live deployment (`C:\Users\<user>\.config\opencode\`): `opencode.json` (config, gitignored secrets), `AGENTS.md`, `agents\*.md`, `orchestration\harness\*` (SHA256-identical to repo for engine/tests/README), `orchestration\state\` + `retired\` (historical), `backups\`. **Drift noted:** live `orchestration\harness\SKILLS.md` (skills-system reference, authored 2026-12-14 from the skills project's evidence) exists only live — recommend committing it to the repo (§J).

---

## C. Component Verification

| Component | Intended responsibility | Test performed | Result |
|---|---|---|---|
| `init` / state seeding | create `.harness`, templates, maxParallel | T-01a..f (both editions) | **PASS** |
| `add` / validation | ids, deps, verify stages, files | T-02a..e | **PASS** |
| Dependency scheduling | Pending→Ready on dep completion; blocked otherwise | T-02d/e, T-03j, sandbox T002 | **PASS** |
| Lifecycle gating | claim→start→impl-done→verify→complete order enforced | T-03a..k, verifier negative test F | **PASS** |
| File-claim conflicts | overlapping claims refused between in-flight tasks | T-06a..e | **PASS** |
| Parallelism budget | maxParallel slots; excess queued | T-07a/b, sandbox `next` | **PASS** |
| Verification gating | complete refused w/o all declared stages; skip needs note | T-04a..c, F | **PASS** |
| Retry / escalation | attempts counted; limit→Blocked | T-04f..i, T-05a..c, sandbox T004 | **PASS** |
| Stale recovery (`reap`) | pid-liveness + threshold; idempotent; never completes | T-11a..j, T-12a/b | **PASS** |
| Health-aware admission | probe gate, refuse/queue, failOpen warn | T-13a..d (live listeners) | **PASS** |
| Atomic state writes | temp+rename; corruption error | T-10a..c | **PASS** |
| Journal durability | append-only audit of every command | T-09e (14+ entries), sandbox (28+) | **PASS** |
| Reporting | TASKS/PROJECT_STATE/DELIVERABLES render | T-09a..d | **PASS** |
| Cross-process resume | state survives process death | T-09f, sandbox fresh-process reads | **PASS** |
| Model routing | all agents → `basalt/swift-qwen4` | config inspection + live `/v1/models` + inference probe | **PASS** |
| Delegated worker execution | subagent runs task, hands off, no self-verify | live sandbox T001 via implementer subagent | **PASS** |
| Worktree isolation | coding subagents get own worktree | observed `implementer-krkiro` worktree this audit | **PASS** |
| DR tooling | bootstrap/doctor/backup/restore | subagent-tested PS5.1+7 (T005, merge 877612b) | **PASS** |
| Build/runtime stages (4/5) vs live workloads | real build/runtime verification | sandbox only; live-model variants not exercised | **UNVERIFIED** (§H) |

---

## D. Execution Lifecycle (task journey, as verified)

1. **Authoring** — orchestrator `add`s tasks (title, deps, priority, files, verify stages) → `Pending`, auto-promoted to `Ready` when deps Completed (`sync`/`next`/`list` all reconcile).
2. **Discovery** — `next` returns Ready tasks sorted deterministically (priority, id), filtered by free slots (`maxParallel` − in-flight) and file-claim conflicts; opt-in health gate may pause dispatch and queue work.
3. **Claim** — `claim -Id -Agent [-WorkerPid]` → `Assigned`; conflict-checked; journalled.
4. **Execution** — `start` → `InProgress`; the agent (subagent brief from `templates/task-brief.md`) implements within claimed files.
5. **Handoff** — `impl-done` → `AwaitingVerification`; claims released. Worker never self-verifies.
6. **Independent verification** — verifier records each declared stage (`verify -Stage 1..6 -Result pass|fail|skip [-Note] [-Evidence]`); `fail` → `Failed` + attempt++; all declared stages resolved → `Verified`.
7. **Completion** — `complete` (gated on `Verified`) → `Completed`; deliverables recorded; dependents released immediately.
8. **Failure path** — `fail`/verify-fail → `Failed`; `reopen` → `Ready` with cleared verification; attempt limit → `Blocked` escalation (re-strategise or user).
9. **Recovery path** — abandoned claims found by `reap` (dead worker pid, or age ≥ threshold without pid) → requeued `Ready`, history preserved.
10. **Reporting** — `report` renders TASKS/PROJECT_STATE/DELIVERABLES; every step is an append-only `journal.jsonl` entry.

---

## E. Agent and Model Routing

- **Config:** top-level `model: basalt/swift-qwen4`; provider `basalt` → `http://127.0.0.1:8080/v1`, apiKey from `{file:.../api-key.txt}` (no plaintext secrets in repo). `qwen4-local` remains a registered selectable profile (not any agent's default since the 2026-12-13 Q4 swap). **Note:** this task brief said "Qwen4-local"; the enforced current architecture is `swift-qwen4` for every agent — documented as-is, no config changed.
- **Pinning:** `orchestrator` (primary), `implementer`, `verifier`, `documenter` pin `model: basalt/swift-qwen4` in frontmatter; `build/plan/general/explore` inherit the top-level default. No agent resolves elsewhere; no lightweight-model exceptions exist.
- **Step limits:** 500 (orchestrator/build/plan/general/explore), 300 (subagents) — generous, no premature-stop risk observed; workers completed briefs without limit errors.
- **Endpoint verification (live):** `GET /v1/models` → `swift-qwen4, qwen4-local`; `POST /v1/chat/completions` (model `swift-qwen4`) → exact expected content `HARNESS_AUDIT_OK`, response `model: swift-qwen4`.
- **Delegation:** orchestrator dispatches OpenCode subagents (depth 1 — subagents cannot spawn children); `implementer`/`general`/`build` run in isolated git worktrees (plugin `opencode-worktrees` v0.2.2); `verifier`/`documenter`/read-only agents are not isolated. Results return as the subagent's final report; the orchestrator reviews, re-verifies and integrates.

---

## F. Test Results

| Suite | Environment | Outcome | Evidence |
|---|---|---|---|
| Engine self-tests (75) | pwsh 7 | **75/75, exit 0** | orchestrator run + verifier re-run |
| Engine self-tests (75) | Windows PowerShell 5.1 | **75/75, exit 0** | verifier re-run (`-ExecutionPolicy Bypass`) |
| Live inference probe | Basalt-Ada | **PASS** (`HARNESS_AUDIT_OK`) | this audit, §E |
| Sandbox single task | `D:\harness-audit-sandbox` T003 | **Completed** | board + journal |
| Sandbox parallel/dep | T001+T003 vs T002 blocked | **PASS** | `next` outputs |
| Sandbox delegated worker | T001 via implementer subagent | **Completed** after independent re-verification (tests 4/4 re-run by verifier) | subagent report + this audit's re-run |
| Sandbox failure/retry | T004 fail→reopen→pass | **Completed**, attempts=1 recorded | board |
| Sandbox queue continuation | T002 released after T001 complete | **Ready → Completed** | board |
| Sandbox persistence | fresh-process reads mid-flight | **PASS** (T001 InProgress visible cross-process) | board |
| Health gate (unavailable model, simulated) | closed-port listener | refuse+queue / failOpen warn / 401=up | T-13a..d |
| Real-server unavailability | — | **UNVERIFIED** (stopping Basalt-Ada prohibited) | §H |

Sandbox workloads were fully isolated (standalone directory, no production files touched). The sandbox is retained as a second regression asset alongside `D:\harness-e2e-sandbox`.

---

## G. Defects and Corrections

**This audit round: no new confirmed defects.** Defects found and fixed earlier on 2026-12-14 (all retested 75/75 both editions, commit `c8348ea`, independently verified PASS):

| Defect | Root cause | Correction |
|---|---|---|
| Partial-write state corruption window | `Write-State` used direct `Set-Content` | temp file + atomic rename; clear corruption error (T-10) |
| No stale-claim recovery (limitation B) | `claimedAt` recorded, never reconciled | `claim -WorkerPid` + `reap` (pid-liveness authoritative; age fallback; idempotent; journalled) (T-11/12) |
| No service-awareness in admission (limitation A) | static `maxParallel` only | opt-in health probe gate on `next` (T-13) |
| Engine PS 7-only | `ConvertFrom-Json -AsHashtable` | 5.1 fallback converter; PS7 path untouched |
| **Non-deterministic dispatch order on PS 5.1** | `Sort-Object` misorders hashtables on 5.1 (found by test failure, not assumed) | PSCustomObject sort-key wrappers (deterministic both editions) |
| PS 5.1 parse failures | files lacked UTF-8 BOM (em-dash misparse) | BOM restored on both scripts |

---

## H. Remaining Risks / Unverified

1. **Verification stages 4/5 (build/runtime) against live model workloads** — exercised only via simulated sandboxes; live-model build/runtime verification remains unproven (recorded in D-007).
2. **Real model unavailability** — the health gate was tested against simulated listeners; taking Basalt-Ada down for a real test is prohibited by hard rules.
3. **`reap` PID-reuse risk** — a recycled pid could make a dead worker look alive (task held, not corrupted); age-threshold path covers no-pid claims. Accepted design (D-007).
4. **Health probe caching** — a stale `lastOk=true` can persist up to TTL (default 300 s) after a failure; conservative by design.
5. **Compaction P0** — summary-output-limit failures persist on very long sessions (both Qwen4 profiles); mitigation applied (buffer 30%, keep.tokens 15000) but root cause not established; GitHub issue pending (T010).
6. **Repo drift** — live `orchestration\harness\SKILLS.md` not in repo (recommend committing; §J).
7. **GitHub Projects board** — still blocked on `read:project` scope (human action); Issues + labels are the backlog meanwhile.

---

## I. Final Architecture (verified)

The tree in §B is the verified final state (repo `43c9746`+ this commit; live deploy hash-matched for engine/tests/README). Responsibilities: engine = sole task-state authority and dispatcher; agents = role-bounded executors on one model; tools = DR; docs = decisions/history; `.harness\` = per-project persistent state; retired = immutable history. No component duplicates another; no alternative models or backends exist anywhere in the live config.

---

## J. Recommendations (justified by findings only)

1. Commit live `SKILLS.md` into the repo (removes the only known drift).
2. File the compaction P0 GitHub issue with the gathered evidence (T010) — mitigation is in place but the root cause is open.
3. Optionally harden `reap` against PID reuse by recording process start-time alongside the pid (low priority; current behaviour fails safe by holding).
4. Extend `tools/doctor.ps1` with an optional Basalt-Ada reachability check (read-only `GET /v1/models`) so operators get the same health signal the engine's admission gate uses.
5. When a real build/runtime-capable project exists, run one live stages-4/5 verification to close §H.1.

---

*Report verified against final implementation at commit time; all claims above trace to executed commands recorded in §F or to the archived verifier evidence (`Temp\opencode\verify-harness-reliability\`).*

---

# FOLLOW-UP — Outstanding-Findings Resolution Round (2026-12-14, later same day)

This section resolves the open findings from the audit above (§G/§H/§J). The original
§A–J text is preserved unchanged as the historical record; each item below maps to the
finding it closes.

## FU.1 Original findings → root causes → corrections

| Finding (from §G/§H/§J) | Root cause (established, not assumed) | Correction | Commit |
|---|---|---|---|
| **Compaction P0** (§H.5, issue #2) — summary hits output token limit on very long sessions | The binding constraint is the **client-declared** `providers.basalt.models.*.limit.output = 32768`, not a server limit. `basalt_config.json` declares only `max-context: 262144`; a live probe confirmed the server accepts `max_tokens=65536`. Cascade: background summary fails → no held summary to swap → session grows → provider rejects request as too long → emergency compaction hits the same cap → `Failed to drain Session`. Zero successful compactions in the entire log window (14 bg failures, 3 post-failure replacements, 0 successes). A summarise-task probe (~4.2k-token prompt) produced a concise 232-token summary, finish=stop — **no systematic degeneration**; overflow is a function of the extreme summarise span legitimately needing a large budget. | Raised `limit.output` **32768 → 65536** for both `basalt` models in live `opencode.json` (backup `opencode.json.pre-outputlimit-fix.bak`; JSON validated; service hot-reloaded — `provider.updated`/`model.updated` log events; inference smoke OK). Safety margin: with `buffer 30%` compaction triggers at ~183.5k < provider-reject threshold 262144−65536 = ~196.6k, and prompt+max-summary-output fits the window. Earlier mitigation (`buffer 30%`, `keep.tokens 15000`) retained. Issue #2 updated with the full evidence chain; **kept OPEN** pending one live long-session confirmation (do-not-close-until-demonstrated rule). | config (live) |
| **`reap` PID-reuse risk** (§H.3, §J.3) | A recycled pid made a dead worker look alive; identity was unconfirmable. | `claim` now records `workerPidStart` (process start time) alongside the pid; `reap` verifies **pid + start time** before trusting liveness; legacy records with no start time are **held (fail-safe)**; reused-pid mismatch is requeued. New T-15 tests cover live-pid hold, start-time-mismatch requeue, legacy hold, missing-pid requeue, and reap idempotency. Tests also surfaced and fixed a **real PS 5.1 bug**: `[datetime]` cast mislabels a `'Z'`-suffixed ISO string as Local kind (8h skew → false reuse verdict); normalised to UTC before compare. | `a5c0d3f` |
| **doctor.ps1 reachability** (§J.4) | No service-health signal in doctor. | Added read-only `-CheckService`: probes `GET /v1/models`, distinguishes service-unreachable vs auth-rejected (401/403) vs healthy, reports resident models vs the configured default, prints actionable hints, and never loads/unloads/swaps. Tested healthy (exit 0, `swift-qwen4` resident) and unhealthy (refused port → UNREACHABLE; bad key → 401) **without disrupting the live service**. | `e63417f` |
| **SKILLS.md repo drift** (§H.6, §J.1) | Live-only doc. | Committed to repo; deployed == repo hash-verified. | `3f5811f` |
| **Stages 4/5 simulated-only** (§H.1, §J.5) | No build-capable target existed. | Built isolated `D:\harness-live-verify-sandbox` (Python 3.12 + pytest; dotnet has runtime but **no SDK**, node/gcc absent). Ran the **full live workflow**: delegated implementer → `impl-done` (no self-verify) → independent pytest **11/11**, `compileall` build **exit 0**, CLI runtime **exit 0** with independently re-derived counts → all declared stages recorded → `complete`. Evidence in `.harness\evidence\T-LV001\`. | `1500740` |

## FU.2 Regression results (post-correction)

| Suite | Environment | Outcome |
|---|---|---|
| Engine self-tests (now **81**, was 75) | PowerShell 7 | **81 passed, 0 failed, exit 0** |
| Engine self-tests (81) | Windows PowerShell 5.1 | **81 passed, 0 failed, exit 0** |
| doctor `-CheckService` healthy | live endpoint | exit 0, resident model reported |
| doctor `-CheckService` unhealthy | refused port / bad key | correctly classified, exit 1, service untouched |
| Compaction config | live | JSON valid, both models 65536, hot-reload + smoke OK |

## FU.3 Updated risk assessment (maps to §H)

- §H.1 stages 4/5 → **CLOSED** (FU.1, live workflow green with evidence).
- §H.3 reap PID reuse → **CLOSED** (identity verified; fail-safe; T-15).
- §H.5 compaction P0 → **MITIGATED at the demonstrated binding constraint**; issue #2 open pending one live long-session confirmation. Residual: if compaction still fails with 65k headroom, the cause is model-side verbosity at extreme spans (Basalt-Ada engine territory).
- §H.6 SKILLS.md drift → **CLOSED** (`3f5811f`).
- §H.2 real model unavailability → **unchanged** (stopping Basalt-Ada prohibited).
- §H.4 health-probe TTL cache → **unchanged** (conservative by design).
- §H.7 GitHub Projects board → **unchanged** (blocked on `read:project`, human action).

## FU.4 Remaining unverified scenarios

1. A genuine ~180k-token session compaction succeeding on this machine (synthetic reproduction impractical) — the 65k-cap fix is evidence-based but not yet exercised end-to-end.
2. Real Basalt-Ada unavailability/recovery (health gate tested against simulated listeners only).
3. Live stages 4/5 against a **model-generated** build artefact (the sandbox build/runtime is toolchain-driven, not model-inference-driven).

## FU.5 Deployment & commit status

- Repo `main`: `3f5811f` (SKILLS.md) → `a5c0d3f` (reap hardening) → `e63417f` (doctor) → `1500740` (live-verify readiness) → this report commit. Pushed to `origin/main`.
- **Deployment gap found by the independent verifier (its action item #1):** at verification time the live engine/tests were a stale pre-hardening build and `doctor.ps1` was undeployed. **Resolved:** the full `orchestration/harness` tree and `tools/` were deployed to `~/.config/opencode`, then hash-verified — **15 files identical, 0 mismatches**; `agents/` zero drift. Live engine now contains `workerPidStart` (reap hardening) and T-15 tests.
- Compaction output-limit fix applied live with backup (`opencode.json.pre-outputlimit-fix.bak`); diff vs backup = exactly the two `output` values.
- Note: an earlier FU.5 draft claimed "hash-matched" before the deploy ran; the verifier correctly flagged the contradiction. This section now reflects the post-deploy, hash-verified state.

## FU.6 Independent verification verdict

**Overall: PASS — 5/5 criteria** (verifier subagent, read-only; repo untouched by it).

1. Engine self-tests both editions: **81 passed, 0 failed, exit 0** (PS7 and PS5.1).
2. Code review of `a5c0d3f`: reap identity logic confirmed **fails safe** (unknown/legacy identity → hold; mismatch/absent pid → requeue); T-15 covers all 5 required cases; PS5.1 `[datetime]`-Kind fix present. Two low-severity observations, non-blocking: (a) a corrupt recorded start-time falls into the mismatch-requeue branch (requires external state corruption; harness always writes round-trippable `'o'`); (b) a pid existing but inaccessible to `Get-Process` is treated dead — pre-existing behaviour, not a regression.
3. `doctor.ps1 -CheckService`: source-confirmed read-only (only `GET /v1/models`; no write verbs); healthy run exit 0, `swift-qwen4` resident.
4. Config fix: parses; both models `output=65536`; backup diff = exactly two lines; no other drift.
5. Deployment: verifier observed the stale-live gap (→ resolved in FU.5); post-fix re-verification shows 0 drift.

