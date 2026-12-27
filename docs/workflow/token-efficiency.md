# Token efficiency: budget rules, config caps, drift check and spend alert (T918 / #835)

Source: T916 token-spend audit (issue #833, `.harness/evidence/T916/audit-report.md`),
recommendations **R1** (lower effective context ceiling + earlier compaction)
and **R3** (tighter tool-output truncation). This page records the settings,
the live-config edits the orchestrator applies, and the zero-token safeguards.

## 1. Budget contract

| Setting | Before (live 2026-12-26) | After (repo template) |
| --- | --- | --- |
| `compaction.buffer` | `"30%"` | `"10%"` |
| `compaction.keep.tokens` | `15000` | `8000` |
| `tool_output.max_lines` | `400` | `150` |
| `tool_output.max_bytes` | `20480` | `8192` |
| paid-model `limit.context` | 1M (provider default) | `180000` (live edit, below) |

Why:

- 48h audit: 1,414 paid calls at >=200k prompt cost $9.25 (48.4% of spend);
  30% buffer + 1M limits + 15k keep let paid prompts grow to 200-600k.
- Tool outputs were 35.3% of prompt tokens (55x amplification); 367 outputs
  exceeded 20KB in 48h, and `read` outputs still exceeded the 20,480-byte cap.

Effective ceiling after the change: a 180k model context with a 10% buffer
auto-compacts near **~162k** prompt tokens and keeps ~8k recent tokens.

Invariant (T938 / #868): for any model entry declaring `limit.context`,
`limit.input` and `limit.output`, `input + output <= context`. Capped paid
entries therefore set `input = context - output` (180000 - 16384 = 163616).
The 180k ceiling itself is unchanged (compaction trigger ~162k, keep 8k).
The live config edit to apply this (input 172032 -> 163616 on the three
capped models) needs owner approval and is NOT applied by this change.

The repo template (`config/opencode.json.template`, mirrored byte-identically
at `modules/factory-config/template/opencode.json.template`) carries the
tightened `compaction` and `tool_output` blocks. It stays provider-neutral, so
the paid-model context cap is a **live** config edit, not a template key.
**G7 flag:** `config/opencode.json.template` is owner-controlled; this change
was authorised by T918.files and awaits owner review before merge.

## 2. Live `opencode.json` edits (orchestrator-side; not applied by T918)

Apply to `C:\Users\Blu\.config\opencode\opencode.json` after backing it up
(e.g. `opencode.json.bak-YYYYMMDD`) and with owner-coordinated restart:

1. Compaction block - `buffer` `"30%"` -> `"10%"`, `keep.tokens` `15000` -> `8000`:

   ```json
   "compaction": {
     "auto": true,
     "background": true,
     "buffer": "10%",
     "keep": { "tokens": 8000 }
   }
   ```

2. Tool-output caps - replace the existing block:

   ```json
   "tool_output": {
     "max_lines": 150,
     "max_bytes": 8192
   }
   ```

3. Paid-model context cap - add `limit.context = 180000` for every paid model
   pin. Models without an explicit `providers.<id>.models.<id>` block (e.g.
   discovered models) need the minimal explicit entry:

   ```json
   "providers": {
     "commandcode": {
       "models": {
         "z-ai/glm-5.3-flash": { "limit": { "context": 180000, "input": 163616, "output": 16384 } },
         "deepseek/deepseek-v4.1-flash": { "limit": { "context": 180000, "output": 16384 } }
       }
     },
     "vercel": {
       "models": {
         "deepseek/deepseek-v4.1-flash-1214": { "limit": { "context": 180000, "input": 163616, "output": 16384 } }
       }
     }
   }
   ```

   Keep free/local models (basalt, llama-local, opencode-go free models) at
   their existing limits. After restart, validate the JSON and confirm the
   effective context in a new session (prompt should compact near ~162k, not
   200k+). If the provider schema rejects a minimal entry, set only
   `limit.context` on the existing model block instead. This edit is
   documented, **not verified live**, by T918.

4. Verify with the drift check (section 3) and confirm the live readback shows
   the new values. Roll back by restoring the backup and restarting.

### Read-tool cap caveat

`tool_output` truncation is enforced by the OpenCode runtime for shell/tool
output, but the audit observed `read` results above `max_bytes` (up to ~61KB).
Repo-side there is no runtime hook to change the built-in `read` tool, so the
fix is two-part:

- the lowered `max_bytes: 8192` / `max_lines: 150` applies to tools that honour
  the cap, and every over-cap output (including `read`) is now reported by the
  daily alert (`tool_outputs_over_cap_by`). The alert reads the live tool state
  schema (`state.content` as a list of `{type,text}` blocks, joined and sized
  in UTF-8 bytes) and falls back to `state.output` for older rows;
- agents must page large files with `read` `offset`/`limit` (80-120 lines) or
  `grep`/`Select-Object -First`, and never `cat` whole `harness.ps1`,
  `harness/README.md` or `tasks.json`. If over-cap `read` outputs persist
  after the rollout, the orchestrator should file an OpenCode runtime issue
  (outside this repo).

## 3. Config-drift check (zero tokens)

`tools/token-budget-drift-check.ps1` asserts the budget contract
(`buffer <= 10%`, `keep.tokens <= 8000`, `max_bytes <= 8192`,
`max_lines <= 150`) and the model-limit invariant
(`input + output <= context` for any entry declaring all three) on the repo
template and, when present, the live config.

```powershell
pwsh -NoProfile -File tools/token-budget-drift-check.ps1            # template + live
pwsh -NoProfile -File tools/token-budget-drift-check.ps1 -SkipLive  # hermetic/CI
pwsh -NoProfile -File tools/token-budget-drift-check.ps1 -Json
```

Exit codes: `0` CLEAN, `1` DRIFT (a setting is looser than the contract or a
required live config is missing under `-RequireLive`), `2` usage/read error.
A missing live config is skipped unless `-RequireLive` is passed. Tests:
`tools/token-budget-drift-check-tests.ps1` (hermetic TEMP fixtures).

## 4. Daily p90 prompt / spend alert (zero tokens)

`tools/token-spend-alert.py` reads the OpenCode SQLite DB **read-only** and
reports the trailing 24h window: calls, paid calls, cost, prompt p50/p90/max,
calls >=200k prompt, cache-hit rate, and tool outputs above the cap.

```powershell
python tools/token-spend-alert.py                 # human summary
python tools/token-spend-alert.py --json          # machine-readable
```

Alerts (exit `1`): `prompt p90 > 150000`, window cost `> $5.00`, or cache-hit
`< 85%` (when calls exist). Exit `0` OK, `2` DB/usage error. Threshold flags:
`--p90-threshold`, `--cost-threshold`, `--cache-hit-threshold`,
`--hours`, `--tool-bytes-threshold`. Tests:
`python tools/token-spend-alert-tests.py` (fixture DBs in TEMP).

### Automation registration (orchestrator-side)

The `token-spend-alert` entry in `config/cron-registry.json` is pending
registration (`id: null`); create the shell cron via
`tools.automation.create` / Code Mode after merge, daily UTC, no model:

```
cron: 0 6 * * *
shell: python tools/token-spend-alert.py --json --quiet
```

Record the returned automation id in the registry and run
`tools/migrate-scheduled-tasks-to-crons.ps1 -Audit` to confirm. The alert is
pure sqlite + stdlib Python: zero model tokens, no network.

## 5. Budget rules (agents)

- Follow the AGENTS.md token rules: short briefs (<1.5K chars), redirect test
  output to `$env:TEMP` and print only tail/summary, baseline once / fix /
  final once, no in-turn gate polling (`dispatch-gate-watch.ps1` instead).
- Prefer `grep`/`glob` + paged `read` over whole-file reads; batch independent
  tool calls in one turn.
- Rotate long-lived sessions; do not keep a 1,000+ call session for days
  (mega-sessions drive most prompt tokens).
- Never switch model/variant mid-session without need (148 switches in 48h
  invalidated prompt caches).

## 6. Related

- `docs/workflow/compaction-cost-routing.md` - earlier compaction research (superseded buffer value here).
- `docs/workflow/cost-practices.md` - tool-call batching and cache warmth.
- `docs/workflow/context-budget.md` - always-loaded file byte budgets.
- `docs/workflow/cron-registry.md`, `config/cron-registry.json` - cron inventory.
