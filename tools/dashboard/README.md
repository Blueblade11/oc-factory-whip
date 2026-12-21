# Architecture Dashboard

Theming: light mode default, dark via header toggle persisted in localStorage (dashboard-theme). Overview includes a component-map SVG diagram. (D001 / issue #310)

An interactive, fully offline HTML dashboard for exploring the `oc-factory-whip`
architecture with **live task-board data served from disk**. All static content
is derived from the repository's `ARCHITECTURE.md`; the only dynamic inputs are
three read-only local JSON endpoints.

## Launch

From the repository root:

```powershell
pwsh tools/dashboard/launch.ps1
```

or with Windows PowerShell 5.1:

```powershell
powershell -ExecutionPolicy Bypass -File tools/dashboard/launch.ps1
```

The launcher prints the bound URL (e.g. `http://127.0.0.1:51234/`) and opens it
in your default browser unless `-NoBrowser` is given. Press **Ctrl+C** to stop;
the listener is closed in a `finally` block.

### Options

| Option | Default | Meaning |
|---|---|---|
| `-Port <n>` | `0` (auto-pick a free port) | Bind to a specific localhost port. |
| `-NoBrowser` | off | Do not open the browser automatically. |
| `-SmokeTest` | off | Start the server, probe every endpoint with `Invoke-WebRequest`, print status + JSON validity, then shut down and exit (`0` = all passed). No browser is opened and no server is left running. |
| `-RepoRoot <path>` | `$PSScriptRoot\..\..` | Repository root to inspect. |
| `-BoardPath <path>` | `<RepoRoot>\.harness\tasks.json` | Harness task board to read. |

Example smoke test (this is how automated verification runs without leaving a
server behind):

```powershell
pwsh tools/dashboard/launch.ps1 -SmokeTest
```

The `.ps1` is saved as UTF-8 **with BOM** per repo convention and uses only
PowerShell 5.1-compatible syntax (no ternary, no `??`, no pwsh-only cmdlets).

## Endpoints

All are served from `http://127.0.0.1:<port>/` and are **read-only**:

| Path | Content |
|---|---|
| `/` | `index.html` (`text/html; charset=utf-8`) |
| `/app.js`, `/style.css`, `/architecture-data.js` | Local static assets |
| `/api/tasks` | Compact board: `{ updatedAt, counts: {status: n}, tasks: [{id,title,status,priority,agent,deps,attempts}] }` |
| `/api/agents` | Array parsed from `<RepoRoot>/modules/factory-agents/agents/*.md` frontmatter (`name`, `description`, `model`, `mode`, plus `source`), falling back to legacy `<RepoRoot>/agents/*.md` only when the module directory is absent or empty; `[]` when both are absent |
| `/api/repo` | Top-level / legacy top-level `agents/` / `tools/` entries (`name`, `isDirectory`) plus git HEAD short-SHA when available |

If `.harness/tasks.json` is missing or corrupt, `/api/tasks` returns
`{"error":"..."}` with HTTP 200 and a valid shape; the server keeps running and
the **Task Board** tab shows a `board unavailable: <error>` banner while every
other tab stays usable.

## Tabs

1. **Overview** — clickable map of the 7 components in `ARCHITECTURE.md` §1 plus
   GitHub/gh integration status; each reveals path, role and key facts.
2. **Agents & Orchestration** — roster cards (orchestrator/Oscar primary,
   implementer, verifier, documenter, explore, general, plan/Perry on
   `opencode-go/deepseek-v4.1-flash`), isolation scope, subagent depth 1 and the
   dispatch-time model chain. Live `/api/agents` data is merged with an embedded
   fallback so the tab works offline.
3. **Workflows** — interactive step chains for the development and git/worktree
   workflows (§3).
4. **Task Lifecycle** — state machine Pending → Ready → Assigned → InProgress →
   AwaitingVerification → Verified → Completed, side states Blocked/Failed and
   the reopen path; click a state for entry conditions and engine rules.
5. **Task Board (LIVE)** — status counts, searchable/filterable task table,
   expandable rows (deps; acceptance/verification when present in the payload)
   and a Refresh button.
6. **Model Routing** — single-resident-model constraint, routing chain, Perry
   exception/fallback, llama-swap exclusivity and throughput implications (§8).
7. **Repo Boundaries** — category A/B/C/D table (§9) plus a live repo snapshot.
8. **Known Gaps** — §10 items as clickable cards.

Static architecture content lives in `architecture-data.js` as `ARCH_DATA`; edit
that object to update the dashboard without touching the UI code. No CDNs,
npm/pip packages or external assets — everything is local.

## Read-only guarantee

The launcher never kills processes, never contacts Basalt-Ada (`127.0.0.1:8080`)
or any inference server, and never writes to the repository. It only binds its
own localhost `HttpListener`, reads files, and (unless `-NoBrowser`) opens its
own URL in a browser.

## Troubleshooting

- **Port in use** — omit `-Port` (default `0` auto-picks a free port) or pass a
  different value. The auto-pick uses a short-lived loopback probe; the
  listener binds only to `127.0.0.1`, so no admin/URL-ACL is required.
- **Board missing / "board unavailable"** — the board is gitignored and may not
  exist in a fresh checkout. The dashboard stays fully usable; run the harness
  to create tasks, or pass `-BoardPath` pointing at an existing board.
- **Browser does not open** — use `-NoBrowser` and open the printed URL
  manually; a warning is printed if `Start-Process` fails.
- **No live agents/repo data** — the endpoints return graceful empty/error
  shapes; the embedded fallback roster and static sections still render.

## Files

- `launch.ps1` — PowerShell HTTP launcher (PS 5.1 + pwsh 7)
- `index.html` — dashboard shell
- `style.css` - light default theme with dark override via data-theme
- `architecture-data.js` — static structured architecture model (`ARCH_DATA`)
- `app.js` — vanilla JS rendering and API integration
