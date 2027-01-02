# T1177 / #1056 — Ubuntu laptop port: scheduled-factory script portability audit

Date: 2026-01-01 · Auditor: subagent (read-only; this file is the only write) · Issue: #1056

## Method

Grep sweep of every in-scope script for Windows-only constructs:
`Get-CimInstance`/`Win32_`, `Get-WmiObject`, hardcoded `C:\`/`C:/`/`AppData`/`F:\`,
`$env:USERPROFILE`, `pythonw.exe`, `powershell.exe` launches, `Register-ScheduledTask`/`schtasks`,
backslash separators in string literals, `Get-Counter`, `PerformanceCounter`, COM (`New-Object -ComObject`),
registry (`HKCU:`/`HKLM:`/`HKEY_`), `Set-TimeZone`, `.exe` invocations, `taskkill`/`cmd.exe`/`wscript`/`cscript`/`msiexec`.

Sources audited (all read-only):
- Repo canonical: worktree `general-d6yfwl` @ `df3f503` (= origin/main at dispatch) — `tools/*`, `modules/*`, `config/cron-registry.json`.
- Live mirror: `F:\Opencode Projects\oc-factory-whip.worktrees\origin-main` (531bcc5) — same shim layout as df3f503.
- Live host-only: `F:\Opencode Projects\oc-factory-whip` (main checkout, feat/T329-dispatch-gate) — `.harness/scripts/*` + legacy pre-split tool copies.
- Live cron scripts: `C:\Users\<user>\AppData\Local\oc-factory-whip\*.ps1`.

**Shim layout note (T068 module split):** at df3f503 several `tools/*.ps1` are 21–120-line compatibility
shims forwarding to `modules/factory-tools/tools/...` or `modules/factory-adapters/adapters/...`.
The audit below cites the REAL source (module path) for those; the shim itself contains no constructs.
The main checkout still holds the legacy monolithic copies (pre-split); where they differ, both are noted.

Verdict key: **BLOCKER** = cannot run correctly on Linux as-is (crash or core function lost) — fix or disable
before laptop cutover. **FIX-NEEDED** = runs but degraded / wrong paths / minor edits required. **OK** = portable as-is.

---

## A. cron-registry.json shell scripts (repo canonical, df3f503)

| # | Script (registry shell) | Real source | Verdict |
|---|-------------------------|-------------|---------|
| A1 | `tools/docs-auto-refresh.ps1` | same (99 L, full) | OK |
| A2 | `tools/deepseek-gate/watchdog.ps1 -PythonExe "C:\...\pythonw.exe"` | `modules/factory-adapters/adapters/deepseek-gate/watchdog.ps1` | BLOCKER (disable-or-port) |
| A3 | `tools/orchestrator-fallback.ps1 -Quiet` | same (460 L, full) | OK |
| A4 | `tools/worker-rate-limit-check.ps1` | `modules/factory-tools/tools/worker-rate-limit-check.ps1` | FIX-NEEDED (minor) |
| A5 | `tools/worker-model-availability-probe.ps1` | same (777 L, full) | FIX-NEEDED (minor) |
| A6 | `tools/grant-new-repo-access.ps1` | `modules/factory-tools/tools/grant-new-repo-access.ps1` | OK |
| A7 | `tools/model-schedule/set-time-routed-model.ps1 -AtBoundary` | `modules/factory-tools/tools/model-schedule/set-time-routed-model.ps1` | BLOCKER |
| A8 | `tools/perry-fallback.ps1 -Quiet` | `modules/factory-tools/tools/perry-fallback.ps1` | FIX-NEEDED |
| A9 | `tools/rules-token-audit.ps1` | same (866 L, full) | BLOCKER |
| A10 | `python tools/token-spend-alert.py` | same | OK |
| A11 | `tools/stale-open-pr-watchdog.ps1` | same (218 L, full) | OK |
| A12 | `tools/hung-worker-scan-report.ps1` | **not in origin/main** (registry status `pending-orchestrator-registration`) | N/A until implemented |

### Detail

**A2 deepseek-gate watchdog (+ start-proxy/stop-proxy family) — BLOCKER; recommend DISABLE on laptop.**
- `watchdog.ps1:129,133` `Get-Command pwsh.exe` / `Get-Command powershell.exe` → on Linux neither resolves
  (binary is `pwsh`, no `.exe`) → `:136 Fail "no PowerShell executable found"` → proxy-restart path dead.
  Linux equivalent: `Get-Command pwsh`.
- `watchdog.ps1:50` `Get-Command curl.exe` → falls back to .NET `HttpWebRequest` (`:59+`), which works on
  Linux → health probe itself survives. Linux equivalent: plain `curl`.
- `watchdog.ps1:12-13,25` `wscript.exe`/`powershell.exe`/`C:\temp` — doc comments only.
- `start-proxy.ps1:135-146` resolves `pythonw.exe` (sibling of `python.exe`, or `-PythonExe`) — pythonw does
  not exist on Linux; `:45` `Get-CimInstance Win32_Process ... CommandLine`; `stop-proxy.ps1:55` same.
  Linux equivalents: `python3` + `setsid`/`nohup`, process inspection via `ps`/`/proc`.
- Registry level: the cron shell string hardcodes `-PythonExe "C:\Users\<user>\AppData\Local\Programs\Python\Python312\pythonw.exe"`;
  laptop registry needs `python3` (flag omitted) — and note the registry itself is `"machine": "Basalt-Ada"`,
  so the laptop needs its own `cron-registry.json`.
- This is Basalt-Ada local-LLM price-gate infrastructure; on the laptop the sensible action is to not register
  this cron (and the `token-spend-alert`/`deepseek` gate rows that depend on it), not to port it.

**A7 set-time-routed-model — BLOCKER (cron fails at param binding).**
- Module source `:138` `[string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\opencode\opencode.json')`.
  On Linux `$env:USERPROFILE` is undefined → `Join-Path $null` throws a param-binding error; cron invokes with
  only `-AtBoundary` (no `-ConfigPath`) → script dies at startup. Backslash child literal also produces a
  literal-backslash filename on Linux. Linux equivalent: `Join-Path $HOME '.config/opencode/opencode.json'`
  (config path shape `~/.config/opencode/opencode.json` is identical on Linux).
- Docs `:117,121` show `powershell -NoProfile ...` examples (doc-only).
- Legacy main-checkout copy `tools/model-schedule/set-time-routed-model.ps1:136` has the identical defect.

**A9 rules-token-audit — BLOCKER (crash unless `-LiveAgents` passed).**
- `:108` `[string]$LiveAgents = ''` default; `:158-159` when empty:
  `$LiveAgents = Join-Path $env:USERPROFILE '.config\opencode\AGENTS.md'` → `$env:USERPROFILE` null on Linux →
  binding error outside any try/catch → daily cron (0 9 * * *) dies. Backslash child literal also wrong on Linux.
  Linux equivalent: `Join-Path $HOME '.config/opencode/AGENTS.md'` (`:10,43` doc references are Windows-shaped too).
- Rest of script (gh, JSON, evidence writer) is portable; `[IO.Path]::GetFullPath` usage at `:155,161` is fine.

**A4 worker-rate-limit-check — FIX-NEEDED (minor).**
- Module source `:573` `$fallback = Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe'`.
  Primary resolution is `Get-Command opencode` (works on Linux); fallback only breaks when opencode is not on
  PATH. Linux equivalent: `Join-Path $HOME '.opencode/bin/opencode'`.
- Legacy main-checkout copy adds `:284` `$svcPath = Join-Path $env:USERPROFILE '.config\opencode' 'service.json'`
  (same pattern; service.json path is `~/.config/opencode/service.json` on Linux).

**A5 worker-model-availability-probe — FIX-NEEDED (minor).**
- `:273` same `opencode.exe` + `$env:USERPROFILE` fallback (primary `Get-Command opencode` at `:271` is portable).
- `:289-292` PS 5.1 native-arg quote-escaping is correctly guarded by `$PSVersionTable.PSEdition -eq 'Desktop'`
  → no action. `:72` doc reference `%USERPROFILE%\.opencode\bin\opencode.exe` (doc-only).

**A8 perry-fallback — FIX-NEEDED (paths only).**
- Module source already uses `$HOME` (`:140-141`: `Join-Path $HOME '.config\opencode\adapters\plan-fallback.json'`
  and `...opencode.json`) — cross-platform-aware, BUT the child literals keep backslashes → on Linux the joined
  path contains literal `\` chars → config not found → `:347-348` "config not found" error path. Fix: forward
  slashes (or `[IO.Path]::Combine`). `:114,118` `powershell -NoProfile` examples are doc-only.
- Legacy main-checkout copy `:99-100` contains a `schtasks /Create ...` deployment EXAMPLE (doc-only; the
  registry has already migrated this to an OpenCode shell cron) and `:116` `$env:USERPROFILE` default (superseded
  by the module version's `$HOME`).

**A10 token-spend-alert.py — OK.** Only platform touch: `:81` `db_path.replace("\\","/")` for the sqlite URI —
already separator-safe. Linux: `python3` invocation (registry shell says `python ...`; ensure `python`→`python3`
alias or update the registry row).

**A1/A3/A6/A11 — OK.** `docs-auto-refresh.ps1`, `orchestrator-fallback.ps1` (matches at `:111,115` are inside the
`.EXAMPLE` comment block), `grant-new-repo-access.ps1` (compat comment only), `stale-open-pr-watchdog.ps1`
(no matches). All use gh/git/JSON only.

**A12 hung-worker-scan-report.ps1 — N/A.** Not present in origin/main or any worktree (only docs + an unmerged
implementer-branch copy `tools/hung-worker-scanner.ps1`); `tools/hung-worker-scan-scheduler.ps1` (legacy task
fallback named in the registry note) also absent. Audit when the script lands; registry row is
`pending-orchestrator-registration` so nothing fires on the laptop until then.

---

## B. Live cron scripts — `C:\Users\<user>\AppData\Local\oc-factory-whip\` (host-local, not in repo)

| Script | Verdict | Evidence | Linux equivalent |
|--------|---------|----------|------------------|
| `harness-engine-refresh.ps1` | FIX-NEEDED | `:6-7` hardcoded `F:\...\origin-main` + `F:\...\oc-factory-whip` | parameterize; repo path under `$HOME`; logic is pure git (portable) |
| `ocp-pub.ps1` | FIX-NEEDED | `:3` `F:\Opencode Projects\laptop-handoff\tools\opencode-config-repo` | point at laptop clone of the config repo |
| `run-gc.ps1` | FIX-NEEDED | `:2` `C:\Users\<user>\AppData\Local\Programs\Python\Python312\python.exe`; `:3` `F:\...\tools\agent-session-gc.py`; `:4` `C:\...\gc.log` | `python3` from PATH; repo-relative tool path; log under `~/.local/state/...` |

Same family (not in the named scope, same pattern, for completeness): `opencode-config-publish.ps1:4` (F:\
laptop-handoff), `board-add-936.ps1:12-15` (F:\ + C:\AppData log), `create-worker-account.ps1:11,21`
(C:\AppData), `deepseek-gate\{set-gate,start-proxy,stop-proxy,watchdog}.ps1` (live copies of the A2 family).

---

## C. Live automation scripts firing now

| Script | Location | Verdict | Evidence | Linux equivalent |
|--------|----------|---------|----------|------------------|
| `.harness/scripts/status-digest.ps1` | main checkout only (NOT in origin/main) | FIX-NEEDED | `:12` `F:\...` default; `:17,27,88,106` backslash literals in `Join-Path` (`.harness\STATUS.md`, `.harness\tasks.json`, `.harness\journal.jsonl`, `opencode\merge-drain.log`) → literal-backslash filenames on Linux; `$env:TEMP` itself exists on pwsh/Linux | forward-slash or `[IO.Path]::Combine`; `$Project` param default → cwd/`$HOME` path |
| `.harness/scripts/factory-watchdog.ps1` | main checkout only | BLOCKER | `:30-31` `Get-CimInstance Win32_Processor`/`Win32_OperatingSystem` (core host check; try/catch degrades to a note, so the script survives but loses CPU/mem alerts); `:14` `F:\` default; `:64` TEMP backslash; `:78` embedded python `db = r"C:\Users\<user>\.local\share\opencode\opencode.db"`; `:92` `python -` | `/proc/stat` + `/proc/meminfo` (or `vmstat`/`free`); db → `os.path.expanduser('~/.local/share/opencode/opencode.db')` (same relative shape); `python3` |
| `.harness/scripts/stack-queue.ps1` | main checkout only | FIX-NEEDED | `:10` hardcoded `Get-Content 'F:\...\merge-drain-allow.json'` (no param) → on Linux `$allow=$null` → G7 allow-list logic degrades (all G7 PRs skipped, non-G7 still merges); `:11` TEMP backslash log | `$PSScriptRoot`-relative allow path; forward slashes |
| `.harness/scripts/merge-drain.ps1` (same family) | main checkout only | FIX-NEEDED (minor) | `:9-10` `Join-Path $env:TEMP 'opencode\merge-drain-state.json'` / `'merge-drain.log'` backslash literals | forward slashes |
| `tools/merge-queue.ps1` | repo (682 L, worktree==origin-main) | OK | no matches | — |
| `tools/swarm-idle-guard.ps1` | repo (470 L) | OK | `:135` `return 'powershell.exe'` reachable only when PS<6 (Windows-only host); on pwsh 7 `:130` `(Get-Process -Id $PID).Path` or `:134` `'pwsh'` — both resolve on Linux. `-ExecutionPolicy Bypass` arg is a harmless no-op there | — |
| `tools/orphan-process-cleanup.ps1` | repo (89 L) | BLOCKER | `:34,50,58` `Get-CimInstance Win32_Process` (core process-tree walk; Linux `Get-Process` lacks ParentProcessId/CommandLine); `:24,27` `$env:USERPROFILE` in param defaults → `Join-Path $null` binding error → script crashes at startup on Linux; `:29` deny list is Windows process names (`services.exe`, `csrss`, `wininit`, `explorer`, `WSearch`, `.exe` regexes); `:59` requires parent named `opencode-pty` (Windows host process; Linux pty naming differs) | `ps -eo pid,ppid,comm,args` or `/proc/<pid>/{stat,status,cmdline}`; `$HOME/.local/state/opencode/...`; Linux deny list (systemd, sshd, desktop session processes); verify pty parent naming |
| `tools/model-schedule/set-time-routed-model.ps1` | shim → A7 | BLOCKER | see A7 | see A7 |
| `tools/model-schedule/deepseek-peak-gate.ps1` | shim → module (no matches in module) | OK | tests file `deepseek-peak-gate-tests.ps1:358` mentions taskkill in a guard regex (test-only) | — |
| `tools/perry-fallback.ps1` | shim → A8 | FIX-NEEDED | see A8 | see A8 |
| `tools/worker-rate-limit-check.ps1` | shim → A4 | FIX-NEEDED | see A4 | see A4 |
| `tools/rules-token-audit.ps1` | repo (866 L) | BLOCKER | see A9 | see A9 |
| `tools/deepseek-gate/watchdog.ps1` | shim → A2 | BLOCKER (disable-or-port) | see A2 | see A2 |
| `tools/model-schedule/*` (rest) | — | — | `set-time-routed-model-tests.ps1:537` `$env:WINDIR\...\powershell.exe` — test-only, not scheduled; `sync-factory-live*.ps1` exist ONLY in the main checkout (host-local, `:44` `C:\Users\<user>\.config\opencode\factory-live` default) — not in origin/main, out of repo scope; fix if the laptop needs them | — |

---

## D. Summary

- **BLOCKER (fix or disable before laptop cutover):** `orphan-process-cleanup.ps1` (crash + CIM),
  `set-time-routed-model.ps1` (param-binding crash; cron fails), `rules-token-audit.ps1` (crash without
  `-LiveAgents`), `factory-watchdog.ps1` (CIM host check + hardcoded paths), `deepseek-gate` watchdog family
  (disable on laptop — Basalt-Ada-only infra; if ported: `pwsh` lookup + python3 + /proc).
- **FIX-NEEDED:** `worker-rate-limit-check.ps1` + `worker-model-availability-probe.ps1` (opencode.exe fallback
  only), `perry-fallback.ps1` (backslash child paths; already `$HOME`), `status-digest.ps1` / `stack-queue.ps1` /
  `merge-drain.ps1` (backslash path literals + `F:\` defaults/paths), AppData trio `harness-engine-refresh.ps1` /
  `ocp-pub.ps1` / `run-gc.ps1` (hardcoded host paths), cron-registry deepseek row (`-PythonExe pythonw.exe`).
- **OK (portable as-is):** `docs-auto-refresh.ps1`, `orchestrator-fallback.ps1`, `grant-new-repo-access.ps1`,
  `merge-queue.ps1`, `swarm-idle-guard.ps1`, `stale-open-pr-watchdog.ps1`, `deepseek-peak-gate.ps1`,
  `token-spend-alert.py` (ensure `python3`).
- **N/A:** `hung-worker-scan-report.ps1` (not implemented in origin/main yet).
- Cross-cutting fixes for the laptop: (1) `$env:USERPROFILE` → `$HOME` everywhere; (2) backslash literals in
  `Join-Path`/string paths → forward slashes or `[IO.Path]::Combine`; (3) `Get-CimInstance Win32_*` → `ps`/`/proc`;
  (4) `*.exe` lookups (`pwsh.exe`, `curl.exe`, `opencode.exe`, `pythonw.exe`) → extensionless Linux names;
  (5) `python` → `python3`; (6) per-machine `cron-registry.json` (registry says `"machine": "Basalt-Ada"`).
- No `Get-WmiObject`, COM (`New-Object -ComObject`), registry (`HKCU:`/`HKLM:`/`HKEY_`), `Get-Counter`,
  `PerformanceCounter`, `Register-ScheduledTask` (in code; `schtasks` appears only in perry-fallback docs),
  or `Set-TimeZone` constructs were found in any in-scope script.