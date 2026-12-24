# Security

Scope: the global OpenCode execution harness and its GitHub repository
(`Blueblade11/oc-factory-whip`, **public**). This document states what is
protected, how, and the rules that must never be broken.

## 1. Secrets handling

- **Never committed.** `.gitignore` excludes `service.json`, `*.pem`, `*.key`,
  `*.pfx`, `*.p12`, `id_rsa*`, `id_ed25519*`, `api-key*`, `*credentials*`,
  `.env*`. The initial commit was secret-scanned before push (no token/key
  patterns matched); only file *paths* to secrets appear in docs, never values.
- **API keys** are referenced by path, not value: `opencode.json` uses
  `{file:...api-key.txt}`. The Basalt-Ada key lives outside this repo.
- **Backups exclude credentials by default.** `tools/backup.ps1` omits secrets;
  `-IncludeSecrets` is opt-in, warns, and secrets should still travel
  out-of-band. See `BACKUP_AND_RECOVERY.md`.
- **GitHub token** (`gh`) is stored in the OS keyring with scopes
  `gist, read:org, repo, workflow`. It is never written to the repo.

## 2. Permission model (OpenCode)

The global config declares 39 `effect: ask` rules gating destructive and
sensitive operations (secret reads, `Remove-Item`/`rm`/`del`, `git push`,
`git reset --hard`, `git clean`, `git branch -D`, process/service kills,
`reg`, `setx`, `winget`, `Invoke-Expression`, `scp`, `ssh`, …). Nothing is
auto-allowed; a human approves each match. This is the primary safety net and
must not be loosened to "speed things up".

## 3. Worktree isolation as a safety boundary

Coding subagents (`implementer`, `general`, `build`) run in their own git
worktree + branch; the `opencode-worktrees` plugin refuses edits, shell
commands and git operations targeting the main checkout. This contains
parallel agents and protects the orchestrator's uncommitted work. It is
pattern-based (common reach-paths), not a sandbox - treat it as collision
avoidance plus a guardrail, not a security sandbox against a hostile agent.

Full threat model, protected vs. unprotected resources, phased hybrid path
(Phase 0-5), and the secret-injection standard: `docs/workflow/container-isolation.md`.

## 4. Inference-layer hard rules (Basalt-Ada)

- **Never terminate/restart the inference server processes.** Model changes go
  through the API only.
- One model resident at a time; never load a pack while another holds VRAM.
- Config (profile) changes require a controlled, coordinated server restart
  with a prior backup.
- Do not switch models mid-task for convenience.

## 5. Git safety

- No force-push and no overwriting existing remotes. The harness remote is
  **public** (since 2026-12-14, D-011; renamed `oc-factory-whip`, D-013);
  history is append-only in practice — contents are architecture/agent-prompts
  only, no secrets (pre-publish secret scan passed; see §1, §6).
- Destructive git operations stay behind the `ask` gate (§2).
- Operational state (`.harness/`, `orchestration/state/`, worktrees) is never
  committed; it is backed up with `tools/backup.ps1` instead.

## 6. Repository privacy

`oc-factory-whip` is **public** (since 2026-12-14, D-011) and must remain so. It contains internal
architecture, agent prompts and machine-layout examples (`config/AGENTS.md`
references `%USERPROFILE%\...` paths - documentation only, no secrets). Do not
fork it publicly or paste its contents into public issues. (The repo is already
public since D-011; the pre-rename "do not make it public" clause is superseded.)

## 7. Reporting a vulnerability

Open a **public** security advisory on the GitHub repo (Security → Advisories)
or contact the repository owner directly. Do not disclose in public issues.
Because this is a single-owner repo, there is no public bug-bounty
process; report privately and allow a fix before disclosure.

## 8. Supported versions

Security posture is described for OpenCode v2.5.1, git 2.56.x, and the pinned
`opencode-worktrees#v0.2.2`. Re-validate after any version bump (run
`tools/doctor.ps1 -SelfTest`).