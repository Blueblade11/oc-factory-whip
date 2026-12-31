# Worker Model Registries

Structured, version-controlled registries for the worker model allocation
cost-priority policy (T075, issue #161).

## Files

- `infinite-quota-registry.json` — eligibility registry for infinite/unlimited-quota models (`opencode-go` free + 4 `commandcode` `:free` models; T584/#775).
- `cheaper-models-audit.json` — periodic cheaper-model audit (top 3).
- `model-category-buckets.json` — FREE / CHEAP / LOCAL category buckets and provider allowlist (`free.providers`: `opencode-go`, `commandcode`); temporary depth-1 lead `basalt/qwen4-local#low` (T953/#890, remove `lead` to restore free-first); LOCAL entries: `basalt/qwen4-local` + GPU-local opt-in `llama-local/qwen3.5-4b`/`llama-local/qwen3.5-9b`; paid fallback is `commandcode/deepseek/deepseek-v4.1-flash`, 180k-capped.
- `snapshots/` — immutable historical snapshots (one pair per audit run, plus `*-commandcode-models.json` / `*-commandcode-free-diff.json` from the daily Command Code diff).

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

Daily Command Code `:free` diff/refresh (T584/#775; public catalog, no credentials):

```
pwsh tools/worker-model-commandcode-refresh.ps1          # refresh matched timestamps; snapshot+diff on change
pwsh tools/worker-model-commandcode-refresh.ps1 -Check   # read-only diff (exit 1 when out of sync)
pwsh tools/worker-model-commandcode-refresh-tests.ps1    # hermetic offline tests
```

Every normal run refreshes `last_verified_at` / `retrieved_at` on matched `commandcode` free entries so
they stay within `max_age_days` (7); a non-empty diff writes an immutable snapshot + diff record under
`snapshots/` and updates only `commandcode` entries in `model-category-buckets.json` and
`infinite-quota-registry.json`. Daily Windows Scheduled Task registration instructions (hidden
launcher pattern, no live task registered in T584) are in
[`docs/workflow/worker-model-allocation.md`](../../workflow/worker-model-allocation.md).

## Selection (dispatch time)

```
pwsh tools/worker-model-select.ps1
```
