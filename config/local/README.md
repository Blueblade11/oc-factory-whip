# config/local — machine-specific values for the portable harness

This repo is the canonical **portable** source. Machine-specific values live here
(and in the live install under `~/.config/opencode/`), never in the tracked templates.

## Placeholders in `config/opencode.json.template`

| Placeholder | Meaning | How it is filled |
|---|---|---|
| `{{INFERENCE_BASE_URL}}` | Base URL of the inference server (Basalt-Ada). Default: `http://127.0.0.1:8080/v1` | `tools/bootstrap.ps1 -InferenceBaseUrl <url>` |
| `{{API_KEY_FILE}}` | Path to the API-key file (e.g. `%LOCALAPPDATA%\Basalt-Ada\api-key.txt`). Rendered as `{file:<path>}` | `-ApiKeyFile <path>` or `$env:OPENCODE_API_KEY_FILE`; when absent the `apiKey` setting is omitted entirely |
| `{{PYTHONW_PATH}}` | Absolute path to `pythonw.exe` (godot-ai MCP launcher) | `-PythonwPath <path>` — optional |
| `{{UVX_PATH}}` | Absolute path to `uvx.exe` (godot-ai MCP) | `-UvxPath <path>` — optional |

If `-PythonwPath`/`-UvxPath` are not both provided, `bootstrap.ps1` omits the whole
`godot-ai` MCP section from the rendered config (the harness does not need it).

## Other machine-specific items

- `config/AGENTS.md` in this repo is a **reference copy of the live machine's**
  `~/.config/opencode/AGENTS.md` and contains PC-specific paths (Basalt-Ada install
  location, API-key path). Do not deploy it verbatim to a new machine; edit per machine.
- The Basalt-Ada inference server is **external**: these scripts never install it.
  When it is missing, tools report it and point at the external install.
- Secrets (`service.json`, api-key files, `*.pem`/`*.key`, …) are excluded from
  `tools/backup.ps1` archives by default and should travel out-of-band
  (encrypted channel), never inside a backup zip.

## Live layout (produced by bootstrap.ps1)

```
~/.config/opencode/
├── opencode.json        <- rendered from config/opencode.json.template
├── AGENTS.md            <- machine-specific, edited by hand
├── agents/*.md          <- repo agents/
└── orchestration/       <- repo orchestration/ (harness + README + retired)
```

## Basalt-Ada effort / deterministic-testing variants (host-owned snippet)

- `config/local/basalt-effort-variants.json` - partial OpenCode config snippet adding
  explicit `qwen4-local` reasoning-effort variants (`none`, `low`, `high`, `xhigh`)
  and a `deterministic` variant (`reasoningEffort: "none"`, `temperature: 0`,
  fixed `seed: 3407`), plus the T915/#832 default `agents.orchestrator.variant: "low"`
  (owner directive 2026-12-26: all models default to low/none reasoning where
  possible; raise to high/xhigh only when the owner explicitly directs). Host-owned
  reference only; **not applied by any script**.
- Apply/rollback procedure and profile taxonomy (`default | deterministic | deep`,
  including the `spec > 0` seeded-sampling caveat): see
  `docs/workflow/deterministic-testing-profiles.md` (T450 / #560, design T438 / #538).
- Invariant: no model IDs in `agents/**` or `modules/factory-core/**`; G7
  `config/opencode.json.template` untouched; no live config change in the task.