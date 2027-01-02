# Container isolation for AI agents

Policy and design note for isolation boundaries around coding subagents
(implementer/general/build) and the secret-injection standard. Source of truth
for the investigation: `docs/reports`? no — the T461 investigation report
(`Blueblade11/oc-factory-whip#505`, task T461, 2026-12-24). This document
adopts recommendations 1 and 6 from that report (ADOPT). Companion: `SECURITY.md`
§3 (worktree isolation as a safety boundary) and `docs/workflow/credential-safe-diagnostics.md`.

## 0. Core statement

> **Worktrees are collision avoidance, not a sandbox.**

Git worktrees + branch-per-task protect the orchestrator's uncommitted work and
prevent parallel agents from clobbering each other's files. They do **not**
provide a security boundary against a hostile or misbehaving agent: there is no
filesystem, network, or credential isolation between workers. Treat worktree
isolation as collision avoidance plus a guardrail, never as a sandbox. See
`SECURITY.md` §3.

## 1. What IS protected today

| Control | What it does | Reference |
|---|---|---|
| Worktree-per-session collision avoidance | Each coding subagent gets its own git worktree + branch (`worktree-<agent>-<rand6>`); plugin refuses edits/shell/git ops targeting the main checkout | `SECURITY.md` §3; `docs/workflow` agent-orchestration |
| Branch-per-task + PR-only merges | Changes land via PR API only, never direct push to main | `docs/workflow/autonomous-merge-policy.md` (G1–G8) |
| G1–G8 merge gates | Change-control review gates before merge | `docs/workflow/autonomous-merge-policy.md` |
| T448 default-deny board isolation | Cross-project board mutation refused | harness task board |
| Agent budget (cap 20, child cap 2, depth 2) | Concurrency/depth accounting limits | `orchestration/state/agent-budget.json` |
| Defender real-time scanning | Malware detection on host | `docs/workflow/windows-defender-guidance.md` |
| OpenCode permission `ask` rules (39) | Human approval for destructive/sensitive shell ops | `SECURITY.md` §2 |
| Default-deny egress? | **No** — see §2 | — |

These are governance/review/accounting controls, not execution sandboxes.

## 2. What is NOT protected today (shared resources)

All workers run under the single Windows account `Blu` and share one kernel,
one NTFS namespace, and one set of host credentials. Specifically **not**
isolated:

