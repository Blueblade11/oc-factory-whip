# llama-swap capability verification — coordinating Basalt-Ada (A) + llama.cpp worker (B) on Windows

**Date:** 2026-12-15 · **Studied at:** `mostlygeek/llama-swap` @ `5dd665e5` (main, 2026-12-14), release **v282** (2026-12-12)
**Method:** docs + source reading only. Nothing installed or run. VERIFIED = read in docs/source at the cited path/line; ASSUMED = inferred, not directly evidenced.

**Repo:** https://github.com/mostlygeek/llama-swap (canonical; Go, zero deps; README.md).

---

## 1. CURRENT STATE — latest release, Windows binaries

**VERIFIED.**
- Latest release **v282**, published 2026-12-12 by the release bot. Assets include **`llama-swap_282_windows_amd64.zip`** (native Windows binary, 24.9 MB, sha256 `d5d2ee…f26ef4`, 1,433 downloads at capture). Also darwin amd64/arm64, linux amd64/arm64, freebsd amd64. Source: GitHub Releases API `repos/mostlygeek/llama-swap/releases/latest`.
- `.goreleaser.yaml` (repo root): `goos: [linux, darwin, freebsd, windows]`, `goarch: [amd64, arm64]`, `ignore: windows/arm64`; Windows archived as **zip**. → **Native Windows/amd64 build exists; no Windows/arm64 build.**
- README "Installation": Docker, Homebrew (macOS/Linux), MacPorts, **WinGet** (`winget install llama-swap`, community-maintained by Dvd-Znf, issue #327, "not an official part"), release binaries for "Linux, Mac, Windows and FreeBSD", source builds (`make windows-amd64`). Source: README.md.
- **Windows CI is real:** `.github/workflows/go-ci-windows.yml` runs `make test-windows` on `windows-latest` with `-race` over `./internal/config ./internal/hw ./internal/perf ./internal/process`, plus a server-level suite exercising **real subprocess taskkill tree-kill** ("Windows specific behaviour", Makefile comment). `cmd/` utilities are excluded (some are POSIX-only, e.g. vllm-wrapper uses `syscall.Kill`).
- A stale third-party mirror (pkg.go.dev) says "Windows currently untested" — **contradicted by the CI config above**; treat as outdated. (ASSUMED: mirror lag, not a live caveat.)

**Answer:** native Windows build: **YES** (amd64 only). Not WSL-only.

## 2. CORE LIFECYCLE — cmd / cmdStop / readiness / failure

**VERIFIED (source + docs).**
- **`cmd` is arbitrary**, not llama-server-specific: "It is a plain command line — whatever you would type in a shell to start the server yourself" and "Nothing here is llama.cpp-specific. vLLM, SGLang, TabbyAPI, Ollama's OpenAI endpoint and anything else that speaks the API work the same way" (`docs/kb/guides/model-runtime/writing-cmd.md`). Parsing: `SanitizeCommand` strips `#` comments, joins `\`-continuations, then tokenizes with `shlex.Windows.Split` on Windows / `shlex.Posix` elsewhere (`internal/config/commands.go:11-44`); execution is a direct `exec.Command(args[0], args[1:]...)` — **no shell wrapper** (`internal/process/process_command.go:536`).
- **Readiness:** llama-swap waits 250 ms, then polls `checkEndpoint` (default `/health`) **once per second** through the model's own reverse proxy until HTTP 200 (`internal/process/process_command.go:594-658`). Any path on the model's `proxy` URL is valid ("`checkEndpoint: /v1/models`", writing-cmd.md). `checkEndpoint: "none"` skips the check entirely (last resort).
- **Timeout control:** global `healthCheckTimeout` seconds, **default 120, minimum 15** (`docs/config.example.yaml`); per-model copy exists (`ModelConfig.HealthCheckTimeout`, `internal/config/model_config.go:206`). If the endpoint returns `{"progress":0.42,"message":...}` with a non-200, the countdown **restarts each time `progress` changes** — the timeout bounds "how long a load may go without progress", not total load time (config.example.yaml; writing-cmd.md "Loading progress"; process_command.go:601-649). A 43 GB pack taking tens of seconds fits the 120 s default; example config uses 500.
- **Failed start:** start error → state `Stopped`, the waiting client gets the error (OpenAI-style error JSON, HTTP 500 via `swaputil.SendError`/`NewErrorEnvelope`; `internal/router/base.go:562,676`, `internal/swaputil/httperror.go:45`). **No automatic retry** — searched `internal/router`, `internal/process`, `internal/server` for retry logic: none on the start path (only capability-detection retry and client-facing 429 `Retry-After`). The next request re-triggers a start.
- **Premature exit / timeout during health check:** process exiting mid-start → `upstream command exited prematurely` (process_command.go:576-578, 613-614); health-check timeout → `abort()` kills the process (5 s grace) and returns the error (process_command.go:572-575, 618-623). Unexpected exit **while serving** → "upstream process exited unexpectedly", state dropped, waiters get the error; model is simply not loaded, next request restarts it (process_command.go:266-285).
- **`cmdStop`:** optional per model. When empty: POSIX sends SIGTERM to the process group; **Windows default is `taskkill /f /t /pid ${PID}`** (force + tree) — `internal/config/model_config.go:239-242`, config.example.yaml ("on Windows, calls taskkill … processes have 5 seconds to shutdown until forceful termination"). `${PID}` is substituted **only in `cmdStop`** (writing-cmd.md macro table; config.example.yaml macros note).
- **Unload flow:** `killProcess` = run cmdStop (or tree-terminate) → wait `unloadTimeout` (global default **10 s**, per-model override; used before force-kill) → force-kill the tree (`internal/process/process_command.go:723-777`). TTL auto-unload reuses the same path (process_command.go:368-389).

## 3. PROCESS-TREE SHUTDOWN

**VERIFIED (source).**
- **Whole-tree kill, scoped to the spawned PID only.** Windows: `taskkill /t /pid <pid>` walks **descendants of the process llama-swap started** — graceful first (no `/f`), forced after the timeout (`internal/process/runtime_windows.go:20-53`). Unix: signals the whole process group (`runtime_unix.go`). It **cannot reach a process it did not start**: a proxy target like Basalt-Ada on :8080 is not a descendant of the adapter script, so tree-kill cannot touch it.
- **Job-object backstop:** on Windows llama-swap puts *itself* in a Job Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`; all children it spawns thereafter are in that job, so **if llama-swap exits/crashes, the OS kills every child** (`internal/process/treecleanup_windows.go:12-49`). Consequence for our design: an **adapter script** running as a llama-swap child dies with llama-swap (fine — it's a throwaway worker), but Basalt-Ada is safe **iff it was not started as a descendant of llama-swap** (it is an independent service; ASSUMED safe per standard Windows job inheritance, children auto-join the job unless they break away).
- **cmdStop on an already-exited process:** `Stop()` is an **idempotent no-op** when already stopped ("Stop is a no-op (and not an error) when already Stopped", process_command.go:450-452). `sendStopSignal` with a nil/dead process returns nil (runtime_windows.go:42-44). If the process died on its own, `cmdDone` is already closed and `killProcess` returns immediately (process_command.go:765-767). A `taskkill` against a dead PID just logs "stop signal failed" (warn) — not fatal (process_command.go:756-758).

## 4. PROXY / ROUTING — can a model be an external server?

**VERIFIED.**
- **A `models:` entry cannot be URL-only.** `cmd` is required in practice: empty `cmd` → `SanitizeCommand` returns `empty command` → start fails (`internal/config/commands.go:39-41`; `SanitizedCommand` is the only cmd consumer, `internal/config/model_config.go:263-265`). There is no "static route / no-process" flag on model entries. (No "cmd is required" validator string exists in `internal/config`; the failure surfaces at start time — VERIFIED by absence of any proxy-only model handling in `internal/router`/`internal/process`.)
- **The external-backend mode is `peers:`** — a dictionary of remote servers: `peers.<id>.proxy: <base URL>` + `models:` list (or `catalog:` auto-discovery from the peer's `/v1/models`, `refresh` default 120 s). "A peer can be another llama-swap or **any** server providing the `/v1/` endpoints llama-swap supports" (`docs/kb/examples/peers-and-multi-host.md`); config.example.yaml `peers:` section (openrouter example with `apiKey` injection). Peer models are addressed as `<peerID>/<modelID>`; the request's `model` field is rewritten to the peer's ID (`internal/router/peer.go:325` `ReplaceRequestModel`).
- **Peer caveat (critical):** "llama-swap does not manage the peer's lifecycle. It cannot start, stop or TTL-unload anything on the other side." (peers-and-multi-host.md, Caveats). Peers bypass the queue/health-check/swap machinery entirely — requests are proxied straight through (`internal/router/peer.go`; no checkEndpoint involvement). Peer `timeouts.responseHeader` default **60 s** (300 s for tailcat) — `internal/config/peer.go:137-153`.
- **API compatibility of what llama-swap proxies:** OpenAI `v1/completions|chat/completions|responses|embeddings|models|audio/*|realtime (WS)|images/*`, Anthropic `v1/messages(+count_tokens)`, llama-server extras, streaming SSE with `X-Accel-Buffering: no` (README feature list; process_command.go:507-509). Tool calls are plain request-body pass-through (filters only strip/set params, config.example.yaml `filters`). Basalt-Ada speaks OpenAI+Anthropic `/v1` (per local AGENTS.md context) → compatible as a peer **and** as an adapter model's `proxy` target.

**Answer:** model entry = managed process only; external server = **peer** (no lifecycle) — or a model entry whose `cmd` is an adapter script and whose `proxy` points at the external URL.

## 5. REQUEST WAITING / QUEUEING during swaps

**VERIFIED.**
- "The router **serializes model swaps and queues requests until the selected model is ready**" (`docs/kb/guides/routing/capacity-and-queues.md`). Scheduler FIFO: "blocks indefinitely: any work that has to wait (starting a process, stopping siblings, waiting for ready) is deferred to a swap goroutine" (`internal/router/scheduler/fifo.go:84-85`). Requests for the same in-flight swap attach as waiters (fifo.go:117-118); **no queue-length cap, no server-side queue timeout found** (searched scheduler/router for maxQueue/queueCap/drop — none; only unload drops queued requests for the *unloaded* model, fifo.go:253).
- Client experience: the HTTP request **hangs (waits)** — it does not get an error while loading. With `sendLoadingState: true`, streaming clients receive in-band SSE loading frames including **"Queue position: #N"** (`internal/router/base.go:629-642`; config.example.yaml; `docs/kb/guides/model-runtime/client-compatibility-and-loading-feedback.md`: "be prepared for a request to wait … Keep the client timeout longer than the model's startup time"). Non-streaming clients just block until ready or `healthCheckTimeout` fires.
- Rejection (not queueing) only for `concurrencyLimit` / `globalConcurrencyLimit` breaches → immediate **429** (config.example.yaml; capacity-and-queues.md).
- Practical max wait = `healthCheckTimeout` (load side) + client HTTP timeout. For tens-of-seconds loads the 120 s default suffices; example config sets 500.

## 6. EXCLUSIVE GPU RESIDENCY

**VERIFIED.**
- **Managed models:** "Out of the box llama-swap runs one model at a time" (`docs/kb/guides/routing/groups-and-matrix.md`). Default group semantics: `swap: true` (one member at a time) + `exclusive: true` (loading a member unloads every other group) reproduces single-residency instance-wide (config.example.yaml `groups:` comments; groups-and-matrix.md). Swap serialization includes "**stopping siblings**" before starting the new model (fifo.go:84-85; matrix solver step 5 "queue X if a model chosen for eviction is still busy", groups-and-matrix.md). `persistent: true` groups are never unloaded by others; `matrix` DSL and `capacity` pools (resource limits + `evict_cost`) offer finer control (groups-and-matrix.md; config.example.yaml).
- **External server (peer):** **no.** llama-swap has no visibility into a peer's residency and cannot call its unload API ("does not manage the peer's lifecycle", peers-and-multi-host.md; maintainer in discussion #1005: "llama-swap wasn't designed for the use case … where it will call the other server's proprietary APIs to control the state of their resources"). Coordination of Basalt's residency is **only** possible through the cmd/cmdStop adapter channel (which *is* llama-swap's sanctioned extension point — see §9 and #1005).

## 7. READINESS WAITING

**VERIFIED.**
- Yes: `checkEndpoint` is **any URL path on the model's proxy**, polled 1/s for HTTP 200; requests are held until ready or failure (config.example.yaml `checkEndpoint`: "all requests wait until the endpoint is ready or fails"; process_command.go:627-635 — the check is issued **through the model's reverse proxy**, so it tests the same endpoint clients will hit).
- Long timeouts: `healthCheckTimeout` is global (default 120 s, min 15 s, arbitrarily raisable — example: 500), **progress-aware** (countdown restarts on each `progress` change, writing-cmd.md). Per-model `timeouts.responseHeader` (default 0 = no timeout) bounds response-header waits for proxied inference (config.example.yaml; model_config.go:229-236).
- **Gap for Basalt-as-adapter:** the health check passes on *any* 200 from `http://127.0.0.1:8080` — e.g. `/v1/models` returns 200 even when the wrong profile is resident. A readiness signal that means "**this** profile is resident" requires either (a) a Basalt endpoint that 404s/503s until the profile loads (ASSUMED — depends on Basalt's implementation, not verified here), or (b) the documented wrapper pattern: the adapter's `cmd` process itself polls Basalt until resident, then serves a local `${PORT}` listener whose `/health` (or chosen checkEndpoint) is the real gate (the `vllm-wrapper serve` design, §9).

## 8. WINDOWS-SPECIFIC

**VERIFIED (source + CI).**
- Native binary (v282 zip, §1); WinGet package (community).
- Process management: children run with `CREATE_NO_WINDOW` (`runtime_windows.go:11-18`); stop = `taskkill /t` tree (graceful → `/f` force after `unloadTimeout`); default `cmdStop` on Windows = `taskkill /f /t /pid ${PID}` (model_config.go:239-242); Job-object `KILL_ON_JOB_CLOSE` reaps all children when llama-swap exits (treecleanup_windows.go). Windows CI exercises real taskkill tree-kill of subprocesses (Makefile `test-windows` comment; go-ci-windows.yml).
- Command parsing: `shlex.Windows.Split` tokenization, direct `CreateProcess` (commands.go:32-36; process_command.go:536). **Practical consequence (ASSUMED from this mechanism, standard Windows behavior):** `.bat`/`.ps1` adapters must be invoked as `cmd /c script.bat` / `powershell -File script.ps1`, not as bare paths.
- GPU handling: **metrics/UI only, never lifecycle gating.** Windows monitors: `sysmon`, `nvidia-smi` (configurable `path`), `d3dkmt` (config.example.yaml `performance.monitors`); hardware detection via nvidia + DXGI + WMI `Win32_VideoController` (`internal/hw/detect_windows.go`). Nothing in the swap path checks VRAM before loading (no such feature found in router/process).
- Paths: Windows-specific store-path validation (`internal/config/load_windows.go`); no other path-handling caveats found.
- Known-issue trail: nothing Windows-specific in release v282 notes; pkg.go.dev "Windows currently untested" is stale vs CI (§1).

## 9. VERDICT INPUTS — adapter feasibility

**VERIFIED precedent — this exact pattern is maintainer-endorsed and shipped:**
- Discussion **#1005** ("llama-swap with multiple inference engines", Aug 2026): user wants to swap between engines with their own load/unload APIs. Maintainer (mostlygeek): "llama-swap wasn't designed for the use case … where it will call the other server's proprietary APIs … **You may be able to leverage a wrapper script like `cmd/vllm-wrapper` that makes use of `cmd` and `cmdStop` to send API calls to the other servers.**" Author later confirmed a working multi-engine setup (socat + Caddy + matrix) after ~2 months.
- `cmd/vllm-wrapper/README.md` is the canonical adapter template: **`cmd: wrapper serve`** = call the external server's API (wake/load) → poll until healthy → **listen on `${PORT}` and reverse-proxy to the external upstream**; **`cmdStop: wrapper sleep --stop-pid ${PID}`** = call the external server's unload/sleep API → terminate the serve process so llama-swap's unload completes while the external daemon lives on. (vllm-wrapper itself is Linux/macOS-only — Unix signals; a Windows Basalt adapter must be a PowerShell/Go equivalent. ASSUMED: portable with modest effort.)
- Design permits every needed element: arbitrary `cmd` script (§2); `cmdStop` runs an arbitrary stop command with `${PID}` and is **not** limited to killing the process (§2, vllm-wrapper); tree-kill on stop only touches the script's descendants, never Basalt (§3); requests queue behind the load indefinitely with in-band progress (§5); default exclusive group serializes A↔B residency with the adapter's `cmdStop` (Basalt `/v1/unload`) running **before** the worker starts (§6); readiness gate configurable + long timeouts (§7).

**Risks / gaps for the adapter on Windows:**
1. **Readiness semantics** (§7): need a profile-resident-aware gate — wrapper-listener pattern (b) is fully within documented behavior; plain `proxy: :8080 + checkEndpoint: /v1/models` would pass instantly regardless of residency.
2. **Job object** (§3): if llama-swap dies, the adapter script dies with it — Basalt stays up (independent service), but llama-swap's in-flight unload bookkeeping is lost; Basalt's own router remains the source of truth. No kill of Basalt either way.
3. **No start retry** (§2): a failed `/v1/load` surfaces as a 500 to the client; the client (OpenCode) must retry — same as any llama-swap load failure.
4. **Default Windows cmdStop is force-kill** — the adapter **must** define an explicit `cmdStop` that calls `/v1/unload` (and terminates the wrapper, vllm-wrapper `--stop-pid` style), otherwise the default `taskkill /f /t` would kill the script without ever unloading Basalt's profile.
5. Basalt-side assumptions (auto-swap on request, single-residency enforcement, `/v1/load`/`/v1/unload` semantics) come from local AGENTS.md context, **not** verified against Basalt source here (ASSUMED).

---

## Capability matrix

| # | Requirement | Supported? | Evidence | Gap |
|---|---|---|---|---|
| 1 | Native Windows binary | **YES** (amd64) | v282 release asset `…_windows_amd64.zip`; `.goreleaser.yaml`; WinGet | arm64 Windows not built |
| 2 | `cmd` = arbitrary (non-llama.cpp) command | **YES** | writing-cmd.md; commands.go; #1005 maintainer answer | Windows: no shell → invoke scripts via `cmd /c`/`powershell -File` (ASSUMED) |
| 3 | Readiness = poll arbitrary HTTP endpoint, 200-gate | **YES** | config.example.yaml `checkEndpoint`; process_command.go:594-658 | Check passes on any 200 from the proxy target → needs profile-aware endpoint or wrapper listener |
| 4 | Long load timeouts (43 GB pack) | **YES** | `healthCheckTimeout` default 120 s, min 15, progress-aware reset; example 500 | — |
| 5 | Requests queue during swap (no client error) | **YES** | capacity-and-queues.md; fifo.go:84-85; base.go:642 "Queue position" | No server-side queue cap/timeout; client HTTP timeout is the bound |
| 6 | One-model-at-a-time exclusivity | **YES** for managed models | groups-and-matrix.md "one model at a time"; swap/exclusive defaults; fifo "stopping siblings" | **NO** for peers — external residency invisible |
| 7 | Coordinate EXTERNAL server residency (Basalt load/unload via API) | **ONLY via adapter** (cmd/cmdStop scripts) | #1005 maintainer answer; vllm-wrapper README; cmdStop docs | Not native; adapter is a first-class sanctioned pattern |
| 8 | Never kill/restart Basalt | **YES if Basalt is not a descendant** of llama-swap | taskkill `/t` scope = spawned PID tree (runtime_windows.go); peers untouched; job-object kills only children | If Basalt were ever a child of llama-swap, KILL_ON_JOB_CLOSE reaps it (treecleanup_windows.go) — keep it an independent service |
| 9 | cmdStop vs already-exited process | **YES** (idempotent) | process_command.go:450-452; killProcess cmdDone fast-path | — |
| 10 | OpenAI-compat proxying (streaming, tools) | **YES** | README endpoint list; SSE `X-Accel-Buffering`; body pass-through | Peers bypass queue/health machinery |
| 11 | External server as route target w/o process mgmt | **YES via `peers:`** | peers-and-multi-host.md; config.example.yaml `peers` | Peer = no lifecycle, no queue, 60 s responseHeader default |
| 12 | Windows process-tree shutdown tested | **YES** | go-ci-windows.yml; Makefile test-windows (taskkill suite) | — |
| 13 | GPU/VRAM gating before load | **NO** (metrics only) | perf monitors + hw detect are UI//metrics; no gate in router | VRAM safety must come from the adapter/Basalt logic |
| 14 | Auto-retry on failed start | **NO** | no retry path in router/process; client gets 500 | Client-side retry required |

## Assessment

**Viability of the adapter approach: HIGH — it is the documented, maintainer-endorsed pattern** (#1005 + shipped `vllm-wrapper`), and every mechanism it needs (arbitrary cmd/cmdStop, `${PID}`, queueing, exclusivity, tree-kill scoping, configurable readiness/timeout) is VERIFIED in source. On Windows specifically: native binary, CI-tested process/taskkill paths, explicit `cmdStop` required (default is force tree-kill and would skip `/v1/unload`).

Recommended shape (evidence-backed, not a new supervisor):
- **Basalt model entry** = adapter: `cmd` = small wrapper (vllm-wrapper pattern) that calls Basalt `/v1/load`, polls until the profile is resident, then listens on `${PORT}` proxying to `http://127.0.0.1:8080`; `checkEndpoint` on `${PORT}`; `cmdStop` = wrapper step calling `/v1/unload` then exiting (so `taskkill`/tree-kill never has to touch Basalt, which stays an independent service).
- **Worker model entry** = plain `cmd: llama-server --port ${PORT} …`, default exclusive group → A and B alternate with one resident at a time, unload-before-load guaranteed by the scheduler.
- Keep `healthCheckTimeout` ≥ 300 s for the 43 GB pack; `sendLoadingState: true` for in-band progress; client timeouts > load time.
- Alternative for Basalt routing only: **peer entry** (zero lifecycle risk) — but then nothing unloads Basalt's pack before the worker starts (VRAM-overlap risk on a 12 GB GPU); peer-only is acceptable only if Basalt idle-unloads on its own (ASSUMED, Basalt-side).

**Smallest fallback if llama-swap is rejected:** Basalt-router-native — Basalt already enforces single residency and auto-swaps on request (AGENTS.md); route the orchestrator model through Basalt and point OpenCode's worker model directly at the local llama-server, accepting that *something else* (Baseline idle policy or manual `/v1/unload`) must free VRAM before the 4B server starts. That is strictly less capable than the adapter (no serialization) and approaches a custom supervisor, which is out of scope — so the adapter remains the smallest *safe* option.

---

### Source index

| Cite | Path / URL |
|---|---|
| README | `README.md` @ main |
| Config example | `docs/config.example.yaml` @ main |
| writing-cmd | `docs/kb/guides/model-runtime/writing-cmd.md` |
| peers example | `docs/kb/examples/peers-and-multi-host.md` |
| groups/matrix | `docs/kb/guides/routing/groups-and-matrix.md` |
| queues | `docs/kb/guides/routing/capacity-and-queues.md` |
| loading feedback | `docs/kb/guides/model-runtime/client-compatibility-and-loading-feedback.md` |
| troubleshooting | `docs/kb/guides/model-runtime/troubleshooting-model-wont-load.md` |
| vllm-wrapper | `cmd/vllm-wrapper/README.md` |
| model defaults | `internal/config/model_config.go:153-265` |
| cmd parsing | `internal/config/commands.go:11-44` |
| process lifecycle | `internal/process/process_command.go:266-285, 340-466, 468-669, 671-777` |
| Windows runtime | `internal/process/runtime_windows.go`, `internal/process/treecleanup_windows.go` |
| scheduler | `internal/router/scheduler/fifo.go:19-25, 84-118, 253`; `internal/router/base.go:556-700` |
| peers impl | `internal/router/peer.go:130-330`; `internal/config/peer.go:137-153` |
| Windows CI | `.github/workflows/go-ci-windows.yml`, `Makefile` (`test-windows`) |
| release assets | `.goreleaser.yaml`; GitHub API `releases/latest` (v282) |
| Windows hw detect | `internal/hw/detect_windows.go` |
| Discussion | https://github.com/mostlygeek/llama-swap/discussions/1005 |
