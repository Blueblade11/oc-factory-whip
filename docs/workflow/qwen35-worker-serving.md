# Qwen3.5-4B worker serving (Option B — GPU serving with swap lifecycle)

Status: **disabled by default**. No scheduled task, no config edits, no agent wiring.
Tracking: GitHub issue #137 (umbrella #9). Decision: D-020 (2026-12-17).

## Why Option B

The owner decision (D-020) chose **GPU serving with swap lifecycle** over keeping
the worker on CPU or running two models concurrently:

- Basalt-Ada enforces one model resident at a time (rule #2). qwen4-local (Oscar)
  holds ~11 GB VRAM, leaving no room for a 4B worker on the 12 GB RTX 4070 SUPER.
- Therefore the production model must be unloaded via the Basalt API, the worker
  runs on the freed VRAM under llama.cpp, then the production model is restored.
- Trade-off accepted: Oscar (qwen4-local, the session model) is **offline during
  the worker window**; escalation only happens post-restore; operationally fragile.

## Safety rules (hard)

1. **Never terminate or restart Basalt-Ada server processes** (`basalt.exe`,
   `serve.server` python). Model changes are API-only; Basalt keeps running as
   router. Only `POST /v1/unload` and `POST /v1/load` are used.
2. Only stop the `llama-server.exe` process this script started — verified by
   PID + process name (`llama-server`) before `Stop-Process`.
3. Restore qwen4-local in a `finally` block so it happens even on errors/timeouts.
4. Cached GGUF only — no downloads. SHA-256 + size + magic verified before run.
5. Worker binds `127.0.0.1:8081` (Basalt stays on `:8080`).
6. Feature stays disabled by default: no scheduled task, no config edits, no
   agent wiring, not referenced by any default path.

## Cached quants (verified 2026-12-21)

Both current worker quants live under `C:\Users\<user>\llama.cpp\models\` (no downloads):

| model | file | bytes | SHA-256 |
|---|---|---:|---|
| Qwen3.5-4B (IQ4_XS) | `C:\Users\<user>\llama.cpp\models\qwen3.5-4b\Qwen3.5-4B-IQ4_XS.gguf` | 2,477,053,088 | `658A9E7E406DEB06D0179755E3C14F6A82915A4BE4962A2F92A64D948D2E572F` |
| Qwen3.5-9B (UD-Q4_K_XL) | `C:\Users\<user>\llama.cpp\models\qwen3.5-9b\Qwen3.5-9B-UD-Q4_K_XL.gguf` | 5,966,095,584 | `6F5D30666C2D8AE16A306E616D95341DCF3CC46810DF84D7E6F5A7D1E4C1B293` |

Both files have `GGUF` magic (checked by reading the first four bytes). The
script default `GgufPath`/`ExpectedSize`/`ExpectedSha256` still refer to the older
`models\t027-active\qwen3.5-4b\Qwen3.5-4B.gguf` file; for either quant above,
pass `-GgufPath`, `-ExpectedSize` and `-ExpectedSha256` explicitly so the
integrity gate validates the file actually being served.

## Concurrency switch (`-Parallel`)

`worker-swap.ps1` accepts `-Parallel N` (N = 1/2/4/8) and `-CtxSize`. It forwards
these to `llama-server.exe` as `--parallel N --ctx-size N`. In the llama.cpp build
used here, `--ctx-size` is **per slot** (startup log: `n_slots = N,
n_ctx_slot = <CtxSize>`), so N=8 at `CtxSize 8192` allocates eight 8192-token
slots. Both quants are 32-layer `qwen35` hybrids (8 full-attention layers, KV
heads 4, head dim 256 → 32 KiB/token at fp16 → ~256 MiB KV per 8192-token slot,
~2 GiB at N=8). Measured 4B VRAM at N=1 / 8192 ctx was 3,872 MiB; the 9B weights
are 5.56 GiB, so N=8 is expected to fit under the 12 GB card, but VRAM must be
sampled per config and a too-hot config aborted, never forced.

One config at a time: unload → verify → start → requests → stop (verified
PID + process name) → restore in `finally` → `GET /v1/models` confirmation.
Do not run a second engine or benchmark on the GPU during a worker window.
Concurrency/memory cap and measured fan-out results are in the T315 hill-climb
workspace: `C:\Users\<user>\Basalt-Ada-hillclimb\concurrent\` (`PLAN.md`, `THEORY.md`,
`REPORT.md`, `ledger.jsonl`, `configs/`, `concurrency_harness.py`, `run_sweep.ps1`),
with raw outputs under `.harness\evidence\T315\` in this repo. See issue #367 /
task T315. **No speed or fan-out claim is made here** — results belong in that
report and are only valid for the measured configs.

## Usage

```powershell
# Full lifecycle demo + measurement (unload -> serve -> smoke -> restore)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action smoke

# Manual start (caller manages unload/restore) -- use -Parallel for concurrent slots
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action start -Parallel 4 -CtxSize 8192 `
  -GgufPath 'C:\Users\<user>\llama.cpp\models\qwen3.5-4b\Qwen3.5-4B-IQ4_XS.gguf' `
  -ExpectedSize 2477053088 -ExpectedSha256 '658A9E7E406DEB06D0179755E3C14F6A82915A4BE4962A2F92A64D948D2E572F'

# Stop a previously started worker by recorded PID
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action stop
```

The script reads the API key from `C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt`
and never prints it. It sends `Authorization: Bearer <key>`.

## Lifecycle (Option B)

1. `GET /v1/status` baseline; capture `nvidia-smi`.
2. `POST /v1/unload {"model":"qwen4-local"}`; poll until `loaded=false`.
3. Verify GGUF integrity (size + SHA-256 + first 4 bytes `GGUF`).
4. Start `llama-server.exe` with:
   `-m <gguf> --ctx-size 32768 --parallel 1 --n-gpu-layers 99 --host 127.0.0.1 --port 8081 --jinja`
   (stdout/stderr captured to evidence logs; PID recorded).
5. Poll `GET http://127.0.0.1:8081/health` until ready (timeout 180s).
6. Smoke:
   - (a) `POST /v1/chat/completions` short prompt.
   - (b) `POST /v1/chat/completions` with `tools=[...]`; assert a `tool_call` returns.
7. Measure tok/s (from `timings.predicted_per_second` + wall time) and capture
   `nvidia-smi` (VRAM) + system RAM.
8. Stop only the started `llama-server` (PID + name verified).
9. `finally`: `POST /v1/load {"model":"qwen4-local"}`; poll `/v1/status` until
   `loaded=true` and `model=qwen4-local` (timeout 300s).
10. Capture `nvidia-smi` after restore; write summary JSON.

## Measured baseline (2026-12-17, RTX 4070 SUPER 12 GB)

- GGUF: `Qwen3.5-4B.gguf`, 3,032,091,584 bytes,
  SHA-256 `217002FA8008EF4FC6D548353A3AEBEF055A96E6FF8E0E2C0953EF8254A89C14`,
  magic `GGUF`.
- VRAM: before unload 11442 MiB -> after unload 1397 MiB -> during worker 5653 MiB
  -> after restore 11442 MiB.
- System RAM during worker: 16.92 GiB used / 31.75 GiB total.
- Chat tok/s: 120.54 (64 predicted tokens in 0.581s; prompt 23 tokens at 436.58 tok/s).
- Tool-call smoke: passed (`get_weather` with `{"location":"Paris"}`).
- Worker health ready: 3.05s. Unload: 1.54s.
- Context: 32768. GPU layers: 99. Parallel slots: 1.
- Restore: `loaded=true`, `model=qwen4-local` (load response immediate).

## Limitations

- Oscar (qwen4-local) is offline during the worker window; escalation only
  post-restore.
- Operationally fragile: a crash mid-window leaves the production model unloaded
  until `POST /v1/load` is issued (the script's finally block covers normal
  paths; manual recovery via API is possible).
- Not wired into agents/config; no scheduled task; default-disabled.
- One worker *server* on port 8081; concurrency is bounded by `-Parallel N`
  slots (max 8 exercised) and by VRAM, not fixed at 1. Each slot's context is
  `-CtxSize` tokens; the aggregate KV budget is N × CtxSize. Concurrency is only
  safe while qwen4-local is unloaded: while it is resident there is no VRAM for
  a second model (hard rule #1/#2).

## Evidence

Raw outputs/logs are under `.harness/evidence/Z003/` (GGUF integrity, nvidia-smi
before/after-unload/during/after-restore, smoke request/response JSON, timings,
status snapshots, summary).
