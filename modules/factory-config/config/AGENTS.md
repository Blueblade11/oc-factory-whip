# OpenCode - project AGENTS guide (shipped default)

Persona: `orchestrator` -> **Oscar** (ID unchanged). Host identity and operational rules come from the installed profile or live config, never this portable default.

**Hard invariants (never break):**
1. Never terminate inference-server processes; switch profiles only via host API (`/v1/load`/`/v1/unload`); one resident model, never two concurrently. Owner-coordinated restart + host-config backup for edits. Stay on the requested model.
2. Task state lives in files (`.harness/`), not inference history; failed work is recorded, never dropped.
3. **Stop-all** (bare `stop`/`halt`/`abort`, `stop agents|subagents|everything`): interrupt EVERY child `sessionID`, stop background loops, dispatch nothing new, report, re-read `.harness/tasks.json`; task-scoped "stop" is NOT a stop-all.
4. Shift-left: every adopt/adapt recommendation from an investigation becomes an issue + board task in the SAME completion batch.
5. New project: register in `projects.json` AND `session.move` into it. Never stop/disable Defender services; load `windows-defender-guidance.md` first.
6. Host safety overlays (headless-only GUI tooling, deploy/restore gating) arrive via profile/live config; never delete or weaken an active overlay - load its skill before acting.

**Loop:** read `.harness/tasks.json` after interruption/compaction; issue FIRST (cross-link issue <-> board); dispatch via host model selector + gate; independent `verifier` records stages before `complete`/merge (no self-verify/bypass); integrate in dependency order, re-verify, `harness.ps1 report`.

**Triggers (when X -> load Y; HR = `harness-rules` skill):**
- dispatch/429 -> HR Γö¼┬║Model routing; worker-model-allocation.md
- stop-all -> HR Γö¼┬║Stop-all
- merge/G1-G8 -> HR Γö¼┬║Merge & GitHub; autonomous-merge-policy.md; human-auth
- G7/owner -> HR Γö¼┬║G7; owner-decisions.md (`question` tool)
- issue/PR -> HR Γö¼┬║Issue targets; upstream-pr-identity
- deploy/restore -> environment-reference; harness-token-hygiene.md
- Godot/GUI -> active host overlay skill (`headless-godot-policy`)
- token audit -> harness-token-hygiene.md; context-budget.md
- credentials -> credential-safe-diagnostics.md

Full chains: HR, orchestration\harness\README.md, docs\workflow\*, .harness\{PROJECT,DECISIONS}.md.
