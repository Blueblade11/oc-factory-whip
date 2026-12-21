# Windows Defender performance guidance for development workspaces

Opt-in, narrowly scoped guidance for reducing Windows Defender real-time
scanning overhead on trusted, high-churn development directories (T310 /
issue #352). Windows only: non-Windows installations are unchanged by this
document.

**Project bootstrap makes no automatic Defender policy changes.** `bootstrap.ps1`,
`doctor.ps1` and every install script leave Defender configuration untouched.
Everything below is manual, measured, owner-approved and reversible.

## Hard rules

- Keep Defender enabled. **Never** disable real-time protection (for example
  `Set-MpPreference -DisableRealtimeMonitoring $true` is forbidden).
- **Never** exclude an entire drive (`D:\`), a project root, Git metadata
  (`.git`), dependency directories (`node_modules`, `.venv`, `vendor`, package
  caches), `Downloads`, or any untrusted repository.
- Exclusions are opt-in, one path at a time, justified individually, approved
  by the machine owner, and removed when no longer justified.
- **Never** exclude the processes that run agents or shells
  (`powershell.exe`, `pwsh.exe`, `opencode*`, `node.exe`) via
  `-ExclusionProcess`: that effectively stops scanning of everything those
  processes open, which is far broader than one build directory.
- Do not restart, stop or reconfigure the Defender service while measuring.
  Measurements are passive and read-only.

## 1. Measure churn first (identify candidates)

Only directories with **high file churn of trusted, regenerable content** are
candidates. Typical examples are build outputs, compiler caches and generated
artifacts - not source trees. Measure before proposing anything:

```powershell
# Size and file count of a candidate directory (read-only)
Get-ChildItem -LiteralPath 'D:\build-cache\<toolchain>' -Recurse -File -ErrorAction SilentlyContinue |
    Measure-Object -Property Length -Sum |
    Select-Object Count, @{n='TotalMB'; e={[math]::Round($_.Sum / 1MB, 1)}}

# Files rewritten during the last 15 minutes (churn from one build)
Get-ChildItem -LiteralPath 'D:\build-cache\<toolchain>' -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object LastWriteTime -gt (Get-Date).AddMinutes(-15) |
    Measure-Object | Select-Object Count
```

A directory that is large but static is not a Defender cost; a directory that
rewrites thousands of files per build is. `<toolchain>` is a placeholder -
record the real path and the measured numbers in the exclusion proposal.

## 2. Inspect current Defender state (read-only)

```powershell
# Existing exclusions - review before adding anything
(Get-MpPreference).ExclusionPath
(Get-MpPreference).ExclusionProcess
(Get-MpPreference).ExclusionExtension

# Protection status - must stay enabled throughout
Get-MpComputerStatus |
    Select-Object AMServiceEnabled, AntivirusEnabled, RealTimeProtectionEnabled,
                  IsTamperProtected, AntivirusSignatureLastUpdated
```

If `ExclusionPath` already contains a broad entry (a drive root, a project
root, a dependency directory), report it to the owner - do not add to it, and
do not remove policy-managed entries on your own.

## 3. Check whether MsMpEng.exe is actually the cost

Disk I/O counters for Defender's engine, sampled around one representative
build (`Win32_Process` exposes them; `Get-Process` does not):

```powershell
Get-CimInstance Win32_Process -Filter "Name='MsMpEng.exe'" |
    Select-Object Name,
        @{n='ReadMB';  e={[math]::Round($_.ReadTransferCount  / 1MB, 1)}},
        @{n='WriteMB'; e={[math]::Round($_.WriteTransferCount / 1MB, 1)}},
        ReadOperationCount, WriteOperationCount, WorkingSetSize
```

Take a snapshot before and after the build and compare. For a continuous view:

```powershell
Get-Counter '\Process(MsMpEng)\IO Read Bytes/sec',
            '\Process(MsMpEng)\IO Write Bytes/sec',
            '\Process(MsMpEng)\% Processor Time' -SampleInterval 1 -MaxSamples 15
```

Resource Monitor (`resmon.exe`) gives the same picture interactively: Disk tab
(sorted by `MsMpEng.exe` in "Processes with Disk Activity"), CPU tab for its CPU
share, and the File section to see which paths are being touched.

Waiting time matters more than raw counters: Defender cost shows up as extra
wall time and I/O wait in the build, not necessarily as high CPU. Measure the
build itself, repeated:

```powershell
Measure-Command { <representative build command> }
```

Discard the first run (cold cache), compare medians of several runs, and only
then decide whether the exclusion is worth its risk. If there is no meaningful
improvement, do not add it.

## 4. Propose a path (individually justified)

Fill this in per candidate and keep the record with the owner's approval:

| Path | What writes it | Measured churn | Why exclusion is safe | Re-review date |
|---|---|---|---|---|
| `D:\build-cache\<toolchain>` | trusted compiler, output fully regenerable from source | e.g. 4 000 files / 15 min | content is derived artifacts, not agent-fetched code | yyyy-mm-dd |

Reject the proposal if the directory can receive code or dependencies fetched
by an agent. Agents execute untrusted code and dependencies; an excluded
directory that an agent can write to becomes an unscanned launch pad.

## 5. Apply (opt-in, administrator, owner approval)

Requires an **elevated** shell and explicit owner approval of the exact path.
Example only - substitute the approved path:

```powershell
# OPT-IN EXAMPLE ONLY - run only after owner approval, in an elevated shell.
Add-MpPreference -ExclusionPath 'D:\build-cache\<toolchain>'
```

Remove it when the justification expires:

```powershell
Remove-MpPreference -ExclusionPath 'D:\build-cache\<toolchain>'
```

If a value is managed by Group Policy it re-applies after removal: do not fight
the policy, ask the machine administrator.

## 6. Verify after the change

```powershell
# Exactly the approved path(s), nothing broader
(Get-MpPreference).ExclusionPath

# Protection must still be fully enabled
Get-MpComputerStatus |
    Select-Object AMServiceEnabled, AntivirusEnabled, RealTimeProtectionEnabled
```

Expect `RealTimeProtectionEnabled : True` and an exclusion list containing only
what was approved. Then repeat the measurements from sections 1 and 3: if the
I/O or build time did not improve, remove the exclusion.

## Risks and trade-offs

- **Reduced scanning of excluded paths.** Defender will not scan excluded
  paths in real time or during on-demand scans - that is the entire mechanism.
  Malware placed there goes undetected.
- **Agent execution risk.** Agents fetch and run dependencies and generated
  code. Excluding a directory agents can write to trades detection for speed in
  exactly the place where new, unreviewed code appears.
- **Machine-wide and persistent.** Exclusions apply to all users and survive
  reboots and updates until removed; they also apply to other projects sharing
  the path.
- **Supply-chain blind spot.** A compromised compiler or build script writing
  into an excluded cache is not inspected.
- **Benefit may be small.** Measure first; the only real trade-off is build
  speed versus detection, and only the owner can accept it.
- **Never a substitute for isolation.** Untrusted repositories and downloads
  stay scanned; use worktrees/sandboxes for those, not exclusions.

## Non-Windows

Linux and macOS setups are unchanged: none of the commands or settings above
apply, and no factory script behaviour differs on those platforms.
