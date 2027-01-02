# Lease contention (full chain)

While another session holds the board lease, this session goes **zero-token idle** — the wake-up
signals are the lease holder's explicit release announcement OR the lease's idle expiry (owner
directive 2026-12-30; T1028 / #991; idle TTL T1208/#1208; D-248: never take over a live lease).

On `OWNER-CONFLICT` (dispatch-gate verdict, exit 2) or a board mutation refused by the engine:

1. **Stand down** (DECISION-REQUIRED). Do not dispatch, do not mutate the board, and do not
   re-poll the lease or gate in-turn.
2. **Zero-token idle**: no polling, no dispatches, no turns. The lease is an idle TTL: it expires
   after the holder's last guarded write, so an idle holder's lease auto-expires and the next
   mutation auto-acquires — a release announcement is not required (a LIVE lease is still never
   force-handed off).
3. **Waiting is mechanical, never in-session**: run
   `pwsh -NoProfile -File tools/dispatch-gate-watch.ps1 -Once` (exit 0=GO / 2=HOLD) or a
   `type: shell` automation; the LLM session spends zero tokens while waiting.
4. **Never re-acquire a lease the holder has not released** while it is live (D-248).
   `owner -Action takeover` is only for a stale/dead owner and requires `-Reason` plus explicit
   coordination.
5. On the holder's release announcement OR idle expiry: check `owner -Action status` once, then
   acquire (or let the first mutation auto-acquire) if the lease is free; resume the loop.

Full protocol: `docs/workflow/harness-owner-lease.md`; gate: `tools/dispatch-gate.ps1`
(`OWNER-CONFLICT`, exit 2, never bypassed - including `tools/dispatch-gate-exempt.ps1`).

**Scope (#1387):** dispatch-gate / merge-admission / board-global gate the *board being mutated* only; cross-repo/workspace dispatch is not gated by another board's lease. Pass `-Project <board-root>` (or `-OwnerStatePath`) to scope the gate.

Resident invariant: `AGENTS.md` invariant 8 (lease contention - zero-token idle until wake-up:
release announcement or idle expiry).