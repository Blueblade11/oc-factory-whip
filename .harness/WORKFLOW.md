# Harness Dispatch Retry Workflow (T332 / #400)

Operational checklist for recovering from worker-dispatch provider transport
failures. Policy and classification details:
[docs/workflow/worker-model-allocation.md](../docs/workflow/worker-model-allocation.md).

## When to invoke

- In the orchestrator dispatch loop when a subagent dispatch fails with a
  connection-level error (`ECONNREFUSED`, `ENOTFOUND`, `EAI_AGAIN`, 5xx), or
- From the 10-minute scheduled check (`-ScanSessions`, or fixture rehearsals),
  or with `-ScanJournal` to classify recorded `event` lines.

## Rehearsal (read-only)

```powershell
pwsh tools/worker-dispatch-retry.ps1 -HarnessDir <project>\.harness -Diagnose `
  -FailureText 'T501: connect ECONNREFUSED 127.0.0.1:8090' -FailedProvider llama-local
```

`-Diagnose` / `-DryRun` writes nothing and reports the planned classification,
provider-excluding re-selection, backoff and idempotency decision.

## Recovery run

```powershell
pwsh tools/worker-dispatch-retry.ps1 -HarnessDir <project>\.harness `
  -FailureText '<error text>' -FailedProvider <provider> -FailedModel <provider/model>
```

1. Confirm `classification.provider.transport >= 1` and inspect `actions`.
2. Verify `selected_model` / `fallback_chain` contain no candidate of the failed
   provider (selector previews with `-NoRotationAdvance -SkipLocalProbe`).
3. Consume only `due_retries` whose `next_retry_at <= now`; re-dispatch the
   same task brief with the re-selected model. Never dispatch a second copy of
   a task that is already `Assigned`, `InProgress`, or `queued`.
4. On `provider.rate-limit` (429): do **not** run this tool's transport path;
   keep the existing `worker-rate-limit-check.ps1` cooldown + in-session model
   swap. No provider circuit is opened by 429.
5. On `exhausted` (default 5 retries, backoff 30 s / 2 m / 5 m / 10 m / 15 m)
   or `escalated: true` (empty/unexcludable selector chain): escalate to
   Oscar/owner; never silently drop the task.

## State and audit files

- `<harnessDir>/dispatch-retry-queue.json` — bounded retry queue (task id,
  `retry_key`, attempts, `next_retry_at`, `selected_model`, `failed_provider`).
- `orchestration/state/worker-model-health.json` — additive provider transport
  failure counters and circuit fields (shared with the companion health probe
  and circuit breaker, #399).
- `<harnessDir>/journal.jsonl` — one harness-compatible `event` line per
  re-queue (`type=dispatch-retry`); `tasks.json` is never mutated by this tool.
- `<harnessDir>/evidence/dispatch-retry/` — one JSON evidence record per retry.

## Safety invariants

- Never kill or restart OpenCode sessions or inference processes.
- Never touch Basalt-Ada `:8080`, `/v1/load` or model residency.
- Never double-cool a 429 through both the cooldown and provider-circuit paths.
- Acquire `<harnessDir>/state.lock` **before** reading `tasks.json` and the
  retry queue, and release it in `finally` on all paths, so concurrent
  invocations never lose a queue entry; dry runs never lock or write.
- Sanitize Bearer tokens, key=value secrets and URL userinfo credentials in all
  state, journal and evidence outputs.

Tests: `pwsh tools/worker-dispatch-retry-tests.ps1` (58 assertions, PS 7 + PS 5.1).
