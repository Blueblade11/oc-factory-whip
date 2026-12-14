# Improvement Backlog

> Evidence-driven backlog for continuous harness improvement. Items arise from audit
> findings, verifier observations, operational pain, and external research — never from
> busywork. Status: `proposed | accepted | in-progress | done | rejected | deferred`.

| ID | Description | Expected benefit | Priority | Complexity | Status | Related research | Verification requirement |
|---|---|---|---|---|---|---|---|
| IMP-001 | Reap: treat unparseable recorded `workerPidStart` as unknown identity → hold (fail-safe) instead of mismatch-requeue (fail-open on tampered state) | closes verifier observation 2a; hardens fail-safe guarantee | high | low | **done** (`f5dc5b8`; T-15f/f2; verifier PASS 4/4; deployed) | — | 83/83 both editions ✓ |
| IMP-002 | Doctor: compaction-health check scanning recent `opencode.log` for compaction failure/success signatures | turns "watch logs manually" (issue #2 follow-up) into an automated signal | high | low | **done** (`28222e0`+`aa2616c` guard; fixtures + real log verified; deployed) | R-002 | fixtures: unavailable excluded, failures counted ✓ |
| IMP-005 | Engine: journal-derived rebuild of `tasks.json` when the snapshot looks corrupt (journal as ultimate authority) | crash-consistent recovery beyond "corruption error" | medium | medium | deferred | R-001 OpenHands | corruption-injection tests; no state loss |
| IMP-006 | Engine: failure-kind annotation (`transient`/`permanent`) on `fail`/verify-fail records; guidance on reopen | retry policy can differ by failure class | medium | low | **done** (`0b3763d`; verifier PASS 4/4; T-16 tests 89/89) | R-005 | schema+tests ✓; compat probe ✓ |

## Retired / rejected ideas
- Memory-hierarchy layer (R-004 Letta/MemGPT): architecture mismatch — `.harness/` files already serve the archival role.
- LLM-judge validation layer (R-005): independent verifier role already covers it; adds cost/nondeterminism.
- External workflow infra / Postgres checkpointers (R-003, R-006): single-server rule; board+journal already equivalent.
