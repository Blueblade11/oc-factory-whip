# Token audit & context budget

Daily audit cron `daily-rules-token-audit` (`0 9 * * *` UTC, #682/T523, shell-only 0 model tokens via `tools/rules-token-audit.ps1`; replaces prompt automation `aut_2aac3e3d5001AD9EGAAu6z9Cgw`) writes trend reports to `.harness/evidence/token-audit/`; baseline and offload method live in `.harness/evidence/T522/TOKEN-OFFLOAD-REPORT.md` plus `docs/workflow/harness-token-hygiene.md` (brief/report boilerplate, evidence references instead of inline logs).

## Rules (T1020/#992, owner 2026-12-30)
- **Every `.md` write:** assess token delta. Keep always-loaded files (`AGENTS.md`, harness-rules index, `config/AGENTS.md`) lean; move history/rationale to on-demand docs. Run `context-budget-lint.ps1` / `rules-token-audit.ps1` after editing.
- **Advisories => actionable:** any flag/warning from an audit/lint/review/automation becomes an issue+board task, a fix, or an explicit recorded `no-action + reason`. Never silently unconsumed.
- **Zero-token first:** prefer deterministic 0-inference enforcement (scripts/hooks/CI/lint/cron) over prompt text or LLM checks.

## Enforcement (zero-token)
- `context-budget-lint.ps1 -ChangedOnly -BaseRef <sha>`: per-file bytes + chars/4 token delta for changed `*.md`; FAIL on always-loaded budget breach, WARN on on-demand docs. Wired in CI preflight (keyed on changed `*.md`) and `.githooks/pre-push` (warn-only; install: `git config core.hooksPath .githooks`).
- `rules-token-audit.ps1`: on flags (non-DryRun) records one durable open advisory per flag in the T1140 advisory ledger (`.harness/state/advisory-ledger.json`, deduped by tool + payload hash); exit 1 on flags preserved (daily automation depends on it). Close: `advisory-ledger.ps1 -Verb resolve -Id <id> -ActionRef <issue-or-task>` or `-NoActionReason "<reason>"`.
- `advisory-action-guard.ps1`: fails on open advisories past TTL without resolution/no-action (CI preflight and cron/orchestrator consumers).

Related docs: `docs/workflow/context-budget.md` (per-turn context thresholds, lint, lossless DECISIONS compaction) and `docs/workflow/cost-practices.md`.
