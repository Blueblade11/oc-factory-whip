# PowerShell UTF-8 BOM convention (T1142 / #996)

Shipped `.ps1` files in this repository are UTF-8 with BOM (EF BB BF). CI
`syntax-guard` rule S10 rejects any shipped `.ps1` without the BOM:
"missing UTF-8 BOM; shipped .ps1 files must be UTF-8 with BOM (PS5.1-safe
encoding)". The BOM makes Windows PowerShell 5.1 read the file as UTF-8
instead of the system ANSI code page.

## The failure mode

PowerShell 7 `Set-Content -Encoding UTF8` writes UTF-8 **without** a BOM, so
authoring a `.ps1` with the default PS7 cmdlet silently produces a file that
fails S10 in CI. Use a BOM-safe writer instead:

```powershell
# Write text as UTF-8 with BOM
$p = 'tools/my-tool.ps1'
[System.IO.File]::WriteAllText($p, $text, [System.Text.UTF8Encoding]::new($true))

# Or prepend the BOM to existing bytes
[System.IO.File]::WriteAllBytes($p, ([byte[]](239,187,191) + [System.IO.File]::ReadAllBytes($p)))
```

The guard exposes the same writer contract as dot-sourceable helpers:
`Write-Ps1Utf8BomFile -File <path> -Text <text>` and
`Add-Ps1Utf8Bom -File <path>` (idempotent, returns `$true` when rewritten).

## Guard: tools/ps1-bom-guard.ps1

Deterministic, zero-inference guard (Windows PowerShell 5.1 and PowerShell 7).

```
pwsh tools/ps1-bom-guard.ps1 [-Paths <path[]>] [-Staged] [-BaseRef <ref>] [-RepoRoot .]
                              [-Fix] [-DryRun] [-CheckManifestDigests] [-Json]
```

Target selection: `-Paths` (files or directories), `-Staged` (git staged
files), `-BaseRef` (`git diff <ref>...HEAD`), otherwise a repo-root walk that
skips `.git`, `.harness`, `node_modules`, `worktrees`.

Findings (exit 1, exact `file:line:col`, one-line fix):

| Rule             | Meaning                                                        |
|------------------|----------------------------------------------------------------|
| `S10`            | missing UTF-8 BOM (line 1:1)                                    |
| `S10-NONASCII`   | non-ASCII content in a PS5.1-run `.ps1` without BOM             |
| `BOM-WRONG`      | UTF-16/UTF-32 BOM instead of the UTF-8 BOM                      |
| `BOM-INVALID-UTF8` | UTF-8 BOM present but the payload is not valid UTF-8          |
| `NONASCII`       | non-ASCII character in a PS5.1-run `.ps1` that already has BOM  |

`-Fix` is opt-in: it prepends the BOM (valid UTF-8 payload) or re-encodes a
UTF-16/UTF-32 BOM as UTF-8 with BOM, and always writes a backup next to the
file as `<file>.bomguard.bak` first. `-Fix -DryRun` reports `would-fix`
actions without writing. Exit codes: 0 clean, 1 findings/mismatches, 2 usage
or IO error.

## Manifest digest sync

Prepended BOM bytes change the file SHA-256, so any `modules/*/manifest.json`
entry covering that file must be refreshed. `-CheckManifestDigests`
recomputes the LF-normalized SHA-256 (CRLF normalized to LF, identical to
`factory-modules.ps1 Get-FactoryFileSha256`) for the selected `.ps1` files
and reports each mismatched entry with the exact replacement line:

```
pwsh tools/ps1-bom-guard.ps1 -Paths tools/my-tool.ps1 -CheckManifestDigests
```

A changed path matches an entry when it is the module source
(`modules/<module>/<src>`) or the installed `dest` path; the digest is always
taken over the module source file. Copy the reported `replacement line` over
the entry's `sha256` line and confirm with `pwsh tools/factory-modules.ps1
verify`.

## CI and tests

`tools/ps1-bom-guard-tests.ps1` is hermetic (TEMP fixtures only) and runs in
the `preflight` job of `.github/workflows/ci.yml`, fail-closed.
