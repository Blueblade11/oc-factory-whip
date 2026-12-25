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

## Commands

```powershell
# Verify manifests (schema, shape, DAG, digests, dest mapping).
pwsh modules/factory-tools/tools/factory-modules.ps1 verify

# Recompute ALL sha256 entries from actual files using Get-FactoryFileSha256.
# Normalizes entry shape to {src, dest, sha256}. Writes only when changed.
pwsh modules/factory-tools/tools/factory-modules.ps1 refresh-manifest

# Fail closed if any digest is stale or equals a raw CRLF Get-FileHash digest.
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
  raw CRLF `Get-FileHash` was used).

## Refresh (-RefreshManifest)

- Recomputes every `sha256` from the actual file using `Get-FactoryFileSha256`.
- Normalizes each file entry shape to `src, dest, sha256`.
- Accepts legacy `dst` key as `dest` during normalization (shape repair).
- Writes a manifest only when content changes; reports scanned/changed/updated counts.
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
