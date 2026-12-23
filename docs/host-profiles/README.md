# Host Profiles (opt-in)

Host profiles are **not** shipped as factory-config defaults. The factory-config
module installs only generic, provider-agnostic config (`AGENTS.md`,
`profile.schema.json`, `opencode.json.template`). A host profile supplies
host-specific inference identity (provider, model, endpoint, key path, local
tool paths) and is applied only by explicit opt-in on that host.

This keeps the shipped harness deployable to new projects without assuming any
single local inference stack (no provider, model, endpoint, port, key path, or
user path in shipped defaults).

## Basalt-Ada host profile (legacy-basalt)

The Basalt-Ada host profile lives at:

- `config/profiles/legacy-basalt.json` (repo-root host config copy; used by
  profile render/golden tests and kept in sync with this host)

It is **not** installed by `tools/factory-modules.ps1 install` / bootstrap
factory-config module deployment. Installing `factory-config` onto a new project
installs no host-specific profile.

### Explicit opt-in install (Basalt-Ada host only)

To apply this host profile on a Basalt-Ada machine, copy it into the target
config location explicitly (do not treat it as a default):

```powershell
# Example: copy the host profile into a project's factory profile dir (opt-in)
$src = "config/profiles/legacy-basalt.json"
$dst = "<project>/orchestration/factory/profiles/legacy-basalt.json"
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
Copy-Item -LiteralPath $src -Destination $dst -Force
```

Then render/merge it explicitly with the profile renderer/bootstrap:

```powershell
# Dry-run render (supply machine-specific vars as needed; unresolved tokens fail closed)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/bootstrap.ps1 `
  -DryRun -Profile config/profiles/legacy-basalt.json
```

Notes:
- The profile schema (`orchestration/factory/profile.schema.json`, shipped by
  factory-config) validates the profile structure; it remains generic.
- `config/profiles/legacy-basalt.json` is a host-specific opt-in artifact, not a
  shipped default. New projects must not depend on it being present after
  factory-config install.
- For other hosts/stacks, author a new host profile (validated against the same
  schema) and apply it explicitly; do not add host identity to shipped defaults.
