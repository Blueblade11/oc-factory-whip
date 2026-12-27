# T588 (#785) implementation evidence - deterministic resident-model safeguard

Branch: worktree-implementer-vhhbgo (from origin/main b848c329)

## Implemented

1. `tools/dispatch-gate.ps1`
   - New optional `-RequestedModel` / `-RequestedProvider` (+ env fallbacks
     `DISPATCH_GATE_REQUESTED_MODEL` / `DISPATCH_GATE_REQUESTED_PROVIDER`).
   - Runs BEFORE and INDEPENDENT of the D-238 `-DispatchExempt` short-circuit.
   - Read-only GET `http://127.0.0.1:8080/v1/models` with Bearer key
     (`%LOCALAPPDATA%\Basalt-Ada\api-key.txt`; overridable with `-BasaltUrl`,
     `-BasaltKeyFile`, `-BasaltModelsFixturePath`).
   - BLOCK (exit 3, verdict `BLOCK`) when:
     * GPU-local request (provider `llama-local`, or unqualified qwen3.5-4b/9b)
       and ANY resident model reports `status.value` = loaded/loading;
     * a resident-server request (e.g. `basalt/qwen4-workers`) differs from the
       currently loaded model;
     * Basalt unreachable / key unreadable / malformed response (fail closed:
       reason `resident-model conflict: basalt unreachable; cannot verify
       residency ...`).
   - Matching resident request (e.g. `basalt/qwen4-local` while `qwen4-local`
     loaded) is not blocked. Empty requested model = legacy behavior unchanged
     (0 = GO / 2 = HOLD untouched; no probe runs).
   - Reason text includes: `resident-model conflict: Basalt '<id>' is loaded on
     :8080; one-model-resident invariant`.

2. `modules/factory-tools/tools/worker-model-select.ps1` (source behind the
   `tools/worker-model-select.ps1` shim)
   - New `-AllowLocalGpu` opt-in switch + `-ResidentModelsFixturePath` test hook.
   - GPU-local classification (generic, no host tokens): host profile
     `local.gpu_providers` / `local.resident_providers`, bucket entry
     `gpu_local: true`, or a local candidate competing with a loaded resident.
   - GPU-local candidates excluded by default with `resident_conflict:` reason;
     even with `-AllowLocalGpu`, excluded when residency is unverified
     (fail closed) or any resident model is loaded.
   - Resident-server candidate that would replace a loaded resident excluded.
   - New additive JSON field `resident_conflict` { checked, endpoint,
     loaded_models, gpu_local_opt_in, excluded, reason }; normal selection
     fields unchanged.
   - `docs/registries/worker-models/model-category-buckets.json`: llama-local
     qwen3.5-4b/9b entries flagged `"gpu_local": true` (host data).
   - Existing selector tests updated to pass `-AllowLocalGpu` where they
     intentionally expect GPU-local candidates; module manifest digests
     refreshed.

3. Host files (C:\Users\<user>\llama-swap)
   - `llama-gpu-guard.ps1`: pre-start guard (`-Check`/`-WhatIf` supported).
     Reads Basalt `/v1/models`; loaded/loading -> logs `[REFUSE]` to
     `gpu-guard.log` and exits 3 WITHOUT launching; probe failure fail-closed
     exit 3; no resident -> logs `[ALLOW]` and execs original command with
     identical args, propagating exit code. Added
     `CmdletBinding(PositionalBinding=$false)` so swap.yaml-style trailing
     llama-server args bind to the remaining-arguments `-Command` cleanly.
   - `swap.yaml`: backed up to `swap.yaml.bak-20261226-t588` (SHA256
     71E26324DBC44EB54AF8171E09E303AAFCEF5437EB23EF663B87E03569F7F3D2);
     `qwen3.5-4b` and `qwen3.5-9b` `cmd` wrapped with llama-gpu-guard.ps1,
     original llama-server args preserved. `qwen4-local` proxy entry untouched.
     YAML validated via python yaml.safe_load (models: qwen4-local, qwen3.5-4b,
     qwen3.5-9b).
   - llama-swap/llama-server were NOT started/restarted; Basalt-Ada was NOT
     restarted/unloaded/loaded (read-only /v1/models only).

