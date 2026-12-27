# Worker Model Allocation - Health Probe (companion)

Continued from [worker-model-allocation.md](worker-model-allocation.md).

## Pre-dispatch provider health probe + circuit breaker (T331/#399, PR #404)

`tools/provider-health-probe.ps1` checks liveness **before** dispatching to a dead endpoint (two parallel HTTP
GETs, shared 1 s cancellation deadline clamped 1–2 s; cache hit ~0 ms, no network I/O):

| Key | Endpoint | Healthy | Cache TTL (+/-) |
|---|---|---|---|
| `local_llama` | `GET http://127.0.0.1:8090/health` | HTTP 2xx | 30 s / 60 s |
| `opencode_go` | `GET https://opencode.ai/inference/go/openai/v1/models` (public catalog, no credentials) | HTTP 2xx | 30 s / 60 s |

- **State:** `orchestration/state/worker-model-health.json` (gitignored, atomic temp+rename) holds cached
  `providers` and `circuits`; probe writes preserve existing `circuits` verbatim. No token/key/header/credential
  read, logged or persisted. `-HealthForce` bypasses cache; `-HealthNoWrite` is read-only; `-HealthFixturePath`
  provides offline fixtures.
- **Safety:** Basalt-Ada `:8080` is never reloaded, unloaded, restarted or mutated (T588/T900 added a
  read-only `GET /v1/models` residency probe only); no inference process started/stopped/loaded/unloaded.
  `tools/dispatch-gate.ps1` is no longer host-load-only: when a requested model/provider is supplied
  (`-RequestedModel`/`-RequestedProvider`, env `DISPATCH_GATE_REQUESTED_MODEL`/`DISPATCH_GATE_REQUESTED_PROVIDER`)
  it runs a deterministic resident-model check BEFORE and INDEPENDENT of the D-238 `-DispatchExempt`
  short-circuit. GPU-local requests (`llama-local/*`, llama-server model names `qwen3.5-4b`/`qwen3.5-9b`,
  or malformed ids containing them) while any Basalt model is occupied (`status.value` loaded/loading/active/
  resident/running), or requests that would change the loaded resident model, are a hard BLOCK (verdict
  `BLOCK`, exit 3); an unreachable/key-missing Basalt fails closed with the same BLOCK. Matching-resident
  requests and remote models pass; calls with no requested model keep the legacy host-load-only 0/2 contract.
  Callers that know the model pass it through (`tools/auto-dispatch.ps1`, `tools/agent-budget.ps1
  -RequestedModel/-RequestedProvider`). Pre-start `C:\Users\<user>\llama-swap\llama-gpu-guard.ps1` refuses
  llama-server spawn while a resident is occupied (loaded/loading/active/resident/running), and the read-only
  `tools/basalt-resident-watchdog.ps1` alerts (exit 2 + log line, never kills/unloads) when a resident is
  occupied AND a `llama-server` process is running.
- **Health-aware dispatch admission (opt-in by caller):** `llama-local/*` candidates are removed from
  `fallback_chain` when `local_llama` is unhealthy, with an explicit `reasons` entry (candidate, probe reason,
  HTTP status). `-ProviderHealthStatePath` (default above), `-ProviderHealthFixturePath`, `-LocalFallbackModel`
  (default `basalt/qwen4-local`); `-SkipLocalProbe`, `-ExcludeLocalModels` and legacy fixture mode disable live
  gating.
- **Circuit breaker:** opens after **>=2 consecutive `provider.transport` failures within 5 min**
  (`ECONNREFUSED`, `ENOTFOUND`, `EAI_AGAIN`, HTTP 5xx); record via `-RecordTransportFailure
  <provider/model|provider>`, `-TransportFailureReason`, `-TransportFailureStatus`, or shared state
  `circuits.<provider>.failures`. While `open`, every model of that provider is omitted with an explicit reason.
  **Only a successful probe exits `open`:** `open` -> `half-open` (candidates allowed), second success ->
  `closed` (history cleared); failed probe while `half-open` -> `open`. **HTTP 429 never opens a circuit**
  (model-level cooldown only). No healthy candidate => selector exits non-zero with `tier: none`,
  `selected_model: null`, `healthy_candidates: []` (immediate escalation).
- **Output/tests:** `provider_health` (`healthy`, `http_status`, `reason`, `cache`, `checked_at`, `expires_at`,
  `circuit`, `consecutive_transport_failures`; `basalt.probed=false`) and `healthy_candidates` (=
  `fallback_chain`). Tests: `pwsh tools/worker-model-allocation-tests.ps1` (347 assertions, including T915/#832
  reasoning-effort coverage; fixture-based, PowerShell 7).
