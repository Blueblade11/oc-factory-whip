# A1 — Inference profile schema v1 (design deliverable)

Concrete formalization of the profile abstraction from
[`03-inference-abstraction.md`](03-inference-abstraction.md), implementing
decision **Q-2 (dedicated Factory profile JSON)**.

Machine-readable schema: [`profile.schema.json`](profile.schema.json).
Design only — nothing in `oc-factory-whip` was changed.

---

## 1. Purpose and boundary

A **profile** is the single source of inference identity for a Factory
installation (global) or a project. The renderer consumes a profile plus the
portable base config and produces (or merges into) the OpenCode
`opencode.json`.

**Invariant:** no other Factory file (`factory-core`, `factory-agents`,
`factory-tools`) names a provider, model, endpoint, or key path. A profile is
the only place provider/model identity exists, and it is portable across
devices.

---

## 2. Profile document (v1)

```jsonc
{
  "schema": 1,
  "name": "device-or-project-label",
  "extends": "@inherit",                       // optional: parent profile / "@inherit"

  "providers": {                               // REQUIRED; arbitrary provider keys
    "primary": {
      "name": "Primary inference",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "{{INFERENCE_BASE_URL}}",
        "apiKey": "{file:{{API_KEY_FILE}}}",
        "headerTimeout": 900000,
        "chunkTimeout": 1800000
      },
      "models": {
        "default-model": {
          "name": "Whatever the device serves",
          "modelID": "default-model",
          "limit": { "context": 262144, "output": 65536 },
          "capabilities": { "input": ["text"], "output": ["text"] }
        }
      }
    }
  },

  "model": "primary/default-model",            // REQUIRED: <providerKey>/<modelId>

  "agents": {                                   // optional per-agent overrides
    "plan": { "model": "primary/default-model" }
  },

  "optional": {                                 // portable optional sections; omitted when absent
    "mcp":   { "servers": { /* ... */ } },
    "plugins": [ /* ... */ },
    "permissions": [ /* ... */ ],
    "compaction": { /* ... */ },
    "experimental": { /* ... */ }
  },

  "vars": { "INFERENCE_BASE_URL": "http://127.0.0.1:8080/v1" }  // optional {{VAR}} values
}
```

Field semantics:

| Field | Required | Meaning |
|---|---|---|
| `schema` | yes | must be `1` (schema version; fail closed on unknown) |
| `name` | no | human label for the profile |
| `extends` | no | parent profile path or `@inherit` (project inherits global) — see file 04 |
| `providers` | yes | map of **arbitrary** provider key → provider config; the key is NOT assumed to be "basalt" |
| `providers.<key>.package` | yes | OpenCode provider package (OpenAI-compatible for any endpoint) |
| `providers.<key>.settings.baseURL` | no | endpoint URL; supports `{{VAR}}` substitution |
| `providers.<key>.settings.apiKey` | no | **must** be `{file:...}` or env reference — never an inline secret (validated) |
| `providers.<key>.settings.*` | no | extra provider settings passed through (e.g. timeouts) |
| `providers.<key>.models` | no | map modelId → model descriptor (`name`, `modelID`, `limit`, `capabilities`) |
| `model` | yes | default model as `<providerKey>/<modelId>` |
| `agents.<name>` | no | per-agent overrides: `model` and/or `steps` |
| `optional.*` | no | portable OpenCode sections; emitted only when present |
| `vars` | no | values substituted into `{{VAR}}` tokens at render time |

---

## 3. Render contract (profile → OpenCode config)

The renderer composes a **portable base** with **profile-derived sections** and
**merges** into `opencode.json` (never a blind overwrite; see A2 for the
preservation rule).

| Output key | Source |
|---|---|
| `$schema`, `default_agent` | portable base (constant) |
| `model` | `profile.model` |
| `providers` | `profile.providers` (each provider emitted as `{name?, package, settings, models?}`) |
| `agents` | `profile.agents` only — each entry emitted exactly as declared (`model` and/or `steps`); an agent absent from `agents` simply inherits `model` |
| `mcp`, `plugins`, `permissions`, `compaction`, `experimental` | `optional.*` when present; otherwise the portable base defaults (permissions / compaction / experimental / plugins) |

### 3.1 `{{VAR}}` substitution

Values may contain `{{NAME}}` tokens. Resolution order (first match wins):
1. profile `vars` map;
2. render-time CLI/environment overrides (e.g. `-InferenceBaseUrl`, `-ApiKeyFile`);
3. legacy placeholder aliases: `{{INFERENCE_BASE_URL}}`, `{{API_KEY_FILE}}`,
   `{{PYTHONW_PATH}}`, `{{UVX_PATH}}` (keeps the current 4-placeholder contract
   working during migration).
