# Model Time Routing (TR002 / #181; live design T903 #812, T908 #826, T912 #830)

The DeepSeek gate schedule (`tools/deepseek-gate/gate-config.json`) drives a
scheduled switcher (`tools/model-schedule/set-time-routed-model.ps1`) that
rewrites the live OpenCode config (`%USERPROFILE%\.config\opencode\opencode.json`)
so that the top-level `model` and the schedule-managed agent pins follow DeepSeek's
UTC peak pricing windows:

| Gate decision (owner directive 2026-12-26, T903/#812) | Target model |
|---|---|
| OFF-PEAK or CN-holiday-exempt | `commandcode/deepseek/deepseek-v4.1-flash` |
| Inside a DeepSeek PEAK window | `commandcode/z-ai/glm-5.3-flash` |

Live state verified 2026-12-26T21:10Z (Saturday, off-peak): top-level `model` and
`agents.{time-routed,orchestrator,build,implementer}.model` are all
`commandcode/deepseek/deepseek-v4.1-flash` (`-Status -AgentIds
'time-routed,orchestrator,build,implementer'` -> OFF-PEAK, exit 0).

## Schedule-managed fields

Managed by the switcher (`-AgentIds 'time-routed,orchestrator,build,implementer'`,
default-on top-level `model`):

- top-level `model` (T912/#830; escape hatch `-NoGlobalModel` manages only the
  agent pins and leaves the top-level value untouched);
- `agents.time-routed.model`;
- `agents.orchestrator.model` (Oscar);
- `agents.build.model` (Bob);
- `agents.implementer.model`.

Multi-agent support (`-AgentIds`) landed in T908/#826; top-level `model`
management landed in T912/#830. Everything else is untouched by the switcher —
notably `agents.plan.model` (Perry, see below), and the default pins
`agents.{general,explore,verifier,documenter}.model` =
`opencode-go/iceman-contributor-free` and `agents.title.model` =
`commandcode/recursive/flint-v1.1:free` (live config, 2026-12-26).

## Schedule source of truth

`tools/deepseek-gate/gate-config.json` — read at runtime by the switcher, whose
semantics mirror `gate.py` (`holidayExempt`, `peakWindowsUtc`, `holidaysPath`):

| Window (UTC) | Days | Treatment |
|---|---|---|
| 01:00–04:00 | Mon–Fri only | **Peak** -> `commandcode/z-ai/glm-5.3-flash` |
| 06:00–10:00 | Mon–Fri only | **Peak** -> `commandcode/z-ai/glm-5.3-flash` |
| 04:00–06:00, 10:00–01:00 | Mon–Fri | Off-peak -> `commandcode/deepseek/deepseek-v4.1-flash` |
| all day | Sat + Sun | Off-peak -> `commandcode/deepseek/deepseek-v4.1-flash` |

Windows are start-inclusive, end-exclusive (`04:00:00` sharp is off-peak;
`01:00:00` sharp is peak). CN public holidays covered by
`tools/deepseek-gate/holidays-cn.json` (coverage 2025–2027) are treated as
off-peak: holiday exemption overrides peak windows. Details:
[`docs/deepseek-price-gate.md`](deepseek-price-gate.md).

The local deepseek proxy gate (`tools/deepseek-gate/`) still governs only direct
`api.deepseek.com` traffic (the `deepseek` provider repointed at the loopback
proxy); the switcher's role is limited to rewriting the config's managed model
fields, and `gate-config.json` is the shared schedule authority.

## Switcher: `tools/model-schedule/set-time-routed-model.ps1`

- **Managed mapping:** `-OffPeakModel` default
  `commandcode/deepseek/deepseek-v4.1-flash`; `-PeakModel` default
  `commandcode/z-ai/glm-5.3-flash`.
- **Fail-closed by design:** brace/string-aware targeted edit of only the managed
  fields; post-edit JSON validation plus a structural guard per target
  (everything other than the managed field must be byte-identical); timestamped
  backup before any write; atomic temp-file rewrite; nothing written unless every
  target succeeds (single backup + single atomic write for the whole set).
- **Operator-pin protection:** if a managed field currently holds a value that is
  neither the off-peak nor the peak model, the script refuses (exit 1) unless
  `-Force`.
- **Idempotent:** already at target -> no write, no backup (exit 0).
- **Exit codes:** 0 ok/no-op/read-only; 1 error (no write); 2 off-peak applied;
  3 peak applied.
- **Read-only diagnostic:** `-Status` (alias `-ProbeOnly`) prints UTC decision,
  target model and current value for every managed field; never writes.
- **Boundary mode (`-AtBoundary`):** accepts a run only when the evaluation
  instant is within `-BoundaryToleranceSec` (default 120 s = scheduled
  boundary+60 s offset + 60 s jitter margin) of a configured peak-window
  boundary; far-off runs fail closed (exit 1, no write). Pre-peak triggers at
  boundary-60 s (e.g. 00:59Z / 05:59Z before the 01:00 / 06:00 start) and
  post-peak triggers at boundary+60 s (04:01Z / 10:01Z after the 04:00 / 10:00
  end) are both within tolerance. `-AsOfUtc`/`-Now` exist for offline tests and
  diagnostics.
- **Offline tests:** `pwsh -NoProfile -File
  tools/model-schedule/set-time-routed-model-tests.ps1` -> **66 passed, 0 failed**
  (2026-12-26, T912 verifier + re-run).

## Live automations (OpenCode automations, not Windows Scheduled Tasks)

The live schedule is three active OpenCode automations. All run the
**factory-live runtime copy**
`C:\Users\Blu\.config\opencode\factory-live\tools\model-schedule\set-time-routed-model.ps1`
with `-AgentIds 'time-routed,orchestrator,build,implementer'`
(`tz: UTC`; captured via `tools.automation.list`, 2026-12-26T21:06Z):

| Automation id | Name | Cron (UTC) | Extra args | State |
|---|---|---|---|---|
| `aut_2b2f1722b001oytwoTK0IqQ2Dm` | OpenCode Model Schedule (boundary 00:59Z/05:59Z Mon-Fri UTC) - 4 agents | `59 0,5 * * 1-5` | `-AtBoundary -Quiet` | active |
| `aut_2b2f1722f0012dZMIGDu9ppLXj` | OpenCode Model Schedule (boundary 04:01Z/10:01Z Mon-Fri UTC) - 4 agents | `1 4,10 * * 1-5` | `-AtBoundary -Quiet` | active |
| `aut_2b2f17232001ZYObMeQOD5GWMW` | OpenCode Model Schedule - Weekend Reconcile (19:00Z Sat+Sun UTC) - 4 agents | `0 19 * * 0,6` | `-Quiet` (no `-AtBoundary`) | active; fired 2026-12-26T19:00Z, exit 0 |

- The two weekday crons cover the four boundary instants (00:59/05:59 pre-peak
  and 04:01/10:01 post-peak UTC, Mon–Fri); the weekend reconcile is a plain
  enforce run on Saturday and Sunday evenings (off-peak all weekend).
- **Predecessor automations:** the three earlier time-routed-only automations
  were found `paused` at T908 verification (2026-12-26;
  `.harness/evidence/T908/VERIFY.md`). As of the 2026-12-26T21:06Z snapshot they
  no longer appear in `tools.automation.list` — only the three active 4-agent
  automations above remain.
- **Runtime copy parity:** the factory-live switcher, `gate-config.json` and
  `holidays-cn.json` hash-match the repo copies (SHA-256, 2026-12-26). Repo ->
  factory-live sync is automated by `tools/model-schedule/sync-factory-live.ps1`
  (T910/#828; `-Check` read-only drift report).
- **Wrapper command used:** `pwsh -NoProfile -File
  "C:\Users\Blu\.config\opencode\factory-live\tools\model-schedule\set-time-routed-model.ps1"
  -AgentIds 'time-routed,orchestrator,build,implementer' [-AtBoundary] -Quiet`.
- **Missed-run risk (owner-accepted, D-035):** with boundary triggers only, a
  missed run leaves the pins stale until the next trigger or weekend reconcile;
  fail-closed semantics mean a late/misaligned run never writes a stale
  decision.

### Retired legacy scheduling (superseded)

The older Windows Scheduled Task registration (`OpenCode Time-Routed Model`,
VBS hidden launcher, 4 weekday triggers) documented in earlier revisions of this
document is **not** the live registration and is superseded by the three OpenCode
automations above. (The `config/cron-registry.json` /
`docs/workflow/cron-registry.md` files referenced by an earlier revision of this
document are not present in the repo.)

## Perry (`plan`) — pinned exception, not schedule-managed

`agents.plan.model` = `vercel/deepseek/deepseek-v4.1-flash-1214` (Vercel AI
Gateway; owner directive 2026-12-26, T903/#812). The switcher never touches it.
A companion watcher automation keeps Perry recoverable (T911/#829):

| Automation id | Name | Cron (UTC) | Action | State |
|---|---|---|---|---|
| `aut_2b419f862001F1ZpimutsP02Wt` | Perry Model Fallback (every 5 min) | `*/5 * * * *` | shell: `pwsh -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\perry-fallback.ps1" -Quiet` | active; 4 runs, last 2026-12-26T21:05Z, exit 0 |

`tools/perry-fallback.ps1` probes the Vercel gateway (`-ProbeOnly`: exit 0
reachable, 4 unreachable), rewrites only `agents.plan.model` (falls back to
`basalt/qwen4-local` when the gateway is unreachable, recovers when it returns),
with backup + structural guard + operator-pin protection.

## Session stickiness and off-peak glm check

An existing OpenCode session keeps the model selected at session start; config
rewrites (switcher or manual) do not retro-fit running sessions, and dispatch-time
selection does not change them either. A session started during a peak window can
therefore still hold `commandcode/z-ai/glm-5.3-flash` after the switch to
off-peak.

`tools/check-offpeak-glm-sessions.ps1` (T913/#831) is a read-only diagnostic for
that: when the switcher `-Status` reports OFF-PEAK it queries the OpenCode session
database (`%USERPROFILE%\.local\share\opencode\opencode.db`, `session_v2`) for
non-archived sessions whose stored model matches `glm-5.3-flash` (override with
`-Grep`) and lists them. Exit codes: 0 clean (or PEAK phase, where glm is
expected), 2 off-peak offenders listed, 1 error. It never writes. Verified
2026-12-26 (T913): off-peak run listed 1 offender and exited 2; `-Grep
zzzznomatch` exited 0; DB mtime unchanged.

## Config template note

`config/opencode.json.template` still carries the original additive TR002
`agents.time-routed` block (`opencode-go/deepseek-v4.1-flash`) as the
human-reviewable template; it is not what drives the live schedule. The live
config is the deployed, schedule-managed state. Any PR touching
`config/opencode.json.template` remains G7 human review
(`docs/workflow/autonomous-merge-policy.md`).
