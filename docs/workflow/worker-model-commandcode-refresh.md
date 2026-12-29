# Command Code Provider — FREE Rotation, Daily Diff (T584, #775, 2026-12-26)

Provider `commandcode` (`https://commandcode.ai`, GOAT plan) is wired into worker model allocation via
**registry/bucket data only** — `worker-model-select.ps1` stays provider-agnostic and hermetic.
`pin-validate.ps1` treats non-`opencode-go` providers as untracked/valid, and host-profile health gating
only gates providers listed in `provider_health.gate` (no `commandcode` gate), so Command Code free
entries are not dropped by pin validation or health gating.

## FREE rotation (4 `:free` models, cost $0, no thinking variants emitted)

| Provider-qualified id | Name | Context | Note |
|---|---|---|---|
| `commandcode/recursive/flint-v1.1:free` | Flint 1.1 | 262,144 | free tier |
| `commandcode/reflection/beam-contributor:free` | Beam 1.0 Contributor | 1,048,576 | free tier |
| `commandcode/stealth/glyph-cluster:free` | Glyph Cluster | 256,000 | free tier |
| `commandcode/stealth/crux-alpha:free` | Crux Alpha | 1,048,576 | **WORKER-QUARANTINED (T968/#927, 2026-12-29)** - 3/3 d2f-cutover subagent dispatches errored (output-token truncation x2, cancelled x1) with zero edits landed; excluded from worker-model-select rotation/fallback until a bounded worker-role usability test passes (short brief -> edits landed -> summary under reply cap). Catalog/registry eligibility unchanged; free-until 2026-01-05. |

All 4 are `eligible` and fresh in `infinite-quota-registry.json` (evidence `free tier (:free id) - $0
per request`, `source_urls: ["https://api.commandcode.ai/provider/v1/models"]`) and listed in
`buckets.free.entries` with `variants: []`, `default_variant: null`. They rotate with the existing
`opencode-go` free models at depth 1 (`hard_environment_facts` now reads "FREE = opencode-go free models
AND Command Code free models"). Depth 2 never uses free rotation; opencode-go free order is unchanged.

## No lead/CHEAP pin — paid fallback (T952/#888, owner directive 2026-12-27)

The temporary depth-1 `lead` override and the sole Command Code CHEAP pin were removed from
`model-category-buckets.json` because the model was too expensive. No Command Code paid entry
remains in `buckets.cheap.entries`; depth-1 dispatch is free-first again (the free rotation cursor
is unchanged), and the paid fallback is `commandcode/deepseek/deepseek-v4.1-flash` (180k-capped).
No other Command Code paid model is added.

## Daily free-model diff / refresh tool

`tools/worker-model-commandcode-refresh.ps1` (PowerShell 7, public no-auth catalog) computes the live
`:free` set, diffs it against the stored Command Code free entries (bucket `free.entries` +
eligible registry entries), writes an **immutable snapshot + diff record** under
`docs/registries/worker-models/snapshots/` when the diff is non-empty, and atomically updates ONLY the
Command Code entries (adds new free entries, marks disappeared registry entries ineligible, removes
them from bucket `free.entries`). **Every normal run refreshes `retrieved_at` and `last_verified_at` to
now for matched Command Code free entries**, keeping them inside the selector's `max_age_days` (7)
freshness window; other providers' entries are never touched. `-Check` is read-only (exit 0 in sync,
exit 1 diff, exit 2 input error, exit 3 fetch error; normal mode exits 0 on success). No credentials.

```powershell
pwsh tools/worker-model-commandcode-refresh.ps1          # daily refresh + diff
pwsh tools/worker-model-commandcode-refresh.ps1 -Check   # read-only diff report
pwsh tools/worker-model-commandcode-refresh-tests.ps1    # 39 hermetic assertions (offline fixtures)
```

## Daily Windows Scheduled Task — REGISTRATION INSTRUCTIONS ONLY

Do **NOT** register a live task in T584; these are deployment-only instructions. Mirror the
`OpenCode Worker Rate-Limit Check` hidden-launcher pattern (windowless VBScript; `wscript.exe //B
//NoLogo` suppresses UI and propagates the child exit code):

- **Name:** `OpenCode Command Code Free-Model Refresh` (daily)
- **Program/script:** `wscript.exe`
- **Arguments (exact):** `//B //NoLogo "D:\oc-factory-whip\tools\task-hidden-launcher.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\worker-model-commandcode-refresh.ps1"`
- **Trigger:** Daily (once per day; e.g. 04:00 local time, after the UTC day boundary)
- **Run as:** interactive user (InteractiveToken); no credentials stored in the task.

See [`worker-model-allocation.md`](worker-model-allocation.md) for the dispatch chains and
[`../registries/worker-models/README.md`](../registries/worker-models/README.md) for registry files.


## Worker-role usability verdict (T968/#927, 2026-12-29)

Vetting matrix record (per #921 "Command Code GOAT free models: worker-role usability"):

| Model | implementer | general | verifier | explorer | Verdict |
|---|---|---|---|---|---|
| commandcode/recursive/flint-v1.1:free | unproven (no worker-role evidence in this change) | unproven | unproven | unproven | remains in rotation (catalog-eligible) |
| commandcode/reflection/beam-contributor:free | unproven | unproven | unproven | unproven | remains in rotation |
| commandcode/stealth/glyph-cluster:free | unproven | unproven | unproven | unproven | remains in rotation |
| commandcode/stealth/crux-alpha:free | **FAIL** (d2f S1: truncation, 0 edits) | **FAIL** (d2f S3: truncation, 0 edits; S2 cancelled before landing) | unproven | unproven | **QUARANTINED** from worker dispatch (selector excludes; see model-category-buckets.json worker_quarantine) |

Evidence: issue #927 (2026-12-28 d2f-cutover dispatch). Re-enable only with fresh worker-role evidence.
