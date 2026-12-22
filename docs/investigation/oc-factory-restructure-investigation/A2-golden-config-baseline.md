# A2 - Golden config baseline (design deliverable)

Phase 1's safety net: prove the profile renderer reproduces the **current** live
OpenCode configuration byte-for-byte before any other refactor step.

**Status:** capture plan + structural baseline recorded; **F-13 reconciled by owner decision Q-6 (2026-12-18, see `DECISIONS.md`)**. No files in
`oc-factory-whip` were changed. Machine-specific values are *described*, not
copied here.

---

## 1. Key discovery — the repo template has drifted from the live config

Before designing the golden test, the live config and the repo template were
compared (read-only). **They are not the same shape.** The live
`~/.config/opencode/opencode.json` has grown beyond `config/opencode.json.template`
(additional providers + an additional MCP server).

| | Repo template | Live `opencode.json` |
|---|---|---|
| Path | `D:\oc-factory-whip\config\opencode.json.template` | `%USERPROFILE%\.config\opencode\opencode.json` |
| Size | 5,848 bytes, 195 lines | 21,713 bytes, 389 lines |
| SHA-256 (at audit) | `DB2CA08236CB91B1CD6C4EE91E4BC11BEA47231DB27D4FA2BB84D55D1FC351F0` | `5BCDFC5BC0D4602FA09D214F3D69C10B405FB1C406A0C607EE9195C219AFCF28` |
| Top-level keys | `$schema, default_agent, model, providers, agents, compaction, permissions, experimental, plugins, mcp` | identical key set |
| `providers` | `basalt` only | `basalt`, `llama-local`, `deepseek` |
| `basalt.models` | `qwen4-local`, `qwen4-q5-legacy` | same |
| `llama-local.models` | — | `qwen3.5-4b` |
| `deepseek` | — | settings only (no models) |
| `mcp.servers` | `godot-ai` | `godot-ai` (local), `game-dictionary` (remote) |
| `plugins` | 2 entries (ollama exclusion + worktrees v0.2.2) | identical 2 entries |
| `permissions` / `compaction` / `experimental` | 39 rules / same / same | identical |
| `agents` | 8 agents, pins `basalt/qwen4-local` except `plan` → `opencode-go/kimi-k3.1-pro` | identical |

**Consequences (now design rules):**

1. **The repo template cannot serve as the phase-1 golden baseline** on its own —
   capturing the live config (normalized) is required. (Finding F-13.)
2. **The renderer must MERGE, not replace.** Existing live config keys that the
   profile does not own (e.g. `llama-local`, `deepseek`, `game-dictionary`, user
   additions) must be preserved. Profile rendering only owns the keys it derives
   (`model`, `providers`, `agents`, and declared `optional.*`). This is consistent
   with the "preserve existing OpenCode configurations" requirement and with the
   current bootstrap "never clobber without `-Force`" behaviour.
3. **Drift detection is needed**: template ↔ live drift must be surfaced by
   `doctor -CompareLive` (already a drift tool) so the repo template and/or the
   live config can be reconciled deliberately (before phase 1's golden test is
   frozen). This is a phase-0 prerequisite, not an automatic overwrite.

**Resolution (Q-6, 2026-12-18, owner):** F-13 is resolved. Keep `config/opencode.json.template` as the portable minimum (no template edit). The Phase 1 (T072) golden baseline is the
**redacted live superset** (`%USERPROFILE%\.config\opencode\opencode.json`) captured per §2.
The drift is explained by intentional live-only extras (providers `llama-local` + `deepseek`,
remote MCP `game-dictionary`) that are unmanaged by the portable template; they are preserved
by the merge-preservation rule (consequence 2), which is a required Phase 1 renderer behavior.
See `DECISIONS.md` Q-6.

---

## 2. Capture procedure (to run at phase-1 start)

Goal: a **redacted, deterministic** baseline that the renderer must reproduce
from the legacy profile.

1. **Freeze inputs.** Record hashes of live `opencode.json`, the template, and
   the legacy profile (`A1 §4.1`). Also list `~/.config/opencode` at capture time.
2. **Redact machine-specific values to placeholders** (category B, D-006), only:
   - provider `baseURL` values → `{{INFERENCE_BASE_URL}}` (per provider, if >1);
   - `{file:...}` key paths → `{{API_KEY_FILE}}`;
   - `pythonw.exe` / `uvx.exe` / absolute tool paths → `{{PYTHONW_PATH}}` / `{{UVX_PATH}}`;
   - any absolute `C:\Users\...` path in MCP commands → its placeholder token.
   Nothing secret is ever printed; keys are already `{file:...}` references,
   never inline values, and are normalized to the placeholder.
3. **Store** `golden/opencode.baseline.json` (normalized) + `golden/manifest.json`
   (`{capturedAt, sourceSha, templateSha, profileSha, redactionRules[]}`) in the
   phase-1 test fixture location (repo `tests/profiles/golden/` once
   implementation starts; stored here only as a plan until then).
4. **Compare structurally and textually** with the same serializer the renderer
   uses (parse JSON equality for safety; exact text equality for the golden
   claim). Provide a diff summary on mismatch, fail closed.

### Capture command sketch (PowerShell 5.1 + 7 safe, read-only)

```powershell
$live = Join-Path $env:USERPROFILE '.config\opencode\opencode.json'
$template = 'D:\oc-factory-whip\config\opencode.json.template'
Get-FileHash -LiteralPath $live -Algorithm SHA256
Get-FileHash -LiteralPath $template -Algorithm SHA256
```

(Normalization is a regex pass over the parsed JSON's string values; it never
reads or stores key material. The normalized baseline is the fixture.)

---

## 3. Golden test design (phase 1 acceptance)

- Input: legacy profile (`A1 §4.1`) + redacted/captured baseline.
- Render via the new profile renderer.
- **Assertions:**
  1. Parsed JSON is deep-equal to the baseline.
  2. Rendered text equals the baseline under the same serializer.
  3. No `{{VAR}}` token remains.
  4. Inline-secret validation accepts the legacy profile (apiKey is `{file:...}`).
- **Merge-preservation assertion (separate test):** against a live config that
  contains extra providers/MCP servers, render/merge with a profile that does not
  own them and assert those entries are preserved verbatim.
- Any failure blocks phase 1 → 2 progression.

---

## 4. Notes / limitations

- This document does not store real secrets or machine paths; only structural
  facts and hashes.
- The live config can change after capture; the golden fixture is a point-in-time
  baseline tied to its recorded hash, not a live assertion.
- **F-13 resolved (Q-6, 2026-12-18, owner):** keep `config/opencode.json.template` as the portable minimum (no template edit). The Phase 1 (T072) golden baseline is the **redacted live superset** captured per §2. The profile renderer must **MERGE-preserve unknown keys** (extra providers `llama-local`/`deepseek`, remote MCP `game-dictionary`, user additions) and never clobber them. The drift is explained by these intentional live-only extras unmanaged by the portable template; no unexplained live/template drift remains. See `DECISIONS.md` Q-6.

## Canonical records
- [`DECISIONS.md`](DECISIONS.md) (Q-6), [`HANDOVER.md`](HANDOVER.md),
  [`07-findings-index.md`](07-findings-index.md)
- Repo decisions: `.harness/DECISIONS.md`, [`../../DECISIONS.md`](../../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
