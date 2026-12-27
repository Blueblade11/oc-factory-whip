# T900 (#785) corrective round for T588 - implementation evidence

Branch: worktree-implementer-vhhbgo (base b848c329; parent commit 6de2629 T588)
Issue: https://github.com/Blueblade11/oc-factory-whip/issues/785
Review input: .harness/evidence/T588/verifier.md (findings F1-F7)

## F-item status

| Finding | Status | Change |
|---|---|---|
| F1 watchdog | FIXED | New read-only `tools/basalt-resident-watchdog.ps1`: detects Basalt occupied resident (shared occupied-status set) AND running `llama-server` process; writes ALERT line to log/evidence path + exit 2; clean exit 0; probe failure writes UNKNOWN + exit 3. No kill, no unload, no service control. Hermetic test hooks: `-BasaltModelsFixturePath`, `-ProcessListFixturePath`, `-LogPath`, `-Json`. Covered in `tests/test_t588_resident_guard.py` (5 watchdog tests). |
| F2 guard fail-open | FIXED | `C:\Users\<user>\llama-swap\llama-gpu-guard.ps1` now treats the shared occupied-status set (`loaded`, `loading`, `active`, `resident`, `running`) as occupied and REFUSEs exit 3. Same predicate in `tools/dispatch-gate.ps1` (`Test-DispatchOccupiedStatus`), `modules/factory-tools/tools/worker-model-select.ps1` (`Test-OccupiedResidentStatus`) and the watchdog (`Test-OccupiedStatus`). Guard `loading` fixture regression test added. |
| F3 unwired / docs | FIXED | `tools/auto-dispatch.ps1`: `Invoke-AdDispatchGateFast` accepts `-RequestedModel`/`-RequestedProvider` and forwards them to `dispatch-gate-fast.ps1`/`dispatch-gate.ps1`; `Get-AutoDispatchPlan` passes the selector model hint plus any explicit task/brief model pin fields (`model`, `requestedModel`, `requested_model`, `modelHint`) to the gate (no known model => legacy call with no flags). `modules/factory-tools/tools/agent-budget.ps1`: new `-RequestedModel`/`-RequestedProvider` params forwarded to the gate at Acquire/Renew; with `-DispatchExempt` plus a requested model/provider the gate still runs (residency BLOCK not exempt); legacy exempt without requested model unchanged. `docs/workflow/worker-model-allocation.md` updated (no longer "host-load-only"), plus `skills/harness-rules/SKILL.md` and `docs/workflow/agent-orchestration-policy.md`. Hermetic wiring tests added. |
| F4 malformed-id classification | FIXED | `Get-DispatchResidencyTarget` tokenizes model/provider on `/ \\ | # , whitespace`; any token containing `llama-local` or equal to bare `qwen3.5-4b`/`qwen3.5-9b` classifies GPU-local regardless of prefix segmentation. `local/llama-local/qwen3.5-4b` and bare `llama-local` now BLOCK exit 3. Regression tests added. |
| F5 llama-swap runtime | DEFERRED (unchanged) | llama-swap stays DOWN by owner direction; swap.yaml landed as config, validated by YAML parse + direct guard exercise. |
| F6 issue lifecycle | OPEN | Closes on T588 completion (orchestrator/owner). |
| F7 selector label | FIXED | `Get-LocalCandidateKind` infers the resident provider from local bucket entries matching the loaded resident id; `basalt/qwen4-workers` with `qwen4-local` loaded is classified resident-replacing (reason "loaded resident 'qwen4-local' would be replaced by basalt/qwen4-workers"), not GPU-local. Regression test asserts the label. |

## Files changed in this corrective commit

- `tools/basalt-resident-watchdog.ps1` (new, UTF-8 BOM, PS 5.1 compatible, read-only)
- `tools/dispatch-gate.ps1` (F2 occupied set, F4 malformed-id token classification)
- `tools/auto-dispatch.ps1` (F3 gate requested-model/provider wiring + task pin fields)
- `modules/factory-tools/tools/agent-budget.ps1` (F3 requested-model/provider passthrough; exempt still gated when model supplied)
- `modules/factory-tools/tools/worker-model-select.ps1` (F2 occupied set, F7 resident-replacing label)
- `modules/factory-tools/manifest.json` (refreshed SHA256 for the two edited module files)
- `docs/workflow/worker-model-allocation.md` (F3: residency check documented; no longer host-load-only)
- `skills/harness-rules/SKILL.md` (F3: run dispatch-gate with `-RequestedModel <selected model>`; BLOCK/WATCHDOG notes)
- `docs/workflow/agent-orchestration-policy.md` (F3: agent-budget requested-model passthrough)
- `tests/test_t588_resident_guard.py` (extended from 19 to 32 tests: guard loading, malformed ids, wrappers forwarding, watchdog F1, selector F7, auto-dispatch/agent-budget wiring)
- `.harness/evidence/T900/implementation.md` (this file)

