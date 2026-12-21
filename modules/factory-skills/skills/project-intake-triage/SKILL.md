---
name: project-intake-triage
description: Triage project-to-board improvement proposals produced by project-issue-intake.ps1. Use when intake proposals exist for review, when deciding which project improvements to file as factory issues or board tasks, or when asked to apply/reject an intake proposal. Never scans boards and never creates issues itself - the tool does the mechanical work; this skill only holds the classification and prioritisation judgment.
---

# project-intake-triage

Oscar-only judgment layer for T304 (issue #350). The deterministic tool
`project-issue-intake.ps1` owns scanning, redaction, dedupe keys and (on
`-Apply`) filing. This skill owns only the human/classification judgment:
what is worth filing, how it is classified, and whether it is approved.

Hard boundary: **this skill never scans a board and never creates an issue.**
If the proposals are missing or stale, run the tool (dry run) - do not read
project `.harness` files and do not open issues by hand as a substitute.

## Input

Proposals come from a factory-side directory (never a project root):

```
proposals.json / proposals.md  <-  pwsh modules/factory-tools/tools/project-issue-intake.ps1 \
    -OutDir <factory-side dir> [-Candidates <manual.json>]
```

Each proposal carries: key, signal, source project/task/evidence path, a
redacted evidence excerpt, suggested title/body and dedupe state
(`new` / `duplicate`). The registry, journals and boards stay untouched.

## Triage

1. Drop every proposal whose dedupe state is `duplicate` - the issue already
   exists; never file it twice.
2. Reject project-local noise. A proposal stays local (do not file) when it is:
   - a one-off environment hiccup (single failed stage with no repeat),
   - already fixed/resolved on the project's board or in a newer commit,
   - about the project's own product backlog rather than the factory
     (harness, agents, tools, workflow, docs),
   - unsupported by the excerpt (no actionable evidence),
   - a personal/local path, credential or machine-specific artifact.
3. Classify and prioritise the survivors exactly per `docs/ISSUE_POLICY.md`:
   class Epic/Feature/Bug/Improvement/Task, priority P0-P3. Classify once.
4. Merge related proposals (same root cause / same task) into one issue
   instead of filing near-duplicates; keep every source key in the body.
5. Decide what to file. When unsure, ask the owner - never silently discard.

## Applying (requires approval)

Filing is a separate, explicit step:

- Obtain orchestrator/owner approval first. Never run `-Apply` unattended.
- Run the tool with `-Apply -ApprovedBy <identity>`, a factory-side `-OutDir`
  and the factory board (`-BoardProject`). Do not pass a source project as the
  board.
- The tool files the issue, adds the board task, cross-links them and writes
  the receipt. Never file the issue by hand "because the tool failed" - record
  the failure and escalate instead.

## Hand-off back to the project agent

The project agent gets a **compact ack only** - one line per filed item:

```
ACK <issue URL> board=<Tnnn> status=filed
```

Never forward the full proposal, journal excerpts, logs or the evidence text.
The detail stays in the factory-side output directory; the project context is
not polluted with it.

## Never

- Write anything into a scanned project (no tasks, markers, config or commits).
- File issues without approval, or `-Apply` without `-ApprovedBy`.
- Touch G7 paths (`.github/**`, bootstrap/backup/restore/doctor,
  `config/opencode.json.template`, `agents/**`).
- Paste secrets, tokens, session ids or user paths into an issue.
