# Bench / serve GPU exclusivity (dispatch pre-check)

Applies to tasks that start a model server or run benchmarks on a host that also runs a production model server (e.g. Basalt-Ada on :8080).

## Required pre-dispatch check (brief must state this protocol)

Before dispatching or running a bench/serve task on a shared-GPU host, the brief MUST state the exclusivity protocol:

1. **Unload production via API only** — call `/v1/unload`. **NEVER** kill Basalt-Ada processes.
2. **If unload returns `409 model_busy`**, STOP — do not force it. Wait for an owner-granted exclusive window.
3. **Confirm VRAM is free** (`nvidia-smi`) before starting the bench/server.
4. **Run the bench exclusively** — two engines cannot share one GPU for same-model loads, and concurrent runs invalidate A/B timings.
5. **Restore production** after the run (`/v1/load`) and confirm healthy.

If the brief omits this protocol for a bench/serve-on-shared-host task, the dispatch is not ready (shift-left guard; #895).
