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

## Usage

```powershell
# Full lifecycle demo + measurement (unload -> serve -> smoke -> restore)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action smoke

# Manual start (caller manages unload/restore)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action start

# Stop a previously started worker by recorded PID
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\qwen35-worker\worker-swap.ps1 -Action stop
```

The script reads the API key from `C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt`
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
- Single worker instance on port 8081; no concurrency beyond `--parallel 1`.

## Evidence

Raw outputs/logs are under `.harness/evidence/Z003/` (GGUF integrity, nvidia-smi
before/after-unload/during/after-restore, smoke request/response JSON, timings,
status snapshots, summary).
