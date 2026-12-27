---
name: gate-turbo-mode
description: Enable overnight high-throughput / turbo dispatch and lightweight qwen3.5 Oscar takeover. Triggers on "turbo", "flood", "hammer the pc", "sleep mode", "overnight", "don't care about CPU", "turn off the gate", "qwen3.5 takeover", "basalt residency guard", "cooldown fallback". Includes active Basalt-Ada residency guard so qwen4-local cannot load while llama-swap holds another model in RAM.
---

# gate-turbo-mode

Owner-controlled overnight mode for Oscar (T499 / #642).

## Trigger

Use when the owner wants unattended/overnight work to proceed without CPU
throttling, wants qwen3.5 to take over as Oscar without heavy reasoning, or
wants to prevent Basalt-Ada from loading `qwen4-local` while llama-swap has a
model resident.

## Safety rails (never break)

- **No CPU busy-loop**: turbo removes dispatch-gate HOLDs (CPU%, wave trees,
  memory pressure, cooldown) but work is still bounded by the queue and the
  agent-budget cap (20). Never spawn infinite loops or deliberately hammer CPU
  with no task.
- **Hard invariants intact**: never terminate Basalt-Ada/opencode processes;
  Basalt control is API-only (`/v1/unload`, `/v1/status`); no autonomous G7
  merges; no live-config blanking (backup-first + atomic + JSON validation).
- **Disable on owner return**: always restore daytime config and disable turbo.

## Enable sequence

1. Confirm intent briefly if ambiguous ("Enable overnight turbo + qwen3.5-9b?").
2. Start llama-swap if needed (`C:\Users\<user>\llama-swap\llama-swap.exe`), verify
   `http://127.0.0.1:8090/v1/models` responds.
3. Enable the active residency guard BEFORE switching Oscar:
   - `pwsh tools/basalt-residency-guard.ps1 -Watch` (or register cron
     `*/1 * * * *` running `-UnloadOnce`).
   - This calls Basalt `/v1/unload` via API whenever llama-swap is resident and
     Basalt reports `loaded`/`loading`, preventing `qwen4-local` from taking RAM.
4. Switch Oscar to qwen3.5 with backup + restore state:
   - `pwsh tools/overnight-oscar.ps1 -Enable -Model llama-local/qwen3.5-9b -EnableTurbo`
   - Lighter option: `-Model llama-local/qwen3.5-4b`.
   - Fails closed if llama-swap is unreachable or the model is not declared in
     the provider catalog.
5. Ensure the cooldown-aware fallback cron is registered (`*/5 * * * *`,
   `pwsh tools/orchestrator-cooldown-fallback.ps1 -Quiet`): it uses
   `worker-model-select.ps1 -Depth 1` to keep `agents.orchestrator.model` on a
   free model that is **not off cooldown** (savant/subq excluded).

## Disable / restore sequence

1. `pwsh tools/overnight-oscar.ps1 -Restore` — restores exact previous
   top-level and orchestrator models and disables turbo.
2. `pwsh tools/dispatch-turbo.ps1 -Disable` (if turbo was enabled separately).
3. Stop the residency guard watch loop if running interactively.
4. Confirm `pwsh tools/overnight-oscar.ps1 -Status` reports `DAYTIME` and
   `pwsh tools/dispatch-turbo.ps1 -Status` reports `DISABLED`.

## Error handling

- Any malformed policy/config file or unreachable probe => fail closed, no
  write, report evidence.
- Never guess state when a JSON file is corrupt; restore from the latest
  timestamped backup under `<config dir>\backups\overnight-oscar\`.
