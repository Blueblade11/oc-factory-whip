# 03 — Inference abstraction: the provider/model-agnostic profile

The core abstraction that removes all inference identity from orchestration.
Replaces hardcoded `basalt/qwen4-local`, `providers.basalt`, the Basalt key
path, and `127.0.0.1:8080` with a single **profile** the renderer consumes.

---

## 1. Problem it solves

Today the config template bakes in:

- `"model": "basalt/qwen4-local"`
- a `providers.basalt` block + two Basalt model definitions
- `agents.*.model` pins on every agent
- `plan` → `opencode-go/kimi-k3.1-pro`

plus tooling defaults (`127.0.0.1:8080`, `Basalt-Ada\api-key.txt`). None of this
is portable to a device with a different (or no) inference backend.

---

## 2. Profile model

A profile is a portable, per-device document (JSON) that names at least one
provider, a default model, and optional per-agent overrides. It is the *single
source* of inference identity. Nothing else in Factory names a provider or model.

```jsonc
{
  "schema": 1,
  "providers": {
    "primary": {
      "package": "@opencode/ai/providers/openai-compatible",
      "baseURL": "http://127.0.0.1:8080/v1",     // any OpenAI-compatible endpoint
      "apiKey": "{file:/path/to/key}",           // or inline env reference; never committed
      "models": {
        "default-model": {
          "name": "Whatever the device serves",
          "limit": { "context": 262144, "output": 65536 }
        }
      }
    }
  },
  "model": "primary/default-model",
  "agents": {
    "plan": { "model": "primary/default-model" }   // optional override
  },
  "optional": {
    "mcp":       { /* e.g. godot-ai */ },
    "plugins":   { /* e.g. worktree-isolation */ }
  }
}
```

### Rules

- `providers` is **provider-name-agnostic**: the key (`primary`) is arbitrary and
  is not assumed to be "basalt". Any OpenAI-compatible endpoint works — Basalt,
  llama.cpp, remote host, OpenCode Go, DeepSeek.
- `model` is resolved at render time; the template becomes
  `"model": "{{MODEL}}"` and `agents.*.model` becomes optional (only emitted when
  the profile overrides it).
- **A device with no local backend** sets a `"remote"` provider or a
  `"none"`/`"inference": "disabled"` profile. Orchestration installs and the
  engine self-tests pass without any inference endpoint.
- Secrets are always `{file:…}` or env references — never inline, never committed.

---

## 3. How it plugs into the existing config template

Map the current template → profile-driven rendering:

| Template today | Rendered from profile |
|---|---|
| `"model": "basalt/qwen4-local"` | `"{{model}}"` |
| `providers.basalt.settings.baseURL` | `providers.primary.<pkg>.settings.baseURL` |
| `providers.basalt.settings.apiKey` | `…apiKey` (or omitted when no key) |
| `providers.basalt.models.{qwen4-local,qwen4-q5-legacy}` | provider's `models{}` from profile |
| `agents.*.model = basalt/qwen4-local` | only emitted if profile declares an override (else inherits `model`) |
| `agents.plan.model = opencode-go/kimi-k3.1-pro` | profile's `agents.plan` (optional) |
| `mcp.servers.godot-ai` (+ `{{PYTHONW_PATH}}`/`{{UVX_PATH}}`) | `optional.mcp` section (omitted when absent) |

Bootstrap keeps its "never clobber without `-Force` + backup" behavior; it now
merges a profile-derived config instead of substituting four hardcoded
placeholders. The four existing placeholders remain a *legacy profile shape* for
backward compatibility during migration (see file 06, phase 1).

---

## 4. Adapters vs profiles

- The **profile** is declarative (what to talk to).
- An **adapter** (`factory-adapters`) is the optional executable glue for a
  specific backend — e.g. the Basalt `POST /v1/load|unload` lifecycle that
  `global-pause/play` and `doctor -CheckService` currently hardcode, or the
  llama-swap router, or the DeepSeek gate.

Moving those calls behind an adapter means `global-pause.ps1` no longer says
`$BasaltUrl = 127.0.0.1:8080` and `POST /v1/unload`; it calls a generic
`adapter.unload()` that the device's profile selects (and is a no-op when no
adapter is installed).

---

## 5. Multi-device support

Because identity lives in a small profile document:

- device A: Basalt local profile → `qwen4-local`.
- device B: remote llama.cpp profile → `qwen3.5-9b`.
- device C: OpenCode Go profile → external model.
- device D: `none` (control-plane-only install, no inference).

All four run identical `factory-core` / `factory-agents` without a source change.
Profiles can themselves be layered: a **project profile** can override the
**global profile** (file 04).

---

## 6. Validation

- Profile schema validation (JSON schema) at render time; fail closed on an
  invalid profile (mirroring the engine's schema-guard philosophy).
- A dependency-free "profile doctor" check: provider reachability is warning-only
  (as bootstrap already does), never a hard failure at install time.
