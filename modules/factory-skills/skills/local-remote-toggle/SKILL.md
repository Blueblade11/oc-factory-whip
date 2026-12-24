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

## Canonical default and drift recovery (T501 / #646)

On this factory host the canonical default mode is **Remote**; Local is only for
owner-directed maintenance. The two managed model IDs and the full recovery
runbook are recorded in `docs/workflow/model-drift-guard.md`.

To recover from a consistent Local state back to the canonical default:

```powershell
pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Remote
```

`toggle-local-remote.ps1` fails closed (no write) if either managed field holds
an unmanaged pin. If a third-party model was written into either field, restore
both fields to the adapter's managed models (or restore the latest timestamped
backup under `<config dir>\backups\local-remote-toggle\`) and then run
`-Mode Remote`.

## Read-only drift guard

`tools/model-drift-guard.ps1` is a deterministic READ-ONLY guard over the same
two fields: it PASSes only when both equal the same managed model, and FAILs on
disagreement, an unmanaged pin, a missing key, duplicate/ambiguous keys or
malformed JSON. Optional `-Mode Remote|Local` additionally FAILs on drift from
the owner's selected mode. Exit codes: `0` PASS, `1` FAIL, `2` usage/parse
error; emits a human summary plus `GUARD_JSON` (or pure JSON with `-Json`).

`tools/dispatch-gate.ps1` invokes the guard read-only as a non-blocking WARN
(`[WARN] MODEL-DRIFT-WARN: ...`) and fails open on any guard error, so dispatch
is never blocked by this check. On that warning, follow the recovery steps above.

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
