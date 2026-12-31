// Model string helpers for the selector <-> OpenCode Model.Ref bridge.
//
// Selector strings look like `provider/model#variant` (e.g.
// `basalt/qwen4-local#low`, `vercel/deepseek/deepseek-v4.1-flash-1214#none`)
// or `provider/model:free` with no variant. OpenCode Model.Ref is
// `{ providerID, id, variant? }` where the provider is the first path segment
// and the remaining path (including any `:free` suffix) is the model id.

export function parseModelString(value) {
  if (value == null) return null
  if (typeof value === "object") {
    if (typeof value.providerID !== "string" || typeof value.id !== "string") return null
    const ref = { providerID: value.providerID, id: value.id }
    if (typeof value.variant === "string" && value.variant.length > 0) ref.variant = value.variant
    return ref
  }
  const raw = String(value).trim()
  if (!raw) return null
  const slash = raw.indexOf("/")
  if (slash <= 0 || slash === raw.length - 1) return null
  const providerID = raw.slice(0, slash)
  let id = raw.slice(slash + 1)
  let variant
  const hash = id.lastIndexOf("#")
  if (hash > 0 && hash < id.length - 1) {
    variant = id.slice(hash + 1)
    id = id.slice(0, hash)
  }
  if (!id) return null
  const ref = { providerID, id }
  if (variant) ref.variant = variant
  return ref
}

export function modelRefToString(ref) {
  if (!ref || typeof ref.providerID !== "string" || typeof ref.id !== "string") return null
  const suffix = typeof ref.variant === "string" && ref.variant.length > 0 ? `#${ref.variant}` : ""
  return `${ref.providerID}/${ref.id}${suffix}`
}

export function modelStringToRef(value) {
  return parseModelString(value)
}

export function baseModelString(value) {
  const ref = parseModelString(value)
  if (!ref) return null
  return `${ref.providerID}/${ref.id}`
}

function baseOf(value) {
  if (value == null) return null
  if (typeof value === "object") {
    if (typeof value.base_model === "string" && value.base_model.length > 0) return normalizeBase(value.base_model)
    if (typeof value.model === "string" && value.model.length > 0) return normalizeBase(value.model)
    return baseModelString(value)
  }
  return normalizeBase(String(value))
}

function normalizeBase(value) {
  const ref = parseModelString(value)
  return ref ? `${ref.providerID}/${ref.id}` : String(value)
}

function collectBaseSet(list) {
  const set = new Set()
  for (const entry of Array.isArray(list) ? list : []) {
    const b = baseOf(entry)
    if (b) set.add(b)
  }
  return set
}

// Classify a selector candidate as 'free' | 'local' | 'paid'.
// Free/local mirrors worker-model-select Test-PrPaidModel: not free and not
// local => paid (the paid routing guard must then allow it before any resume).
export function classifyCandidate(candidate, selectorOutput) {
  const model = typeof candidate === "string" ? candidate : candidate && candidate.model
  if (typeof model !== "string" || !model) return "paid"
  const category = typeof candidate === "object" && candidate ? candidate.category : undefined
  const base = baseOf(model)
  const buckets = (selectorOutput && selectorOutput.category_buckets) || {}
  const freeSet = collectBaseSet(buckets.free)
  const localSet = collectBaseSet(buckets.local)
  // The host profile/local provider list can name local models that the
  // selector keeps in the `lead` bucket; category_buckets.local covers them.
  if (localSet.has(base)) return "local"
  if (category === "local") return "local"
  if (freeSet.has(base)) return "free"
  if (category === "free") return "free"
  if (base.endsWith(":free")) return "free"
  return "paid"
}

export function isSafeModelString(value) {
  return typeof value === "string" && /^[A-Za-z0-9._:/@#+-]+$/.test(value)
}
