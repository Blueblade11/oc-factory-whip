# Idle-gated CRF24 batch re-encode

`tools/idle-batch-reencode.ps1` automates the manual `R:\crf24\batch-crf24.ps1`
workflow (T311 / issue #353): re-encode over-bitrated video captures with x264
CRF 24, but only while the machine is idle.

Scope is deliberately narrow: `R:\crf24` and `E:\Captures` (overridable with
`-SourcePaths`). Neither `E:\` broadly nor any other folder is touched.

## Modes

| Invocation | Mode | Side effects |
| --- | --- | --- |
| `pwsh tools/idle-batch-reencode.ps1` | Inventory / dry-run (default) | Writes the manifest, report and log in the state dir only |
| `pwsh tools/idle-batch-reencode.ps1 -Apply` | Encode | Also writes `<name>_crf24.mp4` beside each selected source |

`-Apply` is the only opt-in. There is no automatic NVENC switch: the encoder
benchmark in the issue showed `h264_nvenc -cq 24` produces roughly twice the
file size of `libx264 -crf 24` at equivalent nominal quality, which defeats the
size-reduction goal.

## Inventory (read-only)

For every `.mp4`/`.mkv` under the source paths (recursively):

1. Files that are themselves `_crf24` outputs are skipped (`existing-output`).
2. Sources whose `<name>_crf24.mp4` output already exists are skipped
   (`output-exists` / `completed` on resume).
3. `ffprobe` supplies bitrate, duration and stream counts. Matroska often has
   no container bitrate, so the size/duration fallback is used when needed.
4. A source is selected when its bitrate is **strictly above**
   `-MinBitrateMbps` (default 25 Mb/s); otherwise `below-threshold`.

The JSON manifest records, per file: `path`, `bytes`, `bitrateMbps`,
`durationSec`, `outputPath`, stream counts, `status`, `detail` and - after an
encode - `outputBytes`, `savedBytes`, `savedPercent`. Sources are only ever
read: nothing is modified, renamed, moved or deleted.

## Idle gate

Before every file (and therefore again between files) the workflow samples:

| Signal | Probe | Idle when |
| --- | --- | --- |
| CPU load | `Get-Counter '\Processor(_Total)\% Processor Time'` | `<= -CpuThresholdPercent` (default 20 %) |
| OS free RAM | `Get-CimInstance Win32_OperatingSystem` | `>= -MinFreeRamGB` (default 8 GB) |
| Heavy apps | `Get-Process` vs the watchlist | no match |

Default watchlist: `obs*`, `vegas*`, `steam*`, `EpicGamesLauncher`,
`Battle.net`, `RiotClientServices`, `javaw` (`-WatchedProcesses` overrides it;
wildcards allowed).

Rules:

- `-IdleSamplesRequired` consecutive idle samples (default 6) are needed before
  an encode starts. At the default 10 s sampling interval that is about one
  minute of sustained idle; use `-IdleSamplesRequired 30` for the ~5 minute
  example in the issue.
- A busy sample (CPU above threshold or too little RAM) resets the count.
- A watched application blocks immediately (hard stop) and is re-checked
  between files. An **in-progress encode is never interrupted**: the batch
  stops after the current file and exits 3; rerun to resume.
- `-MaxGateSamples` (default 60) bounds the wait; when exhausted the batch is
  paused the same way.
- Every gate decision is logged in `encode.log`.
- Unprobeable CPU/memory fails closed (never assumed idle).

All probes can be injected for tests: `-CpuSamples`, `-FreeRamSamplesGB` and
`-BusyProcessSamples` are consumed in order (last value repeats), and the gate
decision function (`Test-ReencodeIdleGate`) is pure over sample objects.

## Encode

One file at a time - x264 already saturates every core, so intra-task
parallelism (`parallel-throttle.ps1`) does not apply to a single encode. The
exact command from the issue is preserved:

```
ffmpeg -i <src> -map 0:v:0 -map "0:a?" -c:v libx264 -preset slow -crf 24 `
       -pix_fmt yuv420p -c:a copy -movflags +faststart <name>_crf24.mp4
```

The output is written beside the source. Exit codes are checked; a failed file
is marked `failed` and the batch continues with the next one. Stdin is closed
so ffmpeg can never hang on an overwrite prompt, and an output that appears
between the check and the encode is skipped instead of overwritten.

After each successful encode the output is verified with `ffprobe`: duration
(1 s or 1 % tolerance), video/audio stream counts against the source, and a
non-empty size. Failures are marked `verify-failed` and left on disk as
evidence - the owner decides what to do with them.

## Resumability

The manifest is checkpointed after every file. A rerun re-inventories, sees the
existing outputs and skips them; entries previously recorded as `completed`
keep that status. `pending` entries (paused by the gate) are simply selected
again on the next run.

## State files

Default `-StateDir` is `%LOCALAPPDATA%\factory-idle-batch-reencode`:

- `manifest.json` - per-file status and totals (the resume record)
- `report.md` - human-readable table plus total savings
- `encode.log` - every inventory, gate and encode decision

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Done / clean |
| 1 | At least one encode or verification failure |
| 2 | Usage or environment error (missing ffprobe/ffmpeg, no source path) |
| 3 | Paused by the idle gate (rerun to resume) |

## Tests

`modules/factory-tools/tools/idle-batch-reencode-tests.ps1` is hermetic: a
TEMP fixture tree, fake `ffprobe`/`ffmpeg` shims injected via
`-FfprobePath`/`-FfmpegPath`, and injected gate samples. No real encoding and
no `R:`/`E:` access. It asserts selection/skips, source hashes unchanged in
every mode, dry-run side-effect freedom, the exact ffmpeg argument list,
gate blocking/allowing/re-checking, hard stop without interrupting an encode,
resume, failure continuation and the missing-ffprobe error. Run it with either
edition; exit code 0 means all passed.
