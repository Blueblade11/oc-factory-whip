# Owner decisions — native question prompts (T062, issue #128)

Policy: whenever an outcome depends on a genuine **owner decision**, the
factory raises it as a structured prompt through OpenCode's native `question`
tool. A plain-text question, a silent end-of-turn stall, or a decision buried
in a status report are not acceptable channels.

## When a question prompt is required

Raise a prompt when the orchestrator (or a subagent via escalation) cannot
proceed without the owner choosing:

- approval / authorization for an operation or scope change;
- direction or trade-off choice between materially different options;
- release/merge gate that policy reserves to the owner;
- whether to resume, keep deferred, or close parked/deferred work;
- consent for a destructive or hard-to-reverse operation;
- genuinely ambiguous owner intent where guessing risks wrong work.

Do **not** prompt when a documented default exists, when the decision is the
orchestrator's own (decompose, dispatch, verify, integrate), or just to appear
active. One prompt per decision (or one call with a small batch of related
questions).

## Shape of the prompt (native `question` tool)

- `header`: short label (<= 30 chars), e.g. `"Deploy restart"`.
- `question`: self-contained — context, the decision, and consequences; the
  owner may not have the surrounding conversation in view.
- `options`: 2-4 choices, each `label` (1-5 words) + `description` (what it
  does, cost, side effects). Put the recommended option **first** and mark it
  `(Recommended)` in the description with the reason. Never remove the
  automatic free-form answer option.
- Use `multiple: true` only when the choices are genuinely combinable.

Example:

```
question: "PR #120 CI is green and all gates pass, but the branch-protection
  readback returns 404 to Oscar (non-admin). Merge via PR API with this
  limitation recorded, or leave it for you to merge?"
options:
  1. "Authorize Oscar to merge (Recommended)" — merge via PR merge API, G6
     limitation recorded in evidence.
  2. "Owner merges" — you merge on GitHub; no autonomous action.
  3. "Leave open" — no merge now.
```

## Subagent escalation

Subagents cannot prompt the owner directly. A subagent that reaches a genuine
decision or blocker ends its report with a `DECISION-REQUIRED` block:

```
DECISION-REQUIRED
- id: D1
- context: <one or two sentences; what was tried>
- question: <the decision the owner must make>
- options: A) <label> — <description> (recommended: <why>) | B) ... | C) ...
- if-no-answer: <safe default / Blocked state>
```

The orchestrator MUST convert each block into a native question prompt (it
must not silently pick for the owner or stall).

## Recording the answer

- Append a harness journal event: `harness.ps1 event -Project <p> [-Id <task>]
  -Type note -Detail "owner decision <id>: <question> -> <chosen option/answer> (asked <timestamp>)"`.
- Architecture-level choices go to `.harness/DECISIONS.md`.
- Authorization-bound operations use the `human-auth` skill ledger (scoped,
  single-use authorization; the native ask gate is its approval channel).
  **Exception (2026-12-21 owner directive, D-220 / issue #343):** PR merges into
  `Blueblade11`-owned repos do NOT use the ledger — see the waiver in
  `docs/workflow/autonomous-merge-policy.md`; G7 paths remain human-gated.
- Update the task's notes/status when the answer changes its course.

## Why the native `question` tool (alternatives considered, 2026-12-17)

| Mechanism | Verdict |
|---|---|
| OpenCode native `question` tool | **Chosen** — structured synchronous prompt, free-form answer built in, zero code, works for every agent that has the tool |
| Permission `ask` gates | Action-scoped only (specific tool actions), static config — wrong layer for general decisions |
| Automation / timers | Asynchronous notifications — not a synchronous decision prompt |
| Custom slash command / skill | Cannot itself render an interactive prompt; an instruction-only wrapper |
| Harness-engine code | Cannot create an OpenCode UI prompt; out of scope |

Smallest effective implementation: mandatory instruction in
`agents/orchestrator.md`, the global `config/AGENTS.md` (and its live deployed
copy), `orchestration/harness/README.md`, and the template
`orchestration/harness/templates/decision-question.md` (this document is the
reference).

## Limitations

- The `question` tool must be available to the orchestrating agent; subagents
  escalate in text instead.
- Prompting is a policy/instruction guarantee, not a hard engine gate; a
  session started from an outdated agent prompt may not follow it until the
  live copy is synced.
- A non-interactive/automated run (no human attached) must fall back to a safe
  default and record the unanswered decision.
