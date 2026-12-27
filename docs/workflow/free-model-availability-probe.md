# Free-Model Availability Probe (T229, #316)

Daily re-verification of the free `opencode-go` worker models so the cost-first
dispatch rotation does not silently shrink to the paid fallback.

## Why

`tools/worker-model-select.ps1` builds the depth-1 free rotation from the
eligible entries of `docs/registries/worker-models/infinite-quota-registry.json`
and treats entries older than `max_age_days` (default 7) as stale/ineligible.
Nothing re-verified eligibility on a schedule, so after a week every free entry
went stale and depth 1 fell through to `basalt/qwen4-local` /
`commandcode/deepseek/deepseek-v4.1-flash`. The availability probe closes that gap: it probes each
eligible free model and refreshes `last_verified_at` on success, or records the
model as rate-limited (cooldown) / unavailable (ineligible).

## Tool

`tools/worker-model-availability-probe.ps1` (standalone tool; no compatibility
shim - it lives directly under `tools/` per the T229 file scope).

For every registry entry with `eligibility_status == eligible` (provider
`opencode-go` or unspecified) it:

1. skips local-provider entries (`basalt/*`, `llama-local/*`) - the probe never
   performs inference against the local Basalt model;
2. skips models that are currently cooling off (unless `-IgnoreCooldown`);
3. issues one cheap inference probe (or one presence check in `scan` mode);
4. on success, refreshes the entry's `last_verified_at` to now (keeps it fresh
   for the selector);
5. on a rate limit / quota error, writes a cooldown entry to the shared
   cooldown state (the same schema the selector already honors);
6. on a provider error or a confirmed model-gone result, sets the entry's
   `eligibility_status` to `ineligible`;
7. appends one JSONL audit record per model plus a run summary.

## Authentication and endpoint (open risk resolved)

The probe authenticates **without ever handling a secret**:

- The OpenCode credential store holds the `OpenCode` provider credential
  (visible as `stored` in `opencode auth list`); the running OpenCode server
  uses it. The probe never reads, exports, prints or copies it.
- The probe issues the cheap call through the local OpenCode server with
  `opencode api post /api/experimental/generate/text -d '<json>'`. The
  `opencode api` CLI owns the local-server authentication (a direct HTTP request
  to the server endpoint returns `401 Unauthorized` without it).
- Request body: `{ "prompt": "Reply with exactly: OK", "model": { "providerID":
  "opencode-go", "id": "<model_id>" } }`. The endpoint is stateless, uses the
  server base configuration and no tools/session. It exposes no `max_tokens`
  field, so cheapness comes from the minimal prompt asking for a one-token
  answer; the response is `{ "data": { "text": "OK" } }`.
- Provider failures come back as structured bodies (`ProviderRequestError` with
  `reason`/`status`/`retryAfterMs`, `ModelNotFoundError`, `UnauthorizedError`,
  `ServiceUnavailableError`), which the probe classifies.

The probe escapes embedded JSON quotes (`\"`) for the native command automatically.

### Downgrade: `-Transport scan`

If the server generate endpoint is unavailable, `-Transport scan` performs a
models-endpoint presence check (`opencode models`, or `-ModelsFixturePath`)
composed with the cooldown state that `worker-rate-limit-check.ps1` maintains
from recent subagent session errors. A present model refreshes
`last_verified_at` (weaker evidence), an absent one is marked ineligible, and
cooling models are skipped. The scan never performs inference.

## Outcome mapping

| Probe result | Registry / cooldown action |
|---|---|
| success (`data.text`) | `last_verified_at = now` |
| rate limit / quota (`reason=rate_limit`, `status=429`, or a rate-limit message) | cooldown entry, duration `clamp(retry_after, 60s, CooldownMinutes*60)` (default cap 60 min); an existing later expiry is preserved |
| overloaded (`reason=overloaded`) | cooldown entry |
| provider error (`reason=provider`, 5xx, provider-not-found, invalid request) | `eligibility_status = ineligible` - only when at least one model verified OK in the same run; otherwise the run fails and the registry is left unchanged (provider-wide guard) |
| model gone (`ModelNotFoundError`) | `eligibility_status = ineligible` after `-ModelGoneAttempts` (default 2) - a transient 404 is not trusted on the first result |
| authentication error | no registry/cooldown change; the run fails (exit 3) |
| server unavailable / unparseable output | no registry/cooldown change; the run fails or is partial |

## State files

- **Registry** `docs/registries/worker-models/infinite-quota-registry.json`:
  only `last_verified_at` and `eligibility_status` are touched, as surgical
  text patches - untouched entries keep their exact bytes. The patched text is
  re-parsed and validated before the atomic write. A corrupt/missing registry
  fails closed (exit 2) with nothing written.
