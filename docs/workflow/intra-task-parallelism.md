# Intra-task parallelism

The harness runs several layers of concurrency, and they are deliberately
separate:

| Layer | Governed by | Decides |
| --- | --- | --- |
| Agent concurrency | engine `maxParallel` + file-ownership claims | how many *tasks/agents* run at once |
| Subagent depth | `experimental.subagent_depth` | how deep a delegation tree may go |
| **Intra-task parallelism** | this hint + `parallel-throttle.ps1` | how many *workers inside one task* process independent items |

This page is about the third layer only. It never changes `maxParallel`
semantics, the task schema or worker behaviour silently: it is guidance the
implementer applies and records, so a verifier can see what was chosen and why.

## When to use it

Use bounded parallelism when a task's work is **independent per item**:
SHA-256 verification of hundreds of files, bulk copy+hash of media, image or
thumbnail generation, large inventory diffs, per-project scans. In such a
workload a sequential loop uses one core of a many-core machine; parallelising
across items is a pure speed-up with no change in results.

Do not parallelise work that is inherently ordered, shares mutable state, or is
already bound by one file/one stream. Parallelism must not change results,
ordering guarantees or error handling.

## Size to the bottleneck

More workers is not always faster. `Get-FileHash` hashes one file per thread,
so a many-file hash job scales with cores - but if the files live on one
spinning disk (or a network share), extra readers only thrash the head and can
be *slower* than a modest count. The throttle therefore depends on both the
workload and the target media.

`parallel-throttle.ps1` (installed at `tools/parallel-throttle.ps1`)
implements the rule:

| Workload | Media type | Base workers |
| --- | --- | --- |
| `Cpu` (bound in memory) | not used | logical processors |
| `Io` / `Disk` | `SSD` | `ceil(cores / 2)` |
| `Io` / `Disk` | `HDD` | `min(4, max(1, ceil(cores / 4)))` |
| `Io` / `Disk` | `Unspecified` | `min(4, max(1, ceil(cores / 2)))` (conservative) |

Memory cap: 2 GB are reserved for the OS/agent and 1 GB per worker assumed, so
`workers <= max(1, floor(MemoryGB - 2))`; unknown memory imposes no cap.
`-Min` / `-Max` clamp the result (both must be >= 1).

Detection is best-effort and never throws: logical processors from
`$env:NUMBER_OF_PROCESSORS` then `Get-CimInstance Win32_Processor`, memory from
`Get-CimInstance Win32_OperatingSystem`, media type from
`Get-Partition`/`Get-PhysicalDisk` for the drive holding `-Path` (a UNC path is
never probed). When the core count cannot be detected at all it falls back to
the safe default **2** and says so in a warning. Nothing is cached between
calls - compute once per task and reuse the value.

Every input can be injected (`-LogicalProcessors`, `-MemoryGB`, `-MediaType`),
which makes the sizing a deterministic pure function of its inputs and lets the
tests run without touching real hardware.

## Helper usage

```powershell
# dot-source for the Get-ParallelThrottle function (CLI mode also works)
. tools/parallel-throttle.ps1

$throttle = Get-ParallelThrottle -Path 'F:\projects' -Workload Io

# basis object for logging / verification
$hint = Get-ParallelThrottle -Path 'F:\projects' -Workload Io -PassThru
# Throttle LogicalProcessors MemoryGB MediaType Base MemoryCap Min Max Path SafeDefault Basis
```

PowerShell 7:

```powershell
$throttle = Get-ParallelThrottle -Path 'F:\projects' -Workload Io
$files | ForEach-Object -Parallel {
    (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash
} -ThrottleLimit $throttle
```

Windows PowerShell 5.1 (runspace pool):

```powershell
$throttle = Get-ParallelThrottle -Path 'E:\media' -Workload Io
$pool = [runspacefactory]::CreateRunspacePool(1, $throttle)
$pool.Open()
$jobs = foreach ($f in $files) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript({ param($p) (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }).AddArgument($f)
    [pscustomobject]@{ Pipe = $ps; Handle = $ps.BeginInvoke() }
}
$hashes = foreach ($j in $jobs) { $j.Pipe.EndInvoke($j.Handle); $j.Pipe.Dispose() }
$pool.Close(); $pool.Dispose()
```

## Log the throttle (required)

Every task that uses parallelism records the chosen throttle **and** the
hardware basis in its deliverables or evidence, so the choice is reviewable:

```powershell
$hint = Get-ParallelThrottle -Path $target -Workload Io -PassThru
"intra-task parallelism: throttle=$($hint.Throttle); $($hint.Basis)" |
    Add-Content .harness/DELIVERABLES.md
# -> intra-task parallelism: throttle=10; workload=Io cores=20 memory=31.7 GB media=SSD base=10 memoryCap=29 throttle=10
```

Never hard-code a core count in a brief, script or report.

## Brief-template hint (verbatim block)

`templates/task-brief.md` lives in the harness install, outside this repo, so
the hint is kept here and pasted into a brief when the task is
independent-per-item:

> ### Hardware-aware intra-task parallelism (independent-per-item work)
>
> This task's work is independent per item (file, project, image, record), so
> use bounded parallelism instead of a sequential loop:
>
> - detect the hardware: logical processors
>   (`$env:NUMBER_OF_PROCESSORS` or `Get-CimInstance Win32_Processor`), memory
>   (`Get-CimInstance Win32_OperatingSystem`), and the media type of the target
>   drive (`Get-PhysicalDisk`) when the work hits a disk;
> - pick the throttle with `tools/parallel-throttle.ps1`
>   (`Get-ParallelThrottle`): about **half the logical cores** when the
>   workload contends on a shared disk, **full logical cores** when CPU-bound
>   in memory, and throttle further for an HDD or a network target;
> - run with `ForEach-Object -Parallel -ThrottleLimit <n>` (PowerShell 7) or a
>   runspace pool (PowerShell 5.1);
> - record the chosen throttle AND the hardware basis (cores, memory, media
>   type) in the task deliverables. Never hard-code a core count.
>
> Keep correctness identical to the sequential version: same results, same
> ordering guarantees, same error handling.

## Orchestrator dispatch note

When a task brief clearly describes an independent-per-item workload, include
the hint above in the brief. Keep it optional: this is guidance for the
implementer, not an engine rule. Do not overload `maxParallel` with it -
`maxParallel` governs agent concurrency, a separate concept.

## Tests

`parallel-throttle-tests.ps1` is hermetic (all hardware facts injected) and
runs on both editions:

```powershell
pwsh -NoProfile -File modules/factory-tools/tools/parallel-throttle-tests.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/parallel-throttle-tests.ps1
```

It covers CPU scaling, HDD vs SSD throttling, Min/Max clamps, the memory cap,
unknown media fallback, the one-core case, bad paths, failed hardware queries,
determinism and the `-PassThru` basis fields. Exit code 0 = all pass.
