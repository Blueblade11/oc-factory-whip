// D-224 swap-eligible provider error classification.
//
// Mirror of tools/worker-429-detect.ps1 Get-WorkerSwapErrorClass so the plugin
// and the repo tooling classify the same provider failures into the same
// classes (issue #1064 / #1066). Returns the class string or null for
// non-swap-eligible errors.
export function classifySwapError(error) {
  if (!error || typeof error !== "object") return null
  const type = typeof error.type === "string" ? error.type : error.type == null ? "" : String(error.type)
  const status = error.status == null ? "" : String(error.status)
  const message = typeof error.message === "string" ? error.message : error.message == null ? "" : String(error.message)

  if (status === "429" || /rate.?limit/i.test(type) || /\b429\b|rate.?limit|too many requests|quota exceeded|usage limit/i.test(message)) {
    return "rate-limit"
  }
  if (/go-active/i.test(type) || /opencode\s+go\s+is\s+active/i.test(message)) {
    return "provider.go-active"
  }
  if (/provider\s+rejected\s+this\s+request/i.test(message)) {
    return "provider.rejected"
  }
  if (/upstream\s+model\s+provider\s+is\s+temporarily\s+unavailable/i.test(message)) {
    return "provider.unavailable"
  }
  if (/provider\s+health\s+probe\s+skipped/i.test(message)) {
    return "provider.health-probe-skipped"
  }
  return null
}
