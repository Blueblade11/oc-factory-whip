# Agent definition sync: canonical source and drift check (T417 / issue #524)

Status: 2026-12-23. **D524 resolved (owner decision: option A, repo canonical /
live mirror)** — journalled on T417; see the Decision section at the end.
The read-only drift check enforces visibility without automatic sync.

## The rule (D524)

**Version-controlled repository artifacts are canonical. The live user config is
a deployed, host-specific mirror - never the source of truth.**

| Artifact | Canonical (repo) | Deployed (host) | Notes |
|---|---|---|---|
| Resident prompt | `config/AGENTS.md` | `C:\Users\<user>\.config\opencode\AGENTS.md` | Shipped file must stay portable; host identity enters only at deploy. |
| Full rule reference | `skills/harness-rules/SKILL.md` | `<live>\skills\harness-rules\SKILL.md` | On-demand skill; part of the canonical rule set. |
| Agent role definitions | `modules/factory-agents/agents/*.md` | `<live>\agents\*.md` | G7 path: explicit human review/merge. |
| Policies and procedures | `docs/workflow/*.md` | - | Portable where possible. |

`harness-rules` is deliberately part of the canonical rule set: **the resident
`AGENTS.md` may be trimmed, but a rule may never be silently lost.** A rule that
leaves the resident prompt must already exist in the skill (or a canonical doc)
in the same change.

Host-specific values (local server URL, API-key path, repo root, provider/model
ids, home directory) belong to the host overlay - the live config or the host
profile. They are allowed in the live mirror and are normalized away by the
drift check. They must not be added to the shipped `config/AGENTS.md`.

## Sync procedure

1. **Edit canonical first.** Never patch a rule only in the live file.
2. **Deploy the mirror.** Module-managed files:
   ```powershell
   pwsh tools/factory.ps1 update -Scope global -Module <module> -From . -Check   # read-only delta
   pwsh tools/factory.ps1 update -Scope global -Module <module> -From .           # apply
   ```
   User-authored skills (no module manifest entry, e.g. `harness-rules`): copy
   the file by hand after a backup - nothing overwrites live config
   automatically.
   > **Hazard:** the `factory-config` module maps `config/AGENTS.md` to the live
   > `AGENTS.md`. On a host with a customized resident prompt, a module update
   > would replace it. Back up the live file (`AGENTS.md.bak-YYYYMMDD-HHmmss`),
   > run the update, then re-apply the host overlay and re-run the drift check.
3. **Check for drift.**
   ```powershell
   pwsh -NoProfile -File tools/agent-definition-sync.ps1 -Check
   ```
   Exit codes: `0` no errors (warnings allowed), `1` drift/finding,
   `2` usage/IO error. The tool is strictly read-only - it never copies or
   overwrites anything.
4. **Record** the sync (harness journal event or task notes) with the check
   result.

## Trimming the resident prompt

1. Move the rule into `skills/harness-rules/SKILL.md` (or the relevant
   `docs/workflow/*.md`) first.
2. Trim it from the resident prompt.
3. Run the drift check: the `R-*` rule markers must stay green, and the
   resident size cap must hold.
4. Deploy the skill and the prompt together.

Do not delete a rule outright, and do not move a rule from the skill into the
resident prompt as a way to make a diff disappear.

## The drift check

`tools/agent-definition-sync.ps1` compares the canonical pair
(`config/AGENTS.md` + `skills/harness-rules/SKILL.md`) with the live pair
(`<live>\AGENTS.md` + `<live>\skills\harness-rules\SKILL.md`).

| Check | What it enforces |
|---|---|
| `resident-cap` | Live `AGENTS.md` <= `-MaxResidentBytes` (default 6000; `0` disables). |
| `shipped-portability` | `config/AGENTS.md` has no drive paths, local server URLs or provider/model ids. |
| `rule-markers` | Each `R-*` invariant exists in the canonical set **and** in the live set. Advisory markers only warn while the canonical set is completed. |
| `agents-diff` | Normalized line diff. A live-only line is drift unless it is host-specific or its tokens are covered by the canonical rule set. Canonical-only lines are a warning (resident prompt may omit what the skill carries). |
| `skill-parity` | Normalized line parity for the `harness-rules` skill: one-sided lines are drift (host-specific live lines excepted). |

Useful options: `-RepoRoot`, `-LiveRoot`, `-MaxResidentBytes`,
`-CoverageThreshold`, `-MaxDiffLines`, `-Json`. Defaults read this checkout and
`%USERPROFILE%\.config\opencode`.

The `R-*` marker list is the explicit no-silent-loss baseline (stop-all,
shift-left, dispatch gate, model select, independent verifier, G1-G8, PR merge
API, owner decisions, harness-rules, worktree isolation, issue-first,
credential safety, board state, verification stages, server safety). Extend it
when a rule becomes canonical; never remove an entry just to make the check
pass.

Known warnings (advisory, non-blocking):

- `AGENTS-SHIPPED-ONLY`: canonical portable `config/AGENTS.md` carries rules
  that the slim host-prompt mirror offloads to the `harness-rules` skill.
  Expected under D524 (T411/#518 landed the slim canonical form).
- `R-MERGE-ADMISSION`: resolved — canonical `skills/harness-rules/SKILL.md`
  now contains the marker; no warning on current `-Check`.

Limitations: line/token comparison is a heuristic (wording changes can mask
semantic change), and the check compares artifacts, not agent behaviour. It
does not replace review of the actual rule text.

Tests:
```powershell
pwsh -NoProfile -File tools/agent-definition-sync-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools/agent-definition-sync-tests.ps1
```

## Decision D524 (#524) — RESOLVED 2026-12-23

Owner selected **A) Repo canonical, live mirror**. Journalled on T417.
Result: version-controlled repo is canonical; live user config is the deployed
host mirror; read-only `tools/agent-definition-sync.ps1 -Check` detects drift;
no automatic sync in either direction; `skills/harness-rules/SKILL.md` is the
accepted canonical baseline.

### Recorded decision prompt

- id: D524
- context: Rules live in both `D:\oc-factory-whip` (versioned) and
  `C:\Users\<user>\.config\opencode` (live). Without a declared source, edits made
  live are lost on the next deploy, and repo edits never reach the running
  orchestrator.
- question: Which location is the canonical source of agent definitions and
  rules?
- options:
  - A) **Repo canonical, live mirror (recommended)** - `config/AGENTS.md` +
    `skills/harness-rules/SKILL.md` + `modules/factory-agents/agents/*.md` are
    canonical; live is deployed. Rationale: review, history, backup, PR gates,
    and it makes silent rule loss detectable.
  - B) Live canonical, periodic repo snapshot - fastest for incident edits, but
    the repo becomes a lagging copy and drift is only found after the fact.
  - C) Split - host-specific values canonical live; rules canonical in repo -
    precise, but needs a render/merge step to keep the resident prompt coherent.
- if-no-answer: keep the read-only drift check as the gate; no automatic sync in
  either direction; the current snapshot at `skills/harness-rules/SKILL.md`
  stays the accepted baseline.
