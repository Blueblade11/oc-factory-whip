---
name: local-remote-toggle
description: Switch the orchestrator between the remote (online) default and the local Basalt-Ada model by editing ONLY the OpenCode config. Use when the user says "switch to local models", "switch to online models", "go local", "go online", "use the local model", "toggle local/remote", "show model mode", "which model am I on", "model status" or "maintenance mode". Config-only: never starts, stops, restarts, loads or unloads any server.
---

# local-remote-toggle

Deterministic helper: `toggle-local-remote.ps1` (beside this file). It flips
**only two fields** of the OpenCode config:

| Field | Remote | Local |
|---|---|---|
| top-level `model` | `opencode-go/hy4-flash` | `basalt/qwen4-local` |
| `agents.orchestrator.model` | `opencode-go/hy4-flash` | `basalt/qwen4-local` |

Workers, `plan`, `time-routed`, MCPs, providers and every other config entry are
never touched.

## When to use

- The user asks to switch between local and remote/online models, or to enter
  "maintenance mode" / "local mode" / "online mode".
- The user asks which model mode is active right now.

## Verb mapping

| User directive | Run |
|---|---|
| "switch to local models", "go local", "use the local model", "maintenance mode" | `-Mode Local` |
| "switch to online models", "switch to remote", "go online", "back to remote" | `-Mode Remote` |
| "toggle local/remote", "flip the model mode" | `-Mode Toggle` |
| "show model mode", "which model am I on", "model status" | `-Mode Status` (read-only, default) |

From the repo:

```powershell
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Status
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Local
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Remote
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Toggle
```

Installed layout: run the same helper from the deployed skill directory, e.g.
`~/.config/opencode/skills/local-remote-toggle/toggle-local-remote.ps1`.

`-ConfigPath` defaults to the live config
(`<home>\.config\opencode\opencode.json`); tests must always pass a fixture copy.

## Workflow

1. Map the user's words to one verb above.
2. Run the helper (add `-ConfigPath` only when explicitly testing a fixture).
3. Report back: `mode before -> after`, both before/after values, and the
   backup path (for a write). For `-Mode Status`, report the read-only summary.

Exit codes: `0` = success (status, applied, or already in the requested mode);
`1` = error (nothing written, or the write was rolled back from the backup).

## Safety

- CONFIG-ONLY: never start, stop, restart, load or unload a server process. In
  Remote mode nothing routes to a local server; a running local server is left
  alone.
- Before every write: timestamped backup under
  `<config dir>\backups\local-remote-toggle\<UTC stamp>\` (override with
  `-BackupDir`), atomic temp-file + move write, read-back verification.
- Fails closed (no write) on a malformed config, an operator pin, a mixed
  state, a missing field, a duplicate key or a write error.
- Idempotent: re-applying the active mode is a no-op with no extra backup.

## Tests

Hermetic fixtures only - the live config is never read or written:

```powershell
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1
```
