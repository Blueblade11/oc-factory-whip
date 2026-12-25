# Vision attachments: oversized-image guard (T497 / #627)

## Problem (corrected diagnosis, 2026-12-24)

`basalt/qwen4-local` **is** vision-capable.

- `basalt_config.json`: `vision=dynamic`
- `/v1/models`: `input_modalities=[text,image,video]`, `basalt.video=true`
- `opencode.json`: model capabilities include `input=[text,image,video]`
- Direct `/v1/chat/completions` test with a `2048x1252` / `937 KB` PNG from `prompt-media` returned an accurate description.

The real defect is **client-side** (OpenCode 2.6.7, which this repo cannot patch): OpenCode silently drops oversized image attachments before they reach `prompt-media`. No owner-visible warning is raised.

**Evidence (issue #627):**

| Image | Result |
|---|---|
| `6000x6000` / ~2.9 MB PNG | **Dropped silently** by OpenCode 2.6.7 (never reached the model / prompt-media) |
| `2048x1252` / `937 KB` PNG | **Delivered** to the model; described accurately |

Conclusion: the attachment is lost before model inference when it exceeds an undocumented client-side size/dimension cap. Because the drop is silent, the owner and the harness have no signal that the model never saw the image.

## Scope limit

This repo cannot patch the OpenCode client. The deliverable here is a **host-side guard** (detect / downscale / warn) plus this workflow. The silent-drop itself remains an OpenCode 2.6.7 client behavior until fixed upstream.

## Guard tool

Canonical: `modules/factory-tools/tools/image-attachment-guard.ps1` (root shim: `tools/image-attachment-guard.ps1`).

- Runtime: **PowerShell 7 (`pwsh`) only** (Windows PowerShell 5.1 unsupported).
- Dependencies: **System.Drawing only** (Windows built-in). No external packages.
- Defaults: `-MaxDimension 2048` px, `-MaxBytes 1572864` (1.5 MiB).
- Behavior:
  - Inspects dimensions + byte size (`Test-ImageAttachment`).
  - If max dimension > threshold **or** size > threshold: downscales preserving aspect ratio to fit the max dimension, preserves PNG/JPEG format, writes **atomically** (temp file + rename). For size-only overages it shrinks proportionally and may iterate to land under the byte cap.
  - If within limits: **passes through byte-identical** (source not rewritten).
  - `-Force` allows in-place atomic replacement; without `-Force` and without `-OutputPath` a `.guarded.<ext>` sibling is written.
  - `-WhatIf` / `-WhatIfSupport` makes no changes.
  - `-Report` is read-only and lists which attachments would be dropped/modified and why (the explicit warning surface).

## Workflow: downscale before attach

Before dispatching any image-bearing task (or before attaching an image in chat), run the guard.

### 1) Warn / report (no writes)

```powershell
pwsh -NoProfile -File tools/image-attachment-guard.ps1 `
  -InputPath .\design.png, .\ref.jpg `
  -Report
```

- Exit code `0`: all attachments within limits (no action needed).
- Exit code `1`: one or more attachments **would be dropped/modified by OpenCode**; downscale before dispatch. The output lines flag each file with `[WARN]` / `[OK]` and the reason (including `WOULD_BE_DROPPED_BY_OPENCODE`).
- Exit code `2`: usage / IO error.

**Warning guidance:** treat a `[WARN]` / exit `1` as "do not attach this image as-is" — OpenCode may silently drop it. Downscale first, then re-run `-Report` until exit `0`.

### 2) Downscale (atomic)

Downscale to an explicit safe output (original kept):

```powershell
pwsh -NoProfile -File tools/image-attachment-guard.ps1 `
  -InputPath .\design.png `
  -OutputPath .\design.safe.png
```

Or downscale in place (atomic temp + rename):

```powershell
pwsh -NoProfile -File tools/image-attachment-guard.ps1 `
  -InputPath .\design.png `
  -Force
```

Preview without writing:

```powershell
pwsh -NoProfile -File tools/image-attachment-guard.ps1 `
  -InputPath .\design.png -Force -WhatIf
```

### 3) Re-check

```powershell
pwsh -NoProfile -File tools/image-attachment-guard.ps1 -InputPath .\design.safe.png -Report
```

Attach only images that report `[OK]`.

## Functions (dot-source)

```powershell
. .\tools\image-attachment-guard.ps1
Test-ImageAttachment  -Path .\design.png -MaxDimension 2048 -MaxBytes 1572864
Limit-ImageAttachment -InputPath .\design.png -OutputPath .\design.safe.png -MaxDimension 2048 -MaxBytes 1572864
Invoke-ImageGuard     -InputPath .\design.png -Report
```

## Notes

- The guard is a mitigation, not a client fix. If OpenCode changes its attachment cap/behavior, re-validate the defaults against the evidence above.
- Do not commit generated/synthetic test images; the hermetic tests generate their own fixtures under the temp directory.
- Related: issue #627, task T497. Original (incorrect) hypothesis was "model is text-only"; corrected diagnosis confirmed vision capability and isolated the silent client-side drop.
