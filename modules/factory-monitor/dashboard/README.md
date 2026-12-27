# Factory Monitor Dashboard

Read-only local HTTP dashboard for the oc-factory-whip factory architecture.

Run:
  pwsh modules/factory-monitor/dashboard/launch.ps1 -SmokeTest

Endpoints: /, /app.js, /style.css, /api/tasks, /api/agents, /api/repo, /api/architecture

Default board: D:\oc-factory-whip\.harness\tasks.json (overridable via -BoardPath/-RepoRoot).
No CDN/external assets; vanilla ES5; offline.