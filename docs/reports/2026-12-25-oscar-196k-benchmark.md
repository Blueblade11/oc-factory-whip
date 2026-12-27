# Oscar 196K Usable-Context Benchmark (T560)

Issue #745, epic #741 workstream 4. Scope: methodology + measured/unmeasured dimensions only; no live-config changes; no premium DeepSeek V4 Pro.

## 1. Hard gate

Usable context = n_ctx - reserve, reserve = reasoning overhead 32768 + tool/structured overhead 8192 = 40960 tokens. Gate: usable >= 196000.

Probe evidence: `.harness/evidence/T560/v1-models.json` (GET /v1/models with bearer key, 2026-12-25; resident model untouched).

| Candidate | n_ctx | reserve | usable | gate (>=196000) |
|---|---:|---:|---:|---|
| qwen4-local | 262144 | 40960 | 221184 | PASS |
| qwen4-workers | 65536 | 40960 | 24576 | FAIL |

## 2. Methodology

Dimensions and measurable thresholds (documented reproducible procedure; probe commands in section 5):

- Long-context: needle-in-haystack recall at 196K and 224K input; PASS if recall >= 95% across 5 trials.
- Tools: multi-step tool-call success rate over 20 scripted tasks; PASS if >= 90%.
- Structured output: JSON schema conformance over 50 prompts; PASS if >= 98%.
- Decomposition: subtask completion / budget adherence over 10 tasks; PASS if >= 85% and no budget overrun.
- Recovery: error-recovery success over 20 injected failures; PASS if >= 80%.
- Resource profile (VRAM/RAM/KV): measured via nvidia-smi / /proc or Basalt status; PASS if peak VRAM <= 24 GB and RAM <= 64 GB at 196K.
- Reliability: crash/retry rate over 50 runs; PASS if >= 99%.
- Quantization: quality delta vs fp16 baseline on a fixed eval set; PASS if delta <= 3%.
- Cost: cost per 1M usable tokens; reported, no pass threshold (informational).

Probe design: a reproducible probe procedure (section 5) runs prompts via /v1/chat/completions without switching resident model; raw outputs saved under `.harness/evidence/T560/`. Status: NOT RUN — blocker: probe procedure not yet executed; no synthetic numbers invented. All dimension results below are explicitly unmeasured.

## 3. Candidates

### qwen4-local (primary, >=196K)
- n_ctx 262144; usable 221184 (PASS gate).
- Quantization/KV: int8 KV (default per probe), slots 1, multimodal input.
- Residency: loaded.
- Resource estimate (assumptions, not measured): weights ~? unknown; KV int8 at 221K ~ (221184 * layers * heads * head_dim * 2 bytes) unmeasured; VRAM/RAM unmeasured. Blocker: no nvidia-smi snapshot captured.
- Cost model (assumptions): local hardware amortization + electricity; no API cost. Unmeasured cost data; labeled unmeasured.
- Reliability/quality dimensions: unmeasured (blocker: probe not run).

### qwen4-workers (contrast, fails gate)
- n_ctx 65536; usable 24576 (FAIL gate). 4 slots.
- Quantization/KV: int8 KV, text-only.
- Resource/cost/reliability: unmeasured (same blocker).

Second >=196K candidate: none in local catalogue (/v1/models returns only the two presets above). Config scan: `config/opencode.json.template` and `orchestration/docs` reference only these presets; no additional >=196K economical candidate. Therefore only qwen4-local qualifies; qwen4-workers documented as rejected contrast.

## 4. Quantization effects

Impact on effective context, KV cache footprint, quality/reliability risk, throughput: unmeasured. Cited source: probe reports KV modes fp16/int8/nvfp4/k8v4/k8v5 (int8 default). Quantization effects not benchmarked; blocker: no eval run. Risk note (unmeasured): lower precision KV reduces footprint but may affect recall; needs measurement.

## 5. Probe commands (reproducible)

```
$k=(Get-Content 'C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt' -Raw).Trim()
Invoke-RestMethod -Headers @{Authorization="Bearer $k"} -Uri http://127.0.0.1:8080/v1/models
```
Chat probe (example, not yet run):
```
Invoke-RestMethod -Method Post -Headers @{Authorization="Bearer $k";'Content-Type'='application/json'} -Uri http://127.0.0.1:8080/v1/chat/completions -Body '{"model":"qwen4-local","messages":[{"role":"user","content":"..."}]}'
```
Raw outputs to `.harness/evidence/T560/`.

## 6. Total cost + recommendation + migration

Total cost: unmeasured (no cost data; assumptions: local electricity + amortized GPU). Recommendation: qwen4-local is the only economical >=196K candidate in pool; keep assignment configurable via config (no live-config edits). Migration plan: (1) document candidate in config as option, (2) add probe script, (3) run dimensions, (4) re-evaluate before switching; no premium models; no live-config changes.

## 7. Evidence

- `.harness/evidence/T560/v1-models.json` (probe, measured).
- All other dimensions: explicitly unmeasured with blockers above.

## 8. Measured vs unmeasured summary

Measured: n_ctx, KV modes, slots, residency, multimodality (from probe). Unmeasured: long-context, tools, structured output, decomposition, recovery, resource profile, reliability, quantization effects, cost — blocker: probe/benchmark harness not run; no fabricated numbers.
