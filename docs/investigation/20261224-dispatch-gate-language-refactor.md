# Investigation: dispatch-gate language refactor for resource optimisation

- Board task: **T001** (oc-factory-whip); GitHub issue: **#631**
- Date: 2026-12-24
- Scope: read-only investigation. No code/runtime changes; Basalt-Ada and other services untouched.
- Shift-left follow-ups: **T004 / #633** (drift reconciliation), **T005 / #634** (PowerShell telemetry optimisation).

## Verdict

**NO-GO on a language refactor (Go / Rust / Python) of the dispatch gate. GO on PowerShell-side telemetry fixes (#615/#616/#623), preceded by drift reconciliation (T004/#633).**

The ~2.2–3.1 s gate cost is ~95% CIM/WMI telemetry latency (`Win32_Processor.LoadPercentage` ~1.09–1.43 s, `Win32_Process` ~0.27–0.45 s), not scripting overhead. Rewriting in Go/Rust/Python does not remove WMI service latency unless the telemetry source is also replaced; and an in-process PowerShell prototype using `PerformanceCounter` + `Get-Process` + `[Environment]::ProcessorCount` achieves the same decision in **23–30 ms** (~50x faster) with zero new toolchain.

## 1. Gate family inventory

### 1.1 This checkout (`C:\Users\BLULAP23\projects\oc-factory-whip`, branch `feat/T329-dispatch-gate`, HEAD `7f079ec` 2026-12-22)

| File | Size / lines | Role |
|---|---|---|
| `tools/dispatch-gate.ps1` | 116 lines | Only host-load gate present. `#Requires -Version 5.1` (:1); D-232/#386 (:4). Calls `Get-CimInstance Win32_Processor` (:59), `Win32_ComputerSystem` (:60), `Win32_Process` (:47, :62). Verdicts GO/HOLD, `exit 0` / `exit 2` (:116). |
| `tools/dispatch-baseline.json` | 2366 B at investigation time | Git-ignored (`.gitignore:51`); `capturedAt = 2026-12-24T08:15:56.2416185Z`, 203 `baselinePids`; externally recaptured at `10:32:46Z` (3488 B, 299 PIDs) before verification. |
| `tools/agent-budget.ps1` | 262 total / 240 non-blank lines | Atomic slot manager; `orchestration/state/agent-budget.json` (:48); `agent-budget-tests.ps1` (19 assertions, PS5.1+PS7). |
| `tools/z-delegation-gate.ps1` | ~186 lines | Default-disabled delegation gate (`orchestration/state/z-delegation.json` :76, fail-closed, exit 0/1). |
| `tools/global-pause.ps1`, `global-play.ps1` | — | Dispatch suppression (`orchestration/state/global-pause.json`, `global-pause.lock`:24–26). |
| `tools/worker-model-select.ps1`, `worker-rate-limit-check.ps1` | — | Model/cooldown throttle; orthogonal to host load. |
| `tools/async-dispatch-invariants-tests.ps1` | 129 lines | Static text invariants (T116/#234); no dispatch-gate assertions. |
| `tools/deepseek-gate/gate.py` | — | Separate UTC price/time gate (Python stdlib precedent); unrelated to host load. |
| `tools/bootstrap.ps1` | 313 lines | D-006 deployer: deploys `agents/*.md`, `skills/`, `config/AGENTS.md`, `orchestration/` (:177–211) — **not `tools/`**. |

Absent in this checkout: `dispatch-throttle.ps1`, `dispatch-gate-fast.ps1`, `dispatch-gate-exempt.ps1`, `dispatch-queue.ps1`, `dispatch-gate-tests.ps1`, `dispatch-queue-tests.ps1`, `dispatch-exempt-tests.ps1`, `auto-dispatch.ps1`, `dispatch-exempt.json`, `dispatch-gate-state.json`, `dispatch-queue.json`.

### 1.2 `origin/main` (`b56570d` 2026-12-23) — canonical full gate family

Present there (read-only `git ls-tree` / `git show`; line counts are total lines, verifier confirmed 505 non-blank / 551 total for `dispatch-gate.ps1`): `tools/dispatch-gate.ps1` (551 total / 505 non-blank), `dispatch-throttle.ps1` (569), `dispatch-queue.ps1` (173), `dispatch-gate-fast.ps1` (35), `dispatch-gate-exempt.ps1` (22), `auto-dispatch.ps1` (385), `dispatch-exempt.json` (1), `dispatch-gate-tests.ps1` (426), `dispatch-queue-tests.ps1` (267), `dispatch-exempt-tests.ps1` (75).

Last gate commits: `d5db0ca` (#486 exempt short-circuit), `7474932` (#486 `-DispatchExempt`), `603e2fb` (#453 queue), `b4b4bca`/`8479f51`/`8ef4c6e` (#445 fast preset/cost classes), `6e13201` (#422 throttle), `ddc90f6` (#395). **No #615–#624 perf commits** on `origin/main` — those remain unmerged hypotheses.

### 1.3 Deployed live install (`C:\Users\BLULAP23\.config\opencode`)

`tools\` contains only 7 scripts (`agent-budget.ps1`, `backup.ps1`, `bootstrap.ps1`, `doctor.ps1`, `global-pause.ps1`, `merge-readiness.ps1`, `restore.ps1`). Deployed `AGENTS.md:12` **requires** `tools/dispatch-gate.ps1` before every subagent dispatch and D-238 `tools/dispatch-gate-exempt.ps1`; neither exists in live `tools/`. Repo `config/AGENTS.md` and `origin/main:config/AGENTS.md` have no dispatch-gate call; live `AGENTS.md` is a newer owner-maintained G7 file.

Callers on `origin/main`: `tools/auto-dispatch.ps1:217-239` (`Invoke-AdDispatchGateFast`), `tools/dispatch-gate-fast.ps1:24-32`, `tools/dispatch-gate-exempt.ps1:19-21`. In this checkout no caller of `dispatch-gate.ps1` exists in repo code.

### 1.4 Preservation contract

**Local `dispatch-gate.ps1` (7f079ec):**
- CLI: `-CaptureBaseline`, `-MaxLoadPercent` (75), `-MaxWaveProcs` (6), `-StaggerSec` (8), `-Json`, `-Wait` (:35–42). `-CaptureBaseline` writes `dispatch-baseline.json` (`{capturedAt, baselinePids}`, UTF-8, ISO-8601 UTC) and exits 0 (:46–52).
- `-Json` schema (:95–106): `at`, `verdict`, `cpuPercent`, `logicalCpus`, `baselinePids` (count), `waveProcessTrees`, `waveThreads`, `recommendedDelaySec`, `reason`, `topWave[] {ProcessId, Name, ThreadCount, MB}` (≤5). Text mode (:109–110): `[GO|HOLD] cpu=... cores=... waveTrees=... waveThreads=... baseline=... delay=...s - <reason>` plus indented `pid=... <Name> threads=... <MB>MB`.
- Exit codes: `0` GO, `2` HOLD (:116; `-CaptureBaseline` always 0 :51). `-Wait` sleeps `Min(delay, StaggerSec*2)` only on GO (:113–115). Thresholds: CPU ≥ `MaxLoadPercent` → HOLD delay 30; `waveCount ≥ MaxWaveProcs` → HOLD delay 20; CPU ≥ `MaxLoadPercent-20` or `waveThreads ≥ cores*2` → `StaggerSec`; else `Max(2, StaggerSec/2)` (:76–93).
- Heavy filter (:62–65): name matches `^(godot|godot\.engine|pwsh|powershell|opencode|python|node|ffmpeg|sox|whisper)` AND (`ThreadCount ≥ 12` OR `WorkingSetSize > 300MB`); wave = heavy PIDs not in baseline (:68).

**`origin/main` superset (must be preserved by any refactor targeting #486/#573/#582):**
- Extra switches (`origin/main:tools/dispatch-gate.ps1:95–134`): `-RefreshBaseline`, `-HoldDelaySec` (30), `-RampWindowSec`/`-RampCpuDelta`/`-RampThreadsDelta`, `-ChildKind`/`-EstimateChildCost` (`light|standard|harness|serve|godot`), `-StatePath`, `-BaselinePath`, `-MaxBaselineAgeMin` (1440), `-Now`/`-Clock`, `-SnapshotPath`, `-IdleOnly`, `-NoRecord`, `-Lightweight`, `-DispatchExempt`, `-CpuPercent/-WaveThreads/-WaveProcs/-LogicalCpus` overrides, `-Enqueue/-Dequeue/-NextQueued/-QueueStatus`, `-CancelTicket`, `-Ticket`, `-Priority` (0), `-MaxQueue` (100), `-QueuePath`, `-BriefHash`.
- D-238 short-circuit (:138–168): `-DispatchExempt` or `tools/dispatch-exempt.json {"dispatch_exempt": true}` → deterministic GO before dot-sourcing, CIM, baseline/queue reads, or state writes; `-Json`: `verdict=GO, recommendedDelaySec=0, reason, cpuPercent=0, waveThreads=0, waveProcessTrees=0, logicalCpus=0, baselinePids=@(), waveProcesses=@(), cooldownRemainingSec=0, taskAgnostic=true`; exit 0; never inspects task ID/ticket/brief/role.
- Base `-Json` schema (:371–397) extends local with `baselineCapturedAt`, `baselineRefreshed`, `baselineRefreshReason`, `childKinds`, `childThreads`, `costClass`, `cooldownRemainingSec`, `rampUp`, `rampDeltaThreads`, `rampDeltaCpu`, `statePath`, `stateCorrupt`, `stateWriteError`, `topWave`. Canonical UTF-8-no-BOM JSON via `ConvertTo-DispatchCanonicalJson` (`dispatch-throttle.ps1:142`). Queue modes add `verdict=QUEUED|OK|GO|HOLD`, `ticket`, `queuePosition`, `estimatedWaitSec`, `queueDepth`, `released`, `cancelled`, `tickets[]` (:403–510); exit codes **0 GO/OK, 2 HOLD/queue-full, 3 QUEUED**.
- State files (category C, git-ignored): `dispatch-baseline.json`, `dispatch-gate-state.json` (`schemaVersion=1`, `leases[]`, `samples[]` max 24 — `dispatch-throttle.ps1:33–35,263–298`), `dispatch-queue.json` (`schemaVersion=1`, `sequence`, `tickets[]` — `dispatch-queue.ps1:15,30–89`), `dispatch-exempt.json`.
- Cost profiles (`dispatch-throttle.ps1:43–48`): light 2 threads/×0.5/10 s, standard 16/×1/20 s, harness 24/×2/45 s, serve 12/×2.5/60 s, godot 38/×3/90 s.

### 1.5 Drift finding (top risk)

Issues #486/#582/#615–#624 and deployed `AGENTS.md:12` describe a rich gate family; this working tree has only the 116-line original gate, and live `tools/` has none of the gate scripts. Cause: local checkout is on stale `feat/T329-dispatch-gate` at `7f079ec`; the full family is on `origin/main` (`b56570d`). Any perf work landing here without syncing `origin/main` would silently regress D-232/D-234/D-236/D-238/D-453 behaviour and break live `AGENTS.md` calls. G7 `AGENTS.md` edits require explicit human review. Tracked as **T004 / #633**.

## 2. Baseline measurement (hermetic, read-only)

**Host:** `12th Gen Intel(R) Core(TM) i5-12450H`, 8 cores / `NumberOfLogicalProcessors = 12`, 2500 MHz, 16 866 447 360 B RAM; `PSVersion=7.6.11 Edition=Core`.

### 2.1 Cold and in-process runs

Commands: `& tools/dispatch-gate.ps1 -Json` (3 runs); `& 'C:\Program Files\PowerShell\7\pwsh.exe' -NoProfile -NonInteractive -File ... -Json` (3); `& 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ... -Json` (3).

| Mode | Run 1 | Run 2 | Run 3 | Verdict / exit |
|---|---|---|---|---|
| In-process `&` (pwsh 7) | 2105.2 ms | 1435.4 ms | 1459.8 ms | HOLD / 2 (CPU 66→38%, waveTrees 7–9, baseline 203) |
| Cold `pwsh.exe -File` | 2976.6 ms | 3121.0 ms | 2913.4 ms | HOLD / 2 (CPU 57→21%, waveTrees 8–10) |
| Cold `powershell.exe` 5.1 | 4599.8 ms | 3067.9 ms | 3118.3 ms | HOLD / 2 |

Bare interpreter startup: pwsh 7 `853.4 / 795.2 / 933.8 ms`; Windows PowerShell 5.1 `551.3 / 581.6 / 577.1 ms`.

### 2.2 Component decomposition (3 rounds, `Diagnostics.Stopwatch`)

| Component | Round 1 | Round 2 | Round 3 | Share of ~1.4–1.6 s in-process |
|---|---|---|---|---|
| `Get-CimInstance Win32_Processor` (`LoadPercentage` avg) | 1220.1 ms | 1088.6 ms | 1107.9 ms | ~75–85% |
| `Get-CimInstance Win32_Process` + full heavy filter | 445.6 ms | 278.1 ms | 269.2 ms | ~18–20% |
| `Get-CimInstance Win32_ComputerSystem` | 25.9 ms | 34.6 ms | 46.3 ms | ~2% |
| `Get-Content` + `ConvertFrom-Json` baseline (203 PIDs) | 20.5 ms | 9.6 ms | 7.6 ms | <1% |
| `-notcontains` wave PID filter + thread sum | 47.4 ms | 2.2 ms | 0.8 ms | <1% |
| **Sum of probed work** | **1759.5 ms** | **1413.1 ms** | **1431.8 ms** | — |

`get-cim` independent probe: `Win32_Processor avg=70 ms=1433.5`, `Win32_ComputerSystem logical=12 ms=46.2`, `Win32_Process count=301 ms=200.2`, `Get-Process count=304 ms=43.0`, baseline JSON `ms=102.4`, `Get-Counter '\Processor(_Total)\% Processor Time'` first call `ms=1871.3` (warm 1011–1799 ms), `[Environment]::ProcessorCount=12 : 0.047 ms`, `Win32_OperatingSystem: 259.2 ms`.

### 2.3 Fast alternatives (measured, read-only)

- `Get-Process` + threshold filter: **85.4 / 16.9 / 10.0 ms** (304 processes) — 17–40× faster than CIM `Win32_Process`.
- `New-Object System.Diagnostics.PerformanceCounter('Processor','% Processor Time','_Total').NextValue()`: **6.99 / 1.23 / 1.61 ms** warm (cold first-call type init ~1.4 s in the investigation run; **5.6 s** in the independent verifier's probe — cold init is variable; `Get-Counter` cmdlet slower).
- Python 3.12 `ctypes.windll.kernel32.GetSystemTimes`: **0.535 ms/call** (1000 calls = 535.29 ms), `cpu%=66.0` over 200 ms window; `os.cpu_count()` 0.03 ms; interpreter startup **92–134 ms**.
- **Optimised-PS prototype** (perf counter + `[Environment]::ProcessorCount` + `Get-Process` filter + baseline `-notcontains`, full decision, no writes): **1499.9 ms** cold-first (PDH/type init), then **30.4 ms** and **23.4 ms** steady-state.

### 2.4 Comparison with T460 and caveat

T460's 2.2–2.4 s/call with `Win32_Processor` ≈1.05 s (#581 comment) is reproduced. Host was under concurrent load (CPU probes 46–94%, 301 processes, waveTrees 7–10), so absolute ms are noisy ±30%; the ranking (`Win32_Processor` ≫ `Win32_Process` ≫ everything else) is stable. **CIM latency dominates independent of implementation language.**

Correctness detail: both `PerformanceCounter.NextValue()` and `GetSystemTimes` require two samples/delta for a meaningful CPU %; a single instantaneous call returned `cpu=0` / unstable `112.3%`. Any rewrite must handle this.

## 3. Candidate language comparison

Toolchain availability on this host:

| Tool | Status |
|---|---|
| `pwsh` | Installed: `C:\Program Files\PowerShell\7\pwsh.exe` (7.6.11); also Windows PowerShell 5.1 |
| `python` | Installed but not on PATH: `C:\Users\BLULAP23\AppData\Local\Programs\Python\Python312\python.exe` (3.12.10); `python`/`python3` on PATH are Microsoft Store stubs; `py` absent |
| `go`, `rustc`, `cargo`, `gcc`, `clang`, `dotnet`, `node`, `bun` | NOT FOUND |

| Candidate | Startup | Windows telemetry | Linux telemetry | D-006 packaging / toolchain | Migration cost |
|---|---|---|---|---|---|
| **Optimised PowerShell** (#615/#616/#623) | 795–934 ms cold pwsh 7, 551–582 ms PS5.1 (as separate process); ~0 ms dot-sourced | `PerformanceCounter.NextValue` 1.2–7 ms + `Get-Process` 10–85 ms + `[Environment]::ProcessorCount` 0.05 ms; **~23–30 ms in-process** | `/proc/stat`, `Get-Process` (PS7), `[Environment]::ProcessorCount` | Zero new dependency; PS5.1+PS7 existing; no G7 changes | Lowest: incremental patch + tests; ~50× gate reduction |
| **Go** | ~5–20 ms binary (*hypothesis, no toolchain to measure*) | Win32 `GetSystemTimes` / PDH via `x/sys/windows` (~sub-ms), `CreateToolhelp32Snapshot`; no WMI | `/proc/stat`, `/proc/[pid]` | Needs Go toolchain + per-OS .exe distribution (bootstrap does not deploy `tools/`) | High: rewrite 505-line gate + throttle/queue/exempt/fast + 85/38 tests + build/release pipeline |
| **Rust** | ~2–10 ms binary (*hypothesis*) | `windows` crate (`GetSystemTimes`, Toolhelp); `wmi` crate would retain ~1 s cost | `procfs` or std | Needs Rust toolchain + cross-compile + deploy story | Highest: same rewrite + FFI/crate maintenance; no in-repo precedent |
| **Python 3.12 stdlib + ctypes** | **92–134 ms** measured | `GetSystemTimes` **0.535 ms/call**, `os.cpu_count()` 0.03 ms; process enumeration needs ctypes Toolhelp32 or `psutil` (not verified); PS bridge re-adds ~0.8–0.9 s | `/proc/stat` + `/proc/[pid]` stdlib | Not on PATH (Store stub); `tools/deepseek-gate/gate.py` precedent but not bootstrap-managed; two runtimes | Medium: rewrite + PATH/bootstrap fix + mixed-language family unless PS shim kept |

Decision-relevant: even Python (~100–250 ms total via `GetSystemTimes`) beats compiled-binary startup concerns by avoiding CIM; compiled-vs-interpreted startup difference (~10 ms) is an order of magnitude smaller than removing the 1.1–1.4 s CIM call.

## 4. Migration risk & incremental options

Test parity baseline: local checkout has no gate/queue tests; `origin/main` has 83/38 `Assert`/`Check` call sites (consistent with #486's "85/0 gate tests, 40/0 queue tests"; exact assertion totals **unverified** — not executable here without writing files). `tools/agent-budget-tests.ps1` (19 assertions) and `tools/async-dispatch-invariants-tests.ps1` are PS5.1+PS7 hermetic.

| Option | Gain | Risk / blast radius | Rollback |
|---|---|---|---|
| **(a) Keep PS + land #615/#616/#623** | ~1.4–3.1 s → ~23–30 ms warm decision; cold first call ~1.5 s, pwsh startup 0.8–0.9 s if fresh process | Low; non-G7 `tools/`; preserves CLI/JSON/exit codes/state schemas/PS5.1+7; cache staleness needs fail-closed tests | `git revert`; delete ignored cache JSON; zero deploy change |
| **(b) Tiny native telemetry helper called from PS** | Removes ~1.35 s CIM + ~5–20 ms spawn; no compiler on host | Medium: per-OS binary distribution under D-006, unsigned-exe/AV risk; PS still pays 0.8–0.9 s startup | Delete helper; PS falls back to CIM |
| **(c) Standalone gate binary + PS shim** | ~2.9–3.1 s → ~10–30 ms (*hypothesis*) | High: reproduce 505-line gate + throttle/queue/exempt + canonical JSON + state schemas + deterministic `-Now/-SnapshotPath` replay + 85/38 tests; `AGENTS.md:12` and `auto-dispatch.ps1:217–239` call `.ps1` (AGENTS.md is G7) | PS shim delegating/restoring old implementation; binary swap with backup |
| **(d) Full gate family replacement** | Same as (c) + throttle/queue/fast/exempt/auto-dispatch | Very high: D-232/D-234/D-236/D-238/D-453 contracts, cap-20 boundary, state migration, two toolchains, no local compiler | Multi-commit revert + state shims; highest regression risk |

Issue impact: **#540** (chokepoint) requires exit 0/2/3 and advisory-only semantics; **#573/#453** requires byte-compatible `dispatch-queue.json` and FIFO/priority ordering; **#582** notes `MaxWaveProcs=6` tuned on 28-core host vs **12 logical CPUs** measured here — a policy calibration problem, not a language problem; **#486/#393** D-238 short-circuit and 85/0 + 40/0 parity are non-negotiable; **D-006** bootstrap does not deploy `tools/` and `doctor.ps1 -CompareLive` is blind to `tools/` and `AGENTS.md` drift; **G7** edits to `config/AGENTS.md`, `agents/**`, `bootstrap.ps1`, `doctor.ps1`, `config/opencode.json.template` require explicit human review.

## 5. Explicit GO / NO-GO recommendation

| # | Ranked intervention | Verdict | Confidence |
|---|---|---|---|
| 1 | **Reconcile drift first** (T004/#633): sync working tree/live with `origin/main` gate family; detect missing `AGENTS.md`-referenced `tools/*.ps1` | **GO (prerequisite)** | High |
| 2 | **Land #616 + #615** (T005/#634): `PerformanceCounter` two-sample delta + `Get-Process` + `[Environment]::ProcessorCount`, CIM fallback, 5 s TTL cache, PS5.1+PS7 parity | **GO** | High (23–30 ms prototype vs 1.44–2.11 s gate) |
| 3 | **#623 PS7 fast paths / conditional background sampler** and **#582 host-core recalibration** (12 vs 28 logical CPUs) | **GO (secondary)** | Medium |
| 4 | Tiny native telemetry helper (option b) | **NO-GO now**; revisit only if PS cache proves insufficient | Medium |
| 5 | **Language refactor to Go / Rust / Python** (options c/d) | **NO-GO** | High |

**Verified facts:** timings, component decomposition, toolchain availability, file inventories, `origin/main` contracts, deployed `AGENTS.md` references. **Hypotheses (not measured):** Go/Rust binary startup 2–20 ms and build sizes; exact `origin/main` assertion totals (83/38 call sites counted, not executed); real-cadence gain from 5 s TTL cache; whether #615–#624 target a machine whose `origin/main` differs from `b56570d`.

## Addendum — final checked-out state (2026-12-24 10:42Z)

After T001 verification, a concurrent merge brought `origin/main` into this checkout's `main` branch (`2dc8a83`, then `be214b2` for this report). Current `tools/` now contains the full gate family (`dispatch-gate.ps1` 633 total lines including #541, `dispatch-throttle.ps1`, `dispatch-queue.ps1`, `dispatch-gate-exempt.ps1`, `dispatch-gate-fast.ps1`, `auto-dispatch.ps1`, `dispatch-exempt.json`, and gate/queue/exempt/auto-dispatch tests). Therefore the **repo-side** drift described in §1.5 is resolved; the **deployed live-side** drift remains: `C:\Users\BLULAP23\.config\opencode\tools\` still has none of the gate scripts while deployed `AGENTS.md:12` calls `dispatch-gate.ps1` and `dispatch-gate-exempt.ps1`. T004/#633 now scopes the remaining deploy/drift-detection work; T005/#634 should land against the full 633-line gate on `main`.

## Related

#581 (parent CPU/runtime investigation), #615/#616/#623/#624 (PowerShell gate optimisations), #582 (dynamic adaptation/fingerprint), #540/#573/#486/#393 (chokepoint/queue/exemption), #628 (unrelated one-shot dashboard generator rewrite), #632/T002 (concurrent README refresh, not part of T001).
