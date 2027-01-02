# Linux cron port (T1175 / #1326)

Port of the harness cron registry to a Linux host. Two runners are supported:
**systemd (default)** and a **crontab managed block** (alternative). Both invoke
the same runner `tools/cron/cron-run.ps1`.

## Layout

- `tools/cron/cron-export.ps1` — reads `config/cron-registry.json`, emits units.
- `tools/cron/cron-run.ps1` — runs one registry entry by `-Name`.
- `tools/cron/cron-single-instance.ps1` — overlap guard (dot-sourced by runner).
- Export output: `.harness/cron-export/` (manifest.json + units/block).
- Runtime state: `.harness/cron-state/<name>.json`, logs `.harness/logs/<name>.log`.

## Unit naming

`oc-factory-<name>.service` / `oc-factory-<name>.timer` (name = registry entry name).

## Timezone

Host laptop TZ is fixed at `America/Vancouver` (UTC-8, no DST). Registry times are
UTC. systemd timers use `OnCalendar=... UTC`-suffixed expressions (UTC). The
crontab alternative converts UTC to the host offset (`-TzOffsetMinutes`, default
host UTC offset).

## Install (systemd)

```sh
cd <repo> && pwsh -NoProfile -File tools/cron/cron-export.ps1 -Format systemd -Install
sudo loginctl enable-linger "$USER"
```

## Install (cron alternative)

```sh
cd <repo> && pwsh -NoProfile -File tools/cron/cron-export.ps1 -Format cron -Install
```

systemd and crontab are mutually exclusive: installing one refuses if the other
is already installed.

## Status and logs

- State: `.harness/cron-state/<name>.json` (`status`: ok/failed/timeout/skipped-overlap).
- Logs: `.harness/logs/<name>.log` (rotated to `.log.1` over MaxLogBytes).

## Windows bridge

The registry commands are Windows-oriented; entries referencing `C:\`, `pythonw.exe`
or `AppData` are skipped as non-portable. Portable entries only are exported.