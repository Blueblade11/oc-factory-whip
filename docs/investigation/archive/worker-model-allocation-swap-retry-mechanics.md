# Worker Model Allocation - Swap/Retry Mechanics (archive)

On-demand archive for [`../../workflow/worker-model-allocation.md`](../../workflow/worker-model-allocation.md)
sections "Automatic in-session swap - vendored OpenCode plugin (T1090 / #1066, D-257)"
and "Transport-failure retry / re-queue (T332/#400, PR #405; Q2)".
Preserves the detailed mechanics verbatim (canonical summary + pointer in the
workflow doc). Canonical records: `.harness/DECISIONS.md`, issues #1066/#400, PR #405.

## Automatic in-session swap - vendored OpenCode plugin (T1090 / #1066, D-257)

Auto-swap of child sessions stuck on a swap-eligible provider error. The vendored OpenCode v2 server plugin `orchestration/vendor/opencode-d224-autoswap/` (pinned in the config template as a local `file:///` package) handles the OpenCode `retry` hook and `session.step.failed` / `session.retry.scheduled` fallback events: on a swap-eligible error class (`tools/worker-429-detect.ps1`) it refuses the same-model retry, picks the next model via `tools/worker-model-select.ps1 -Depth 1 -SkipLocalProbe -ExcludeModel <failed full>,<failed base>`, then `interrupt` -> `switchModel` -> `prompt` resume directive on the **same** session. Child sessions only (`onlyChildSessions: true`), capped at `maxSwapsPerSession: 3` per session, fail-closed paid guard (`tools/paid-routing-guard.ps1` must return `allowed: true`; selector/guard failures refuse the swap), each decision appended to the gitignored JSONL ledger `orchestration/state/d224-autoswap-ledger.jsonl`.

- **Install / verify:** `pwsh tools/opencode-d224-autoswap-apply.ps1 apply|verify` syncs repo vendor source to `~/.config/opencode/orchestration/vendor/opencode-d224-autoswap` (idempotent; verify is read-only).
- **Drift guard:** `pwsh tools/opencode-d224-autoswap-plugin-drift-guard.ps1` (template must pin the vendored `file:///` URL with `maxSwapsPerSession: 3`, `onlyChildSessions: true`).
- **Tests:** `node --test orchestration/vendor/opencode-d224-autoswap/test/`, `pwsh tools/opencode-d224-autoswap-apply-tests.ps1`, `pwsh tools/opencode-d224-autoswap-plugin-drift-guard-tests.ps1`.
- **Details:** [`orchestration/vendor/opencode-d224-autoswap/README.md`](../../../orchestration/vendor/opencode-d224-autoswap/README.md).

## Transport-failure retry / re-queue - recovery on `provider.transport` (T332/#400, PR #405; Q2)

**Recovery on `provider.transport`:**

1. **Health/circuit:** atomically adds `consecutive_transport_failures`, `last_transport_failure_at`, `last_failure_model`, `last_error`, `circuit_open`, `circuit_state`, `circuit_open_until`, `source` under `providers.<provider>` in `orchestration/state/worker-model-health.json` (shared with T331/#399); 2 failures within 5 min open the circuit, a healthy probe half-opens/closes it; HTTP 429 never opens a circuit.
2. **Re-selection:** two read-only selector previews (`-NoRotationAdvance -SkipLocalProbe`): chain enumeration, then `-ExcludeModel` covering every candidate of the failed provider plus the failed model. Empty chain (`tier: none`) or unexcludable provider sets explicit `escalated: true` + `escalation_reason: no-healthy-candidate|failed-provider-not-excluded` in decision, queue entry and journal line.
3. **Bounded queue:** `<harnessDir>/dispatch-retry-queue.json`, backoff **30 s / 2 m / 5 m / 10 m / 15 m** (cap 15 min), default **5 retries** (`-MaxRetries`); exhaustion => `exhausted`/`escalated: true` -> owner. Due retries (`next_retry_at <= now`) reported in `due_retries`.
4. **Guards + locking:** reads `<harnessDir>/tasks.json`, re-queues only `Ready`/`AwaitingVerification`; suppresses `Assigned`, `InProgress`, `Verified`, `Completed`, `Blocked`, `Failed` and active sessions. Repeated failure with an existing `queued` entry is idempotent (`already-queued`, same `retry_key`). **`state.lock` is acquired BEFORE reading `tasks.json` and the retry queue**, serializing the entire read-modify-write of queue, health state and journal across concurrent dispatch loop / scheduled-check runs; `-DryRun`/`-Diagnose` never lock or write.
5. **Audit/redaction:** appends a journal-only `event` line (`cmd=event`, `type=dispatch-retry`, `retry_key`, `attempt`, `backoff_seconds`, `next_retry_at`, `selected_model`, `evidence`) to `<harnessDir>/journal.jsonl` (no `tasks.json` mutation; journal-derived rebuild stays valid) plus one JSON file in `<harnessDir>/evidence/dispatch-retry/`. Bearer tokens, `key=value` secrets and **URL userinfo** (`https://user:pass@host`) are redacted in all outputs.
6. **Diagnostic/safety:** `-DryRun`/`-Diagnose` rehearses classification, guards, selection preview and backoff with zero writes; `-ScanJournal` classifies journal transport lines (**unparseable timestamps fall back to check time**); `-ScanSessions` enables live `/api/session` scan (fixtures always scan). Never kill/restart sessions or inference processes; never load/unload/restart Basalt-Ada or touch `:8080`; never call `-MarkRateLimited` for 429. Tests: `pwsh tools/worker-dispatch-retry-tests.ps1` (58 assertions, PowerShell 7). See `.harness/WORKFLOW.md` for the dispatch-loop checklist.