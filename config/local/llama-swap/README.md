# config/local/llama-swap — Phase 1 router integration (machine-local)

Phase 1 of the llama-swap integration (issue #53): **llama-swap v282** runs as the
single client-facing model router coordinating Basalt-Ada (Qwen4 primary, `:8080`)
and llama.cpp worker models. Design: **hold + direct proxy** — recorded in
`.harness/DECISIONS.md` (entry "2026-12-15 — llama-swap adapter design"); full guide in
`docs/workflow/llama-swap-integration.md`; runtime proof P1–P7 PASSED and verified
(evidence: `<project>/.harness/evidence/P1-P7/`).

The four verified artefacts below are **byte-identical copies** of the machine-local
source of truth (`C:\Users\Blu\llama-swap\`), hash-verified on 2026-12-15. They are
**not templated or parameterised** — `config/local/` is machine-local by convention
(see `config/local/README.md`). Do not edit them here or in the runtime dir without
re-running the P1–P7 proof.

## Endpoint map

| Endpoint | Role | Notes |
|---|---|---|
| `http://127.0.0.1:8090` | **Client-facing router** (llama-swap) | Point OpenCode `providers.basalt.baseURL` here when the router is live. Exclusive group: one resident model, stop-siblings-first, FIFO queue. |
| `http://127.0.0.1:8080` | **Basalt-Ada direct** (recovery) | Always available while Basalt runs. The `swift-qwen4` router entry proxies straight here via `basalt-hold.ps1` (serve/sleep adapter); it is also the recovery endpoint if the router is stopped. |
| `:8090/health`, `:8080/health` | Health gates | llama-swap and Basalt both answer `GET /health` with 200. |

## Files

| File | SHA256 (verified 2026-12-15) |
|---|---|
| `swap.yaml` | `BBEF0C1B98F76AB52A49309E2254BE5197A69054C4B0F877BB66B80FD9B48F56` |
| `basalt-hold.ps1` | `CA3DDCADA7CEFDF438C7EE41B358C3F1622C1578E5919BAB91CFF6D29D99BC23` |
| `sampler.ps1` | `EAAEB7E92FEFA29DE3CCE9C9756B8FB27F3A79FDB7BC6F5A982C109D0329A960` |
| `conn-sampler.ps1` | `E2461E062D917E052F67F71DDA34989121F50EDCCF2C617F16DB229B0444F293` |

Operational scripts (not part of the verified set): `start-llama-swap.ps1`
(idempotent install/start: hash-syncs the artefacts into the runtime dir, validates
via `llama-swap.exe -validate`, starts on `127.0.0.1:8090` only if the port is
free, health-gates `/health`, **never kills anything**), `stop-llama-swap.ps1`
(stops **only** the llama-swap PID — PID file or port-owner lookup, name-validated —
then verifies Basalt `:8080` direct health).

Runtime layout (produced by `start-llama-swap.ps1`, never by bootstrap):

```
C:\Users\Blu\llama-swap\
├── llama-swap.exe        <- external binary, already present; never downloaded here
├── swap.yaml             <- synced byte-identical from this directory
├── basalt-hold.ps1       <- synced byte-identical (referenced by swap.yaml cmd/cmdStop)
├── sampler.ps1 / conn-sampler.ps1   <- proof instrumentation, synced
├── llama-swap.pid        <- written by start, removed by stop
└── phase1-start.log / phase1-stop.log
```

## Invariants

- **Exclusive residency**: no `groups` section = llama-swap's default instance-wide
  exclusive group — exactly **one resident model at a time**; loading a model stops
  siblings first; concurrent requests queue FIFO. This mirrors the Basalt-Ada
  one-model-resident rule (`config/AGENTS.md` hard rule 2) across both backends.
- **Delegation is disabled by default**: the worker entry (`qwen3.5-4b`) exists in
  the router for capability/routing only. The delegated-worker workstream remains
  on HOLD (issue #9, decision D-010); no agent is configured to run workloads on a
  worker model through this router. Enabling delegation requires an explicit human
  decision — Phase 1 does not enable it.
- **Never kill Basalt-Ada**: the stop script targets only the llama-swap PID;
  Basalt is verified, never touched.

## Known limits

- A residual **load-vs-stop race window** exists (a request arriving mid-swap can
  interleave with a sibling stop); it **self-heals** via the compensating unload in
  the `basalt-hold.ps1` protocol (status-first check, exit-sentinel, 409 recheck).
- Upstream, `healthCheckTimeout` doubles as the **stop timeout** (`doSwap` reuses
  it); the exit-sentinel protocol keeps Basalt stops ~2 s, well inside the 120 s
  bound configured in `swap.yaml`.
- `llama-swap.exe` is an **external dependency**: this directory ships no binary
  and the start script never downloads one.

## Usage

```powershell
# install + start (idempotent; safe to re-run)
powershell -NoProfile -ExecutionPolicy Bypass -File config\local\llama-swap\start-llama-swap.ps1

# stop router + verify Basalt direct health (recovery)
powershell -NoProfile -ExecutionPolicy Bypass -File config\local\llama-swap\stop-llama-swap.ps1
```

Live repoint of `~/.config/opencode/opencode.json` (`baseURL` → `:8090`) is a
**separate orchestrator/human step** — never performed by these scripts.