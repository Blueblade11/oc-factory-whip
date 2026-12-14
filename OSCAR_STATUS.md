# Oscar — Continuous Status

> Current repository and workstream state. GitHub `main` is the canonical committed source;
> working-tree reports are explicitly distinguished from committed state.

- **Repository head:** `cacd2adc66876efea2caba9b0e70ce782ec07689` (C001 / T013; 2026-12-14).
- **Engine:** v2.1.0; state schema v1. C001 independently verified PASS at 118/118 assertions on PowerShell 5.1 and PowerShell 7.
- **Trusted Single-Writer Core:** H001–H005 complete and independently verified. H001 adds the cross-process single-writer lock, pause-aware reap, non-zero unknown-command exit, and stale-temp cleanup. H002 synchronises deployment templates and documentation. H003 adds durable checkpoints. H004 adds structured implementation handoffs and verifier attribution. H005 adds token telemetry, journal events, and stats.
- **Central-engine initiative:** C001 committed (#22 closed). C002 / T014 is implemented in the live working tree, but is **not yet committed to GitHub main**: `init -Register/-Registry`, central `orchestration\state\projects.json` registry, idempotent registration, corrupt-registry refusal, atomic registry write, and read-only `doctor -EngineUpdate` version/hash comparison. All six discovered projects are registered in the live registry. T-22 and T-22b bring the reported suite to 121/121 on both PowerShell editions. Independent verifier is currently checking the registry and update check; #23 remains open pending PASS, evidence correction, and commit.
- **Next sequence:** after C002 verifier PASS → record T014 with evidence → commit → close #23 → C003 / T015 (#24: safe-boundary admission, staging, atomic swap, rollback) → C004 / T016 (#25) → C005 / T017 (#26) → final report.
- **Known correctness work still open:** D2 escalation-unblock retry-limit bypass (#12); D3 state-before-journal ordering and unjournalled status synchronisation (blocks journal-derived recovery / Y001 re-base); engine-side evidence-reference validation remains incomplete; `doctor -CompareLive` still omits `config/AGENTS.md` (#27).
- **Outstanding validation risks:** the compaction output-limit fix is deployed/configured but has not been exercised in a real long-session compaction at the target context size; real model-unavailability testing remains prohibited by the Basalt-Ada safety constraint. Do not claim these as fully verified.
- **Paused workstreams:** cycle-3 Y001–Y003 remains paused; Qwen3.5-4B delegation remains on hold under D-010; Vice/lightweight-worker proposals remain rejected under D-009.
- **Deferred:** FR-04 repository intelligence and FR-12 custom ACI tools; revisit only on measured need.
