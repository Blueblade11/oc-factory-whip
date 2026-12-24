# Default model drift guard (T501 / #646)

Deterministic, READ-ONLY guard for the two OpenCode config fields managed by
`local-remote-toggle`:

- top-level `model`
- `agents.orchestrator.model`

## Canonical default and managed models

| Mode | Model ID |
|---|---|
| Remote (canonical owner default) | `opencode-go/hy4-flash` |
| Local (owner-directed maintenance only) | `basalt/qwen4-local` |

Observed failure (#646): both fields silently drifted to the unmanaged pin
`llama-local/qwen3.5-9b`, which put `local-remote-toggle` into Unexpected state
(its fail-closed guard refuses to write when either field is not one of the two
managed models). The live config was restored to Remote; this guard detects the
drift deterministically before it blocks maintenance.

## Guard contract (`tools/model-drift-guard.ps1`)

```
pwsh tools/model-drift-guard.ps1 [-ConfigPath <opencode.json>] [-Mode Remote|Local] [-Json]
```

- **READ-ONLY**: never writes, creates backups, starts/stops servers, or mutates
  harness state. Safe to call from pre-dispatch checks.
- **PASS (exit 0)**: both fields equal the same managed model
  (`Remote`/`Remote` or `Local`/`Local`); when `-Mode` is supplied, the detected
  mode also matches the expected mode.
- **FAIL (exit 1)**: fields disagree; either field is not one of the two managed
  models; either key is missing; a managed key is duplicated (ambiguous JSON);
  malformed JSON; non-object root or non-string value; or `-Mode` mismatch.
- **USAGE (exit 2)**: unknown/malformed arguments or invalid `-Mode`.
- **Output**: human summary plus `GUARD_JSON=...` by default; `-Json` writes
  pure machine-readable JSON on stdout (human line to stderr).

`-ConfigPath` defaults to `<home>/.config/opencode/opencode.json`; tests always
pass a temp fixture. Hermetic suite: `tools/model-drift-guard-tests.ps1`
(Windows PowerShell 5.1 and PowerShell 7), which snapshots the live config
SHA256 before/after and asserts it is unchanged.

## Pre-dispatch wiring

`tools/dispatch-gate.ps1` invokes the guard read-only as a **non-blocking WARN**
(`[WARN] MODEL-DRIFT-WARN: ...`) and adds `modelDriftWarn` to its JSON result.
Any guard/parse/host error fails OPEN: the gate never turns a guard failure into
exit 2 or blocks dispatch because of this check. `-ModelDriftGuardPath` and
`-ModelDriftConfigPath` overrides keep gate tests hermetic.

## Recovery

1. Confirm the current drift verdict (read-only):
   `pwsh tools/model-drift-guard.ps1 -Mode Remote`
2. For a consistent Local state (or an owner-approved return to Remote), run:

   ```powershell
   pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Remote
   ```

   This creates a timestamped backup, writes atomically, and verifies read-back.
3. For an unmanaged pin (e.g. `llama-local/qwen3.5-9b`) or a mixed state, note
   that `toggle-local-remote.ps1` fails closed (no write) until both fields hold
   managed models. Restore both fields to `opencode-go/hy4-flash` (from the
   latest backup under `<config dir>\backups\local-remote-toggle\` or by editing
   the two fields), then run `-Mode Remote` above.
4. Re-run the guard with `-Mode Remote` and expect `PASS` / exit 0.

## Follow-up

`tools/doctor.ps1` is a G7 path and was intentionally not modified here. Adding
a doctor drift diagnostic is a separate owner-reviewed follow-up.
