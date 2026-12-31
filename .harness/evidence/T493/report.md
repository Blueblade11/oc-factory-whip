# T493 (#624) — conditional evaluation of background sampler for gate probes

Verdict: **NO ACTION — do not adopt a background sampler.**

Consolidated record landed on `origin/main` (prior copy: commit `726ae6d` on
branch `worktree-implementer-jsiuhs`, never merged). Measurements below were
taken once in that evaluation (this host, 2026-12-31, pwsh 7, hermetic temp
paths) and are NOT re-measured here. No code, config or workflow changes.

## Prerequisite status (all merged on origin/main)

| Item | Issue | Commit |
|---|---|---|
| TTL cache for host snapshot (T484) | #615 | `ce024bc` |
| Get-Process wave enumeration + CIM fallback (T485) | #616 | `ef9caef` |
| CPU LoadPercentage probe cached within TTL (T486) | #617 | `35aed66` |
| Fast .NET telemetry + 15 s TTL snapshot cache (T005/T006) | #634 | `bbea72c`, `f93e40a` |

Implementation: `tools/dispatch-telemetry.ps1` (`Get-DispatchHostSnapshot` 15 s
TTL cache, PerformanceCounter CPU probe with CIM fallback, Get-Process heavy/PID
enumeration), wired into `tools/dispatch-gate.ps1` (`-TelemetryCacheTtlSec`,
`-TelemetryCachePath`).

## Measured evidence (from the T493 evaluation, not re-run)

Snapshot helper (`Get-DispatchHostSnapshot -IncludeMemory`, 4 iterations):

- warm cache hit: **6–21 ms** (`FromCache=True`)
- cold probe (after first call): **619–632 ms**
- first-ever cold probe in a fresh process: 9305 ms (one-time PerformanceCounter
  type/category init; later processes ~0.6 s)

Probe component breakdown (`tools/dispatch-telemetry.ps1`):

- `Get-DispatchTelemetryCpuPercent`: 1059 ms first call (counter init) / **203 ms** later
- `Get-DispatchTelemetryMemoryLive`: **446–516 ms** (CIM Win32_OperatingSystem + Win32_PerfFormattedData_PerfOS_Memory)
- `Get-DispatchTelemetryHeavyProcesses`: 44 ms
- `Get-DispatchTelemetryLivePids`: 13 ms
- `Get-DispatchTelemetryLogicalCpus`: 14 ms

Gate end-to-end (`dispatch-gate.ps1 -NoRecord -Json`, pinned live owner fixture,
isolated state/queue/baseline/cache; 2 iterations each):

- cold cache: **3489 ms / 3268 ms**
- warm cache: **2063 ms / 2088 ms**
- `pwsh` process startup baseline: 315 ms

Host probe cost a sampler could eliminate: **~1.2–1.4 s per cold-cache gate run**.
The remaining ~2.06 s warm run is dominated by pwsh startup and the wave
idle-CPU sampling window (T541/#695) — not host telemetry.

## Why NO ACTION

1. The #624 condition ("ONLY if T484/T486/T485 prove insufficient") is not met:
   warm hits are single-digit ms and the 15 s TTL serves clustered gate calls.
2. The zero-token watcher polls every 45–60 s (longer than the 15 s TTL), so
   every scheduled probe is cold. Saving ~1.2 s per 45–60 s (≈2–3 % duty) does
   not justify a continuously resident process with its own CPU/memory/handle
   footprint and added failure modes (stale samples, crash/restart lifecycle,
   cache poisoning) — the exact risk #624 flags.
3. Remaining latency is dominated by process startup and wave idle sampling.

## Decision record location

No `tools/policy-registry.json` entry: that registry holds active, enforced
policies with an `owner_approved_at` and a mechanical check; a NO ACTION
disposition has neither. No evidence index exists in the repo. This note is the
durable record of the disposition.

## Verification for this consolidated landing (evidence-only change)

- Prerequisite commits verified present: `git cat-file -t` on `ce024bc`,
  `ef9caef`, `35aed66`, `bbea72c`, `f93e40a` all `commit`.
- Prior evaluation test outcomes (unchanged, no code touched):
  `tools/dispatch-telemetry-tests.ps1` 21 passed / 0 failed;
  `tools/dispatch-gate-tests.ps1` 188 passed / 0 failed;
  `tools/root-module-drift-guard.ps1` exit 0; `tools/factory-modules.ps1 verify` exit 0.
