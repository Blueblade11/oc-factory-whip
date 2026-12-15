# Phase 0 feasibility report — llama-swap coordination of Basalt-Ada + llama.cpp worker (issue #53)

**Date:** 2026-12-15 · **Actor:** Oscar (orchestrator) · **Board:** PH0 · **Status:** FEASIBILITY FINDINGS — awaiting owner review; no runtime changes made.
**Companion:** `llama-swap-capability-verification.md` (source-level capability study, v282 @ `5dd665e5`). This report synthesizes it with the read-only environment audit (same date).

## 0. Recommendation: GO (conditional)

llama-swap **can** safely coordinate Basalt-Ada and a llama.cpp worker on Windows **via the
maintainer-endorsed adapter pattern** (discussion #1005; shipped `cmd/vllm-wrapper` template).
Basalt-Ada is never killed: its model lifecycle is driven exclusively through its HTTP API
(`/v1/load`, `/v1/unload`); llama-swap's Windows tree-kill is scoped to processes it spawned
(the adapter/worker), never to Basalt's independent service tree. Exclusive GPU residency and
request queueing are router-enforced for both managed entries.

Conditions (all must hold before Phase 1 config changes):
1. Explicit `cmdStop` on the Basalt entry (Windows default = force tree-kill, which would skip `/v1/unload`).
2. Profile-aware readiness: the adapter gates on `swift-qwen4 status=loaded` (poll `/v1/models`), not a bare 200.
3. Non-colliding listen port (llama-swap default 8080 collides with Basalt; use 8090).
4. `healthCheckTimeout >= 300` (Qwen4 cold load recorded 20.7–21.3 s; Windows refuses RAM parking — no fast-wake) + client timeouts > load time.
5. Protocol-level completion barrier in Phase 2 (harness): Oscar yields with no active request before a worker batch; batch drains before Qwen4 restore. llama-swap cannot know batch completion — this stays a harness guarantee.
6. Proof run P1–P7 (§6) passes **with owner authorization** before any live-config change.
7. Feature disabled by default until independent verification + Phase 3 viability comparison (per #53).

Smallest alternative (documented, NOT recommended): Basalt-router-native — workers pointed
straight at llama-server, Oscar stays direct on :8080. Loses router-enforced exclusivity (VRAM
overlap risk unless manual unloads), no serialization, and edges toward the forbidden custom
supervisor. The adapter remains the smallest *safe* option.

## 1. Architecture (target, Phase 1)

```mermaid
flowchart LR
  OC["OpenCode sessions<br/>Oscar: swift-qwen4 (pinned)<br/>workers: qwen3.5-4b (per-agent pin, Phase 1)"]
  OC -->|"single client-facing endpoint"| LS["llama-swap :8090<br/>exclusive group: serialize + stop-siblings-first<br/>FIFO queue during swaps; sendLoadingState"]
  LS -->|"managed entry: cmd/cmdStop"| AD["basalt-adapter (PS or Go)<br/>serve: POST /v1/load -> poll status=loaded -> listen ${PORT} proxy :8080<br/>sleep: POST /v1/unload -> exit"]
  AD -->|"API only (never killed)"| BA["Basalt-Ada server :8080<br/>PERSISTENT: router 17628 -> python 4532 -> engine worker (swapped)"]
  LS -->|"managed entry: cmd"| LL["llama-server ${PORT}<br/>Qwen3.5-4B GGUF (2.82 GiB, cached)<br/>child of llama-swap; taskkill-safe"]
```

- Both models are **managed entries** in one exclusive group → one resident at a time, swaps
  serialize (stop-siblings-first, verified `fifo.go:84-85`), requests queue indefinitely during
  a swap (client sees a hang, not an error; `sendLoadingState` emits queue-position frames).
- Oscar and workers share the endpoint → exclusivity is router-enforced even if a worker request
  arrives while Oscar is mid-turn (it queues the handoff; Phase 2's barrier keeps batches clean).
- Basalt's process tree (router/python/engine-worker) is an **independent service** — never a
  descendant of llama-swap → `taskkill /t` can never reach it. The adapter dies with llama-swap's
  job object if llama-swap crashes (acceptable: Basalt stays up; restart llama-swap, first request
  re-runs the adapter → `/v1/load` — idempotency of a load-when-already-loaded is P1's first check).

## 2. Verified llama-swap capabilities (excerpt — full citations in the companion doc)

| Requirement | Verdict | Evidence (companion doc §) |
|---|---|---|
| Native Windows binary | YES (amd64, v282) | §1 (release asset, goreleaser, WinGet) |
| Arbitrary `cmd`/`cmdStop` | YES (no shell → `cmd /c` / `powershell -File`) | §2 (`writing-cmd.md`, `commands.go`) |
| Readiness gate, long timeouts | YES (200-poll via model proxy, default 120 s, progress-aware reset) | §2/§7 |
| Queue during swap | YES (FIFO, indefinite, no cap) | §5 (`fifo.go:84-85`) |
| Exclusive single residency (managed) | YES | §6 (`groups-and-matrix.md`) |
| External-server lifecycle control | adapter only — maintainer-endorsed (#1005, vllm-wrapper) | §9 |
| Never kill Basalt | YES if Basalt is an independent service (taskkill `/t` scope; peers untouched) | §3 (`runtime_windows.go:20-53`) |
| VRAM pre-load gating | NO native (monitors are metrics-only) — exclusivity ordering covers it | §8 |
| Auto-retry failed start | NO (500 to client; next request restarts) | §2 |
| URL-only/static-route backend | NO (`peers:` exists but bypasses queue/health/exclusivity) | §4 |

## 3. Environment findings (read-only audit, 2026-12-15)

**Basalt-Ada** (`C:\Users\Blu\Basalt-Ada`): 3-process tree — router `basalt.exe` PID 17628 →
python `serve.server` PID 4532 (listens :8080, config `host 0.0.0.0`, key enforced) → engine
worker `basalt.exe` PID 34288 (holds ~10.8 GiB VRAM). `swift-qwen4` loaded (35.69 GiB pack),
`qwen4-local` unloaded (42.86 GiB pack). `/v1/load` swaps profiles **without restarting the
server** (source `serve/handler.py` + `docs/configuration/models.md`: "Clients wait through a
swap; they do not get a 503"; only the per-model engine worker is ended/started).
`max-loaded-models=1`; **RAM parking refused on Windows** (no fast-wake). Key file:
`%LOCALAPPDATA%\Basalt-Ada\api-key.txt` (location only). Recorded swap timings
(`swift-qwen4-q4-swap-report-20261213.md`): **20.7–21.3 s per cold profile swap; ~25 s full-restart
downtime**. No persistent server/swap event log (campaign logs only).

**llama.cpp** (`C:\Users\Blu\llama.cpp`): `llama-server.exe` **1.1.1-dev (build 13171) CUDA build**;
`start-qwen35.ps1` targets `ggml-org/Qwen3.5-4B-GGUF:Q4_K_M`, ctx 32768, `--n-gpu-layers 99`,
port 8081. GGUF cache valid and resolvable: **Qwen3.5-4B-Q4_K_M.gguf 2.82 GiB** + mmproj 350 MB.
Never served (empty models/logs dirs, no process, nothing on 8081). `--n-gpu-layers 99` is only
feasible once Basalt's engine is unloaded (full 12 GiB free then); layer budgeting may be needed
if any co-residency were ever attempted (it won't be — exclusivity).

**llama-swap:** **no compiled binary installed**; source export (~v282 era) at
`%TEMP%\opencode\llama-swap-src`. Phase 1 needs the v282 Windows zip (or a Go build) — tooling,
not a model; acquisition requires owner authorization. **Default listen port 8080 collides with
Basalt** → use 8090.

**OpenCode:** default model `basalt/swift-qwen4`; all four agent defs pin it; `providers.basalt`
baseURL `http://127.0.0.1:8080/v1` (file-referenced key); worktree plugin v0.2.2 intact
(`isolatedAgents: implementer,general,build`); `subagent_depth: 1`. Phase 1 will repoint the
worker agents at the llama-swap endpoint with a per-agent model pin (the "no per-agent overrides"
convention predates #53 and is superseded by it for worker agents only; Oscar stays pinned).

**Security flags (pre-existing, out of scope, recorded):** Basalt API key visible in process
command lines (`Win32_Process`); server binds `0.0.0.0` with `open:true` (key enforced).

## 4. Compatibility gaps

1. **No static-route mode** — Basalt must be a managed entry with an adapter listener (not a URL-only peer; peers bypass queue/health/exclusivity).
2. **Readiness pitfall** — a bare `/v1/models` 200 passes with the wrong profile resident → adapter must poll profile status (or gate on its own listener, which only starts after status=loaded).
3. **Windows default `cmdStop` = force tree-kill** → explicit `cmdStop` mandatory (else `/v1/unload` never runs and VRAM stays held by the engine worker).
4. **No auto-retry** on failed start/timeout → OpenCode client retries; llama-swap state `Stopped` until then. `/v1/load` idempotency when already loaded must be verified (P1).
5. **Job-object reaping** — if llama-swap dies, adapter children die; Basalt survives (independent service). Recovery: restart llama-swap; state re-initializes on next request.
6. **No VRAM gating in the swap path** (monitors are metrics-only) → exclusivity ordering (stop-siblings-first) is the only guarantee; verified in source.
7. **Port collision** (8080 default) and **no binary installed** (Phase 1 acquisition).
8. **Basalt `/v1/load` blocking semantics** — docs say clients wait through swaps; whether the HTTP call itself blocks until loaded (vs returns immediately) is unverified → adapter polls status regardless (P1 confirms).

## 5. Proposed configuration + adapter design (Phase 1, after approval)

**llama-swap config** (scratch dir first; live deploy only after proof): `listen: 0.0.0.0:8090`,
`healthCheckTimeout: 300`, `sendLoadingState: true`, one default exclusive group with two entries:

- `swift-qwen4` (Oscar): `cmd: powershell -NoProfile -File basalt-adapter.ps1 serve --model swift-qwen4 --upstream http://127.0.0.1:8080 --port ${PORT}`;
  `cmdStop: powershell -NoProfile -File basalt-adapter.ps1 sleep --port ${PORT} --pid ${PID}`;
  `checkEndpoint: /health` (adapter's own listener — 200 only after status=loaded).
- `qwen3.5-4b` (worker): `cmd: C:\Users\Blu\llama.cpp\bin\llama-server.exe --model <gguf path> --ctx-size 32768 --n-gpu-layers 99 --host 127.0.0.1 --port ${PORT} --jinja`;
  explicit `cmdStop` (same as default taskkill, declared for auditability); `checkEndpoint: /health`.

**Adapter** (`basalt-adapter.ps1`, two verbs; PowerShell = no toolchain; Go port optional later —
vllm-wrapper is Linux/mac-only):
- `serve`: POST `/v1/load {model}` (file-referenced key) → poll `/v1/models` until `status=loaded`
  (timeout ≥ 300 s) → start `HttpListener` on `${PORT}` reverse-proxying to `:8080` (streaming/SSE
  pass-through, auth header injected) → exit 0 only when the listener is serving.
- `sleep`: POST `/v1/unload {model}` → wait engine-exited (poll status) → exit.
- Proxy streaming performance under PS is the main implementation risk → verify in P2; Go adapter
  (or `llama-swap`'s own proxy if it can target an external upstream for a managed model — it
  cannot; hence the listener) is the fallback.

**OpenCode (Phase 1):** Oscar keeps `basalt/swift-qwen4` but baseURL → `http://127.0.0.1:8090/v1`
(entry model id = `swift-qwen4` → pass-through); worker agents get `model: swap/qwen3.5-4b`-style
pin (final ids per llama-swap routing) on the same provider; previous direct-Basalt config kept
recoverable (D-006 deploy discipline; backup before change).

## 6. Minimal proof plan (owner authorization required — runtime-disruptive)

Setup (non-disruptive): acquire llama-swap v282 Windows binary; write adapter + config in scratch;
record baseline (PIDs 17628/4532/34288, `nvidia-smi`, `/v1/models`). **No OpenCode config changes.**

| # | Proves | Method |
|---|---|---|
| P1 | Qwen4 initially available | Chat via :8090 → response; also verifies `/v1/load` idempotency (already-loaded → no-op, no restart) |
| P2 | Safe handoff trigger | Worker chat request → observe adapter `sleep` → `/v1/unload` → engine PID 34288 exits, 17628/4532 survive; llama-server starts on `${PORT}` |
| P3 | VRAM released | `nvidia-smi` during/after P2 → ~10.8 GiB freed, worker ~3 GiB held |
| P4 | Worker available | Chat via :8090 → Qwen3.5 response |
| P5 | Reverse handoff | Basalt chat request → worker killed → adapter `serve` → `/v1/load` → new engine PID → response |
| P6 | No co-residency + queueing | High-frequency `nvidia-smi` polling across both handoffs → never two engines resident; a concurrent request during a handoff queues (FIFO) and completes after it (no 503) |
| P7 | Basalt survives | `Get-Process` 17628/4532 + `/health` 200 before/during/after; engine PID change is the *only* process churn |

Record every phase's wall time (feeds Phase 3 baseline; replaces estimates). **Rollback:** taskkill
only PIDs llama-swap spawned (its children — safe); `/v1/load swift-qwen4` to restore residency;
verify resident + server PIDs; delete scratch. Live config untouched throughout.

## 7. Expected switching overhead (recorded + estimated)

| Phase | Time | Basis |
|---|---|---|
| Qwen4 cold load (restore) | **20.7–21.3 s** | recorded 2026-12-13 swap report |
| Full-restart downtime (not used here) | ~25 s | recorded (context only) |
| Handoff to worker (unload + llama-server load) | **~10–20 s** | unload ~1–3 s (unmeasured) + 2.82 GiB load ~5–15 s (unmeasured estimate) + adapter ~1–2 s |
| Round trip per delegation cycle | **~35–50 s** | sum; amortized over a whole worker batch (Phase 2) |
| Request wait during swap | queue, no cap | client timeout must exceed load time |

Unmeasured numbers are estimates (marked) — the proof run measures them. D-009's "swap-serialized
execution" concern applies **per batch, not per task**: one ~35–50 s round trip amortized over a
batch of worker tasks is the design's throughput bet (to be validated in Phase 3).

## 8. Boundaries honoured

Read-only phase: nothing installed, downloaded, started, stopped, or reconfigured; no live config
changes; no models fetched; Basalt untouched; D-009/D-010/#9/#1/#8 records preserved (a
superseding decision D-012 will be appended only after owner review of these findings + the proof).
Qwen4 stays Oscar's model; Qwen3.5-4B is the only worker candidate; no Gemma, no broad refactoring.