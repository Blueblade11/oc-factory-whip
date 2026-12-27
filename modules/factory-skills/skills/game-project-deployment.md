---
name: game-project-deployment
description: "How the oc-factory-whip harness deploys game-project skills (game-design and godot) into a Godot or other game project. Use when onboarding a game project, refreshing its skills, or checking which game skills bootstrap installs."
tags: [game, godot, gamedev, deployment]
date: 2026-12-25
---

# Game-project skill deployment

The harness ships two third-party skills from `saschb2b/skills`
(https://github.com/saschb2b/skills) for **game projects**, alongside the
factory's own skills (`human-auth`, `secret-safe-diagnostics`, `xqc-swarm`):

| Skill | Role | Source snapshot | Install-time security advisory |
|---|---|---|---|
| `game-design` | Decides *what* to design and *why*: mechanics, balance, economies, loops, UX, critique, concept bundles | 2026-08-10 | Snyk Medium (3 issues) |
| `godot` | Writes the *engine* code: typed GDScript, scenes, nodes, resources, UI, physics, CLI workflow | Refreshed 2026-12-25 to **Godot 4.8** | Snyk Low |

Both are description-triggered: OpenCode activates them on design- or
Godot-touching work. Shipping them in `skills/` does **not** force them into
non-game projects' workflows; they simply become available when relevant.

## Deployment path

`tools/bootstrap.ps1` recursively copies every file under `skills/` into
`<LiveDir>/skills/` (C7/G7 note: `bootstrap.ps1` itself is a G7 path and is not
modified by this change). After a bootstrap, `skills/game-design/`,
`skills/godot/`, and this guide are present in the live global skills
directory. No separate game-project installer is required.

To verify a deployment:

```powershell
Get-ChildItem "$env:USERPROFILE\.config\opencode\skills\game-design\SKILL.md"
Get-ChildItem "$env:USERPROFILE\.config\opencode\skills\godot\SKILL.md"
```

For a project-local install (e.g. when using `npx skills@latest add`), the
target is `<project>\.agents\skills\`; the factory's canonical copies live in
`D:\oc-factory-whip\skills\`.

## Usage contract for game projects

1. **Check the project's Godot version first.** Read `project.godot` for
   `config/features` (for example `PackedStringArray("4.8", "Forward Plus")`).
   The `godot` skill is a dated snapshot: version-specific claims must be
   re-verified against official docs when a newer minor ships. Its
   `references/pitfalls.md` carries the 4.8 breaking changes and changed
   defaults; other reference files carry their own `Verified` lines.
2. **Run both skills together on design-touching engine work.**
   `game-design` decides the mechanic, balance, interface, or progression;
   `godot` implements it. Do not let one defer to the other.
3. **Follow the project's Godot window policy.** Headless remains the default
   for probe suites (`--headless`, `--check-only --script`, `--import`), with
   visible windows permitted only where the project's `AGENTS.md` allows them.
   State the current policy verbatim in sub-agent briefs.
4. **Review the Snyk Medium advisory on `game-design`** before treating its
   guidance or `/game-design wire` scaffolding as authoritative for a repo.

## Scope: when a project is a game project

A harness deployment is a **game project** when the target repo contains a
Godot `project.godot`, a Unity `ProjectSettings/ProjectVersion.txt`, an Unreal
`*.uproject`, or an equivalent game-engine manifest, or when its `prompt.txt` /
design brief describes a game. For those projects, Oscar should consult
`game-design` first on any design-touching change and `godot` for Godot engine
work. Non-game projects need no special action: the skills are present but
inactive unless their trigger conditions match.

## Maintenance

- Upstream source: `https://github.com/saschb2b/skills` (install with
  `npx skills@latest add saschb2b/skills --skill game-design` and
  `--skill godot`).
- When Godot ships a new minor, refresh `skills/godot/` against the official
  [migration guide](https://docs.godotengine.org/en/4.8/tutorials/migrating/upgrading_to_godot_4.8.html)
  and release notes, bump the `date` in `SKILL.md` frontmatter and the
  `**Verified YYYY-MM-DD**` line in each affected reference file, and keep
  volatile facts under version-tagged headings (see `skills/godot/MAINTENANCE.md`).
- Relative links in both bundles are checked with a markdown link sanity pass;
  keep all `references/` files intact when updating. Note that
  `game-design/references/concept/templates.md` contains relative links to
  concept-bundle files (`vision.md`, `pillars.md`, `loop.md`, etc.) that are
  **scaffolds created in the target project**, not files inside the skill
  bundle — those 14 links are expected to be unresolved within `skills/`.

## Cross-links

- Issue: `Blueblade11/oc-factory-whip#710` (board T540).
- `docs/workflow/project-onboarding.md` — existing-project onboarding and
  engine sync procedure.
- `tools/bootstrap.ps1` — deploys `skills/` recursively.