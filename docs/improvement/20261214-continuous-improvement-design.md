# Continuous Improvement System — Design

> **DEFERRED (owner directive 2026-12-14):** frozen historical design record;
> self-improvement is not an active objective. Preserved, not implemented as roadmap.

**Date:** 2026-12-14 · **Initiative:** overnight mission §5
**Scope:** a governed loop that improves both the central engine and the agents operating it, without ever weakening independent verification or safety gates.

## 1. The loop

```
OBSERVE → ANALYSE → RESEARCH → PROPOSE → IMPLEMENT → VERIFY → BENCHMARK → ADOPT OR REJECT → REPEAT
```

| Stage | OC Harness mechanism | State today | Gap / owner |
|---|---|---|---|
| OBSERVE | `journal.jsonl` (append-only event log), test-suite output, verifier evidence files, GitHub issues, `logs/oscar_activity.log` | journal records commands + outcomes; evidence unenforced (audit L2) | tokens absent pre-H005; no progress-level events (T2 dependency) |
| ANALYSE | failure/attempt analysis from journal; periodic audit reviews (20261214 pattern) | manual, human-led | needs structured lessons query (research T1) + cadence rule: audit after every milestone |
| RESEARCH | external architecture reports (`docs/improvement/`), explore agents | first report exists (20261214) | ad hoc; cadence = per major initiative |
| PROPOSE | GitHub issues with objective + acceptance criteria + labels (FR pattern #10–#21) | established | every proposal must carry a measurement plan (new rule, §3) |
| IMPLEMENT | board task → implementer subagent → worktree isolation | established | — |
| VERIFY | independent verifier (never fixes code), stages 1–6, engine-enforced gate | established, engine-enforced since H001 lock era | invariant — see §4 |
| BENCHMARK | engine suite (103 assertions, both editions) + verifier spot-checks | engine-only | agent-behaviour evals missing (research T3); metrics not aggregated (H005 `stats` is step one) |
| ADOPT OR REJECT | decision recorded in `docs/DECISIONS.md` (append-only) + issue close/reopen | D-log exists | adoption must cite measured evidence; rejections recorded too (prevents re-litigation) |
| REPEAT | backlog generation: analysis findings → issues → board tasks | done 20261214 (12 issues) | make cadence explicit: after each milestone + on every blocked/escalated task |

## 2. What the loop improves (two targets, one governance)

1. **Central engine** (harness.ps1, templates, tools): changes go through the normal task board; central-engine tasks (C001–C005) additionally get versioning/compatibility gates (engine version, state-schema validation, pins, atomic update + rollback).
2. **Agents operating the engine** (agents/*.md, config/AGENTS.md, skills, brief conventions): changes are prompt-instruction edits — historically the least-governed surface (capability audit area 4). Rules: (a) never edit an agent definition to relax a verification/evidence requirement; (b) every agent-instruction change ships with a rationale citing observed behaviour (journal/evidence), not intuition; (c) breaking instruction changes get a migration note in DECISIONS.md.

## 3. Measurement plans are mandatory

Every PROPOSE-stage issue must state: metric, data source, target, review point. Examples:
- T1 lessons loop → attempt-count distribution per task (journal), escalation rate; review after 10 retried tasks.
- T2 stuck detection → flag false-positive rate; review after 20 flags.
- T3 eval scenarios → regressions caught pre-merge vs post-merge; review quarterly.
Baseline data sources that must exist first: H005 (`stats` + token telemetry), journal events (already), verifier verdicts (already).

## 4. Safety invariants (permanent, not negotiable by this loop)

1. **Verifier independence:** the verifier agent never fixes code and never shares an implementation verdict. A self-improvement change may not merge a rule that lets an implementer self-verify.
2. **Gates only tighten or stay:** no change may remove/weaken an acceptance criterion, verification stage, or engine gate to make a task pass. Weakening requires a DECISIONS.md entry with user authorisation (precedent: issue #2 reopen-on-failure condition).
3. **Evidence before claims:** adoption claims cite measured metrics; hypotheses are labelled (research report §4 discipline).
4. **Rollback path for everything:** engine changes revert via git (central) + `*.prev` backups (deployed, C003); agent-instruction changes revert via git (they live in the repo; live copies are deployments, never authority).
5. **State isolation:** no improvement mechanism may write another project's `.harness/` state; engine updates never touch project-specific files (C003 acceptance).

## 5. Cadence

- After every completed milestone: ANALYSE pass (journal review) + issue generation for top findings.
- On every Blocked/escalated task: ANALYSE of the failure kind (transient vs permanent) feeding T1 lessons.
- Research (RESEARCH stage): per major initiative, time-boxed, report in `docs/improvement/`.
- Metrics review: after each milestone batch, from `stats` output once H005 lands.

## 6. Roadmap hooks (board tasks this design creates)

| Task | Loop stages | Depends on |
|---|---|---|
| Metrics aggregation (`stats`) | OBSERVE/ANALYSE | H005 (in milestone) |
| Lessons query + brief injection (process rule first) | ANALYSE/PROPOSE | H005 (journal events) |
| Engine eval-scenarios directory | BENCHMARK | C001–C005 (versioned with engine) |
| Stuck detection (flag-only) | OBSERVE | H005 + configurable thresholds |
| Milestone ANALYSE cadence rule | all | process rule — adopt now (this doc = record) |