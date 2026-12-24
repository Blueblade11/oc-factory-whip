# config/local/llama-swap — Phase 1 router integration (machine-local)

Phase 1 of the llama-swap integration (issue #53): **llama-swap v282** runs as the
single client-facing model router coordinating Basalt-Ada (Qwen4 primary, `:8080`)
and llama.cpp worker models. Design: **hold + direct proxy** — recorded in
`.harness/DECISIONS.md` (entry "2026-12-15 — llama-swap adapter design"); full guide in
`docs/workflow/llama-swap-integration.md`; runtime proof P1–P7 PASSED and verified
(evidence: `<project>/.harness/evidence/P1-P7/`).

The artefacts below are copies of the machine-local source of truth
(`%USERPROFILE%\llama-swap\`). `basalt-hold.ps1`, `sampler.ps1` and `conn-sampler.ps1`
are **byte-identical** to the P1–P7 proof originals (hash-verified 2026-12-15);
`swap.yaml` evolved at PH4 (issue #55: `qwen3.5-9b` worker registration, live-verified
2026-12-14/15 — evidence `<project>/.harness/evidence/PH4/`), the three proof
artefacts it references are unchanged. They are **not templated or parameterised** —
`config/local/` is machine-local by convention (see `config/local/README.md`). Do
not edit the three proof artefacts here or in the runtime dir without re-running the
P1–P7 proof; `swap.yaml` worker-set changes require the PH4-style live verification.

## Endpoint map

| Endpoint | Role | Notes |
|---|---|---|
| `http://127.0.0.1:8090` | **Client-facing router** (llama-swap) | Point OpenCode `providers.basalt.baseURL` here when the router is live. Exclusive group: one resident model, stop-siblings-first, FIFO queue. |
| `http://127.0.0.1:8080` | **Basalt-Ada direct** (recovery) | Always available while Basalt runs. The `swift-qwen4` router entry proxies straight here via `basalt-hold.ps1` (serve/sleep adapter); it is also the recovery endpoint if the router is stopped. |
| `:8090/health`, `:8080/health` | Health gates | llama-swap and Basalt both answer `GET /health` with 200. |

## Files

| File | SHA256 (LF blob, verified 2026-12-15; swap.yaml updated at PH4) |
|---|---|
| `swap.yaml` | `B6D0113A31D3924C2811D2CEBC86D4CCB371B61858E7A43B3BB158DAC1B58527` |
| `basalt-hold.ps1` | `CA3DDCADA7CEFDF438C7EE41B358C3F1622C1578E5919BAB91CFF6D29D99BC23` |
| `sampler.ps1` | `EAAEB7E92FEFA29DE3CCE9C9756B8FB27F3A79FDB7BC6F5A982C109D0329A960` |
| `conn-sampler.ps1` | `E2461E062D917E052F67F71DDA34989121F50EDCCF2C617F16DB229B0444F293` |

Runtime-dir copies are CRLF-normalised on sync (`core.autocrlf=true`; line-endings
only — content identical; runtime SHA256s recorded in the PH4 evidence dir).

Operational scripts (not part of the verified set): `start-llama-swap.ps1`
(idempotent install/start: hash-syncs the artefacts into the runtime dir, validates
via `llama-swap.exe -validate`, starts on `127.0.0.1:8090` only if the port is
free, health-gates `/health`, **never kills anything**), `stop-llama-swap.ps1`
(stops **only** the llama-swap PID — PID file or port-owner lookup, name-validated —
then verifies Basalt `:8080` direct health).

Runtime layout (produced by `start-llama-swap.ps1`, never by bootstrap):

```
%USERPROFILE%\llama-swap\
├── llama-swap.exe        <- external binary, already present; never downloaded here
├── swap.yaml             <- synced byte-identical from this directory
├── basalt-hold.ps1       <- synced byte-identical (referenced by swap.yaml cmd/cmdStop)
├── sampler.ps1 / conn-sampler.ps1   <- proof instrumentation, synced
├── llama-swap.pid        <- written by start, removed by stop
└── phase1-start.log / phase1-stop.log
```

## Worker models

| Entry | Model | Source / quant | Size | Licence | Worker-exclusive VRAM (32k ctx) |
|---|---|---|---|---|---|
| `qwen3.5-4b` | Qwen3.5-4B | `ggml-org/Qwen3.5-4B-GGUF` (Q4_K_XL blob) | 3,032,091,584 B | — | ~5,274 MiB (P1–P7 run 7) |
| `qwen3.5-9b` | Qwen3.5-9B | `unsloth/Qwen3.5-9B-GGUF` UD-Q4_K_XL (imatrix) | 5,966,095,584 B | Apache 2.0 (base model) | 9,310 MiB measured at 128k ctx / q8_0 KV / `-np 1` (2026-12-24, #642) |

9B context raised 32k -> 128k (`--ctx-size 131072 -np 1 -ctk q8_0 -ctv q8_0`) on 2026-12-24 per owner request (#642); measured 9,310 / 12,282 MiB VRAM on RTX 4070 SUPER. Both fit the 12 GiB worker-exclusive budget with Qwen4 fully unloaded during
worker windows (exclusive-residency invariant, PH4 sampler: zero co-residency
rows). 9B quality verified post-install in both thinking modes (coherent output;
`enable_thinking:false` honoured by llama-server) — llama.cpp#23758 garbled-
conversion risk checked and cleared.

## Invariants

- **Exclusive residency**: no `groups` section = llama-swap's default instance-wide
  exclusive group — exactly **one resident model at a time**; loading a model stops
  siblings first; concurrent requests queue FIFO. This mirrors the Basalt-Ada
  one-model-resident rule (`config/AGENTS.md` hard rule 2) across both backends.
- **Delegation is disabled by default**: the worker entries (`qwen3.5-4b`,
  `qwen3.5-9b`) exist in the router for capability/routing only. The
  delegated-worker workstream resumed under a bounded scope via D-012 (the
  D-010 serving-path hold is superseded for llama-swap only); worker agent
  defs are repo-portable since PR #58 (merged, owner-reviewed) and
  live-verified (PH5: zero co-residency). No agent is configured to run
  workloads on a worker model through this router by default.
  Enabling delegation requires an explicit human decision backed by the PH6
  measurement (and issue #60's larger-scale benchmark); smaller-scale
  delegation showed no wall-clock benefit.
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