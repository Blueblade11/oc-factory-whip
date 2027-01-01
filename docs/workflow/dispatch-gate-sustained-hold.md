# Dispatch gate: sustained-HOLD policy (T541 / #695)

Companion to `tools/dispatch-gate.ps1` (D-232 / #386) and
`tools/dispatch-throttle.ps1`. Codifies the fixes and the operator procedure
for the sustained-HOLD pathology reported in issue #695: the gate HOLDing for
hours while counting idle/lightweight process trees, with the drain waiter
itself contributing to the counted wave.

## The four fixes (implemented)

### 1. Idle-tree filter (wave counting measures ACTIVE threads)

Fan-out risk is *active* threads, not idle windows. For fully live samples the
gate CPU-samples every wave tree twice across `IdleSampleSec` seconds (default
1 s). A tree whose CPU delta is below `IdleCpuFloorPercent` of one core
(default 1%) is **idle** and excluded from the counted wave; the excluded count
is reported as `waveProcessTreesIdle` in the gate JSON. Idle Godot editor
windows (0.2–0.6 s cumulative CPU over hours) and helper stubs no longer pin
the gate.

- Opt out: `-NoIdleFilter` or `-IdleSampleSec 0` (legacy count-everything).
- Injected snapshots / sample overrides never trigger sampling: deterministic
  replays (`tools/dispatch-gate-tests.ps1`) stay hermetic and back-compatible.
- Probe failure fails CLOSED: if the second sampling pass yields nothing the
  wave is left unannotated and every tree counts as active.

### 2. Waiter / poller exclusion (no self-referential deadlock)

The process waiting for GO must never pin the threshold it waits on:

- The gate always excludes its own process (`$PID`) from the wave.
- Callers pass `-IgnorePids <pid>`; the drain-waiter / zero-token watcher
  (`tools/dispatch-watcher.ps1`, when deployed) passes its own PID.
- Ignored PIDs are excluded from BOTH the active and idle buckets.

### 3. Baseline refresh unlock (circularity broken)

`-RefreshBaseline` previously refused whenever any wave was counted — but the
stale idle trees ARE the wave, so refresh could never run
(`-IdleOnly` capture had the same circularity). Now:

- **Idle-dominated wave**: when every counted tree is idle (0 active, > 0
  idle), refresh is allowed automatically (`wave idle-dominated ... - refresh
  allowed`). Refreshing an idle wave is safe: there is no active fan-out to
  bake into the baseline.
- **Owner-authorized `-Force`**: `-RefreshBaseline -Force` refreshes even when
  a non-idle wave is active. Use only when the owner has confirmed the active
  trees are expected. Never use `-Force` to bypass a CPU-saturation HOLD.
- An actively-working wave still defers refresh (regression-tested, N8).

### 4. Sustained-HOLD escalation (operator procedure)

When the gate HOLDs for **30+ minutes** and the evidence shows the wave is
idle-dominated (`waveProcessTreesIdle` > 0, `waveProcessTrees` = 0, CPU below
`MaxLoadPercent`, no memory thrash), the orchestrator must:

1. Capture the gate's tree list from the JSON verdict (`topWave` +
   `waveProcessTreesIdle` + `waveProcessTrees`).
2. **Escalate to the owner via the question tool** with that evidence, rather
   than silently re-arming drain waiters or killing processes (forbidden).
3. Offer the owner the recourse options: close the idle windows, authorize
   `-RefreshBaseline -Force`, or adjust thresholds for the session.

Never bypass the gate with `-DispatchExempt` or `-MaxWaveProcs` overrides to
force a dispatch: the exempt wrapper is scoped to deterministic test dispatches
(D-238) and `tools/dispatch-exempt.json` stays `false` by policy.

## OWNER-CONFLICT holds are not a sustained-HOLD pathology (T1028 / #991)

Fix 4 above applies to resource-saturation HOLDs only. When the gate returns
`OWNER-CONFLICT` (exit 2) because a different live session owns the board
lease, the waiting session must NOT escalate, re-poll in-turn, or re-acquire:
go **zero-token idle** until wake-up — the holder's explicit release
announcement OR the lease's idle expiry (an idle holder's lease auto-expires;
D-248: never take over a live lease). The wait runs through
`tools/dispatch-gate-watch.ps1 -Once` / a `type: shell` automation so no LLM
turns are spent. See `docs/workflow/harness-owner-lease.md`.

## Standard companion: atomic drain-waiter

Poll the gate, and on GO run `-Dequeue` **in the same script**, verify the
ticket left `tools/dispatch-queue.json`, then exit. This prevents the GO/HOLD
race between detection and dequeue (a separate process may dequeue between the
two steps). The zero-token watcher implements exactly this pattern:
poll `dispatch-gate.ps1 -Dequeue -Json` on an interval, check the queue head
before consuming, write a marker on release. Pollers pass `-IgnorePids $PID`
(fix 2) so the waiter cannot extend the HOLD it is waiting out.

## Evidence

Issue #695 documents the 2026-12-24/25 sustained HOLD (~5 h, 220+ min of 75 s
polling, CPU 26–47% for most of the window, 43 → 27 → 9 idle trees only after
the owner manually closed Godot windows). The 2026-12-25 reproduction on
Basalt-Ada (T540/T542 verification blocked ~90 min behind 11–18 idle/helper
trees at 12–27% CPU) is the same pathology. Tests: section N of
`tools/dispatch-gate-tests.ps1` (N1–N11) covers all four fixes plus the
refresh-deferral regression.
