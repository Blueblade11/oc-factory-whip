# Dispatch-gate monitor (T543 / #711)

Polls `tools/dispatch-gate.ps1` and emits structured events so queued FIFO tickets
auto-drain without manual polling.

## Poll interval + auto-dequeue decision
- Default poll interval: 60s (`-PollIntervalSec 60`).
- Default sustained-idle HOLD threshold: 300s.
- Auto-dequeue: monitor never dequeues itself; it emits a `wake` event on HOLD->GO;
  the orchestrator (or a `type: shell` automation running `dispatch-watcher.ps1`) performs dequeue.
- Sustained-idle HOLD emits a `notify` owner event, deduped per threshold bucket.

## Enablement (one-shot, owner/orchestrator)
```powershell
pwsh -NoProfile -File tools/dispatch-gate-monitor.ps1 -Once -Json
```
Recurring: OpenCode automation `type: shell`, every 60s:
```powershell
pwsh -NoProfile -File 'D:/oc-factory-whip/tools/dispatch-gate-monitor.ps1' -Once -Json
```

## Event contract
State file (default `.harness/dispatch-gate-monitor.json`) contains `events` array:
- `{ type: "wake", from: "HOLD", to: "GO", at }`
- `{ type: "notify", reason: "sustained-idle-hold", idleSec, at, dedupeKey }`

Fail-closed: corrupt gate state yields HOLD (no false GO). DryRun (`-DryRun`) prints events
without writing state.

## Tests
```powershell
pwsh -NoProfile -File tools/dispatch-gate-monitor-tests.ps1
```