# AGENTS.md invariant enforcement inventory (T1014 / #985)

Mechanical enforcement map for the always-loaded shipped contract
(`config/AGENTS.md` and its byte-identical module mirror
`modules/factory-config/config/AGENTS.md`). Goal: 0-token deterministic checks
wherever a property can be proven statically; prose only where behavior needs a
live agent or host action.

Run the new focused lint:

```powershell
pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root .
pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root . -Json
```

Hermetic tests: `pwsh -NoProfile -File tools/agents-invariant-lint-tests.ps1`.

## Invariant -> mechanism

| Invariant (`config/AGENTS.md`) | Mechanism | Status / reason |
| --- | --- | --- |
| Always-loaded size / token budget (8000-byte global AGENTS, DECISIONS, docs, token delta) | Existing: `tools/context-budget-lint.ps1`, `tools/rules-token-audit.ps1`, `tools/token-budget-drift-check.ps1` | Mechanically enforced; not duplicated in the new lint |
| Canonical AGENTS & module mirror byte-identical; manifest pin | Existing: `tools/root-module-drift-guard.ps1`, `tools/module-layout-tests.ps1`, `tools/factory-modules.ps1 verify` | Mechanically enforced; re-checked as C1 for standalone lint use |
| 1. Never terminate inference-server processes; API-only profile switch; one resident model | Existing: `tools/basalt-residency-guard.ps1` (`/v1/status`, `/v1/unload`), `tools/config-edit-guard.ps1`, `tools/worker-model-availability-probe-tests.ps1`, `tools/worker-outage-alert-tests.ps1`, `tools/paid-routing-guard.ps1`; New: `agents-invariant-lint.ps1` I1, C3, C7 | Enforced (runtime guard + static phrase/kill-cmdlet scan); "stay on requested model" and owner-coordinated host restart/backup remain prose-only (host operator action) |
| 2. Task state in `.harness/` files, not inference history; failed work recorded, never dropped | Existing: `orchestration/harness/harness.ps1` (`claim`/`status`/`complete`/`fail`/`reap`), `tools/board-reconcile.ps1`, `tools/task-complete-guard.ps1`; New: I2, C4, C5 | File-backed state enforced; "no substantive state in inference history" is agent behavior (prose-only) |
| 3. Stop-all interrupts every child, stops loops, dispatches nothing new, reports, re-reads tasks.json; task-scoped stop is distinct | Existing: `skills/harness-rules/events/stop-all.md`, `tools/global-pause.ps1`, `tools/stale-session-watchdog.ps1`, `tools/dispatch-gate.ps1`; New: I3 | Rule presence/pointer resolution enforced; the interrupt-every-child action uses host `session.interrupt` and remains prose-only |
| 4. Shift-left: adopt/adapt recommendation -> issue + board task in the SAME completion batch | Existing: `skills/harness-rules/events/shift-left.md`, `tools/post-issue-comments.ps1`, `orchestration/harness/harness.ps1`; New: I4 | Rule presence enforced; completeness of "every recommendation in the same batch" requires semantic review (prose-only) |
| 5. New project: register in `projects.json` AND `session.move`; never stop/disable Defender; load `windows-defender-guidance.md` first | Existing: `tools/project-scope-policy.ps1`, `tools/project-policy-guard.ps1`, `docs/workflow/windows-defender-guidance.md`, `skills/harness-rules/events/new-project-defender.md`; New: I5, C5, C7 | Defender/service-disabling cmdlets and doc references checked; actual registration + `session.move` is host-side (prose-only) |
| 6. Host safety overlays never deleted/weakened; load overlay skill first | Existing: `tools/config-edit-guard.ps1`, `tools/project-policy-guard.ps1`; New: I6, C6 | Rule + hook presence enforced; "load overlay skill before acting" is agent behavior (prose-only) |
| 7. Owner lease: resolve session ID, `owner -Action status`, acquire/heartbeat, stand down on `OWNER-CONFLICT`, never bypass gate (exit 2) | Existing: `tools/dispatch-gate.ps1` (`OPENCODE_SESSION_ID`, `OWNER-CONFLICT`, `NO-OWNER`), `tools/dispatch-gate-owner-tests.ps1`, `tools/dispatch-gate-watch.ps1`; New: I7, C3 | Gate fail-closed mechanically; heartbeat cadence is runtime behavior (prose-only) |
| 8. Lease contention: zero-token idle while another session holds the board lease; stand down on `OWNER-CONFLICT`; never re-acquire a live lease (D-248); wait for the holder's explicit release announcement (T1028 / #991) | Existing: `tools/dispatch-gate.ps1` (`OWNER-CONFLICT` exit 2 + stand-down wording), `tools/dispatch-gate-owner-tests.ps1` (F3b), `tools/dispatch-gate-watch.ps1`, `docs/workflow/harness-owner-lease.md`, `skills/harness-rules/events/lease-contention.md`; New: I8 | Rule presence + gate stand-down wording enforced mechanically; "no turns until the release announcement" is agent conduct (prose + watcher tooling) |
| Loop: re-read tasks.json after interruption/compaction; issue FIRST; independent verifier stages; no self-verify/bypass; integrate in dependency order, re-verify, report | Existing: `orchestration/harness/harness.ps1`, `tools/dispatch-gate.ps1`, `tools/merge-readiness.ps1`, `tools/task-complete-guard.ps1`; New: L1 | Required rule phrases enforced; verifier independence is an orchestration-chain property (prose-only) |
| Triggers (when X -> load Y) | Existing: `skills/harness-rules/SKILL.md` + `skills/harness-rules/events/*.md`; New: C5, C6 | Every named `.md` doc and hook file must resolve; choosing the right trigger is agent behavior (prose-only) |

## Checks in `tools/agents-invariant-lint.ps1`

- `C1` canonical vs mirror byte identity; `I1`-`I8`, `L1` required rule phrases per invariant.
- `C3` forbidden kill/bypass phrasing in the always-loaded AGENTS text.
- `C4` every `D-<n>` reference in AGENTS resolves to a `## D-<n>` heading in `docs/DECISIONS.md` or `.harness/DECISIONS.md`.
- `C5` every `.md` basename in trigger lines resolves to a file in the repo.
- `C6` mechanical hook files named in the table exist.
- `C7` no shipped production `.ps1` (excluding `*-tests.ps1`) combines `Stop-Process`/`taskkill`/`Stop-Service`/`Restart-Service`/`Set-Service` with an inference-server or Defender/WinDefend identifier on one line.

Exit codes: `0` PASS, `1` violation, `2` usage/IO error.

## CI wiring

`.github/workflows/ci.yml` runs the lint as an advisory-first preflight step
(non-blocking during burn-in; findings do not fail CI until `-FailOnFindings`
is promoted once the rule set is proven clean across sibling branches).

Manual equivalent:

```powershell
pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root .
```
