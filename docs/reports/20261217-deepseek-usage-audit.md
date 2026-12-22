# DeepSeek API usage audit and optimisation (T054, issue #110)

> **Condensed 2026-12-22 (T302, issue #346).** Historical audit; full cost
> tables, reconciliation math and recommendations remain in git history
> (`git log --follow -p -- docs/reports/20261217-deepseek-usage-audit.md`).
> Canonical records were not modified.

## Outcome summary

- **Scope/method (2026-12-17):** read-only snapshot copy of the OpenCode v2
  session DB; 15,045 requests total, 335 metered DeepSeek requests across two
  sessions. Reusable tool: `tools/deepseek-usage-audit.py` (stdlib Python).
- **Cost finding:** OpenCode's `cost` display uses flat off-peak rates, so
  DeepSeek peak-hour spend (01:00–04:00 and 06:00–10:00 UTC, weekdays ex-CN
  holidays) is invisible there; peak recomputation found ~$0.3762 avoidable on
  this dataset. Baseline reconciliation matched to within two absent requests.
- **Disposition:** no unsafe optimisation forced; no architecture, config, model
  or engine change. Current enforcement lives in the UTC price gate
  ([`../deepseek-price-gate.md`](../deepseek-price-gate.md)) and the
  dispatch-layer schedule
  ([`../model-time-routing.md`](../model-time-routing.md),
  [`../workflow/worker-model-allocation.md`](../workflow/worker-model-allocation.md)).
  Non-blocking recommendations: schedule heavy work off-peak, pin one model
  variant per billable session, compact earlier, audit Gemini spend separately.

## Canonical records

- Issue: https://github.com/Blueblade11/oc-factory-whip/issues/110 (T054)
- Tool: `tools/deepseek-usage-audit.py`; reproduce:
  `python tools/deepseek-usage-audit.py --out .harness/evidence/T054/tool-out --day 2026-12-16`
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
