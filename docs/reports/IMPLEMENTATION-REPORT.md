# Implementation Report — OpenCode Project Execution Harness

**Date:** 2026-12-13 · **Model:** `basalt/swift-qwen4` exclusively (Basalt-Ada, single server) · **Status: COMPLETE — all acceptance criteria met (2 noted as mechanism-verified / not-live-exercised, see §7)**

---

## 1. Architecture implemented

A reusable, file-backed orchestration system with three layers:

1. **Engine** (`harness.ps1`) — deterministic task-board state machine per project
   (`<project>\.harness\`): `tasks.json` (source of truth), `journal.jsonl`
   (append-only audit trail), `evidence\<TASK>\` (verification evidence), and
   engine-rendered `TASKS.md` / `PROJECT_STATE.md` / `DELIVERABLES.md`.
   Agent-authored docs (`PROJECT.md`, `DECISIONS.md`, `TEST_RESULTS.md`,
   `CHANGELOG.md`) are seeded from templates and never clobbered.
2. **Agent layer** — one orchestrator (primary) coordinating specialised
   subagents, all on `basalt/swift-qwen4`:
   - `orchestrator` (adapted): plans, decomposes, dispatches, gates, integrates, escalates.
   - `implementer` (new): features, fixes, refactoring, debugging.
   - `verifier` (new): independent stages 1–6 with evidence; never fixes code.
   - `documenter` (new): evidence-only documentation.
   - Planning role = orchestrator + built-in `explore` (no redundant agent created).
   Built-in `build`/`plan`/`general`/`explore` untouched (inherit the top-level
   `basalt/swift-qwen4` default); fallback dispatch path when a dedicated agent
   is unavailable in a session.
3. **Protocol** (`orchestration\harness\README.md`) — the loop, dispatch rules,
   verification stages, conflict rules, safety rules, resume semantics.

Key constraint honoured: `experimental.subagent_depth = 1` — subagents cannot
spawn children, so every dispatch is a self-contained brief from the orchestrator.

## 2. Agents created / modified

| File | Change | Model |
|---|---|---|
| `~\.config\opencode\agents\orchestrator.md` | **modified** — added harness protocol section (original backed up) | pinned `basalt/swift-qwen4` |
| `~\.config\opencode\agents\implementer.md` | **created** | pinned `basalt/swift-qwen4` |
| `~\.config\opencode\agents\verifier.md` | **created** | pinned `basalt/swift-qwen4` |
| `~\.config\opencode\agents\documenter.md` | **created** | pinned `basalt/swift-qwen4` |

Registration verified live: `opencode reload` → probe → 5 real dispatches
(3× implementer, 2× verifier batches covering 4 verifications, 1× documenter)
all resolved and executed.

## 3. Configuration changes

- **`opencode.json`: NONE** — byte-identical to pre-work backup (hash-verified).
  Providers, models, permissions, plugins, MCP untouched.
- Docs updated: `~\.config\opencode\AGENTS.md` (harness section),
  `~\.config\opencode\orchestration\README.md` (pointer to active harness;
  retirement record preserved).
- Retired stack (`orchestration\retired\`, `orchestration\state\`) untouched
  (state last-write remains 2026-12-12).
- Backups: `~\.config\opencode\backups\harness-20261213\` (orchestrator.md,
  AGENTS.md, opencode.json originals).

## 4. Workload distribution mechanism

- Task record: id, description, expected outcome, acceptance criteria, agent,
  dependencies, priority, status, files-in-scope, verification stages,
  deliverables, attempt counter — all persisted.
- Statuses: Pending → Ready → Assigned → InProgress → AwaitingVerification →
  Verified → Completed; side states Blocked / Failed. Transitions enforced.
- Dependency graph: `Pending→Ready` auto-promotion when deps complete;
  completion immediately releases dependents.
- Concurrency: bounded `maxParallel` (default 3, per-project configurable);
  `next` returns only dependency-ready, conflict-free tasks within free slots.
- Conflict control: file-ownership claims (exact + directory-prefix overlap,
  separator-normalised) refuse overlapping claims between Assigned/InProgress
  tasks; `-Force` override is journaled.
- Commands: `init, add, list, next, claim, start, impl-done, verify, complete,
  fail, reopen, block, unblock, report, sync`.

## 5. Verification mechanisms

- Six stages (1 implementation, 2 static, 3 tests, 4 build, 5 runtime,
  6 independent review); each task declares applicable stages at `add` time.
- **Gating:** `complete` is refused unless the task is `Verified` (every
  declared stage resolved); `skip` requires written justification; failure
  verdicts flip the task to Failed and increment attempts.
- **Retry escalation:** reopen allowed below `maxAttempts` (3, clears prior
  verification records); at the limit the engine refuses and escalates to
  Blocked — no infinite loops.
- **Independence:** verifiers are separate agents from implementers and never
  fix code; evidence files land in `.harness\evidence\<TASK>\`; every mutation
  is journaled (`journal.jsonl`).
- **Integration:** dependency-ordered merging with re-verification of affected
  stages; destructive git operations remain behind the `ask` permission gate.

## 6. Tests executed and actual results

### Engine self-tests — `harness-tests.ps1`: **51/51 PASS** (exit 0)
Run 3× during development (each engine defect found → fixed → re-verified),
final run after last edit. Evidence: `orchestration\harness\selftest-results\20261213-100220-selftest.txt`.
Coverage: init/templating/idempotence; add/validation (dup ids, unknown deps);
full lifecycle; complete-before-verify refusal; undeclared-stage refusal;
skip-justification requirement; verify-fail→Failed+attempt counting; reopen
cycle; attempt-limit escalation→Blocked; claim conflicts (file, directory,
disjoint, release, -Force); maxParallel budget; dependency release; block/unblock;
report rendering (TASKS/PROJECT_STATE/DELIVERABLES); journal audit trail;
cross-process resume.

Defects found and fixed by the tests (recorded for honesty): `$Deps`/`$Files`
case-insensitive variable shadowing in `Add-Task`; PSCustomObject immutability
(moved to `ConvertFrom-Json -AsHashtable`); `Write-Host` vs output-stream
capture; path-separator mismatch in overlap check; `Format-Table` hashtable
rendering; dependency sync on completion; two string-interpolation bugs.

### End-to-end harness run — `D:\harness-e2e-sandbox`: **4/4 tasks Completed+Verified**
- **Parallel dispatch:** T001 (greet module+tests) and T002 (usage doc)
  dispatched concurrently — disjoint claims, zero conflicts.
- **Independent verification:** verifier agent ran stages with real commands
  (AST parse checks, full test suites, live cross-checks, critical review);
  12 evidence files under `.harness\evidence\`; verdicts recorded via engine.
- **Dependency ordering:** T003 (shared files with T001) stayed Pending until
  T001 Completed, then dispatched and verified (7/7 assertions + E2E check).
- **Failure recovery (live):** T004 fail(attempts=1/3) → reopen → re-execute
  → verify (stages 1,6) → complete; journal sequence validated by verifier.
- **Resume:** every engine command is a fresh process reading persisted state;
  the multi-turn session itself resumed repeatedly from disk state.
- **Documenter pass:** DECISIONS/TEST_RESULTS/CHANGELOG written strictly from
  evidence; correctly refused to log engine self-tests as project results
  (evidence-gap note — self-test evidence now stored under
  `orchestration\harness\selftest-results\`).
- Project results: `src/greet.ps1`, `tests/greet.tests.ps1` (7/7 pass),
  `docs/usage.md`; rendered state in `D:\harness-e2e-sandbox\.harness\`.

## 7. Known limitations (honest classification)

1. **Stages 4 (build) / 5 (runtime) not live-exercised** — the E2E project has
   no build system or runtime app, so no task declared them. The gating
   mechanism is unit-verified; stage guidance is documented for verifiers.
   *(mechanism verified, not exercised live)*
2. **Parallelism budget is static** — `maxParallel` is configured per project,
   not dynamically probed from runtime load. *(by design; tunable)*
3. **Stalled-task detection is manual** — no watchdog auto-reaps abandoned
   claims; the orchestrator re-dispatches or `fail`s stale InProgress tasks
   (journal timestamps make staleness visible). *(operational note)*
4. **Conflict control is cooperative** — claim-based; edits to files outside
   claims are not auto-detected (no git integration); verifiers' scope checks
   are the backstop.
5. **New agents need a config reload** to register in already-running server
   sessions; verified here via `opencode reload` + live dispatches.

## 8. Remaining tasks

None blocking. Optional future work: build/runtime stage exercise on a real
project; automatic stale-claim reaping; optional git-aware conflict detection.

## 9. Deliverable locations

| Deliverable | Path |
|---|---|
| Engine | `C:\Users\Blu\.config\opencode\orchestration\harness\harness.ps1` |
| Engine self-tests | `C:\Users\Blu\.config\opencode\orchestration\harness\harness-tests.ps1` |
| Self-test evidence | `C:\Users\Blu\.config\opencode\orchestration\harness\selftest-results\` |
| Harness protocol README | `C:\Users\Blu\.config\opencode\orchestration\harness\README.md` |
| Templates (5) | `C:\Users\Blu\.config\opencode\orchestration\harness\templates\` |
| Agents (4) | `C:\Users\Blu\.config\opencode\agents\{orchestrator,implementer,verifier,documenter}.md` |
| Config backups | `C:\Users\Blu\.config\opencode\backups\harness-20261213\` |
| Docs updates | `~\.config\opencode\AGENTS.md`, `~\.config\opencode\orchestration\README.md` |
| E2E sandbox + evidence | `D:\harness-e2e-sandbox\` (`.harness\` = state, evidence, rendered reports) |
| This report | `D:\orchestrate-harness-setup\IMPLEMENTATION-REPORT.md` |

## 10. Acceptance criteria (§11 of the prompt)

- [x] Central orchestration works — E2E loop demonstrated end-to-end.
- [x] Specialised agents operate correctly — 9 live subagent dispatches, all resolved and productive.
- [x] All agents use Swift-Qwen4 — 4 explicit pins + top-level default; no other model exists in config; hash-verified `opencode.json` unchanged.
- [x] Workloads distributed according to dependencies — T003 gating + release demonstrated.
- [x] Independent tasks execute concurrently — T001+T002 parallel dispatch.
- [x] Conflicting modifications controlled — claim conflicts refused (unit + live).
- [x] Automated verification works — gating unit-tested; 4 independent verifications with 12 evidence files.
- [x] Build/runtime failures detected — mechanism implemented + unit-verified; not live-exercised (limitation 1).
- [x] Failed tasks corrected and reverified — T004 live fail→reopen→re-verify→complete.
- [x] Persistent project state works — tasks.json/journal/rendered docs; cross-process.
- [x] Deliverables tracked and documented — DELIVERABLES.md + documenter logs.
- [x] Interrupted workflows resume — disk-state persistence (unit T-09f + real multi-turn session).
- [x] Existing OpenCode functionality intact — config hash-identical, reload clean, session healthy, retired artefacts untouched.
- [x] End-to-end harness execution demonstrated — `D:\harness-e2e-sandbox`, 4/4 tasks.

**Verified vs proposed:** everything in §6 was executed with recorded output;
nothing in this report is proposed-only. The two mechanism-only items are
explicitly classified in §7.
