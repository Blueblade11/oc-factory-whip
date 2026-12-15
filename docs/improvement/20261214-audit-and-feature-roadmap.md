# Engineering Audit & Feature Roadmap — oc-harness-whip

> **DEFERRED (owner directive 2026-12-14):** self-improvement/continuous-improvement
> work is no longer an active objective. The roadmap below is frozen as a historical
> record. Defect findings that are essential to the finish line (core reliability,
> data integrity, clean install, docs accuracy) remain actionable via
> `docs/COMPLETION-CHECKLIST.md`; everything else is deferred.

> **Historical baseline snapshot (2026-12-14, before H001–H005).** The findings and
> roadmap below record the audit state at that point; they are not a live defect
> register. H001–H005 subsequently addressed several P0 items (see
> `OSCAR_STATUS.md`, repository commit history, and issues #15, #17, #18, #20, #21).
> D2 (issue #12) and D3 (journal ordering / issue #5 dependency) remain open.
> Re-check the current engine and issue state before treating any finding below as
> actionable. The audit's original evidence and recommendations are preserved.

**Date:** 2026-12-14 · **Auditor:** Oscar (orchestrator) + 3 independent read-only explore subagents
**Method:** full source read of shipped engine (`orchestration/harness/harness.ps1`, 853 lines), test suite (536 lines, re-executed: 89/89 green, temp-dir isolated), live state (`.harness/`: 40 tasks, 302-entry journal), live deployment hash-compare, docs cross-check, tools read. Every finding cites file:line. VERIFIED = read directly; HYPOTHESIS = inferred.
**Constraint compliance:** read-only; no production code modified; no deployments; cycle-3 (Y001–Y003) untouched; D-009/D-010 preserved.

---

## 1. Executive technical assessment

The harness is **functionally sound for sequential, orchestrator-driven work** and demonstrably
unsafe for **concurrent** work. The engine's core designs are good: atomic temp+rename state
writes (`harness.ps1:100-117`), a well-built stale-worker reaper with pid-reuse detection
(`:611-697`), a transitively-sound `complete` gate (`:509-530`), attempt-limit escalation
(`:572-577`), and PS 5.1/7 handling verified on both editions. The 89-assertion suite is
genuinely broad (lifecycle, claims, verify gate, reap, health, E2E crash recovery) and safe
(temp-dir, helper processes killed in `finally`).

**The systemic gap is concurrency**: there is no file locking anywhere; every mutation is a
whole-file read-modify-write (`:414-446` claim, `:251-257` add, `:694` reap). The engine ships
`reap` + worktree-isolated parallel implementers — multi-process use is the intended mode —
yet two concurrent claims both succeed and one is silently lost (double-dispatch). Related:
`unblock` on an escalation-Blocked task re-queues it, defeating the attempt limit (infinite
retry path); the journal is written *after* state and `sync` promotions bypass it, so it cannot
back any recovery path; the corruption error message claims a journal rebuild that does not
exist on main.

**The second gap is verification integrity in practice**: verify records carry no agent
identity and are accepted from `InProgress` (`:479`), independence is convention-only; 26/30
completions carry no evidence reference; a real verifier FAIL (X005) bypassed the board
entirely, making the recorded pass rate an artifact. **Third: recovery is undiscoverable** —
`reap` appears in no recovery instruction, compaction leaves no state checkpoint, and the
paused Y001/Y002 holds are not encoded on the board (reap would silently requeue them).

**Verdict:** reliable for the way it is actually used today (single-writer orchestration);
must be hardened before it can be trusted for parallel dispatch or unattended long sessions.
The FR evaluation below identifies 6 Adopt, 4 Adapt, 2 Defer, 0 Reject candidates.

---

## 2. Findings register (condensed; full citations in subagent reports, available on request)

### Confirmed defects
| # | Finding | Evidence | Severity |
|---|---|---|---|
| D1 | No file locking; whole-file last-writer-wins → concurrent claim/add/reap lose mutations silently | harness.ps1:414-446, :251-257, :694; no lock primitive in file | HIGH |
| D2 | `unblock` on escalation-Blocked task re-queues → infinite retry defeats attempt limit | :572-577 vs :598-607; tests cover each, never the combination | HIGH |
| D3 | Journal written after state; `sync` unjournaled → journal lags snapshot, cannot back recovery | :190-191, :291-292, :443-444, :182 | HIGH (blocks rebuild) |
| D4 | Corruption error claims journal rebuild that doesn't exist on main; `init -Force` can't repair corrupt file | :96, :215; rebuild only in paused worktree d76165e | MEDIUM |
| D5 | Canonical template lacks verified compaction fix (32768 vs live 65536) → fresh bootstrap regresses closed P0 | config/opencode.json.template:21,38 vs live opencode.json; doctor.ps1:233-237 | HIGH (deploy risk) |
| D6 | bootstrap.ps1 never deploys AGENTS.md → fresh machine missing personas/hard rules | bootstrap.ps1:149-206 | MEDIUM |
| D7 | backup docs claim `.harness/` covered by default; actually needs `-ExtraPaths` | BACKUP_AND_RECOVERY.md:21-24 vs backup.ps1:26-27,114-121 | MEDIUM (doc) |
| D8 | restore `extras/` layout contradicts documented per-project `.harness/` restore | BACKUP_AND_RECOVERY.md:73-81 vs restore.ps1:74-104 | MEDIUM (doc/tool) |
| D9 | Live install behind canonical: harness README issue-tracking section (cited by name in agents/orchestrator.md:47) absent live | Compare-Object; orchestrator.md:47-48 | MEDIUM |
| D10 | Doc drift: assertion counts 51/75 vs actual 89 (9 files); "tools/ planned" false; repo-name/visibility stale; SKILLS.md inverts D-006 canonical/deployed | README.md:26-28,98,123; config/AGENTS.md:96; SKILLS.md:123-125; DEPENDENCIES.md:65; SECURITY.md:58,67-68 | LOW-MED |
| D11 | Paused Y001/Y002 holds not encoded on board; `reap` would silently requeue them | tasks.json (no workerPid, age>threshold); :676-682 | MEDIUM |
| D12 | Unknown command prints help with exit code 0 | :823-849 | LOW |

### Demonstrated limitations
- L1: Verifier independence is convention-only: no agent identity in verify records (:487-493); verify accepted from InProgress (:479); self-verify not technically prevented. VERIFIED.
- L2: Evidence is convention, not enforcement: 26/30 completions without evidence refs; evidence strings never validated against disk (:487-495). VERIFIED.
- L3: Token counts absent from all harness telemetry → tokens/verified-task not computable. VERIFIED.
- L4: Recovery instructions never mention `reap`; no compaction-detection trigger. VERIFIED.
- L5: maxParallel enforced only at `next`, not at claim (:384-386 vs :414-446) — advisory. VERIFIED.
- L6: File-claim matching is literal/relative, no canonicalization, no globs (:138-148). VERIFIED.
- L7: Journal lacks priority/maxAttempts/description → any rebuild loses metadata. VERIFIED.
- L8: X005 verifier FAIL bypassed the board (no verify-fail entry) → pass-rate metric artifact. VERIFIED.
- L9: bootstrap server probe sends no auth header (:105) → healthy-but-auth server reported unreachable. VERIFIED.

### Potential risks (hypotheses, not executed)
- R1: Power-loss durability of atomic rename unproven (platform semantics). HYPOTHESIS.
- R2: Pidless workers requeued while legitimately working (threshold heuristic). VERIFIED logic; occurrence hypothetical.
- R3: Single-machine liveness assumption (no host identity in claims, :430-441). VERIFIED absence; scenario hypothetical.

### Undocumented (new this audit)
D1, D2, D3, D4, D11, L1–L4, L8 are recorded nowhere in repo docs; this document is the first record.

---

## 3. FR evaluation (12 candidates)

Legend: **Adopt** = clear benefit, fits architecture · **Adapt** = useful, needs modification · **Defer** = not currently justified.

| FR | Class | Existing equivalent | Verdict rationale |
|----|-------|--------------------|-------------------|
| FR-01 (#10) lifecycle hooks | **Adapt** | None. Journal records after the fact only (:119-128); no pre-action interception | Deterministic scripts at lifecycle points give blocking checks (locking D1, handoff FR-10, impact FR-05) one execution point. Adapt, not copy: PowerShell hook scripts invoked by harness.ps1, structured exit codes, journalled. |
| FR-02 (#11) trajectories | **Adapt** | Partial: journal {at,cmd,task,detail} (:119-128) — but D3 write-order makes it untrustworthy as history; no durations/decisions | Extend journal (fix order+coverage first), add structured per-task trajectory + replay/inspect. Depends on D3 fix; #5 (Y001 rebuild) is the natural vehicle. |
| FR-03 (#12) failure classification | **Adapt** | Partial: `-Kind transient/permanent` (:552-562, T-16), attempt limit + Blocked escalation (:572-577) | Add taxonomy (impl/test/env/dep/tool/merge/verify-orchestration), meaningful-change-before-retry gate, and fix D2 (escalation marker blocks unblock). Builds on existing mechanics, not a new system. |
| FR-04 repo intelligence (DEFERRED - no issue) | **Defer** | explore subagents provide retrieval; repo is 85 files / 793-line engine | Indexing benefit unproven at this scale; adds invalidation complexity. Revisit when codebase or task volume grows 10×. |
| FR-05 (#13) pre-merge impact | **Adopt** | None. Orchestrator merge review is unstructured (orchestrator.md:62-64) | Lightweight structured merge-admission checklist (blast radius, interfaces, conflicts with concurrent claims) executed by verifier role before merge. Low complexity, direct integration-safety benefit. |
| FR-06 (#14) skills/recipes | **Adapt** | OpenCode skills already ship 9 relevant ones (implementation-workflow, verify-work, task-decomposition, worktree-isolation, git-workflow, systematic-debugging, codebase-investigation, documentation-maintenance, report) + templates/task-brief.md | Do NOT build a parallel system. Formalize: map each task category to existing skill + brief template; add the missing categories (regression repair, security audit) as skill files. Progressive loading is already OpenCode's model. |
| FR-07 (#15) compaction/resume | **Adopt** | Partial: orchestrator.md:33-36 "read board after interruption" — but no checkpoint artifact, no state validation, reap undiscoverable (L4), D11 pause-not-encoded | Highest unattended-operation value. Durable pre-compaction checkpoint (objective/active tasks/git state/next actions) written to `.harness/`; resume = read board + validate repo state (git status, worktrees) before continuing. Never trust generated summaries alone. |
| FR-08 (#16) command policies | **Adapt** | OpenCode permission config exists (39 ask-gates, SKILLS.md:126); harness has no destructive-op controls | Adapt: deterministic policy for harness operations (escalation-unblock refusal = D2 fix; `-Force` hazard warning; block on Completed; destructive git ops require explicit flag). Enforce in engine code, not prompts. |
| FR-09 (#17) analytics | **Adopt** | Partial: tasks/hour + E2E derivable from journal (measured: 2.0 completed/h, median 0.42 h); tokens missing (L3); dispatch/merge events unjournaled | Smallest instrumentation: optional `-Tokens`/`-Usage` on complete/verify; one journal-only `event` verb for dispatch/merge; process fix routing verifier fails through `verify -Result fail` (L8); optional `stats` verb. No schema break. |
| FR-10 (#18) handoff contracts | **Adopt** | None. `impl-done` takes no structured report (:463) | Structured completion report (files, commands, tests, failures, assumptions, verification needs) validated before acceptance; include verifier-identity attribution (fixes L1 half). Engine-side schema check on impl-done. |
| FR-11 (#19) checkpoints | **Adapt** | Worktree isolation gives task-start isolation (plugin, v0.2.2); git is already canonical | Adapt: pre-merge changed-file manifest (from worktree diff) + documented restore procedure. No competing VCS. Small. |
| FR-12 ACI tools (DEFERRED - no issue) | **Defer** | OpenCode provides file/search/edit/test tools | Custom tools = new infrastructure; benefit unproven; OpenCode's built-ins already bound context. Revisit only if edit-malformation or context-dump problems are measured. |

**Counts: Adopt 4 (FR-05, 07, 09, 10) · Adapt 5 (FR-01, 02, 03, 06, 08, 11 — six listed; FR-06/08/11 are Adapt) · Defer 2 (FR-04, 12) · Reject 0.**
Corrected count: Adopt 4, Adapt 6, Defer 2, Reject 0.

---

## 4. Prioritised roadmap

Priority order per user directive: (1) reliability/data integrity → (2) completion correctness → (3) recovery/unattended → (4) throughput/efficiency → (5) maintainability.

### P0 — Reliability core (do first; all small, all test-suite-extendable)
1. **Engine hardening** (issue: D1 locking + D11 pause-aware reap + D12 exit code + orphan tmp GC). Exclusive FileStream lock around read-modify-write; `reap` skips tasks with an explicit pause marker; default branch exits non-zero.
2. **Template/doc accuracy** (issue: D5 compaction-cap regression + D6 AGENTS.md deploy + D7/D8 backup/restore docs + D10 drift sweep). Prevents a fresh bootstrap from regressing the closed P0.
3. **FR-07 resume protocol** — durable checkpoint + validated resume; encodes the fix for L4/D11.
4. **FR-10 handoff contracts** — structured impl-done + verifier identity (L1).
5. **FR-09 minimal telemetry** — token param + event verb + verifier-fail routing process fix (L3/L8).

### P1 — Correctness & recovery depth
6. **FR-03 failure classification** (includes D2 unblock-bypass fix; escalation marker).
7. **FR-01 lifecycle hooks** (deterministic pre/post interception; host for P0 checks).
8. **FR-05 merge admission** (structured verifier checklist).

### P2 — Depth (after P0/P1 measured)
9. **FR-02 trajectories** (requires D3 journal write-order fix; coordinate with #5/Y001 — see decisions).
10. **FR-06 skills formalization** (map to existing OpenCode skills; add missing categories).
11. **FR-08 command policies** (engine-enforced destructive-op guards).
12. **FR-11 pre-merge manifests** (git-based).

### Deferred (no issues created)
FR-04 repo intelligence, FR-12 ACI tools — revisit on measured need.

### Dependency map
- FR-02 ← D3 journal fix (and #5 premise correction).
- FR-01 ← none; enables FR-05/FR-10 enforcement points (but FR-05/FR-10 do NOT depend on it).
- FR-03 ← D2 fix (in scope); benefits from FR-01 hooks (optional).
- FR-09 process-fix half independent; `stats` verb benefits from event verb.
- FR-11 ← worktree convention (exists).
- Everything ← P0 hardening (locking must land before any parallel-dispatch feature).

### Recommended first milestone
**"Trusted single-writer core"**: items 1–5 (hardening, template/docs, FR-07, FR-10, FR-09-minimal).
Rationale: fixes every HIGH defect, makes completion claims honest and measurable, and enables
unattended recovery — without touching architecture, inference config, or paused work.
Acceptance: new harness-tests assertions cover lock contention (two processes claiming), unblock-escalation refusal, checkpoint round-trip, impl-done schema validation, token recording; suite stays green on PS 5.1 + 7; independent verifier pass.

---

## 5. Implementation task sequence (proposal — board tasks only after approval)
H001 engine hardening (D1/D11/D12/tmp-GC) → H002 template+doc accuracy (D5-D10) → H003 FR-07 checkpoint/resume → H004 FR-10 handoff schema → H005 FR-09 telemetry params/event verb → verifier gate per task → V002 independent verification + live-sync decision.
Each: implementer (worktree-isolated) → verifier → orchestrator review/merge. Feature-flagged where behavior changes; disabled by default.

## 6. Decisions requiring user approval
1. **Resume/re-base Y001 (issue #5)?** D3 shows the "journal is ultimate authority" premise is false under shipped write order — the paused WIP (d76165e) must be re-based on a journal write-order fix. Cycle-3 pause means this needs your explicit go-ahead.
2. **Live-install sync (D9):** repo is canonical and ahead (harness README issue-tracking section). Syncing live = a deployment action; confirm you authorise `bootstrap.ps1 -Force` docs/agents sync (no config changes).
3. **Defer acceptance:** confirm FR-04 and FR-12 deferral.
4. **maxAttempts policy:** currently hardcoded 3 (harness.ps1:282); FR-03 proposes per-task override — approve or keep global.

## 7. Evidence standards
Researched/audited: all findings above (VERIFIED unless labelled HYPOTHESIS). Implemented: nothing.
Tested: harness-tests.ps1 re-executed (89/89, temp-dir, no live-state writes). Deployed: nothing.
No benchmark run against live workloads; no Basalt-Ada interaction; cycle-3 untouched; D-009/D-010 preserved.
**Issue links:** FR-01 #10 · FR-02 #11 · FR-03 #12 · FR-05 #13 · FR-06 #14 · FR-07 #15 · FR-08 #16 · FR-09 #17 · FR-10 #18 · FR-11 #19 · engine hardening #20 · template/doc sync #21. FR-04/FR-12 deferred (no issues). #5 commented with D3 premise correction.
