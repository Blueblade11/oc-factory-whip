# Worker Model Allocation — Cost Priority

Owner directive 2026-12-17. Governs **temporary grunt-work workers only**
(dispatched subagents / delegated worker tasks). Does NOT govern Oscar's primary
model or mandatory independent verification.

## Strict priority order

1. Verified infinite-quota models (infinite-quota eligibility registry).
2. Available local models (live read-only probe at dispatch time).
3. Audited cheaper models (top 3 from cheaper-model audit).

Reserve limited-quota premium models for Oscar orchestration, complex reasoning,
difficult debugging and critical decisions.

## Components

### 1. Infinite-Quota Eligibility Registry
Periodically fetch OpenCode Go docs + models endpoint; classify a chat model as
eligible only when cost input/output price == 0 AND `go.monthly_usage == null`
with no contradictory signals. Missing/stale/ambiguous/contradictory => ineligible.
Fields: model_id, provider, eligibility_status, source_urls, evidence,
retrieved_at, last_verified_at, caveats. Historical snapshots preserved.

Staleness: entries older than `max_age_days` (default 7, configurable) are
effectively ineligible.

### 2. Local Model Availability
Local = inference instances currently available on the machine. Detected at
dispatch time via read-only GETs (Basalt `/v1/models`/`/v1/status`,
llama.cpp `/health`). Never start/stop/unload/restart anything.

### 3. Cheaper-Model Audit
Same cadence. Rank top 3 paid chat models by cost, capability, context, reliability.
Exclude free (tier-1), decision/embedding types, missing/ambiguous pricing.
Reassess each audit; no stale claims.

## Operating rules

- Strict tier order 1 -> 2 -> 3.
- Escalate only when necessary.
- Escalation when no eligible model: selector exits non-zero with
  "no eligible worker model — escalate to Oscar/owner".

## Audit cadence

Periodic (e.g. weekly). Command: `pwsh tools/worker-model-audit.ps1`.
Scheduling is a deployment step (not created here).

## Selection results

Selector prints JSON `{ selected_model, tier, reasons, registry evidence
timestamps, local availability snapshot, checked_at }`. Optional `-RecordPath`
appends an audit record.

## Example usage

```
pwsh tools/worker-model-select.ps1
pwsh tools/worker-model-audit.ps1 -Check
```
