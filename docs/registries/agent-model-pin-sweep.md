# Agent model-pin sweep — cooldown/rate-limit awareness (T1147 / #1274)

Sweep output for every config site, guard, writer and selector that reads or
writes OpenCode agent model pins (`agents.<name>.model`, top-level `model`),
recorded when the model-pin cooldown gate landed (issue #1274, task T1147).

On-demand reference (not always-loaded). Deterministic 0-inference tooling;
no inference is spent by any site below.

## 1. Cooldown registry

Canonical path: `<repo>/orchestration/state/worker-model-cooldown.json`
(gitignored runtime state; each checkout/worktree resolves its own state root
from the script's own location, so a fresh checkout simply sees `absent`).

Schema (both keys are full `providerID/modelID` pin strings, identical to the
values stored in `agents.<name>.model`; pin matching is case-insensitive):

| Block | Key | Field | Meaning |
|---|---|---|---|
| `models` | `<pin>` | `cool_off_until` (ISO UTC) | Hard cooldown: active while `cool_off_until > now` |
| `soft_backoffs` | `<pin>` | `soft_backoff_until` (ISO UTC) | Soft backoff: active while `> now` AND `blocks_selection` (default **true** when omitted) |

- Registry writers: `modules/factory-tools/tools/worker-rate-limit-check.ps1`
  (shim `tools/worker-rate-limit-check.ps1`), `tools/worker-model-availability-probe.ps1`.
- Readers: `tools/worker-model-select.ps1` (module canonical, advisory — see
  §4), `tools/check-agent-model-pins.ps1` (fail-closed), and every writer in
  §3 (fail-closed).
- Registry-absent semantics: no cooldown recorded → guard PASSes, writers
  proceed. Registry present but unreadable/corrupt/empty/array-root →
  **fail closed** everywhere (guard exit 1 + `-Fix` refuses; writers refuse +
  exit non-zero).

## 2. Config sites checked

| Site | Pins | Cooldown-aware enforcement |
|---|---|---|
| Host live config `~/.config/opencode/opencode.json` | top-level `model`, `agents.<name>.model` | `tools/check-agent-model-pins.ps1` at dispatch admission (via `tools/dispatch-gate.ps1`, invoked before lease/exempt/turbo admission; non-PASS or non-zero exit → BLOCK). Default config absent → "no agents ⇒ no pins ⇒ PASS". |
| Project/worktree config | same shape | Same guard, passed explicitly via `dispatch-gate.ps1 -AgentPinConfigPath <path>`; explicit path that does not exist is a caller error (fail closed). |
| Allow-list registry `docs/registries/agent-model-pins-allowlist.json` | owner-approved pins | Unchanged by T1147. A pin that is allow-listed but **cooling** is still a guard violation (violations carry `cooldownActive`/`cooldownKind`/`cooldownUntil`/`cooldownReason`); `-Fix` removes cooled pins too (removal defers pin removal to the dispatch-time selector). |
| Config template `config/opencode.json.template` | template pins | Static template; not runtime-guarded. G7 owner-review path — untouched by T1147. |
| Profile files rendered by `profile-render.ps1` (e.g. `config/profiles/*.json`) | profile top-level `model`, `agents.<name>.model` | Script-mode render gates every pin before writing (see §3 row 8). Dot-source/library use is unaffected. |

## 3. Writers checked (all refuse cooled/exhausted write targets)

Shared gate: `modules/factory-tools/tools/model-pin-cooldown.ps1` (canonical,
dot-source-only; shim `tools/model-pin-cooldown.ps1`). Exposes
`Get-ModelPinCooldownState` / `Test-ModelPinCooldown` /
`Invoke-PinCooldownGate` with injectable `-RegistryPath`/`-Now`. Gate returns
`{Action, State, Message}`: `proceed` (healthy/absent — write may proceed),
`skip` (active cooldown — caller logs WARN + exits 0, deliberate no-op),
`refuse` (unreadable registry or missing helper — caller exits non-zero).
`-Force` never overrides a cooldown refusal. Works for any
`providerID/modelID` pin.

| # | Writer | Pins it writes | Registry param | Cooldown behaviour |
|---|---|---|---|---|
| 1 | `modules/factory-tools/tools/model-schedule/set-time-routed-model.ps1` | `agents.<target>.model` (off/peak switch) | `-CooldownRegistryPath` | Active cooldown on the write target → WARN + exit 0, config untouched. Unreadable → exit 1. |
| 2 | `modules/factory-tools/tools/perry-fallback.ps1` | `agents.plan.model` | `-CooldownRegistryPath` | Same semantics (exit 0 skip / exit 1 refuse). |
| 3 | `tools/orchestrator-fallback.ps1` | `agents.orchestrator.model` | `-CooldownRegistryPath` | Same semantics. |
| 4 | `tools/orchestrator-escalate.ps1` | `agents.orchestrator.model` | `-CooldownRegistryPath` | `-Escalate` and auto-escalate (RecordFailure threshold): cooled target → record failure count, WARN, exit 0. **`-Restore` deviation**: restores the saved previous model unconditionally but WARNs when the restore target is cooling (§4). |
| 5 | `tools/overnight-oscar.ps1` | top-level `model` + `agents.orchestrator.model` | `-CooldownRegistryPath` | `-Enable`: cooled target → WARN + exit 0 (config/state untouched), after the provider-catalog check. **`-Restore` deviation**: restores `previous_model`/`previous_orchestrator_model` unconditionally, WARN if cooling (§4). |
| 6 | `modules/factory-skills/skills/local-remote-toggle/toggle-local-remote.ps1` + deployed twin `skills/local-remote-toggle/toggle-local-remote.ps1` (byte-identical) | top-level `model` + `agents.orchestrator.model` (Local/Remote switch) | `-CooldownRegistryPath` | Cooled target → WARN + exit 0 after the no-change check. Both copies resolve the shared helper from three byte-identical layouts: module source sibling, repo checkout via `..\..\modules\...`, and the bootstrap-deployed live tree (`~/.config/opencode/skills/local-remote-toggle/`) via the factory-tools-manifest-deployed sibling `..\..\tools\model-pin-cooldown.ps1` (no modules/ layout exists in the live tree). |
| 7 | `tools/check-agent-model-pins.ps1 -Fix` | removes offending `agents.<name>.model` keys | `-CooldownRegistryPath` | `-Fix` removes cooled-down pins as well (after timestamped backup + read-back); refuses (exit 1, config byte-identical) on unreadable registry. |
| 8 | `modules/factory-tools/tools/profile-render.ps1` (script mode only) | renders top-level `model` + `agents.<name>.model` from a profile | `-CooldownRegistryPath` | Gates the profile's top-level `model` (skips `@none`, requires `provider/model`) and every `agents.<name>.model` before rendering: cooled pin → WARN + exit 0 (nothing written); unreadable registry/missing helper → throw (fail closed). Library/dot-source consumers unaffected. |

Exit-code conventions after the gate: writers keep their existing codes
(perry/orch-fallback 0 no-change / 1 error / 2 fallback applied / 3 recovery /
4 probe-unreachable; set-time-routed 0 no-change / 2 off-peak / 3 peak;
escalate 2 = escalated; overnight/toggle/profile-render 0 = success). The new
cooldown paths add no codes: skip = 0, refuse = 1 (or the script's existing
throw path).

## 4. Documented deviations

1. **Restore paths are warn-only.** `overnight-oscar -Restore` and
   `orchestrator-escalate -Restore` restore the saved previous model even when
   that model is currently cooling (with a WARN). Skipping the restore would
   trap the owner in overnight mode (or stuck-escalation state) for a whole
   quota week; the dispatch-time pin guard still blocks cooled pins from
   steering new dispatches, so the exposure is bounded.
2. **Selector stays advisory (fail-open).** `worker-model-select.ps1` reads the
   same registry but treats cooldown as advisory — corrupt/unreadable state is
   ignored without blocking dispatch. The guard and writers are fail-closed on
   the same registry. This divergence is deliberate: the selector must keep
   dispatch flowing when state is degraded, while pin *writes* and dispatch
   *admission* fail closed.
3. **Per-checkout registry resolution.** The registry path is derived from each
   script's own location, so a worktree guard sees the worktree's
   `orchestration/state/` (typically absent → PASS) rather than the main
   checkout's live registry. Pass `-CooldownRegistryPath` explicitly (or run
   the guard from the checkout whose state should govern) when cross-checkout
   enforcement matters.
4. **Out of scope (#1248).** Honouring `resets at <ISO>` semantics is not
   implemented here; the gate only reads `cool_off_until` /
   `soft_backoff_until` as recorded.

## 5. Verification

- Hermetic suite: `tools/model-pin-cooldown-tests.ps1` (62 assertions: helper
  states, gate decisions, guard cooldown behaviour incl. `-Fix`, and every
  writer's skip/refuse/proceed paths; fixture paths only — the live
  `opencode.json` is never read or written, SHA-256-proven).
  Run: `pwsh -NoProfile -File tools\model-pin-cooldown-tests.ps1`.
- Existing suites re-run green against the wired writers:
  `tools/check-agent-model-pins-tests.ps1` (77),
  `modules/factory-tools/tools/model-schedule/set-time-routed-model-tests.ps1`
  (68), `modules/factory-tools/tools/perry-fallback-tests.ps1` (56),
  `tools/orchestrator-fallback-tests.ps1` (56),
  `skills/local-remote-toggle/toggle-local-remote-tests.ps1` (62),
  `modules/factory-skills/skills/local-remote-toggle/toggle-local-remote-tests.ps1`
  (62), `tests/profiles/profile-render-tests.ps1` (78).
- `tools/check.ps1 -ChangedFiles` maps `tools/model-pin-cooldown.ps1` →
  `tools/model-pin-cooldown-tests.ps1`; the remaining changed scripts have no
  same-dir suites, so the run falls back to the full suite set.