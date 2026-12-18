# Worker Model Registries

Structured, version-controlled registries for the worker model allocation
cost-priority policy (T075, issue #161).

## Files

- `infinite-quota-registry.json` — eligibility registry for infinite/unlimited-quota models.
- `cheaper-models-audit.json` — periodic cheaper-model audit (top 3).
- `snapshots/` — immutable historical snapshots (one pair per audit run).

## Freshness

`max_age_days` (default 7) is stored in each registry. Entries/audits older
than `max_age_days` are treated as stale and skipped by the selector (fail
closed). Missing, stale, ambiguous or contradictory evidence => ineligible.

## Refresh

```
pwsh tools/worker-model-audit.ps1
```

Read-only freshness report:

```
pwsh tools/worker-model-audit.ps1 -Check
```

## Selection (dispatch time)

```
pwsh tools/worker-model-select.ps1
```