- **Cooldown** `orchestration/state/worker-model-cooldown.json` (gitignored):
  shared with `worker-rate-limit-check.ps1`; entry per `providerID/modelID`
  with `model`, `rate_limited_at`, `cool_off_until`, `source`
  (`availability-probe`), `retry_after_ms`, `last_status`. Existing entries are
  preserved, expired entries are pruned on write. The selector omits cooling
  models from `selected_model`/`fallback_chain` until `cool_off_until`.
- **Audit** `orchestration/state/worker-model-availability-audit.jsonl`
  (gitignored): one line per probed model
  (`type=model_probe`, `run_at`, `model`, `outcome`, `action`, `reason`,
  `http_status`, `retry_after_ms`, `attempts`) and one `run_summary` line
  (`status`, `counts`, `notes`).
- With `-DryRun` the per-model `action` values describe what *would* be done;
  nothing is written (no registry, cooldown or audit change).

## Safety

- Never starts, stops, unloads or restarts any inference server; no server
  control endpoint is called.
- Never performs inference against the local Basalt model - local-provider
  entries are skipped and recorded as `skipped_local`.
- No credentials are read, printed or written; no secret is logged.
- The probe itself writes only the registry, the cooldown state and the audit
  log (all suppressed by `-DryRun`).

## Exit codes

| Code | Meaning |
|---|---|
| 0 | run completed (models may have been cooled/marked ineligible - that is a successful outcome) |
| 1 | partial: some models probed, but at least one transport/auth error |
| 2 | corrupt or missing registry (fail closed, nothing written) |
| 3 | run failed: no definitive probe (auth/transport/provider-wide failure) or a state write failed |

## Commands

```powershell
pwsh tools/worker-model-availability-probe.ps1                  # daily run (api transport)
pwsh tools/worker-model-availability-probe.ps1 -Transport scan   # downgrade: presence check
pwsh tools/worker-model-availability-probe.ps1 -DryRun           # probe, write nothing
pwsh tools/worker-model-availability-probe.ps1 -IgnoreCooldown   # re-probe cooling models
pwsh tools/worker-model-availability-probe-tests.ps1             # offline tests, PowerShell 7
```

## Daily scheduled task (deployment step - NOT registered by this change)

**Canonical registration (this machine):** OpenCode shell cron
`worker-model-availability-probe` (`10 5 * * *`, UTC) — see
[`config/cron-registry.json`](../../config/cron-registry.json) and
[`cron-registry.md`](cron-registry.md).

The Windows Scheduled Task example below is a legacy/manual fallback; nothing
is registered live by this doc. To deploy on a machine without the OpenCode
cron (one run per day, after the weekly registry refresh window):

```powershell
$action  = New-ScheduledTaskAction -Execute 'pwsh.exe' `
    -Argument '-NoProfile -File "D:\oc-factory-whip\tools\worker-model-availability-probe.ps1"' `
    -WorkingDirectory 'D:\oc-factory-whip'
$trigger = New-ScheduledTaskTrigger -Daily -At 05:10
Register-ScheduledTask -TaskName 'OpenCode Worker Model Availability Probe' `
    -Action $action -Trigger $trigger `
    -Description 'Daily availability probe of free opencode-go worker models (T229)'
```

Register it only with owner approval; the probe is read/write-limited to the
registry, cooldown state and audit log.

## Tests

`tools/worker-model-availability-probe-tests.ps1` is hermetic (mock transport,
temp fixtures, no CLI/network) and covers: fresh registry rewrite with
byte-preserved untouched entries, rate limit -> cooldown (schema, clamp,
preservation, pruning), provider error -> ineligible, provider-wide guard,
model-gone confirmation and transient-404 recovery, corrupt registry
fail-closed, cooling skip / `-IgnoreCooldown`, the local-provider guard, dry
run, raw CLI-output parsing, corrupt cooldown tolerance, selector schema
compatibility, and a static guard that the probe contains no server-control
patterns.

```powershell
pwsh tools/worker-model-availability-probe-tests.ps1                              # 78 assertions
```

## Limitations

- One minimal prompt per model; a model that answers short prompts but fails
  real work is still "available" - the dispatch attempt remains the authority.
- The generate endpoint has no `max_tokens`, so the probe cannot hard-cap the
  completion; the prompt asks for a one-token answer.
- `scan` mode cannot detect rate limits by itself - it relies on the session
  error scan performed by `worker-rate-limit-check.ps1` in the shared cooldown
  state, and its presence evidence is weaker than a real inference probe.
- Provider-wide failures are never written to the registry (guard), so a
  long provider outage leaves entries stale rather than wrongly ineligible.
