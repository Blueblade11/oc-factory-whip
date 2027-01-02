# Skill/Rule Effect Prune Workflow (#1094)

Deterministic, zero-inference. Audit runs `tools/skill-rule-effect-audit.ps1` per window.
Rules showing no measurable effect (token delta 0, zero verify-fail/reopen/revert/gate-hit) are
pruning candidates. Pruning requires owner-reviewed issue/PR with safety classification.
Never auto-delete guardrails: stop-all, G7, human-auth, lease. G7 review for any resulting change.