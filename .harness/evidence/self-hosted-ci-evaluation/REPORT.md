# T1144 (#1207) - deterministic evaluation: moving oc-factory-whip CI to WSL2 self-hosted runners

- **Task:** T1144 / issue #1207 (origin: KB note `E:\KnowledgeBase\agent-orchestration\004-leeschmidt-selfhosted-ci.md`, read-only)
- **Worktree / branch:** `F:\Opencode Projects\oc-factory-whip.worktrees\general-9otqmg` / `worktree-general-9otqmg`
- **Base:** `origin/main` @ `abe22efb`
- **Date:** 2026-12-31 (host/API probes read-only)
- **Scope:** deterministic evaluation only. No runner registered, no `.github/workflows/ci.yml` change, no repo/workflow setting change, no secret access, no Defender change, no push/PR/comment.
- **Verdict:** **NO-GO** for moving CI to WSL2 self-hosted runners on this host now. Conditional, owner-gated, additive pilot only (section 4).

## 1. Current CI cost / wall-clock evidence (GitHub read-only)

Probes: `gh repo view`, `gh pr list`, `gh run list --limit 100`, `gh api repos/Blueblade11/oc-factory-whip/actions/runs/<id>/jobs`, `.../actions/runners`, `.../actions/permissions`, `.../actions/permissions/workflow`.

| Fact | Observed value |
| --- | --- |
| Repository visibility | `Blueblade11/oc-factory-whip`, **PUBLIC** (`isPrivate=false`) |
| Registered repo runners | `total_count: 0` (no self-hosted runners today) |
| Actions permissions | `enabled=true`, `allowed_actions=all`, `sha_pinning_required=false` |
| Default workflow token | `default_workflow_permissions=read`, `can_approve_pull_request_reviews=false` |
| Open PRs | **31** (all same-repo branches; `isCrossRepository=false`) |
| Recent runs (last 100) | 94 PR + 6 push; at sample: 15 active (11 in_progress, 4 queued), 85 completed |
| Completed run outcomes | 80 success avg 7.2m (max 29.4m); 2 cancelled avg 6.4m (max 11.6m) |
| Completed PR run wall-clock | n=79: avg 7.4m, median 4.6m, p90 20.2m, max 29.4m, total 587m |
| Workflow jobs per run | 7 (`changes`, `preflight`, `selftest_ps7`, `factory_modules_verify`, `dispatch_ps7`, `targeted_tool_tests`, `selftest`) |

Job-level sample (10 most recent completed runs, `created_at` -> `started_at` = queue, `started_at` -> `completed_at` = run):

| Job | queue avg / max | run avg / max |
| --- | --- | --- |
| Detect changed paths | 0.1m / 0.6m | 0.2m / 0.2m |
| Fast preflight (manifest drift + syntax) | 0.1m / 0.5m | 0.7m / 1.1m |
| Self-tests (PowerShell 7) | 0.4m / 3.0m | 0.4m / 0.8m |
| Factory modules verify | 0.4m / 2.9m | 0.2m / 0.2m |
| Dispatch suites (PowerShell 7) | 0.3m / 2.7m | 1.6m / 3.4m |
| Targeted tool suites | 0.3m / 2.8m | 0.4m / 0.9m |
| selftest (aggregator) | 0.0m / 0.2m | 0.0m / 0.1m |

Interpretation:

- **Minutes cost is not the pain.** GitHub Actions standard `windows-latest` runners are free for public repositories; this repo is public (D-011). Moving to self-hosted runners saves **$0 in runner minutes** here. Issue #986's "Actions minutes burn monthly" premise does not hold for standard public-repo minutes; the real cost is wall-clock/queue latency under the 31-PR swarm and premium-minute multipliers only if the repo were private or using larger runners.
- **Queue pain is real but bounded.** Recent job queue time topped out at ~3.0m (Self-tests); wall-clock p90 is 20.2m. PR #1187 raised `selftest_ps7` and `dispatch_ps7` from 10 -> 45 minutes to stop ~10m6s queue-latency cancellations (contract: `docs/workflow/ci-timeout-policy.md`, `tools/ci-timeout-tests.ps1`). The 2 cancelled runs (max 11.6m) are consistent with the pre-fix 10-minute ceiling. The 45m headroom already absorbs the observed queue latency, so self-hosted runners are not needed to fix cancellations.
- Any CI workflow change must preserve the timeout contract (heavy >= 45, fast/aggregator = 10, every job classified in `tools/ci-timeout-tests.ps1`).

## 2. Host capacity check (read-only)