- **Filesystem:** one NTFS namespace; worktrees are sibling directories under
  `D:\oc-factory-whip.worktrees\`. A worker can traverse/read any path the
  account can (subject only to the plugin's path patterns and OpenCode `ask`
  rules). No cross-worktree read denial today.
- **Network:** unrestricted egress as the host user; Basalt-Ada binds
  `0.0.0.0:8080`. No firewall allowlist for workers.
- **Credentials:** Basalt-Ada API key at
  `C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt`; `gh` tokens for
  `OscarOcHarness` and `Blueblade11` in the OS keyring (scopes include `repo`,
  `workflow`); SSH keys under `%USERPROFILE%\.ssh`. All workers can read the
  shared keyring/key file.
- **Harness state:** single `.harness/tasks.json` + `journal.jsonl` +
  `state.lock` per project, serialized by an exclusive OS file lock
  (`FileShare.None`, 10 s wait). `orchestration/state/agent-budget.json` is
  also shared single-writer state. Containers must not own this state.
- **GPU/inference:** one resident model (`qwen4-local`) on the host GPU; any
  container given GPU access would compete for the same VRAM.

Conclusion: a single compromised/misbehaving worker can read any worktree, any
credential the account holds, and reach any host the account can. Worktree
isolation does not prevent this.

## 3. Recommended phased hybrid path

Adopt the hybrid from the T461 report: OS-level scoping baseline for everyone,
container tier only for high-risk tasks.

### Phase 0 — Documentation (this task, T466/#592, T471/#597)

Record the threat model (§1–§2) and the secret-injection standard (§4) so the
limits are explicit and not overstated.

### Phase 1 — Credential scoping (Option 2, part 1)

Replace shared `gh` keyring auth for workers with fine-grained PATs scoped per
worker class/project; read-only deploy keys for clones; orchestrator-only read on
the Basalt key file; workers receive a scoped token via env/secret file (see §4).
Acceptance: a worker cannot push to an unassigned repo; key file unreadable to
worker account; documented rotation.

### Phase 2 — Worktree ACLs + Job Objects (Option 2, part 2)

Provision a dedicated worker account (or at least a separate logon), apply NTFS
ACLs denying cross-worktree reads, launch workers under that account with a
Windows Job Object capping CPU/memory. Acceptance: cross-worktree read denied;
cap enforced under load; no regression in dispatch throughput.

### Phase 3 — Egress rules

Windows Firewall allowlist for worker processes: Basalt host API, GitHub,
approved package registries; deny-by-default otherwise. Acceptance: package
install works; arbitrary outbound blocked; documented exceptions.

### Phase 4 — Container tier (Option 1, scoped) — high-risk tasks only

Prerequisite: Docker Desktop + WSL2 backend (a required factory prerequisite; see
`INSTALLATION.md` §1.1 and `DEPENDENCIES.md`). Admin-gated, owner-approved.

Install WSL2 distro + Docker Desktop (admin-gated, owner-approved). Build a
pinned, minimal image from a repo Dockerfile, bind-mount only the target
worktree + a secret file, no socket/privileged/GPU, resource caps, disposable
lifecycle. Route only high-risk tasks into it. Constraints:

- **<= 4 concurrent containerized tasks.**
- **No GPU passthrough** — Basalt-Ada remains the sole GPU tenant.
- **No Docker socket mount, no privileged mode, no host PID/network namespace
  sharing.**
- Mounts limited to the target worktree (+ explicit minimal data volume); never
  the host home, `.ssh`, keyring, or other projects' `.git`.
- Non-root user inside the container; read-only root filesystem where feasible;
  tmpfs for scratch.
- Resource caps: CPU quota + memory limit per container.
- Pinned image digests; scan images; no `latest` tags.
- Disposable: source of truth is Git; uncommitted work must not live only in a
  container.

Acceptance: PoC runs one high-risk task end-to-end (clone → edit → test → PR)
inside the container; host state intact; cleanup leaves no residue; measured
overhead within budget.

### Phase 5 — Factory integration (if PoC passes)

Add dispatch routing by task risk tier, container lifecycle commands
(start/attach/stop/rebuild), state tracking in `.harness/` (container id, image
digest, mount), and cleanup/reaping. Keep harness state on the host; containers
are execution backends, not state owners. Verification runs in the same backend
as implementation for containerized tasks.

### High-risk task routing (automatic)

Tasks touching G7 paths (`.github/**`, bootstrap/backup/restore/doctor,
`config/opencode.json.template`, `agents/**`), untrusted/external repos, or
installing third-party tooling run in an isolated backend (container once
available; until then, the dedicated worker account + ACLs from Phase 2).

## 4. Secret-injection standard

### 4.1 Core rule

Secrets are injected **at runtime only** — via a read-only file or environment
variable available to the process at run time. They are **never**:

- baked into image layers (Dockerfile `ENV`/`COPY` of a secret file),
- passed on command-line arguments (visible in process listings / shell history),
- written into the repository, logs, issues, commits, or evidence.

This applies to both the current worktree flow and the future container tier.

### 4.2 Redaction

All secret handling follows `docs/workflow/credential-safe-diagnostics.md`
exactly:

- Never emit credential values (API keys, passwords, tokens, cookies, private
  keys, connection strings) in responses, terminal output, logs, issues, commits,
  or evidence.
- No complete dumps of credential-bearing files; no raw environment dumps; no
  raw process command lines containing inline secret args; no printing a
  credential to prove it was loaded.
- Safe alternatives: structured inspection returning only approved non-secret
  fields (`Redact-SecretObject`); verify credentials via authenticated request
  success/failure (HTTP 200 vs 401), never print the value; verify key-file
  presence/length/hash without printing contents; redact before
  logging/forwarding/persisting (`Redact-SecretText`,
  `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`).
- Helper: `tools/secret-redaction.ps1`; tests: `tools/secret-redaction-tests.ps1`.
- Redaction failure = verification failure.

### 4.3 Current worktree flow

- The Basalt-Ada API key file (`C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt`)
  is readable **only by the orchestrator account**; workers must not be able to
  read it.
- Workers receive a **scoped token via env** (e.g. `BASALT_API_KEY` set in the
  worker's process environment by the launcher, sourced from a scoped value, not
  the raw shared key file). Until Phase 1 lands, the shared key is the only key
  and must still not be printed or logged.
- `gh` authentication for workers moves to per-worker-class fine-grained PATs
  (repo-scoped, short-lived) and read-only deploy keys for clones; the shared
  OS keyring login is orchestrator-only.
- Workers never receive the orchestrator's `gh` token or the Basalt key file
  path with read access.

### 4.4 Future container tier

- Secret files are mounted **read-only** into the container, e.g.
  `/run/secrets/basalt_api_key`, and read by the process at startup. They are
  never copied into the image.
- Environment variables sourced from a host-side secret store are acceptable
  only when the value is not echoed in logs or process listings; prefer the
  read-only file mount.
- The container's root filesystem should be read-only where feasible; secrets
  live under a tmpfs/secret mount, not in the image or in `/etc`.
- Containers tolerate HTTP 401 on key rotation and surface it; they must not
  retry-loop. Basalt-Ada key rotation requires a controlled restart; containers
  re-read the mounted secret on restart.
- Redaction rules (§4.2) apply inside the container exactly as on the host:
  no secret values in container logs or evidence.

### 4.5 Verification

Verify credentials by authenticated request success/failure, never by printing
them. Redaction failure = verification failure. See
`docs/workflow/credential-safe-diagnostics.md`.

## 5. Cross-references

- `SECURITY.md` §3 — worktree isolation as a safety boundary (pointer: full
  threat model and phased path live here).
- `docs/workflow/credential-safe-diagnostics.md` — redaction rules (§4.2).
- T461 investigation report (`Blueblade11/oc-factory-whip#505`): current state
  (§1), threat model + minimum baseline (§6), recommendations (§9).
- `docs/workflow/windows-defender-guidance.md` — AV posture for any new runtime.

## 6. Non-goals / rejected

- Wholesale migration of all workers/projects to per-project containers.
- Windows containers (process/Hyper-V isolation) on this Home host.
- Granting containers the Docker socket or privileged host access.
- GPU passthrough to agent containers.
- Moving Basalt-Ada into a container as part of this work.
- Disabling or excluding Defender broadly to "make containers fast."
- Treating worktrees as a security sandbox.
