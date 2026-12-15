# llama-swap Phase 1 integration guide

Established 2026-12-15 (issue #53, board task PH3). Phase 1 integrates
**llama-swap v282** as the single client-facing model router coordinating
Basalt-Ada (Qwen4 primary) and llama.cpp worker models. Runtime proof P1–P7
PASSED and was independently verified READY before this PR; design decision:
`.harness/DECISIONS.md` entry "2026-12-15 — llama-swap adapter design"
(hold + direct proxy). Phase 0 feasibility: `docs/research/phase0-feasibility-report-20261215.md`.

Machine-local artefacts and hashes: `config/local/llama-swap/` (byte-identical
copies of the verified source of truth, hash-recorded in its README).

## Architecture

```
                        OpenCode clients
                              |
                              v
             http://127.0.0.1:8090   llama-swap v282  (-listen 127.0.0.1:8090)
             default instance-wide exclusive group:
             one resident model - stop-siblings-first - FIFO queue
                  |                                |
   swift-qwen4    | proxy: hold + direct           | cmd: llama-server ${PORT}
                  v                                v
   http://127.0.0.1:8080  Basalt-Ada        llama-server 127.0.0.1:${PORT}
   basalt-hold.ps1 serve/sleep adapter      (qwen3.5-4b + qwen3.5-9b worker
   (status-first, exit-sentinel, 409        entries; delegation DISABLED by
    recheck, compensating unload)           default)
                  ^
                  |
   recovery: clients may point directly at :8080/v1 at any time
```

Key points:

- The Basalt entry uses an **explicit proxy** (`http://127.0.0.1:8080`) plus the
  `basalt-hold.ps1` serve/sleep adapter — race-safe load (status-first check,
  exit-sentinel protocol, 409 recheck, compensating unload). Worker entries are
  plain `llama-server` on `${PORT}`.
- Exclusive residency mirrors the Basalt-Ada one-model-resident rule across both
  backends (no `groups` section = llama-swap default exclusive group).
- `healthCheckTimeout: 120` in `swap.yaml` bounds loads **and** sibling stops;
  the sentinel protocol keeps Basalt stops ~2 s.
- Delegation (running agent workloads on worker models through the router) is
  **disabled by default** — workstream on HOLD (issue #9, decision D-010).

## Recovery

Two independent recovery paths if the router misbehaves:

**A. One command — stop the router** (Basalt direct health verified afterwards):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File config\local\llama-swap\stop-llama-swap.ps1
```

Stops only the llama-swap PID, then verifies `http://127.0.0.1:8080/health`.
Clients already pointed at `:8090` must then be repointed to `:8080/v1` (path B).

**B. Restore the live client config** to the direct Basalt endpoint:

- Restore the pre-repoint backup of `~/.config/opencode/opencode.json`
  (`provider.basalt.baseURL` → `http://127.0.0.1:8080/v1`; the orchestrator
  records the backup location when it performs the live repoint), **or** re-render
  from the template:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bootstrap.ps1 -InferenceBaseUrl http://127.0.0.1:8080/v1
```

- Restart OpenCode to pick up the change. The router may stay running or be
  stopped with path A — Basalt answers `:8080` directly either way.

The live repoint itself (pointing `opencode.json` at `:8090`) is a separate
orchestrator/human step; it is never performed by the scripts in this PR.

## Verification

1. **Start (idempotent)**: run `config\local\llama-swap\start-llama-swap.ps1` —
   hash-syncs the four artefacts into the runtime dir, validates via
   `llama-swap.exe -config swap.yaml -validate`, starts on `127.0.0.1:8090`
   only if the port is free, health-gates `GET :8090/health`.
2. **Router up**: `GET http://127.0.0.1:8090/health` → 200; `GET :8090/v1/models`
   lists `swift-qwen4`, `qwen3.5-4b` and `qwen3.5-9b`.
3. **Stop/recovery**: run `stop-llama-swap.ps1` → `:8090` closed, Basalt
   `:8080/health` → 200 (script enforces and reports).
4. **No leftovers**: `Get-Process llama-swap, llama-server` → nothing started by
   these scripts remains.

Inference-level proof (P1–P7: cold-load latency, swap serialization, FIFO queue,
VRAM residency, sentinel timing) was run once on the verified artefacts and is
**not** re-run by this PR (no GPU inference in the integration path).

## Evidence

- Runtime proof + independent verification: `<harness project>/.harness/evidence/P1-P7/`
  (`REPORT.md`, `VERIFICATION.md`, samples, logs).
- Design decision: `<harness project>/.harness/DECISIONS.md` — "2026-12-15 —
  llama-swap adapter design".
- Artefact hashes + machine-local conventions: `config/local/llama-swap/README.md`
  and `config/local/README.md`.