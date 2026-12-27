# G7 & owner decisions

Use OpenCode's native `question` tool - structured prompt (header, self-contained question, options with concise descriptions, recommended first, free-form always available); never a plain-text question or a silent end-of-turn stall. Subagents return a `DECISION-REQUIRED` block for the orchestrator to convert. Record answers in the harness journal / DECISIONS. Full policy: `docs/workflow/owner-decisions.md`.

**G7 paths need explicit human review/merge**: `.github/**`, `tools/bootstrap.ps1`, `tools/backup.ps1`, `tools/restore.ps1`, `tools/doctor.ps1`, `config/opencode.json.template`, `agents/**`, canonical `config/AGENTS.md`, `modules/factory-config/config/AGENTS.md` (issue #680/T522 deploy gating). Never deploy a changed G7 file to live user config without owner approval.
