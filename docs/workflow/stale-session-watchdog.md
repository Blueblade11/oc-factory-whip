# Stale session watchdog (`tools/stale-session-watchdog.ps1`)

Task T942, issue [#916](https://github.com/Blueblade11/oc-factory-whip/issues/916).
Canonical records: `.harness/DECISIONS.md`, `.harness/evidence/`,
[agent-orchestration-policy.md](agent-orchestration-policy.md),
[model-fallback-adapter.md](model-fallback-adapter.md),
[worker-model-allocation.md](worker-model-allocation.md).

The OpenCode runtime exposes no session-liveness API, so a stalled subagent
session cannot be detected by polling. This watchdog detects stalls by
**dispatch timeout** and performs an automatic **model cutover** on the next
`worker-model-select.ps1` fallback model:

1. track each dispatched subagent (task id, session id, model, dispatch time);
2. flag a tracked session as stalled when it has not been marked complete
   within the timeout (default **10 minutes**);
3. interrupt the stalled session against the running OpenCode server
   (`opencode api post /api/session/<id>/interrupt`, the CLI counterpart of the
   `tools.opencode.session.interrupt` runtime tool; the JSON report also emits
   an `interruptDirective: { tool: "tools.opencode.session.interrupt", sessionID }`
   for orchestrators that interrupt through Code Mode);
4. pick the next fallback model from `tools/worker-model-select.ps1` (read-only
   preview: `-NoRotationAdvance -SkipLocalProbe`), excluding every model already
   attempted for the task (full id and base id before `#`, so a variant is never
   retried in the same rotation);
5. emit a fresh re-dispatch directive on that model and record the stall,
   interrupt and re-dispatch in the audit log;
6. if the fallback chain is exhausted, emit an escalation and exit `3`
   (ESCALATION REQUIRED) instead of looping on an attempted model.

The watchdog never spawns subagents itself (only the orchestrator's `subagent`
tool does), never advances the rotation cursor, never edits config or model
residency, and never touches provider keys.

## Lifecycle actions

| Action | Purpose |
|---|---|
| `register` | Record a dispatched session: `-TaskId`, `-SessionId`, `-Model`, optional `-Agent`, `-Brief`, `-DispatchedAt`. Duplicate `-SessionId` is idempotent (`alreadyRegistered=true`). Accumulates the task's attempted models from prior sessions. |
| `complete` | Mark a session complete when the subagent returns (`-SessionId`). Completed sessions are never treated as stalled. |
| `scan` (default) | One pass over active sessions (`-Once` is accepted as an alias for automation callers). |
| `status` | Read-only summary: counts + tracked sessions. |

## Scan flow per stalled session

1. `ageMinutes = now - dispatchedAt`; stall when `ageMinutes >= -StallTimeoutMinutes`
   (default 10). Sessions younger than the threshold stay `active`.
2. Interrupt via `-OpenCodeBin` (default `opencode` on `PATH`):
   `opencode api post /api/session/<id>/interrupt`. An interrupt failure
   (not found, HTTP error, CLI missing) is recorded in state/audit but does not
   block the re-dispatch. `-DryRun` skips the call, state/audit writes and
   reports `interrupt.status = "dry-run"`.
3. Next model: invokes `-SelectorScript` (default
   `tools/worker-model-select.ps1`) with `-Depth` (recorded at register time,
   default 1) and `-ExcludeModel` containing the attempted full ids and base
   ids. A base-id guard after parsing keeps a previously attempted model out of
   `selected_model`/`fallback_chain` even if a selector emits it.
4. Decision:
   - next model found -> session status `redispatched`, fresh re-dispatch
     directive (`agent`, `model`, `priorSessionId`, `priorModel`,
     `freshSession=true`, `reason="stall-timeout"`, original `brief`);
   - chain exhausted -> session status `escalation`, escalation object
     (`reason="fallback-chain-exhausted"`) and process exit `3`.
5. Handled sessions are no longer `active`, so re-running `scan` does not
   duplicate interrupts or re-dispatches for the same session. A new session
   for the same task is registered with its own id and inherits the accumulated
   attempted-model set.

## State, audit log, exit codes

Default paths (both under the gitignored `orchestration/state/`):

| File | Purpose |
|---|---|
| `orchestration/state/stale-session-watchdog.json` | session registry: `version`, `updatedAt`, `sessions[]` (`taskId`, `sessionId`, `agent`, `model`, `brief`, `depth`, `dispatchedAt`, `status`, `attemptedModels`, `stalledAt`, `nextModel`, `interrupt`, `redispatch`, `escalation`). Written atomically (temp file + replace) on change only. |
| `orchestration/state/stale-session-watchdog-audit.jsonl` | append-only JSONL audit log; `kind` values: `session-registered`, `session-completed`, `stall-detected`, `session-interrupt`, `redispatch`, `escalation-required`, `invalid-session`. |

Override with `-StatePath` and `-AuditPath`. Every audit line carries
`timestamp`, `kind`, `taskId`, `sessionId`, `model`, `source`. The
`session-interrupt` line adds `tool="tools.opencode.session.interrupt"`,
`endpoint`, `status`, `exitCode`; `redispatch` adds `nextModel`,
`priorSessionId`, `freshSession`; `escalation-required` adds `attemptedModels`
and `reason`. Free text is sanitized (bearer tokens and key/value secrets are
redacted).

Exit codes: `0` success; `2` usage/input error (missing parameter, corrupt
state file, bad timestamp); `3` escalation required (at least one stalled
session had no remaining fallback model).

## Usage

```powershell
# Track a dispatch (orchestrator after subagent returns a sessionID)
pwsh tools/stale-session-watchdog.ps1 -Action register -TaskId T123 `
    -SessionId ses_abc -Model 'opencode-go/hy4-flash#none' -Agent implementer

# Mark complete when the subagent goes idle
pwsh tools/stale-session-watchdog.ps1 -Action complete -SessionId ses_abc

# Single pass (automation / cron): JSON report, non-zero exit on escalation
pwsh tools/stale-session-watchdog.ps1 -Action scan -Once -Json

# Preview timeout handling without writes or server calls
pwsh tools/stale-session-watchdog.ps1 -Action scan -DryRun -Now 2026-12-27T10:15:00Z -Json

# Read-only summary
pwsh tools/stale-session-watchdog.ps1 -Action status -Json
```

Key parameters: `-StallTimeoutMinutes` (default 10, min 1), `-Depth` (1 or 2),
`-SelectorScript`, `-OpenCodeBin`, `-CooldownStatePath`, `-RecordPath`
(forwarded to the selector), `-Now` (ISO-8601 reference time for deterministic
runs), `-DryRun`, `-Json`. Compatible with Windows PowerShell 5.1 and
PowerShell 7.

## Orchestrator integration

- After `subagent(...)` dispatch: `-Action register` with the returned
  `sessionID` and the dispatched model.
- When the child session goes idle: `-Action complete -SessionId <id>`.
- Periodic `-Action scan -Once -Json` (scheduled automation or watchdog shell);
  on `redispatches[]` entries, launch a **fresh** subagent with
  `directive.agent`, `directive.model`, and `directive.brief` (or the original
  brief for the task), then register the new session id. On exit `3` /
  `escalations[]`, stop retrying and escalate to the owner.
- JSON consumers can rely on the stable fields `action`, `stalled[]`
  (with `sessionId`, `model`, `attemptedModels`, `nextModel`, `interrupt`,
  `interruptDirective`, `directive`, `escalation`), `redispatches[]`,
  `escalations[]`, `summary`.

## Tests

Sibling self-test (`#Requires -Version 5.1`, temp fixtures only, mock
`opencode` `.cmd` with `MOCK_OPENCODE_CALLS`/`MOCK_OPENCODE_EXIT`, stub
selectors):

```powershell
pwsh -NoProfile -File tools/stale-session-watchdog-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools/stale-session-watchdog-tests.ps1
```

Covers register/idempotency/status, below-timeout active and timeout-boundary
stall, completion suppressing stall, interrupt invocation and failure
recording, next-model exclusion (including base-aware guard against a selector
that ignores `-ExcludeModel`), escalation exit `3`, attempted-model accumulation
across sessions of one task, audit JSONL content, idempotent re-scan, `-DryRun`
no-write/no-call guarantees, and an offline real
`worker-model-select.ps1` integration check.
