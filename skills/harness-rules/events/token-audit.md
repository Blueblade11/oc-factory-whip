# Token audit & context budget

Daily audit cron `daily-rules-token-audit` (`0 9 * * *` UTC, #682/T523, shell-only 0 model tokens via `tools/rules-token-audit.ps1`; replaces prompt automation `aut_2aac3e3d5001AD9EGAAu6z9Cgw`) writes trend reports to `.harness/evidence/token-audit/`; baseline and offload method live in `.harness/evidence/T522/TOKEN-OFFLOAD-REPORT.md` plus `docs/workflow/harness-token-hygiene.md` (brief/report boilerplate, evidence references instead of inline logs).

Related docs: `docs/workflow/context-budget.md` (per-turn context thresholds, lint, lossless DECISIONS compaction) and `docs/workflow/cost-practices.md`.
