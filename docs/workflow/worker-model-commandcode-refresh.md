# Command Code Provider — FREE Rotation, CHEAP Pin, Daily Diff (T584, #775, 2026-12-26)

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
| `commandcode/stealth/crux-alpha:free` | Crux Alpha | 1,048,576 | free only until 00:00 UTC 2026-01-05 |

All 4 are `eligible` and fresh in `infinite-quota-registry.json` (evidence `free tier (:free id) - $0
per request`, `source_urls: ["https://api.commandcode.ai/provider/v1/models"]`) and listed in
`buckets.free.entries` with `variants: []`, `default_variant: null`. They rotate with the existing
`opencode-go` free models at depth 1 (`hard_environment_facts` now reads "FREE = opencode-go free models
AND Command Code free models"). Depth 2 never uses free rotation; opencode-go free order is unchanged.

## CHEAP pin (exactly one Command Code paid model)

`commandcode/z-ai/glm-5.3-flash` is the **sole** Command Code entry in `buckets.cheap.entries` (owner
directive): 1,048,576 context, $0.15 in / $0.50 out / $0.03 cache read per 1M, GOAT boosted allowance
$100, `/chat/completions` + `/messages`, `variants: []`, `default_variant: null`. `z-ai/glm-5.3-flashx`
and all other Command Code paid models are deliberately NOT added.

**Temporary depth-1 lead (T590/#786, owner directive 2026-12-26, reversible):** this same model is also the top-level `lead` in `model-category-buckets.json`, so depth-1 dispatch tries it FIRST before the FREE rotation. Cooldown/exclude still applies and the free rotation cursor is unchanged. Remove the `lead` key to restore the previous free-first chain (no code change).

Cheapest paid chat audit on the catalog (input + 3×output per 1M): `tencent/hy4.1-flash` and
`tencent/hy4-flash` at $0.07 / $0.281 (composite $0.913) are the per-token cheapest; GLM-5.3 Flash
(composite $1.65) is the value pick because of the $100 GOAT allowance. Owner reported a `503
overloaded_error` on `/messages` only for GLM-5.3 Flash (`/chat/completions` unaffected); root cause
still to confirm with owner.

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