Probes: `Get-CimInstance Win32_OperatingSystem/Win32_Processor/Win32_ComputerSystem`, `Get-PSDrive`, `Get-Process`, `Get-MpComputerStatus`, `Get-MpPreference`, `wsl --status`, `wsl -l -v`, and the landed read-only health check `tools/selfhosted-runner-health.ps1`.

| Resource | Observed |
| --- | --- |
| OS / build | Microsoft Windows 11 Home, 10.0.26300 |
| CPU | Intel Core i7-14700K, 20 cores / 28 logical processors |
| RAM | 31.7 GB total; **4.9 GB free** at sample (15.4%; health script sampled 19.4%) |
| Disk | C: 305.9 GB free; D: 3104 GB free; F: 1660 GB free; E: 3290 GB free |
| Top memory users | `basalt` 10.1 GB, two `opencode` processes 1.65 GB + 0.85 GB, `MsMpEng` 824 MB, Chrome ~1 GB, `Godot` 651 MB |
| WSL | `wsl --status`: Default Version **2**; `wsl -l -v`: only `docker-desktop` (Stopped, v2) |
| Ubuntu distro | **None installed** (no `Ubuntu-24.04`; #958 covers WSL2/Docker prerequisite drift) |
| Defender | `AMServiceEnabled`, `AntivirusEnabled`, `RealTimeProtectionEnabled`, `BehaviorMonitorEnabled`, `IoavProtectionEnabled` all True; `IsTamperProtected=True` |
| Defender exclusions | Not readable without elevation ("Must be an administrator"); do not change |

Capacity conclusions:

- CPU (20C/28T) is sufficient, but **RAM is the binding constraint**: only 4.9-6 GB free, below the script's 20% threshold. A WSL2 Ubuntu VM defaults to ~50% of host RAM (~16 GB) and would compete with `basalt` (10 GB resident model), OpenCode sessions, Godot, and Defender. Even Lee Schmidt's reference box has the same 32 GB total; 6 runners there work only for lightweight jobs, not alongside a 10 GB local model.
- WSL2 is enabled (v2) but only Docker Desktop's internal distro exists. A dedicated Ubuntu 24.04 distro install is an admin/owner-approved prerequisite, not present today.
- **Defender / D-239 constraints** (`docs/workflow/windows-defender-guidance.md`; note: AGENTS' pointer `docs/workflow/defender-operations.md` does not exist in this checkout):
  - Never stop/disable/restart Defender or disable real-time protection; never exclude drive roots, project roots, `.git`, dependency dirs, `Downloads`, or agent/shell processes (`pwsh.exe`, `powershell.exe`, `opencode*`, `node.exe`).
  - Exclusions are opt-in, one path, owner-approved, reversible. A runner workspace (`_work`) is high-churn **and agent-writable** - the guidance explicitly rejects excluding agent-writable directories. Expect Defender scanning overhead on every checkout/build/test; do not "fix" it by exclusions.
  - Live health script output today: `NO-GO` with `host_ram freeRamPct=19.4 (min 20)`, `wsl_distro wsl2_non_docker_distros=0 [all: docker-desktop]`, `runner_registered totalCount=0`.

## 3. Concurrency, policy, isolation and security

- **`MaxParallel=20` vs D-249 local-slot cap.** `MaxParallel=20` (`orchestration/harness/harness.ps1:63`, `tools/auto-dispatch.ps1` default 20, `modules/factory-tools/tools/agent-budget.ps1` `MaxTotal=20`; policy-registry D-230) is a **global/remote dispatch allowance**, not local CPU/memory capacity. D-249 caps local dispatch at **at most 2 concurrent workers/subagents per host** (map: `docs/investigation/decision-policy-enforcement-map.md`; prompt-only today). Self-hosted runners are not governed by either cap: they would add uncounted local load on top of the 2 local workers, verifier runs, Basalt inference and Defender. A 6-runner setup (Lee's number) is inappropriate: 31 open PRs x 7 jobs can queue ~217 jobs, and even 1-2 runners would consume the remaining RAM. If a pilot ever proceeds, cap at **1 runner** and pause it during local worker/verifier bursts; do not equate runner count with `MaxParallel=20`.
- **Windows-only CI vs WSL2 Linux runner (drop-in blocker).** Every job in `.github/workflows/ci.yml` is `runs-on: windows-latest` with `shell: pwsh`. `tools/check.ps1:97` invokes `$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe`; CI runs Windows-specific tooling/tests (Defender forbidden-op fixtures, module-layout/harness paths). A WSL2 Ubuntu `actions/runner` registers as **Linux/X64** and cannot execute `windows-latest` jobs unchanged. Options are (a) port jobs/tests to Linux (not a drop-in migration; separate task), (b) add a Linux-only lane, or (c) install a **Windows-native** runner on the host (not WSL2) for `windows-latest` parity. WSL2 does not give Windows runner parity.
- **Secret / host exposure on a public repo.** The repo is public (D-011). Self-hosted runners on public repositories are a known risk: an approved fork/external PR can change repo scripts and the workflow runs them (`pwsh -File orchestration/harness/harness-tests.ps1`, `tools/*`, etc.) on the runner. `pull_request` from forks gets a read-only `GITHUB_TOKEN` and no repository secrets, but **arbitrary code executes on this dev box**: WSL2 reaches Windows loopback (`127.0.0.1:8080` Basalt API) and `/mnt/c` by default, and the host account holds `gh` tokens in the OS keyring, SSH keys, and the Basalt API key (shared-credential model in `docs/workflow/container-isolation.md` §2). Worktree isolation/plugin path guards exist only in OpenCode, **not** inside a GitHub Actions runner.
  - Current exposure is limited: 31 open PRs and 100 recent PRs are all same-repo branches (`isCrossRepository=false`), and no runners are registered. But public visibility means fork PRs can arrive later; `actions/permissions/workflow` shows `sha_pinning_required=false` and `allowed_actions=all` (existing workflow actions are SHA-pinned, which is good).
  - Fork-first policy (AGENTS hard rule 8) is not a sandbox; D-248 board-lease isolation is unrelated to runner execution. A self-hosted runner must be treated as an untrusted-code execution surface on the same machine as the owner's credentials and local model.
- **Supply chain / runner persistence.** A persistent runner service in WSL2 survives reboots and runs whatever the repo workflow says; compromise is persistent until removed. Ephemeral per-job runners are not available with plain repo-level `config.sh` runners.

## 4. GO/NO-GO recommendation and bounded plan

### Verdict: **NO-GO** for moving `oc-factory-whip` CI to WSL2 self-hosted runners now

Reasons (all verified above):

1. **Cost:** repo is public; standard GitHub-hosted minutes are free. No minutes savings.
2. **Wall-clock:** recent queue latency max 3.0m and PR #1187's 45m heavy-job timeouts already cover the observed 10m cancellations; current p90 20.2m is driven by queue/serialization at 31 PRs, which 1-2 local runners (RAM-bound) would not reliably beat.
3. **Compatibility:** CI is Windows-only; a WSL2 Ubuntu runner is Linux and cannot run existing jobs unchanged.
4. **Capacity:** only ~4.9-6 GB RAM free (15.4-19.4%) with Basalt at 10 GB; no Ubuntu WSL2 distro installed; Defenders scan overhead cannot be excluded under D-239.
5. **Security:** public repo + persistent self-hosted runner on a credential-holding dev box gives approved fork PRs arbitrary host code execution; no sandbox in Actions; `sha_pinning_required=true` not set.
6. **Concurrency:** D-249 local cap is 2 workers and runners would bypass it; `MaxParallel=20` does not justify local runner count.

### Conditional pilot (only if owner still wants it after #986 telemetry)

Bounded, additive, owner-approved only. No step below was executed in T1144.

**Owner approval gates (mandatory, fail-closed):**

- **G7 `.github/**`:** any workflow/label edit needs explicit owner human review and merge (autonomous merge is forbidden); no subagent publish.
- **Human-auth ledger:** admin actions require single-use target-bound grants via `human-auth.ps1` (`new` -> owner `decide -Decision approved` -> `consume`): WSL2 Ubuntu install, runner registration token creation, runner service install, repo settings changes. Never print or commit tokens.
- **D-239:** no Defender stop/disable/reconfigure/exclusion. Keep real-time protection on; accept scan overhead.
- **Secrets:** no `secrets.*` referenced by the self-hosted job; no credential files mounted; no Docker socket; keep `default_workflow_permissions=read`.
- **Repo settings (admin):** require approval for all outside collaborators/fork PRs; enable `sha_pinning_required=true`; consider disabling fork workflows if not needed.

**Exact bounded WSL2 `actions/runner` registration/label strategy (not run):**

1. Provision (elevated, owner-approved): `wsl --install -d Ubuntu-24.04`; set default user `ghrunner` (non-root, no Windows credential reuse). Keep vhdx off C: if possible (e.g. export/import to D:/F: under owner approval).
2. Harden WSL (`/etc/wsl.conf`, owner-approved): `[automount] enabled=false`, `[interop] enabled=false`, `[boot] systemd=true`. Host `.wslconfig` cap (owner-approved, affects all distros): e.g. `memory=6GB`, `processors=4`; `wsl --shutdown` then restart.
3. Install runner as `ghrunner` from a pinned release: download `actions/runner` linux-x64 tar.gz, verify published SHA-256, extract to `/opt/actions-runner` (or `~/actions-runner`), never `latest`.
4. Get a repo registration token from GitHub UI/Actions settings (or admin API `POST /repos/Blueblade11/oc-factory-whip/actions/runners/registration-token`) under human-auth. Register:
   `./config.sh --url https://github.com/Blueblade11/oc-factory-whip --token <redacted> --name wsl2-ubuntu-01 --labels self-hosted,Linux,X64,wsl2,oc-factory-whip --work _work --unattended --replace`
   then `./svc.sh install ghrunner` and `./svc.sh start`. Remove with `./config.sh remove` + revoke token when done.
5. **Label strategy:** opt-in lane only - `runs-on: [self-hosted, wsl2, oc-factory-whip]` on a **new, non-required** job in a separate workflow or job (never switch required `selftest` or existing `windows-latest` jobs). During burn-in keep `continue-on-error: true`, `timeout-minutes: 10` (fast gate) or 15, and job-level fork guard `if: github.event.pull_request.head.repo.full_name == 'Blueblade11/oc-factory-whip' && github.event.pull_request.head.repo.fork == false`. GitHub-hosted `windows-latest` remains the required fallback path; if the self-hosted runner is offline, the opt-in job only queues/fails at its timeout and the required `selftest` is unaffected. Do not add a Linux job to `ci.yml` without updating `tools/ci-timeout-tests.ps1` classification.
6. Promote only after >=2 weeks of opt-in evidence + owner approval; never route credential-holding or fork-reachable jobs to self-hosted.

**Deterministic runner-health check (landed, read-only):**

- `tools/selfhosted-runner-health.ps1` - no registration, no writes, no Defender ops. Live probes: CIM host metrics, `Get-PSDrive`, `wsl --status` / `wsl -l -v`, `gh api repos/Blueblade11/oc-factory-whip/actions/runners` (GET only). `-SnapshotPath <json>` bypasses live probes for hermetic fixtures; `-Json` emits `{ok, verdict, checks[]}`; exit 0 = GO, 1 = NO-GO, 2 = usage/IO.
- Checks (all fail-closed): `host_cpu` logicalProcessors >= 4; `host_ram` freeRamPct >= 20; `host_disk` freeDiskGB >= 20; `wsl_version` defaultVersion == 2; `wsl_distro` >=1 non-Docker WSL2 distro; `runner_registered` >=1 online runner carrying all expected labels (`self-hosted`, `wsl2`).
- Hermetic tests: `tools/selfhosted-runner-health-tests.ps1` (17 assertions, both PS 7 and Windows PowerShell 5.1): GO path, low RAM, low disk, docker-desktop-only, WSL v1, WSL1 distro, no runner, offline runner, missing `wsl2` label, API label objects, missing snapshot exit 2.
- Current live result on this host: `NO-GO` (`host_ram 19.4%`, `wsl_distro 0`, `runner_registered 0`) - the script correctly refuses the host before any registration.

## 5. Verification (this branch)

| Check | Command | Result |
| --- | --- | --- |
| Health tool tests (PS7) | `pwsh -NoProfile -File tools/selfhosted-runner-health-tests.ps1` | 17 passed, 0 failed (exit 0) |
| Health tool tests (PS5.1) | `powershell -NoProfile -ExecutionPolicy Bypass -File tools/selfhosted-runner-health-tests.ps1` | 17 passed, 0 failed (exit 0) |
| Syntax guard (tool) | `pwsh -NoProfile -File tools/syntax-guard.ps1 -File tools/selfhosted-runner-health.ps1` | OK (exit 0) |
| Syntax guard (tests) | `pwsh -NoProfile -File tools/syntax-guard.ps1 -File tools/selfhosted-runner-health-tests.ps1` | OK (exit 0) |
| Decision citation guard | `pwsh -NoProfile -File tools/decision-citation-guard.ps1` | OK (0 unresolved; recorded in completion report) |
| Live health check | `pwsh -NoProfile -File tools/selfhosted-runner-health.ps1` | NO-GO (exit 1) as expected for this host |

**Findings / follow-ups (no issue/PR/comment filed by this subagent):**

- `docs/workflow/defender-operations.md` referenced by AGENTS does not exist in this tree; canonical doc is `docs/workflow/windows-defender-guidance.md` (pointer drift).
- `sha_pinning_required=false` and `allowed_actions=all` on the public repo are hardening candidates for owner review.
- No public `gh` writes, workflow edits, runner registration, or secret access were performed.
