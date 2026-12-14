# Oscar — Continuous Status

> Current repository and workstream state. GitHub `main` is the canonical committed source;
> working-tree reports are explicitly distinguished from committed state.
> History: `logs/oscar_activity.log`, audits in `orchestration/harness/HARNESS_AUDIT_REPORT.md` (+ `docs/reports/`).

- **Repository head:** `ec5a54c` (C002 / T014; 2026-12-14).
- **Engine:** v2.1.0; state schema v1. Suite **121/121** green on PowerShell 5.1 and PowerShell 7 (C001 independently verified at 118/118; C002 at 121/121).
- **Trusted Single-Writer Core:** H001–H005 complete and independently verified. H001 adds the cross-process single-writer lock, pause-aware reap, non-zero unknown-command exit, and stale-temp cleanup. H002 synchronises deployment templates and documentation. H003 adds durable checkpoints. H004 adds structured implementation handoffs and verifier attribution. H005 adds token telemetry, journal events, and stats.
- **Central-engine initiative:** C001 committed + verified (#22 closed; record-corrected per `.harness/evidence/T013/CORRECTION.md`). C002 committed + verified (#23 closed): `init -Register/-Registry`, central `orchestration\state\projects.json` registry, idempotent registration, corrupt-registry refusal, atomic registry write, and read-only `doctor -EngineUpdate` version/hash comparison. All six discovered projects are registered in the live registry. T-22a/b/c (3 assertions) bring the suite to 121/121; verifier PASS with 15/15 spot-checks both editions (`.harness/evidence/T014/REPORT.md`).
- **Next sequence:** C003 / T015 (#24: safe-boundary admission, staging, atomic swap, rollback) — InProgress → C004 / T016 (#25) → C005 / T017 (#26) → live engine re-sync → final report.
- **Known correctness work still open:** D2 escalation-unblock retry-limit bypass (#12); D3 state-before-journal ordering and unjournalled status synchronisation (blocks journal-derived recovery / Y001 re-base); engine-side evidence-reference validation remains incomplete (L2 — live instance: T013 record correction); `doctor -CompareLive` still omits `config/AGENTS.md` (#27); degenerate registry shapes (empty/top-level `[]`) silently replaced — optional hardening folded into #28.
- **Outstanding validation risks:** the compaction output-limit fix is deployed/configured but has not been exercised in a real long-session compaction at the target context size; real model-unavailability testing remains prohibited by the Basalt-Ada safety constraint. Do not claim these as fully verified.
- **Paused workstreams:** cycle-3 Y001–Y003 remains paused (Y001/Y002 pause-protected); Qwen3.5-4B delegation remains on hold under D-010; Vice/lightweight-worker proposals remain rejected under D-009.
- **Deferred:** FR-04 repository intelligence and FR-12 custom ACI tools; revisit only on measured need.
