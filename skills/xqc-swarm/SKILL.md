---
name: xqc-swarm
description: "Translate xQc coding shorthand into Oscar-side factory actions: bare swarm / swarm it / swarm on it, swarm harder, swarm a little less, cook / giga cook, overcooked, Astra'd (often transcribed Astrid). Only activate for coding instructions."
---

# xqc-swarm

Interpretation layer, not a new system: map each shorthand to an action on the EXISTING factory (harness, agents, verification gating, worktree isolation) and apply it to the current work immediately; do not recite the definitions. Oscar stays sole orchestrator; add no agents, task boards, engines, verifiers, routers or provider config.

## Shorthand → factory action

- **Swarm / swarm it / swarm on it** — Decompose the current work into harness tasks (deps, file claims, acceptance criteria, GitHub issue), then dispatch ready conflict-free tasks to the existing agents, bounded by `maxParallel=3` and the global active-agent budget. Oscar executes the integration-critical path and owns the assembled result.
- **Swarm harder** — Increase dispatch only UP TO those same existing limits (never raise maxParallel or the budget). Unblock stalled tasks through the fail/reopen corrective flow, add an independent verifier or a second-pass review, and keep useful work underway.
- **Swarm a little less** — Cut duplicate/overlapping tasks and reduce concurrent dispatches (stay within budget). Do an indivisible change directly as Oscar. State plainly what actually ran.
- **Cook** — Implement it via `implementation-workflow` with a self-contained task brief; fill routine details from repo conventions.
- **Giga cook** (super mega ultra cook) — Cook, then try the cases most likely to break it, fix findings, and exercise the result in use before handoff (`verify-work`, stages 1–6).
- **Overcooked / forget about that** — Cancel only the walked-back scope: block the affected harness tasks with a journalled reason (engine: `block -Reason` / `event`; there is no cancel verb), notify agents working on it, keep the original goal and unaffected work. If it got overcomplicated, simplify.
- **Astra'd / Astrid / Astra** (dictation mishears Astra'd as Astrid; read it that way regardless of capitalization, but keep literal names in code/data) — Use the existing AUTHORISED DeepSeek Flash route ONLY: check the UTC gate with `tools\model-schedule\set-time-routed-model.ps1 -Status`; when it reports off-peak or holiday-exempt, dispatch heavy non-urgent work to the EXISTING `time-routed` subagent (`opencode-go/deepseek-v4.1-flash` off-peak), whose pin is owned by the existing scheduled switcher. During peak: do NOT silently substitute another model — say so and keep the work on the default until the gate opens or the owner decides. Never create provider config, routing logic, model requests or new agents.

## Combining commands

- Commands combine: "Astrid, swarm it" = DeepSeek Flash route + swarm.
- "Swarm it harder" keeps the model choice in effect until the user changes it.
- Bare "swarm" resumes the last unfinished request; if you cannot identify it, ask what to swarm.

## Proof

Short updates with changed files and real test output (before/after where useful). If still broken, give the exact failure and keep working. Finish with what works and what is unverified.

> Adapted from XQC-SWARM (github.com/malonehedges/XQC-SWARM)
