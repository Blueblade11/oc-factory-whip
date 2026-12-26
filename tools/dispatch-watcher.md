# Zero-token gate-release watcher (T542 / #712)

When `dispatch-gate.ps1` is on HOLD, queued tickets wait in
`tools/dispatch-queue.json`. Polling the gate from a `type: prompt` OpenCode
automation spends tokens on every HOLD tick. Use `tools/dispatch-watcher.ps1`
from a `type: shell` automation instead: PowerShell only, **no model, no tokens**.

## One-shot shell automation (recommended)

Create an automation with trigger `{ "type": "every", "every": "2 minutes" }`,
an expiry, and action `type: "shell"`:

```powershell
pwsh -NoProfile -File 'D:/oc-factory-whip/tools/dispatch-watcher.ps1' -Once -Ticket 'T540-verifier' -Json
```

- Exit `0` and marker `tools/<Ticket>-released.marker` on GO/release.
- Exit `2` with no marker on HOLD.
- The watcher checks the queue head before calling `-Dequeue`, so a higher-priority
  ticket belonging to another task is never consumed on behalf of `-Ticket`.

## Bounded standalone wait

```powershell
pwsh -NoProfile -File tools/dispatch-watcher.ps1 -Ticket T540-verifier -IntervalSec 15 -TimeoutSec 600 -Json
```

## Options

| Option | Meaning |
|---|---|
| `-Ticket <id>` | Required; exact ticket id in `dispatch-queue.json` |
| `-Once` | Single poll, then exit `0` (released) or `2` (HOLD) |
| `-IntervalSec <n>` | Poll interval when not `-Once` (default 15, min 1) |
| `-TimeoutSec <n>` | Bounded wait (0 = no timeout; `Start-Sleep` polls) |
| `-MarkerPath <path>` | Release marker path (default `tools/<Ticket>-released.marker`) |
| `-GatePath` / `-QueuePath` | Overrides for tests |
| `-Json` | Single-line JSON result |

## Tests

```powershell
pwsh -NoProfile -File tools/dispatch-watcher-tests.ps1
```

12 deterministic assertions: HOLD leaves no marker, GO writes a marker carrying
the ticket id and verdict, and non-head tickets do not consume the queue head.

## Shift-left origin

Observed during T540 (#710): a `type: prompt` watcher fired every 2 minutes and
spent model tokens for ~12 minutes of sustained HOLD (CPU 79–94%, wave
saturation). Automation `aut_2acb26715001zixYVeIB6t7WAv` was deleted; this
tool and pattern replace it. Related: #712 (T542), #695 / T541 (sustained HOLD
pathology), T366/#453 (dispatch queue), T459 (orchestrator loop integration).
