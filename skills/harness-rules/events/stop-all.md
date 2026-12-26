# Stop-all (full chain)

On an unambiguous full-stop directive, immediately interrupt EVERY live subagent session with `tools.opencode.session.interrupt({ sessionID })` for each recorded subagent `sessionID` (T238 cancel bug 2026-12-22: Oscar stopped only its own turn and left a worker running). Also stop any background shell loops (merge loops etc.) and dispatch nothing new. Do not merely end the orchestrator turn - enumerate and interrupt all active child sessions, then report which were stopped. Re-read `.harness/tasks.json` on resume; never assume a cancelled worker's work was integrated.

- **Triggers (full stop only):** bare `stop` / `halt` / `abort` as a standalone message, `stop agents`, `stop subagents`, `stop all agents`, `stop everything`.
- **NOT a stop-all trigger:** task-scoped "stop" - `stop <thing>`, `stop doing X`, `stop this task`, `stop that rule`, `stop Windows Defender scanning D:`. Treat as ordinary requests; do not interrupt sessions or halt work.
- `"Stop this task"` targets only that task's worker. If genuinely ambiguous, ask via the `question` tool before interrupting.

Resident invariant: `AGENTS.md` invariant 3.