Host file outside repo (edited in place):
- `C:\Users\<user>\llama-swap\llama-gpu-guard.ps1` (F2: shared occupied-status set; `loading`/`active`/`resident`/`running` also REFUSE exit 3).
- `C:\Users\<user>\llama-swap\swap.yaml` unchanged since T588 commit (backup `swap.yaml.bak-20261226-t588` intact).

## Exercise outcomes (live Basalt, read-only; llama-swap/llama-server NOT started)

- `dispatch-gate.ps1 -RequestedModel llama-local/qwen3.5-4b -DispatchExempt -Json -NoRecord`
  -> exit 3, verdict BLOCK, reason `resident-model conflict: Basalt 'qwen4-local' is loaded on :8080; one-model-resident invariant; requested 'llama-local/qwen3.5-4b' is a GPU-local model`.
- `dispatch-gate.ps1 -RequestedModel basalt/qwen4-local` (injected low-load sample)
  -> exit 0, verdict GO (matching resident not residency-blocked).
- `dispatch-gate.ps1 -RequestedModel local/llama-local/qwen3.5-4b` -> exit 3 BLOCK.
- `dispatch-gate.ps1 -RequestedModel llama-local` (bare) -> exit 3 BLOCK.
- `dispatch-gate.ps1 -RequestedModel local/llama-local/qwen3.5-9b` -> exit 3 BLOCK.
- `llama-gpu-guard.ps1 -Check` live -> exit 3, `[REFUSE] resident-model conflict: Basalt 'qwen4-local' is loaded on :8080; one-model-resident invariant (llama-server NOT started)`.
- `llama-gpu-guard.ps1 -WhatIf -StatusFixturePath <loading fixture>` -> exit 3 REFUSE (F2).
- `tools/basalt-resident-watchdog.ps1 -Json` live (Basalt occupied qwen4-local, no llama-server running)
  -> exit 0, verdict OK, occupied=qwen4-local, llama_server_processes=0.
- Process check after exercises: no llama-server / llama-swap process running.

## Tests

- `python -m pytest tests/test_t588_resident_guard.py -q` -> 32 passed (pre-restart full run).
  Post-restart fresh groups: `-k watchdog` 5 passed; `-k selector` 5 passed.
- `tools/dispatch-gate-tests.ps1` -> 134 passed, 0 failed.
- `tools/dispatch-gate-owner-tests.ps1` -> 29 passed, 0 failed.
- `tools/dispatch-exempt-tests.ps1` -> 7 passed, 0 failed.
- `tools/auto-dispatch-tests.ps1` -> 27 passed, 0 failed.
- `tools/agent-budget-tests.ps1` -> 48 passed, 0 failed.
- `modules/factory-tools/tools/worker-model-allocation-tests.ps1` -> 330 passed, 0 failed.
- `modules/factory-tools/tools/worker-rate-limit-check-tests.ps1` -> 76 passed, 0 failed.
- `tests/docs/worker-model-allocation-doc-tests.ps1` -> 12 passed, 0 failed.
- `modules/factory-tools/tools/module-layout-tests.ps1` -> 122 passed, 0 failed.
- `tools/root-module-drift-guard-tests.ps1` -> 12 passed, 0 failed.
- `tools/factory-modules.ps1 verify` -> PASS (8 modules verified).
- `tools/root-module-drift-guard.ps1` -> OK (0 errors).
- `tools/boundary-check.ps1` -> PASS (19 files scanned).
- `tools/syntax-guard.ps1 -File` on all changed/new `.ps1` -> OK (BOM + ASCII).

## Blocked item (main checkout isolation)

`.harness/tasks.json` T588 entry (and T900 accept text) lives in the main checkout
`D:\oc-factory-whip`, which this worktree session is blocked from editing
(`permission.rejected` on main-checkout paths). Recommended accept-text update for
T588 (orchestrator to apply):

- T588 `accept`: "Gate enforced in dispatch path: dispatch-gate.ps1 enforces a hard resident-model BLOCK (exit 3, not bypassed by -DispatchExempt) with requested model/provider wired through callers that know it (auto-dispatch.ps1, agent-budget.ps1 -RequestedModel/-RequestedProvider) and documented in docs/workflow/worker-model-allocation.md + skills/harness-rules/SKILL.md; llama-swap refuses concurrent load via llama-gpu-guard.ps1 for all occupied statuses (loaded/loading/active/resident/running); read-only process watchdog tools/basalt-resident-watchdog.ps1 alerts (exit 2 + log) when Basalt has an occupied resident AND a llama-server process is running (no auto-kill/unload); regression test tests/test_t588_resident_guard.py passes; issue #785 closed."
- T588 `description` item (3) watchdog is now implemented by
  `tools/basalt-resident-watchdog.ps1` (read-only process-level alert).
