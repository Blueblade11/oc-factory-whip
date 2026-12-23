# Scope and configuration precedence (T318 / issue #374)

## 1. Precedence map

### 1.1 OpenCode config layers (runtime plane)

```
built-in defaults
  -> L1 global      C:\Users\Blu\.config\opencode\opencode.json          (user machine)
       -> L2 project    <repo>\opencode.json
            -> L3 workspace  <repo>\.opencode\opencode.jsonc (highest precedence)
```

L3 is highest precedence. L1 is the deployed copy of the repo template plus machine-local edits (INSTALLATION.md: repo is source, live is deployed copy, D-006).

### 1.2 Per-key ownership and winner

| Key | Declared in | Winner | Notes |
|---|---|---|---|
| `$schema`, `default_agent` | L1 only | L1 | identical in template |
| `model` | L1 | L1 | project-level model override removed (D-002) |
| `providers` | L1 | L1 | |
| `agents` | L1 | L1 | dispatch-time model selection writes defaults here |
| `plugins`, `compaction`, `experimental`, `tool_output`, `policies` | L1 | L1 | template cannot represent some |
| `permissions` | L1, L2 (and possibly L3) | L2 if arrays replace; L1+L2 if arrays concatenate | semantics unverified (SCA005) |
| `mcp` | L1, L2?, L3 | L3 | L3 disables `godot-ai` |

### 1.3 Harness plane (separate from OpenCode config)

| Store | Content | Role |
|---|---|---|
| `<project>\.harness\tasks.json` + `journal.jsonl` + `evidence\` | tasks, files claims, verification records | project-owned task state |
| `<project>\.harness\engine-pin` | one line version constraint | dispatch gate |
| `<project>\.harness\PROJECT.md` etc. | agent-authored project docs | preserved by design |
| central registry `.\orchestration\state\projects.json` | path + registeredAt only | discovery/update-safety list |
| `<project>\.factory\factory.json` | engine version/hashes, mode, globalRoot | install metadata |

Precedence: the pin constrains the live engine (refuse, never override); the registry is discovery only; `.factory/factory.json` records install metadata and does not override the live engine in linked mode.

## 2. Ownership matrix

| Layer | Owner | Edit policy |
|---|---|---|
| L1 global | user (machine owner) | user-owned; never committed |
| repo template (`config/` + `modules/factory-config/`) | G7 (human review) | protected; template is portable minimum |
| L2 project (`opencode.json`) | protected (project config) | frozen unless owner review + backup |
| L3 workspace (`.opencode/opencode.jsonc`) | highest precedence | workspace-local override |
| `.harness` | engine only | project-owned task state |
| `.factory/factory.json` | installer | install metadata |
| central registry | orchestrator | discovery only |

## 3. Audit workflow

Run the read-only audit:

```
pwsh -NoProfile -File tools/scope-config-audit.ps1
pwsh -NoProfile -File tools/scope-config-audit.ps1 -Json -OutputPath .harness/evidence\T318\report.json
```

Hermetic (fixture) run:

```
pwsh -NoProfile -File modules/factory-tools/tools/scope-config-audit-tests.ps1
```

The tool never modifies any input. Input SHA-256s are recorded and (in tests) verified unchanged. Exit codes: 0 no finding at/above -FailOn; 1 findings; 2 usage/IO error.

## 4. Finding IDs

| ID | Check | Default severity |
|---|---|---|
| SCA001 | layer missing, unreadable or invalid JSON | error |
| SCA002 | duplicate action|resource tuple inside one layer | warn |
| SCA003 | same action|resource with different effect across layers | error |
| SCA004 | global ask rule shadowed/lost under replace model | error |
| SCA005 | array-merge semantics unverified | warn |
| SCA006 | template copy mismatch | error |
| SCA007 | module-manifest hash mismatch after normalization | error |
| SCA008 | MCP server declared in >1 layer with differing content | warn |
| SCA009 | top-level key overridden with different value across layers | info |
| SCA010 | project layer declares model/providers | warn |
| SCA011 | engine-pin vs .factory/factory.json version mismatch | warn |
| SCA012 | registry entry points at missing directory | warn |
| SCA013 | docs claim differs from actual template | info |
| SCA014 | output would leak secret/path (redaction self-check) | error |
