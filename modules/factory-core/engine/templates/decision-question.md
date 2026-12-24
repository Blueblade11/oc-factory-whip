# Decision question / escalation template (T062, issue #128)

Use this shape whenever a genuine owner decision is required. Full policy:
`docs/workflow/owner-decisions.md`.

## Orchestrator: native OpenCode question prompt

Call the `question` tool (one call may carry a small batch of related
questions):

```
question: <self-contained: context + the decision + consequences>
header:   <short label, <= 30 chars>
options:
  - label: "<recommended choice, 1-5 words>"
    description: "Why recommended. What it does, cost, side effects. (Recommended)"
  - label: "<alternative, 1-5 words>"
    description: "What it does; when to choose it."
  - label: "<safe/default alternative>"
    description: "What it does; when to choose it."
```

Rules:
- Put the recommended option first and mark it `(Recommended)` in the
  description with the reason.
- Never remove the automatic free-form answer ("Type your own answer").
- One question per decision (or a small batch of related ones). Do not ask
  when a documented default exists.
- Include enough context that the question stands alone.

## Subagent: DECISION-REQUIRED block (escalation)

Subagents cannot prompt the owner. End the report with:

```
DECISION-REQUIRED
- id: D1
- context: <what was tried / why this needs the owner>
- question: <the decision>
- options: A) <label> - <description> (recommended: <why>) | B) ... | C) ...
- if-no-answer: <safe default or Blocked state>
```

The orchestrator converts each block into a native question prompt.

## Record the answer

```
pwsh -NoProfile -File orchestration/harness/harness.ps1 event -Project <path> -Id <taskId> -Type note ^
  -Detail "owner decision D1: <short question> -> <chosen option/answer> (asked <UTC timestamp>)"
```

- Architecture-level decisions: also `.harness/DECISIONS.md`.
- Authorization-bound operations: use the `human-auth` skill ledger, EXCEPT
  PR merges into `Blueblade11`-owned repos (2026-12-21 directive D-220 / issue
  #343: ledger waived; G7 paths still human-gated).
- Update task notes/status when the answer changes course.
