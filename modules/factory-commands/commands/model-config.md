---
description: Configure worker model routing (show/free/lead/provider/pin/doctor) via worker-model-config.ps1
---
Use the worker-model routing config tool (T962 / #914). Do NOT hand-edit registry/buckets/opencode.json unless the tool cannot perform the change.

Tool: `modules/factory-tools/tools/worker-model-config.ps1` (run from repo root).

Translate the user's request into one of these verbs:
- Show status: `pwsh -NoLogo -NoProfile -File modules/factory-tools/tools/worker-model-config.ps1 show`
- List free models: `... free list`
- Add free model: `... free add <provider/model> -Yes` (only with explicit user confirmation; omit -Yes to prompt)
- Remove free model: `... free remove <provider/model>`
- Set lead: `... lead set <provider/model>`
- Clear lead: `... lead clear`
- Allow/deny provider: `... provider allow|deny <provider>`
- Pin/clear agent model: `... pin set <agent> <model>` / `... pin clear <agent>`
- Drift/health check: `... doctor`

Safety: mutating verbs back up files, run selector preview (`-NoRotationAdvance`) + allocation tests, print diff, and require confirmation unless `-Yes` is passed. No partial writes on failure. Never mutate runtime cooldown/lease/rotation state; never run publish/gh write actions.
