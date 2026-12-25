# Decision-Model Gating (opt-in) — T300 / #325

## Purpose

Provide a **cheap, opt-in** typed-decision gate for harness routing/escalation
decisions. The gate calls an OpenCode Go decision endpoint and returns a stable
structured result. It is **default OFF**: when disabled it performs **no network
call** and returns `gate_enabled=false`, so existing harness behavior is
unchanged.

## Safety / policy (hard constraints)

- **Default OFF / zero behavior change when disabled.** No harness dispatch path
  changes unless a gate is explicitly enabled by flag or environment.
- **No API keys/tokens logged or committed.** Credentials are read at runtime
  from `OPENCODE_GO_API_KEY` / `OPENCODE_API_KEY` or a local key file
  (`OPENCODE_GO_API_KEY_FILE` or `-KeyFile`). Error messages redact secret
  values and bearer/api-key patterns.
- **No inference-server model swaps.** The tool calls the Go decision HTTP API
  only; it never calls `/v1/load`, `/v1/unload`, never starts/stops/restarts any
  server.
- **No G7 / agent-config changes.** No model identifiers added under `agents/**`
  or `modules/factory-core/**`.

## Endpoint and model

- Endpoints (per #325 evidence, 2026-12-21):
  - OpenAI Decisions format: `https://opencode.ai/inference/go/openai/v1/decisions`
  - SystemOne format: `https://opencode.ai/inference/go/systemone/v1/systemone`
- Suggested model: `jev-1.16` (input $0.021/M, **output free**, 64K context, ZDR,
  10 monthly usage). Decision/embedding requests do not need the
  `x-opencode-session` header and are callable from scripts (issue #325).

## Tool

`tools/decision-gate.ps1`

```powershell
# Default OFF (no network call, no behavior change):
pwsh tools/decision-gate.ps1 -Question "Is this hard engineering?" -Kind yes_no -Json

# Explicitly enabled (reads key from env / key file at runtime):
$env:OPENCODE_GO_API_KEY = '<runtime-only>'
pwsh tools/decision-gate.ps1 -Enabled -Question "Needs frontier escalation?" -Kind yes_no -State '{"blocker":"..."}' -Json

# Hermetic test / dry parsing (no network):
pwsh tools/decision-gate.ps1 -Enabled -FixtureStatusCode 200 -FixtureResponsePath .\resp.json -Question "q" -Json
```

Parameters (key ones): `-Enabled`, `-Kind yes_no|choice|score`, `-Question`,
`-Options`, `-State`, `-Model` (default `jev-1.16`), `-EndpointStyle openai|systemone`,
`-Endpoint` (override), `-KeyEnv`/`-KeyFileEnv`/`-KeyFile`, `-UsageLogPath`,
`-FailMode open|closed` (default `open`), `-FixtureResponsePath`/`-FixtureStatusCode`.

Stable output schema (JSON):

```json
{
  "gate_enabled": true,
  "model": "jev-1.16",
  "kind": "yes_no",
  "question": "...",
  "decision": true,
  "confidence": 0.92,
  "fallback_used": false,
  "fallback_reason": null,
  "status_code": 200,
  "endpoint_host": "opencode.ai",
  "usage": { },
  "raw_id": "..."
}
```

When disabled: `gate_enabled=false`, `decision=null`, `fallback_used=true`,
`fallback_reason="disabled"`, `status_code=0`, no network call.

## Fallbacks (401/403/429 + errors)

| Condition | Result | Default behavior |
|---|---|---|
| Disabled (default) | `fallback_reason=disabled` | no-op, exit 0 |
| Missing key / key file | `missing_api_key*` | fail-open, exit 0 |
| HTTP 401/403/429 | `http_401/403/429` | fail-open, exit 0 |
| Other HTTP error | `http_<code>` | fail-open, exit 0 |
| Transport error | `transport_error:*` (redacted) | fail-open, exit 0 |
| Parse error | `parse_error:*` (redacted) | fail-open, exit 0 |

`-FailMode closed` makes enabled-path failures exit non-zero (2) while still
returning the structured result; callers that want to block on gate failure opt
in explicitly. Default is **fail-open** so a gate outage never blocks the normal
harness path.

## Usage tracking

When `-UsageLogPath` is set (or `HARNESS_DECISION_GATE_USAGE_LOG` env var), the
tool appends one JSONL record per enabled attempt with timestamp, model, kind,
endpoint host, status, fallback reason, and decision/confidence. **No key, no
prompt secrets beyond the question text already supplied by the caller, no
authorization headers.** Callers should use a local gitignored path (e.g. under
`.harness/` or `orchestration/state/`).

## Identified gate point (evidence) + cost delta

### Gate point: pre-escalation "hard engineering" classifier

**Evidence (harness loop / policy):**
- `docs/workflow/worker-model-allocation.md` → "Escalation (`-Escalation`) is
  for hard engineering only: `opencode-go/deepseek-v4.1-flash` -> `opencode-go/hy4.1-flash` -> `basalt/qwen4-local`. Never automatic."
- `AGENTS.md` → "Escalation (`-Escalation`, hard engineering only): ..." and
  "On a 429/quota or provider failure, swap to the next `fallback_chain` entry
  and retry the same brief; record the swap; escalate when the chain is exhausted."
- `tools/worker-model-select.ps1 -Escalation` emits the escalation chain
  (`deepseek-v4.1-flash` preferred off-peak, omitted during peak per the
  DeepSeek gate). The escalation decision is currently a full-LLM orchestrator
  judgment (expensive) with no cheap typed pre-gate.

**Proposed opt-in use (not wired by default):** before taking the escalation
path, call `decision-gate.ps1 -Enabled -Kind yes_no` with the blocker/brief as
state: "Does this blocker require frontier hard-engineering escalation?" A
`false` decision can route back to the normal depth chain; a `true`/fallback
preserves the existing escalation behavior (fail-open). This is a **decision
support** signal; it MUST NOT auto-escalate or auto-change dispatch without the
existing orchestrator/owner policy.

**Cost delta (estimated, 2026-12-21 pricing evidence from #325):**

| Path | Price basis | Example cost (estimate) |
|---|---|---|
| Decision gate (`jev-1.16`) | $0.021/M input, $0/M output | 500 input tokens = **$0.0000105** |
| Minimal hy4-flash judgment turn (cheapest full LLM) | $0.07/M input, $0.28/M output | 2,000 in + 200 out = **$0.000196** (~19x the gate) |
| Avoided unnecessary frontier escalation call | frontier models 20-50x hy4-flash (#325) | whole-call saving, order of **$0.01-$0.10+** per avoided escalation (depends on model/tokens) |

The delta is **estimated** (token counts vary by brief). The gate's fixed cost is
small ($0.0000105 per 500-token decision) and output is free; the value is
realized when it prevents an unnecessary escalation to a costlier model. Because
`jev-1.16` has a 10/month allowance (issue evidence), usage tracking and
default-off are required.

## Limitations / known constraints

- **Go subscription / privacy settings required.** The endpoint requires a valid
  Go key; workspace privacy settings may block some models (issue #325).
- **Wire schema is tolerant, not vendor-locked.** The tool sends a small stable
  request envelope and tolerates several plausible response shapes (`decision` /
  `answer` / `value` / `result`, nested `output`/`choices`). Real endpoint
  response shape should be confirmed with a live credentialed smoke test before
  enabling in production.
- **Not wired into harness dispatch.** This change adds the helper + doc + tests
  only. Wiring a gate into `harness.ps1` / dispatch requires an explicit opt-in
  flag/config and is out of scope for T300.
- **No key material in tests.** Hermetic tests use fixture responses only.

## Evidence

- Live model/endpoint/pricing evidence recorded in #325 (2026-12-21).
- Local code evidence: `docs/workflow/worker-model-allocation.md` (escalation
  chain + "Never automatic"), `tools/worker-model-select.ps1 -Escalation`,
  `AGENTS.md` model-routing rules.