An unresolved token is a **render failure** (fail closed; never ship a broken
config).

### 3.2 Secret rule

`apiKey` (and any value containing a credential) must be a `{file:...}` or env
reference. An inline secret-looking value is rejected at validation time. The
renderer never logs key values.

---

## 4. Example profiles

### 4.1 Legacy-equivalence profile (the phase-1 baseline)

Reproduces the **current** template exactly. Because the current template pins
`model` on all 8 agents, this profile declares all 8 (phase 1 golden test relies
on this — see A2).

```jsonc
{
  "schema": 1,
  "name": "legacy-basalt",
  "providers": {
    "basalt": {
      "name": "Basalt Local",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "{{INFERENCE_BASE_URL}}",
        "apiKey": "{file:{{API_KEY_FILE}}}",
        "headerTimeout": 900000,
        "chunkTimeout": 1800000
      },
      "models": {
        "qwen4-local": {
          "name": "Qwen4 35B-A3B IQ3_XXS", "modelID": "qwen4-local",
          "limit": { "context": 262144, "output": 65536 },
          "capabilities": { "input": ["text", "image", "video"], "output": ["text"] }
        },
        "qwen4-q5-legacy": {
          "name": "Qwen4 35B-A3B UD-Q5_K_XL", "modelID": "qwen4-q5-legacy",
          "limit": { "context": 262144, "output": 65536 },
          "capabilities": { "input": ["text", "image", "video"], "output": ["text"] }
        }
      }
    }
  },
  "model": "basalt/qwen4-local",
  "agents": {
    "build":       { "steps": 500, "model": "basalt/qwen4-local" },
    "plan":        { "steps": 500, "model": "opencode-go/kimi-k3.1-pro" },
    "general":     { "steps": 500, "model": "basalt/qwen4-local" },
    "explore":     { "steps": 500, "model": "basalt/qwen4-local" },
    "implementer": { "model": "basalt/qwen4-local" },
    "verifier":    { "model": "basalt/qwen4-local" },
    "documenter":  { "model": "basalt/qwen4-local" },
    "orchestrator":{ "model": "basalt/qwen4-local" }
  },
  "optional": { "mcp": { "servers": { "godot-ai": { /* unchanged; uses {{PYTHONW_PATH}}/{{UVX_PATH}} */ } } } },
  "vars": {
    "INFERENCE_BASE_URL": "http://127.0.0.1:8080/v1",
    "API_KEY_FILE": "",
    "PYTHONW_PATH": "",
    "UVX_PATH": ""
  }
}
```

### 4.2 Second OpenAI-compatible backend (device agnosticism proof)

```jsonc
{
  "schema": 1, "name": "remote-llamacpp",
  "providers": {
    "remote": {
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": { "baseURL": "http://inference-host:8080/v1", "apiKey": "{file:/etc/factory/key}" },
      "models": { "qwen3.5-9b": { "modelID": "qwen3.5-9b", "limit": { "context": 131072, "output": 8192 } } }
    }
  },
  "model": "remote/qwen3.5-9b"
}
```

Only `model`/`providers` change; `factory-core` / `factory-agents` untouched.

### 4.3 No-inference (control-plane-only) profile

```jsonc
{
  "schema": 1, "name": "none",
  "providers": {},
  "model": "@none"
}
```

Renderer omits `providers` and `model`; orchestration installs and the engine
self-tests still pass (acceptance criterion 6).

### 4.4 Per-agent override (project profile)

```jsonc
{ "schema": 1, "extends": "@inherit", "agents": { "plan": { "model": "primary/default-model" } } }
```

Inherits all providers/model from the global profile; overrides only `plan`.

---

## 5. Validation & failure behaviour

- Validate against `profile.schema.json` at render time; **fail closed** on an
  invalid profile with a field-level error (never emit a partial config).
- `schema` other than `1` → refuse, suggest `migrate` (mirrors the engine's
  state-schema guard).
- Reject inline secrets in `settings.apiKey`.
- Unresolved `{{VAR}}` → render error.
- Reachability of `baseURL` is **warning-only**, never a hard install failure.

## 6. Versioning

`profile.schema.json` carries `$id` with v1. A future breaking profile change
bumps `schema` to 2 and ships a `migrate` verb (same shape as the engine's
schema migration). Profiles remain plain JSON for portability and easy diff.
