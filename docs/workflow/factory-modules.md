# Factory module manifests (digest convention)

This document defines the module-manifest digest convention for the Factory module
layout (`modules/*/manifest.json`) and the tools that enforce it.

## Canonical digest helper (SOLE helper)

`Get-FactoryFileSha256` in `modules/factory-tools/tools/factory-modules.ps1` is the
ONLY permitted helper for computing module manifest `sha256` values.

It computes SHA-256 over the file bytes with CRLF line endings normalized to LF.
Reason: manifests are committed to git, which stores LF blobs (`core.autocrlf`
converts on Windows checkout). A raw byte hash would differ between a CRLF Windows
checkout and the committed LF blob, so verify would fail on a clean checkout.

`Get-FactoryFileSha256` is the single source of truth used by:

- `factory-modules.ps1 verify` (drift check)
- `factory-modules.ps1 refresh-manifest` (recompute)
- `factory-modules.ps1 check-convention` (convention enforcement)

Do NOT use raw `Get-FileHash` for module manifest digests. Raw `Get-FileHash` hashes
CRLF bytes as-is on Windows checkouts and produces a different digest than the
canonical LF-normalized value, causing 7-assertion verify cascades (e.g. PR #579
115/7; see T509 CI failure investigation, class C2, issue #673).

## Tracking policy (T1124, track-all)

Every file under a module root (`modules/<name>/`) must have an entry in that
module's `manifest.json` — production scripts, test scripts (`*-tests.ps1`),
markdown, data files alike. There is no per-extension or per-test exemption.

The ONLY exclusions (enforced in code by `Get-FactoryModuleShippedFiles`):

- `manifest.json` itself (a manifest cannot list itself)
- `state/*` — the module-root runtime scratch directory (gitignored; the live
  install writes runtime state under `orchestration/state`, not the module tree)

Why: `refresh-manifest` recomputes digests for existing entries, so without this
policy a newly added module file was silently untracked and never deployed by
`bootstrap.ps1` (e.g. `paid-spend-ledger-tests.ps1`, closed by T1124).

Enforcement and repair:

- `check-convention` FAILS CLOSED on any untracked module file
  (`untracked module file '<rel>' has no manifest entry`). Deterministic,
  zero-token.
- `refresh-manifest` APPENDS the missing entry for each untracked file
  (`dest = src`, canonical `sha256`, inserted at its sorted `src` position) and
  reports `EntriesAdded`. Modules whose installed `dest` differs from `src` must
  still have those entries authored with the correct `dest`.

## Commands

```powershell
# Verify manifests (schema, shape, DAG, digests, dest mapping).
pwsh modules/factory-tools/tools/factory-modules.ps1 verify

# Recompute ALL sha256 entries from actual files using Get-FactoryFileSha256.
# Normalizes entry shape to {src, dest, sha256}; appends entries for untracked
# module files (track-all policy). Writes only when changed.
pwsh modules/factory-tools/tools/factory-modules.ps1 refresh-manifest

# Fail closed if any digest is stale, equals a raw CRLF Get-FileHash digest,
# or any shipped module file is untracked.
pwsh modules/factory-tools/tools/factory-modules.ps1 check-convention
```

Equivalent switch forms: `-RefreshManifest`, `-CheckConvention`.

Exit codes: `0` = ok, `1` = verification/convention failure, `2` = usage/IO error.

## Convention checks (-CheckConvention)

For each manifest file entry the check computes:

- `canonical` = `Get-FactoryFileSha256` (LF-normalized, correct)
- `raw` = raw SHA-256 of bytes as-is (diagnostic only)

It fails closed when:

- the manifest digest does not equal `canonical` (stale digest), OR
- the manifest digest equals `raw` while `raw != canonical` (wrong hash class:
  raw CRLF `Get-FileHash` was used), OR
- a shipped module file has no manifest entry (untracked; track-all policy, T1124).

## Refresh (-RefreshManifest)

- Recomputes every `sha256` from the actual file using `Get-FactoryFileSha256`.
- Normalizes each file entry shape to `src, dest, sha256`.
- Accepts legacy `dst` key as `dest` during normalization (shape repair).
- Appends an entry (`dest = src`, canonical `sha256`, sorted `src` position) for
  every untracked shipped module file (`EntriesAdded`).
- Writes a manifest only when content changes; reports scanned/changed/updated/added counts.
- Preserves existing manifest line-ending style (CRLF/LF).

## Enforcement

- `tools/syntax-guard.ps1` rule S12 flags raw `Get-FileHash` usage in shipped
  (non-test) `.ps1` files outside the small allowlist of known non-manifest
  hash-comparison tools. Use `Get-FactoryFileSha256` for manifest digests.
  Non-manifest raw-hash uses may carry `# syntax-guard: allow-raw-hash`.
- `factory-modules.ps1 check-convention` is the semantic check (actual digest values).
- CI / gates should run: `factory-modules.ps1 verify` and `check-convention`.

## Entry shape

Canonical manifest file entry:

```json
{
  "src": "tools/example.ps1",
  "dest": "tools/example.ps1",
  "sha256": "<64-hex uppercase SHA-256 of LF-normalized bytes>"
}
```

Keys are `src`, `dest`, `sha256` (lowercase, that order). `src` is the path
relative to the module root; `dest` is the installed destination path.
