# DeepSeek Price Gate (DSG001, GitHub issue #103)
Local, fail-closed HTTP proxy that routes **all OpenCode DeepSeek requests**
through a UTC price gate, so no request is ever sent to `api.deepseek.com`
during DeepSeek's official peak hours. Python standard library only
(Python 3.12, `pythonw.exe`-friendly); PowerShell scripts run on
PowerShell 7 (`pwsh`).
Code: [`tools/deepseek-gate/`](../tools/deepseek-gate/) — quick commands there
and in the runbook below.
Related (TR002, #181): [`model-time-routing.md`](model-time-routing.md)
covers the `agents.time-routed` template block on the managed `opencode-go/*`
endpoint, which this gate does not touch (it governs direct DeepSeek traffic).
## Dispatch-layer enforcement (#304)
The proxy is not the only gate. Every dispatched worker model comes from
`tools/worker-model-select.ps1`, which evaluates the same schedule
(`gate-config.json` + `holidays-cn.json`) through
`tools/model-schedule/deepseek-peak-gate.ps1` and omits DeepSeek from every
chain during peak - including the `opencode-go/*` paths (`plan`/Perry,
`time-routed`, escalation) that this proxy cannot see. Off-peak and covered CN
holidays keep DeepSeek allowed; a corrupt/missing schedule fails closed
(DeepSeek blocked, never silently allowed). For a manual/direct pin outside the
selector, run
`pwsh tools/model-schedule/deepseek-peak-gate.ps1 -Model <provider/model>`
first: exit 0 = allowed, exit 3 = blocked. Rule and details:
[`docs/workflow/worker-model-allocation.md`](workflow/worker-model-allocation.md).
## Purpose
DeepSeek prices API usage lower off-peak. The owner (Blueblade11) confirmed
on 2026-12-16 that DeepSeek requests must **never be sent during peak
hours**. This gate enforces that locally: OpenCode's `deepseek` provider is
repointed at `http://127.0.0.1:8791/v1`; the proxy forwards requests only
when the UTC clock is off-peak (or the day is a covered Chinese public
holiday), and otherwise answers HTTP 402 without touching the network.
## Architecture (request flow)
```
OpenCode (deepseek provider, baseURL http://127.0.0.1:8791/v1)
   |  POST /v1/chat/completions  (Authorization: Bearer sk-...)
   v
proxy.py  -- loopback-only ThreadingHTTPServer (127.0.0.1:8791)
   |
   |-- GET /_gate/health, /_gate/status ......... answered locally (never forwarded)
   |
   |-- read + cap request body (maxBodyBytes, default 64 MiB -> else 413)
   |-- gate.evaluate(now(), config, holidays)   [pure UTC logic, gate.py]
   |      |
   |      |-- holiday (covered year+date) ...... ALLOW  (holiday_exempt)
   |      |-- inside Mon-Fri 01:00-04:00 or 06:00-10:00 UTC
   |      |                                  ..... BLOCK  -> HTTP 402 JSON
   |      |                                    (nothing is sent upstream)
   |      |-- otherwise ......................... ALLOW  (off_peak)
   |      +-- enabled:false ..................... PASS   (transparent, logged)
   |
   |-- ALLOW/PASS -> forward to https://api.deepseek.com via http.client
   |                  (TLS verification ON; hop-by-hop headers stripped;
   |                  response streamed chunk-by-chunk with flush -> SSE OK;
   |                  upstream 5xx / connect errors -> 502 JSON, NEVER a
   |                  direct fall-through)
   +-- every decision -> logs/gate.jsonl (fixed schema, no headers/keys)
```
Clock injection: the server takes a `now()` callable (default
`lambda: datetime.now(timezone.utc)`), so tests fully control time.

## Schedule (governs; source of truth)

Source: <https://api-docs.deepseek.com/quick_start/pricing> (fetched
2026-12-16; **owner-confirmed 2026-12-16**).

| Window (UTC) | Days | Treatment |
|---|---|---|
| 01:00–04:00 | Mon–Fri only | **Peak** — requests blocked (402) |
| 06:00–10:00 | Mon–Fri only | **Peak** — requests blocked (402) |
| 04:00–06:00, 10:00–01:00 | Mon–Fri | Off-peak — allowed |
| all day | Sat + Sun | Off-peak — allowed |
| all day | Chinese public holidays (covered years) | Off-peak — allowed (holiday exemption overrides peak) |

