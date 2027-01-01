# Lease contention (full chain)

While another session holds the board lease, this session goes **zero-token idle** until the
lease holder explicitly announces release (owner directive 2026-12-30; T1028 / #991; D-248:
never take over a live lease).

On `OWNER-CONFLICT` (dispatch-gate verdict, exit 2) or a board mutation refused by the engine:

1. **Stand down** (DECISION-REQUIRED). Do not dispatch, do not mutate the board, and do not
   re-poll the lease or gate in-turn.
2. **Zero-token idle**: no polling, no dispatches, no turns. The holder's explicit release
   announcement is the only wake-up signal.
3. **Waiting is mechanical, never in-session**: run
   `pwsh -NoProfile -File tools/dispatch-gate-watch.ps1 -Once` (exit 0=GO / 2=HOLD) or a
   `type: shell` automation; the LLM session spends zero tokens while waiting.
4. **Never re-acquire a lease the holder has not released** (D-248). `owner -Action takeover`
   is only for a stale/dead owner and requires `-Reason` plus explicit coordination.
5. On the holder's release announcement: check `owner -Action status` once, then acquire (or
   let the first mutation auto-acquire) if the lease is free; resume the loop.

Full protocol: `docs/workflow/harness-owner-lease.md`; gate: `tools/dispatch-gate.ps1`
(`OWNER-CONFLICT`, exit 2, never bypassed - including `tools/dispatch-gate-exempt.ps1`).

Resident invariant: `AGENTS.md` invariant 8 (lease contention - zero-token idle until holder
announces release).