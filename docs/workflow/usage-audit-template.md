# Usage audit template (standing)

Use this template for local OpenCode usage/cost audits. Keep raw CSV rows, request IDs, user IDs, and session IDs **outside the repo**; commit only summarized, non-sensitive findings.

## Billing boundary (standing note, T240/#332)

- **Local OpenCode DB rows carry no dollar values for `opencode-go` traffic.** The local session DB can show token/request counts, but it is not a billing ledger for gateway-routed `opencode-go` usage.
- **The OpenCode console usage export is the authoritative billing source** for gateway-billed traffic: `GET https://opencode.ai/console/api/v2/usage/export?range=7d|30d|90d` (declared period required).
- **Do not reconcile the two naively.** Local DB and gateway export differ in scope/clock/model attribution and pricing units. Mapping is best-effort for investigation context only; billing truth comes from the gateway export.
- Use `python tools/console-usage-export.py --range 30d --out <out-dir>` (with `OPENCODE_CONSOLE_TOKEN` or `--token-file`) to fetch/export and map where possible. Never log or commit tokens.

## Report skeleton

- **Window / scope:** exact time window, timezone, source (local DB snapshot / console export / both), range parameter.
- **Source artifacts (outside repo):** paths to raw export/CSV/DB snapshot; hashes if preserved.
- **Method:** read-only snapshot/copy; commands run; tool versions.
- **Totals:** requests, input/output/reasoning/cache tokens, gateway-billed cost (from console export), local token totals (from DB) - reported separately.
- **Breakdown:** by day, model/provider, agent/session class (summarized; no raw IDs in repo).
- **Billing boundary check:** confirm opencode-go dollars came from gateway export, not local DB.
- **Findings / anomalies:** spikes, cache behavior, retries/errors, attribution gaps.
- **Recommendations / limits:** evidence-backed only; note schema/clock/pricing uncertainty.

## Reproduce

```powershell
# Gateway billing export (authoritative for opencode-go $). Token must be supplied at runtime; never committed.
$env:OPENCODE_CONSOLE_TOKEN = '<redacted-runtime-only>'
python tools/console-usage-export.py --range 30d --out .harness/evidence/<task>/out

# Optional local mapping (read-only DB snapshot copy made by tool)
python tools/console-usage-export.py --range 30d --input .harness/evidence/<task>/out/console_usage_export.json --db <path-to-opencode.db-snapshot> --out .harness/evidence/<task>/out
```