Windows are **start-inclusive, end-exclusive**: `04:00:00` sharp is
off-peak; `01:00:00` sharp is peak.

**Owner-decision note:** the original task brief for issue #103 carried
literal peak windows that did not match DeepSeek's published pricing
schedule. On 2026-12-16 the owner confirmed the schedule above (fetched from
the pricing page the same day) as governing; it supersedes the brief's
literal windows. The schedule is data-driven config
(`peakWindowsUtc` array of `{days[], startUtc, endUtc}` in
`tools/deepseek-gate/gate-config.json`), not hard-coded - changing windows
is a config edit plus proxy restart, never a code edit.

The same config carries `exemptProviders` (shipped as `["vercel"]`, #998) for
the dispatch-layer PowerShell gate: vercel-routed DeepSeek is exempt from the
peak gate (`provider_exempt`) because it bills through Vercel AI Gateway. This
proxy is schedule-only (it sees direct `api.deepseek.com` traffic), so it
validates the optional key at startup but does not use it for decisions.

## Holiday coverage (2025–2027)

`tools/deepseek-gate/holidays-cn.json` holds flat `YYYY-MM-DD` lists per
year, from the official State Council notices:

| Year | Holidays | Source |
|---|---|---|
| 2025 | 28 dates (Jan 1; Jan 28–Feb 4; Apr 4–6; May 1–5; May 31–Jun 2; Oct 1–8) | State Council notice, Nov 2024 (historical) |
| 2026 | 33 dates (Jan 1–3; Feb 15–23; Apr 4–6; May 1–5; Jun 19–21; Sep 25–27; Oct 1–7) | State Council notice, 2025-11-04 |
| 2027 | 29 dates (Jan 1–3; Feb 5–13; Apr 3–5; May 1–5; Jun 9; Sep 15; Oct 1–7) | 国办发明电〔2026〕10号, 2026-11-05 |

**Adding 2028+:** when the official notice is published, replace
`holidays-cn.json` (same schema: `{"coverage": {...}, "sources": {...}}`;
the generator helper `_gen_holidays.py` shows the expected shape) and
restart the proxy (`stop-proxy.ps1` then `start-proxy.ps1`). Coverage is
strict: dates outside the covered years are treated as **non-holidays**
(never exempt) — e.g. 2028-01-03 (Monday) 07:00 UTC is blocked as peak.
A corrupt or missing calendar file makes the proxy refuse to start.

## Fail-closed semantics

| Situation | Behavior |
|---|---|
| Request inside a peak window (non-holiday) | **Blocked**: HTTP 402 `{"error":{"message":"DeepSeek price gate: request blocked during peak hours (UTC).","type":"deepseek_price_gate","code":"peak_hour_blocked"}}`; nothing leaves the machine |
| Covered Chinese public holiday | Allowed (`holiday_exempt`) |
| Any other time / weekends | Allowed (`off_peak`) |
| Config or holiday file missing / corrupt / unknown key | Proxy **refuses to start** (exit 2); never runs ungated |
| Listen port occupied | Proxy **refuses to start** (exit 3; `allow_reuse_address` off so Windows cannot hijack the bind) |
| Upstream connect error / timeout / upstream 5xx | HTTP 502 JSON `code:"upstream_error"` — **never** falls through to a direct connection |
| Gate evaluation raises unexpectedly | Blocked: HTTP 503 `code:"gate_error"` (fail closed) + stderr + log record |
| Request body > `maxBodyBytes` | HTTP 413 `code:"body_too_large"` (default cap 64 MiB) |
| Chunked (Content-Length-less) request body | HTTP 400 `code:"bad_request"` (buffering required) |
| Log write failure | Proxy keeps serving; record falls back to stderr |
| `enabled: false` in config | Transparent passthrough (gate off, routing preserved); decisions still logged as `passthrough`/`disabled_passthrough` |

## Runbook

All commands from `tools/deepseek-gate/` (use `pwsh`; scripts are UTF-8
with BOM).

**Enable the gate:**

```powershell
# 1. Point OpenCode's deepseek provider at the proxy (timestamped backup
#    written next to the config before any mutation; idempotent; -WhatIf supported)
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Enable `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json

# 2. Start the proxy hidden (pythonw) + verify /_gate/health within 10 s
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-proxy.ps1
```

**Status checks:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Status `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json
# -> current baseURL + whether 127.0.0.1:8791/_gate/health answers

curl.exe -s http://127.0.0.1:8791/_gate/health    # {"status":"ok"}
curl.exe -s http://127.0.0.1:8791/_gate/status    # decision for the current UTC clock,
                                                  # next peak boundary, schedule, coverage years
Get-Content .\logs\gate.jsonl -Tail 5             # recent decisions
```

**Disable the gate:**

```powershell
# Unroute OpenCode (removes only providers.deepseek.settings.baseURL;
# everything else — including other providers — is preserved)
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Disable `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json

# Optionally stop the proxy (verifies the PID's command line is really this
# directory's proxy.py before stopping anything; never touches unrelated
# processes such as Basalt-Ada)
powershell -NoProfile -ExecutionPolicy Bypass -File .\stop-proxy.ps1
```

**Change the schedule / holiday data:** edit `gate-config.json`
(`peakWindowsUtc`) or replace `holidays-cn.json`, then restart the proxy.
Both files are validated strictly at startup; the proxy refuses to start on
any schema violation.

## Log format + key hygiene

One JSONL record per request decision at `logs/gate.jsonl` (path relative to
the config file; configurable via `logPath`). **Fixed schema, nothing else:**

```json
{"ts":"2026-12-16T20:01:16.731+00:00","decision":"allow","reason":"off_peak","method":"POST","path":"/v1/chat/completions","model":"deepseek-chat","upstream_status":200,"duration_ms":412.5}
```

- `decision`: `allow` | `block` | `passthrough` | `error`
- `reason`: `off_peak`, `holiday_exempt`, `peak_window`, `disabled_passthrough`,
  `body_too_large`, `upstream_5xx`, `upstream_connect_error`, `gate_error`, ...
- `model`: only ever the sanitized JSON-body `model` field matching
  `[A-Za-z0-9._-]{1,64}`, else `null`.
- `upstream_status`: null unless the request was forwarded.

**Key-hygiene guarantee:** request headers, `Authorization` values, and API
keys are never logged, never echoed in any proxy response (including
`/_gate/status`), and never written to stdout/stderr. The test suite enforces
this with a canary (`sk-CANARY-<unique>`) sent through both the blocked and
forwarded paths and asserted absent from the log file and captured
stderr. No secret material exists in any committed file of this directory.

## Testing

```powershell
# From the repo root OR from tools/deepseek-gate:
$env:USERPROFILE\AppData\Local\Programs\Python\Python312\python.exe -m unittest discover -s tools\deepseek-gate -v
```

Stdlib-only `unittest`; **no real network calls** (localhost fake upstreams on
ephemeral ports; `api.deepseek.com` is never contacted). Coverage: strict
config/calendar validation, weekday/weekend boundary sweeps, holiday exemption
and coverage-gap treatment, next-peak math, proxy integration with injected
clock (402 block, forwarding, 5xx→502, SSE streaming, health/status,
`enabled:false`, 413 cap, log-failure fallback), canary key hygiene,
fail-closed subprocesses, and `set-gate.ps1` on pwsh 7 temp
copies. Full case list: `tools/deepseek-gate/test_gate.py`.

### DST independence

Windows CPython has no IANA tz database for the `TZ` env var, so DST
independence is proven structurally in
`tools/deepseek-gate/test_gate.py::TestDstIndependenceStructural`:
representation-invariance sweep across explicit UTC offsets plus runtime and
AST tripwires proving `gate.py` never calls local-time APIs. The production
path uses injected/UTC datetimes with `timezone.utc` arithmetic; host clock and
DST cannot affect decisions.

## Watchdog / auto-start

The proxy has no built-in daemon manager. To make it self-healing after
reboot/logon or a crash, the watchdog checks `/_gate/health` and calls
`start-proxy.ps1` only when the proxy is down; `start-proxy.ps1` already
refuses double-starts and verifies PID identity, so repeated watchdog runs are
safe no-ops when the proxy is healthy.

- Watchdog script: `tools/deepseek-gate/watchdog.ps1` (module source:
  `modules/factory-adapters/adapters/deepseek-gate/watchdog.ps1`; the tools
  path is a shim).
- No console window: the T107 windowless launcher pattern is available
  (`wscript.exe //B //NoLogo tools/task-hidden-launcher.vbs ...`) for
  manual/legacy Windows Scheduled Task use.
- The watchdog never stops/kills processes; it only starts the proxy when
  health fails. It never touches Basalt-Ada or any unrelated process.

**Canonical registration (this machine):** OpenCode shell cron
`deepseek-pricegate-watchdog` (`*/5 * * * *`, UTC) — see
[`config/cron-registry.json`](../config/cron-registry.json) and
[`docs/workflow/cron-registry.md`](workflow/cron-registry.md). Cron runs only
while the OpenCode service is up; AtLogOn recovery requires service autostart.

**Legacy fallback (Windows Scheduled Task, manual only):** Registration is an
orchestrator deployment step post-verification (per `docs/model-time-routing.md`
precedent). Do not register live system scheduled tasks as part of code
changes. If a Windows Scheduled Task is needed on a machine without the
OpenCode cron, use `pwsh` (PowerShell 7, per T397/#489):

```powershell
$repo = '<REPO>'  # e.g. 'D:\oc-factory-whip'
$taskName = 'DeepSeek-PriceGate-Watchdog'
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ("//B //NoLogo `"$repo\tools\task-hidden-launcher.vbs`" pwsh -NoProfile -ExecutionPolicy Bypass -File `"$repo\tools\deepseek-gate\watchdog.ps1`"")
$triggers = @(
  New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME,
  New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
)
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Settings $settings -Description 'Start DeepSeek price-gate proxy when down (logon + every 5 min). Issue #312.' -Force
```

Verify / manual run / remove (an `schtasks` two-task alternative is in git
history; never reuse one task name for two triggers):

```powershell
schtasks /Query /TN "DeepSeek-PriceGate-Watchdog" /V /FO LIST
Invoke-RestMethod http://127.0.0.1:8791/_gate/health
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tools\deepseek-gate\watchdog.ps1
Unregister-ScheduledTask -TaskName 'DeepSeek-PriceGate-Watchdog' -Confirm:$false
```

## Limitations

- **Loopback only.** The proxy binds `127.0.0.1` (configurable host, but do
  not expose it) and performs no TLS termination - upstream TLS verification
  is done by `http.client`.
- **Single process.** One proxy instance per port; `start-proxy.ps1`
  refuses to double-start. With the watchdog cron registered
  (`deepseek-pricegate-watchdog`, see [cron registry](workflow/cron-registry.md)),
  restart is automatic while the OpenCode service is running; on a machine using
  the legacy Windows Scheduled Task fallback, AtLogOn + interval recovery applies
  as described above. Without either, recovery is manual (`start-proxy.ps1`).
- **Only OpenCode's `deepseek` provider is routed.** `set-gate.ps1` repoints
  that one provider; direct `api.deepseek.com` calls by any other tool are
  NOT gated by this proxy. (The dispatch-layer gate above governs the
  `opencode-go/*` DeepSeek paths instead.)
- **Holiday coverage ends 2027.** Without a calendar update the gate treats
  2028+ dates as non-holidays (peak applies normally) - safe direction, but
  holiday exemption silently stops working after 2027-12-31.
- **Proxy down = DeepSeek requests fail closed.** If the proxy is not
  running, OpenCode's DeepSeek requests get connection errors (they do NOT
  bypass the gate). Recovery: `start-proxy.ps1` or the watchdog cron/legacy
  scheduled task.
- Request bodies are buffered up to `maxBodyBytes` (default 64 MiB);
  chunked upload bodies are rejected (400). Response streaming (SSE) is
  supported.
- `set-gate.ps1` rewrites JSON via `ConvertTo-Json`: JSONC comments in the
  target file would be lost (the live `opencode.json` is plain JSON).