4. Regression test: `tests/test_t588_resident_guard.py`
   - 19 tests, mock HTTP server only (no live services). Covers T572-P05
     scenario at dispatch-gate (direct params, env fallback, -DispatchExempt,
     unreachable fail-closed, resident-change block, matching resident allowed,
     remote model allowed, no-requested legacy no-probe), llama-gpu-guard
     (check refusal, launch refusal doesn't spawn, fail-closed, allow with
     identical args, WhatIf/asleep), selector (resident loaded excludes
     llama-local, opt-in required, opt-in allowed when none loaded, fail closed
     unverified, backward-compatible shape).

## Exercise outcomes (live Basalt, read-only)

- dispatch-gate `-RequestedModel llama-local/qwen3.5-4b -Json -NoRecord`
  -> exit 3, verdict BLOCK, reason `resident-model conflict: Basalt
  'qwen4-local' is loaded on :8080; one-model-resident invariant; requested
  'llama-local/qwen3.5-4b' is a GPU-local model`.
- dispatch-gate `-RequestedModel llama-local/qwen3.5-4b -DispatchExempt`
  -> exit 3, BLOCK (exempt cannot bypass).
- dispatch-gate `-RequestedModel basalt/qwen4-local` (injected low-load sample)
  -> exit 0, verdict GO (matching resident not blocked).
- llama-gpu-guard `-Check` live -> exit 3, `[REFUSE] resident-model conflict:
  Basalt 'qwen4-local' is loaded on :8080; one-model-resident invariant
  (llama-server NOT started)`, log line appended to gpu-guard.log.
- llama-gpu-guard `-WhatIf -StatusFixturePath <empty data>` -> exit 0,
  `[ALLOW-CHECK (no launch)]`.
- llama-gpu-guard swap.yaml-style positional command with `-Check` -> exit 3,
  no parameter binding error; with empty fixture `-WhatIf` -> exit 0 and
  effective args matched original llama-server args exactly.
- Windows PowerShell 5.1 parity: dispatch-gate BLOCK exit 3 with the same
  reason; llama-gpu-guard `-Check` live exit 3 `[REFUSE]`.

## Test runs

- `python -m pytest tests/test_t588_resident_guard.py -q` -> 19 passed.
- `tools/dispatch-gate-tests.ps1` -> 134 passed, 0 failed.
- `tools/dispatch-gate-owner-tests.ps1` -> 29 passed, 0 failed.
- `tools/dispatch-exempt-tests.ps1` -> 7 passed, 0 failed.
- `tools/dispatch-turbo-tests.ps1` -> 26 passed, 0 failed.
- `modules/factory-tools/tools/worker-model-allocation-tests.ps1` -> 330 passed, 0 failed.
- `modules/factory-tools/tools/worker-rate-limit-check-tests.ps1` -> 76 passed, 0 failed.
- `modules/factory-tools/tools/module-layout-tests.ps1` -> 122 passed, 0 failed.
- `tools/root-module-drift-guard-tests.ps1` -> 12 passed, 0 failed.
- `tools/root-module-drift-guard.ps1` -> OK (0 errors).
- `tools/factory-modules.ps1 verify` -> PASS (8 modules verified).
- `tools/syntax-guard.ps1 -File` on all three changed .ps1 -> OK.
- `tools/boundary-check.ps1` -> PASS (19 files scanned).

## Deferred (not in T588 brief scope)

- Experiment manifest preflight (T572-style plan.json rows): reject
  `llama-local/*` while a resident is loaded unless owner-confirmed.
- Observability: persist gpu-residency snapshot with local-model dispatches.
- llama-swap runtime validation of the wrapped swap.yaml: llama-swap is down by
  owner direction; config landed on disk + YAML-parsed + guard exercised
  directly. Module adapter copy `modules/factory-adapters/adapters/llama-swap/swap.yaml`
  is the machine-local mirror and was intentionally not edited.
- `.harness/tasks.json` T588 notes update + main `.harness/evidence/T588/`:
  blocked by worktree isolation (main checkout D:\oc-factory-whip refused);
  orchestrator must apply notes/evidence from this branch file.
