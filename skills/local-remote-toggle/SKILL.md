---
name: local-remote-toggle
description: Switch the orchestrator between a remote (online) model and a local model by editing ONLY the OpenCode config. Use when the user says "switch to local models", "switch to online models", "go local", "go online", "use the local model", "toggle local/remote", "show model mode", "which model am I on", "model status" or "maintenance mode". Config-only: never starts, stops, restarts, loads or unloads any server.
---

# local-remote-toggle

Deterministic helper: `toggle-local-remote.ps1` (beside this file). It flips
**only two fields** of the OpenCode config - the top-level `model` and
`agents.orchestrator.model` - between the two models named by a **host
adapter**.

Workers, `plan`, `time-routed`, MCPs, providers and every other config entry are
never touched.

## Host adapter (opt-in)

This skill ships host-agnostic: it names no provider, model, endpoint, key path
or user path. To use it, install a small adapter JSON on the host with the two
model IDs to manage:

```json
{
  "remoteModel": "<provider>/<remote-model>",
  "localModel": "<provider>/<local-model>"
}
```

Resolution order (first match wins):

1. `-AdapterPath <file>` - explicit; a missing file is an error.
2. `OPENCODE_LOCAL_REMOTE_ADAPTER` environment variable - a missing file is an
   error.
3. `local-remote-toggle.json` beside the OpenCode config - optional; without
   any adapter the skill is inert: `-Mode Status` still reports the raw config
   values, write modes exit 1.

The adapter is host state: keep it in the live user config directory, not in
this shipped skill directory (an upgrade would overwrite it).

## Canonical owner default and drift recovery (T501 / #646)

On this host the canonical default is **Remote = `commandcode/deepseek/deepseek-v4.1-flash`**;
Local = `basalt/qwen4-local`. Both managed fields must hold the same managed
model (`model` and `agents.orchestrator.model`).

If the config drifted to an unmanaged pin (for example
`llama-local/qwen3.5-9b`), a mixed pair, or a missing key, `toggle-local-remote`
fails closed (no write) with `Unexpected` status. Recover to the canonical
default with:

```powershell
pwsh skills/local-remote-toggle/toggle-local-remote.ps1 -Mode Remote
```

Pass `-ConfigPath <live config>` plus `-AdapterPath <adapter>` when running
from a repo checkout against the live user config. Restore creates a timestamped
backup and touches only the two managed fields.

Read-only deterministic drift check (no writes, exit 0 PASS / 1 FAIL / 2 usage):

```powershell
pwsh tools/model-drift-guard.ps1 -Mode Remote
pwsh tools/model-drift-guard.ps1 -ConfigPath <fixture> -Json
```

`tools/model-drift-guard.ps1` is called read-only as a non-blocking WARN by
`tools/dispatch-gate.ps1` before dispatch. It detects disagreeing fields,
unmanaged pins, missing/duplicate keys and malformed JSON, and emits a human
summary plus `GUARD_JSON` (or pure JSON with `-Json`). Follow-up: wire the same
guard into `tools/doctor.ps1` (G7, owner review required).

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
`<opencode config dir>/skills/local-remote-toggle/toggle-local-remote.ps1`.

`-ConfigPath` defaults to the OpenCode config
(`<home>/.config/opencode/opencode.json`); tests must always pass a fixture
copy.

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

Hermetic fixtures only - a live config is never read or written:

```powershell
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File modules\factory-skills\skills\local-remote-toggle\toggle-local-remote-tests.ps1
```
