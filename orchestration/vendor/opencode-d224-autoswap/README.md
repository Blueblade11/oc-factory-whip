# opencode-d224-autoswap

Vendored OpenCode v2 server plugin for **D-224 automatic in-session model swap**
(T1090 / #1066). It replaces the manual "resume the child session on the next
selector-chain model" step when a child session hits a swap-eligible provider
error.

Repo source of truth: `orchestration/vendor/opencode-d224-autoswap/`.
Installed copy: `~/.config/opencode/orchestration/vendor/opencode-d224-autoswap/`
(synced by `tools/opencode-d224-autoswap-apply.ps1`).

## Behaviour

- **Trigger (primary):** the OpenCode `retry` session hook. On a swap-eligible
  provider error the plugin sets `event.decision = { retry: false }` (the failed
  model is never retried) and schedules a swap flow.
- **Trigger (fallback):** `session.step.failed` / `session.retry.scheduled`
  events, for failures the retry hook does not see. Deduped by an in-flight lock
  and a per-session duplicate window so hook and event paths never double-swap.
- **Swap flow (same session, D-224):**
  1. Child-session filter (`session.get(...).parentID`); primary sessions are
     refused unless `includePrimary: true` (or `onlyChildSessions: false`).
  2. Per-session cap (`maxSwapsPerSession`, default 3).
  3. Selector: `pwsh -NoProfile -File tools/worker-model-select.ps1 -Depth 1
     -SkipLocalProbe -ExcludeModel @(<failed full>,<failed base>)`; uses
     `selected_model`.
  4. Fail-closed paid guard: a candidate is safe only when it is in the
     selector's `category_buckets.free` / `category_buckets.local`, is
     `category: free|local`, or ends with `:free`. Any other candidate is paid
     and must pass `tools/paid-routing-guard.ps1 -Mode guard -Model <candidate>
     -SessionId <sessionID> -Json` (exit 0 AND `allowed === true`); otherwise
     the swap is refused and recorded.
  5. Best-effort `session.interrupt({ resume: false })`, then
     `session.switchModel({ sessionID, model })`, then `session.prompt` with a
     resume directive on the SAME session.
- **Ledger:** every decision (swapped / refused / no-candidate / capped / error)
  is appended as JSONL to `orchestration/state/d224-autoswap-ledger.jsonl`
  (gitignored) with timestamp, source, sessionID, agent, from/to model,
  error class/type/status, attempt, outcome, reason and guard verdict.
- **Error classes** mirror `tools/worker-429-detect.ps1`
  (`Get-WorkerSwapErrorClass`): `rate-limit`, `provider.go-active`,
  `provider.rejected`, `provider.unavailable`,
  `provider.health-probe-skipped`. Anything else is left untouched.

## Options (`plugins[].options` in `opencode.json(c)`)

| Option | Default | Meaning |
| --- | --- | --- |
| `maxSwapsPerSession` | `3` | Swap cap per session. |
| `onlyChildSessions` | `true` | Refuse primary sessions. |
| `includePrimary` | `false` | Allow primary-session swaps. |
| `subscribeEvents` | `true` | Enable the event fallback trigger. |
| `eventDuplicateWindowMs` | `10000` | Duplicate window for event-triggered errors. |
| `commandTimeoutMs` | `30000` | Timeout for selector / guard subprocess calls. |
| `resumePrompt` | see `src/setup.js` | Resume directive; supports `{errorClass}`, `{from}`, `{to}`. |
| `repoRoot` | resolved | Repo root holding `tools/worker-model-select.ps1`. |
| `selectorScript` | `<repoRoot>/tools/worker-model-select.ps1` | Selector override. |
| `paidGuardScript` | `<repoRoot>/tools/paid-routing-guard.ps1` | Guard override. |
| `ledgerPath` | `<repoRoot>/orchestration/state/d224-autoswap-ledger.jsonl` | Ledger override. |
| `powershellPath` | `pwsh.exe`/`pwsh` | PowerShell executable. |

The committed template pins `maxSwapsPerSession: 3` and
`onlyChildSessions: true`; `tools/opencode-d224-autoswap-plugin-drift-guard.ps1`
fails if the template plugin entry, package URL or those options drift.

## Tests

```
node --test orchestration/vendor/opencode-d224-autoswap/test/
```

PowerShell-side coverage (apply/verify, drift guard, real node run) lives in
`tools/opencode-d224-autoswap-apply-tests.ps1` and
`tools/opencode-d224-autoswap-plugin-drift-guard-tests.ps1`.

## Operations

```
pwsh tools/opencode-d224-autoswap-apply.ps1 apply   # sync repo vendor -> installed vendor path
pwsh tools/opencode-d224-autoswap-apply.ps1 verify  # read-only drift check
pwsh tools/opencode-d224-autoswap-plugin-drift-guard.ps1
```
