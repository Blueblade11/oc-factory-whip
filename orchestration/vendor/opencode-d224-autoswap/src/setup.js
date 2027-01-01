// D-224 automatic in-session model swap (T1090 / #1066).
//
// Watches swap-eligible provider failures on child sessions, vetoes any retry
// on the failed model, and resumes the SAME session on the next selector-chain
// model. Paid candidates are fail-closed behind tools/paid-routing-guard.ps1.
// Every decision (swapped / refused / no-candidate / capped / error) is
// recorded to the JSONL ledger.
//
// The core is dependency-injectable (`deps`) so node:test can drive it without
// a running OpenCode server or PowerShell.

import { existsSync } from "node:fs"
import path from "node:path"
import { classifySwapError } from "./classify.js"
import { appendLedger as fsAppendLedger } from "./ledger.js"
import {
  baseModelString,
  classifyCandidate,
  modelRefToString,
  parseModelString,
} from "./model-string.js"
import { createDefaultRunners } from "./runner.js"

export const PLUGIN_ID = "opencode-d224-autoswap"

export const DEFAULT_OPTIONS = Object.freeze({
  maxSwapsPerSession: 3,
  onlyChildSessions: true,
  includePrimary: false,
  subscribeEvents: true,
  eventDuplicateWindowMs: 10000,
  commandTimeoutMs: 30000,
  resumePrompt:
    "[D-224 auto-swap] Your previous model failed ({errorClass}). Continue the same task from where you stopped; do not restart completed work. Model swapped from {from} to {to}.",
})

const LOG_PREFIX = "[" + PLUGIN_ID + "]"

function normalizeOptions(raw) {
  const opts = raw && typeof raw === "object" ? raw : {}
  const merged = { ...DEFAULT_OPTIONS }
  if (Number.isFinite(opts.maxSwapsPerSession) && opts.maxSwapsPerSession >= 0) {
    merged.maxSwapsPerSession = Math.floor(opts.maxSwapsPerSession)
  }
  if (typeof opts.onlyChildSessions === "boolean") merged.onlyChildSessions = opts.onlyChildSessions
  if (typeof opts.includePrimary === "boolean") merged.includePrimary = opts.includePrimary
  if (typeof opts.subscribeEvents === "boolean") merged.subscribeEvents = opts.subscribeEvents
  if (Number.isFinite(opts.eventDuplicateWindowMs) && opts.eventDuplicateWindowMs >= 0) {
    merged.eventDuplicateWindowMs = opts.eventDuplicateWindowMs
  }
  if (Number.isFinite(opts.commandTimeoutMs) && opts.commandTimeoutMs > 0) {
    merged.commandTimeoutMs = opts.commandTimeoutMs
  }
  if (typeof opts.resumePrompt === "string" && opts.resumePrompt.trim()) merged.resumePrompt = opts.resumePrompt
  for (const key of ["selectorScript", "paidGuardScript", "powershellPath", "repoRoot", "ledgerPath"]) {
    if (typeof opts[key] === "string" && opts[key].trim()) merged[key] = opts[key].trim()
  }
  return merged
}

// Find the repository root that owns tools/worker-model-select.ps1 by walking
// up from the plugin location (project canonical, then directory, then cwd).
export function resolveRepoRoot(candidates) {
  const starts = []
  for (const start of candidates) {
    if (typeof start === "string" && start.trim() && !starts.includes(start)) starts.push(start)
  }
  for (const start of starts) {
    let dir = path.resolve(start)
    for (let depth = 0; depth < 12; depth++) {
      if (existsSync(path.join(dir, "tools", "worker-model-select.ps1"))) return dir
      const parent = path.dirname(dir)
      if (parent === dir) break
      dir = parent
    }
  }
  return null
}

function resolveLocationRoot(options, ctx) {
  if (options.repoRoot) return options.repoRoot
  const loc = ctx && ctx.location
  const starts = [loc && loc.project && loc.project.canonical, loc && loc.directory, process.cwd()]
  return resolveRepoRoot(starts) ?? (loc && loc.project && loc.project.canonical) ?? (loc && loc.directory) ?? process.cwd()
}

function resolveLedgerPath(options, repoRoot) {
  if (options.ledgerPath) return options.ledgerPath
  return path.join(repoRoot, "orchestration", "state", "d224-autoswap-ledger.jsonl")
}

function sessionInfo(result) {
  if (!result || typeof result !== "object") return null
  if (result.data && typeof result.data === "object" && (result.data.id || result.data.parentID !== undefined)) {
    return result.data
  }
  return result
}

function describedError(error) {
  if (!error || typeof error !== "object") return { type: null, message: null, status: null }
  return {
    type: error.type == null ? null : String(error.type),
    message: error.message == null ? null : String(error.message),
    status: error.status == null ? null : Number.isFinite(Number(error.status)) ? Number(error.status) : String(error.status),
  }
}

function modelStrings(ref) {
  if (!ref) return { full: null, base: null }
  const stringRef = typeof ref === "string" ? parseModelString(ref) : ref
  const full = typeof ref === "string" ? (parseModelString(ref) ? modelRefToString(parseModelString(ref)) : null) : modelRefToString(ref)
  const base = baseModelString(stringRef)
  return { full, base }
}

function uniqueList(values) {
  const out = []
  for (const value of values) {
    if (typeof value === "string" && value && !out.includes(value)) out.push(value)
  }
  return out
}

export async function setup(ctx, deps = {}) {
  const options = normalizeOptions(ctx && ctx.options)
  const repoRoot = resolveLocationRoot(options, ctx)
  const ledgerPath = resolveLedgerPath(options, repoRoot)
  const now = typeof deps.now === "function" ? deps.now : () => Date.now()
  const schedule = typeof deps.schedule === "function" ? deps.schedule : (fn) => setTimeout(fn, 0)
  const appendLedger = typeof deps.appendLedger === "function" ? deps.appendLedger : fsAppendLedger
  const log = deps.log ?? {
    info: (msg) => console.log(LOG_PREFIX + " " + msg),
    warn: (msg) => console.warn(LOG_PREFIX + " " + msg),
    error: (msg) => console.error(LOG_PREFIX + " " + msg),
  }

  const runners =
    deps.runners ??
    createDefaultRunners({
      repoRoot,
      options: { ...options, commandTimeoutMs: options.commandTimeoutMs },
      deps: deps.runPowerShell ? { runPowerShell: deps.runPowerShell } : {},
    })

  const inflight = new Set()
  const pending = new Set()
  const swapCounts = new Map()
  const lastFailure = new Map()

  async function record(entry) {
    const record = {
      timestamp: new Date(now()).toISOString(),
      plugin: PLUGIN_ID,
      ...entry,
    }
    try {
      await appendLedger(ledgerPath, record)
    } catch (error) {
      log.error("ledger append failed: " + (error && error.message ? error.message : String(error)))
    }
    return record
  }

  async function loadSession(sessionID) {
    if (!ctx || !ctx.session || typeof ctx.session.get !== "function") return null
    try {
      return sessionInfo(await ctx.session.get({ sessionID }))
    } catch (error) {
      log.warn("session.get failed for " + sessionID + ": " + (error && error.message ? error.message : String(error)))
      return null
    }
  }

  async function performSwap({ sessionID, agent, failedRef, error, attempt, source }) {
    const errorClass = classifySwapError(error)
    if (!errorClass) return { outcome: "skipped", reason: "not-swap-eligible" }

    const info = await loadSession(sessionID)
    const parentID = info && info.parentID ? info.parentID : null
    if (options.onlyChildSessions && !options.includePrimary && !parentID) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: modelStrings(failedRef ?? (info && info.model)).full,
        toModel: null,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "refused",
        reason: "not-a-child-session",
        guard: null,
      })
      return { outcome: "refused", reason: "not-a-child-session" }
    }

    const used = swapCounts.get(sessionID) ?? 0
    const from = modelStrings(failedRef ?? (info && info.model))
    if (used >= options.maxSwapsPerSession) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: null,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "capped",
        reason: "max swaps per session reached (" + options.maxSwapsPerSession + ")",
        guard: null,
      })
      return { outcome: "capped" }
    }

    const excludes = uniqueList([from.full, from.base])
    const selection = await runners.runSelector({ excludes })
    if (!selection.ok) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: null,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "no-candidate",
        reason: selection.reason ?? "selector returned no candidate",
        guard: null,
      })
      return { outcome: "no-candidate", reason: selection.reason }
    }

    const candidate = selection.candidate
    const candidateRef = parseModelString(candidate)
    if (!candidateRef || !modelRefToString(candidateRef)) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: candidate,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "no-candidate",
        reason: "unparsable candidate model string",
        guard: null,
      })
      return { outcome: "no-candidate", reason: "unparsable candidate model string" }
    }
    const to = modelStrings(candidateRef)
    if ((from.full && to.full && from.full === to.full) || (from.base && to.base && from.base === to.base)) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: to.full,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "refused",
        reason: "selector returned the failed model",
        guard: null,
      })
      return { outcome: "refused", reason: "selector returned the failed model" }
    }

    const category = classifyCandidate(candidate, selection.output)
    let guard = null
    if (category === "paid") {
      const verdict = await runners.runGuard({ model: candidate, sessionID })
      guard = {
        allowed: verdict.allowed === true,
        reason: verdict.reason ?? null,
        blockedBy: verdict.blockedBy ?? null,
        code: verdict.code ?? null,
      }
      if (verdict.allowed !== true) {
        await record({
          source,
          sessionID,
          agent: agent ?? null,
          fromModel: from.full,
          toModel: to.full,
          errorClass,
          errorType: describedError(error).type,
          errorStatus: describedError(error).status,
          attempt: attempt ?? null,
          outcome: "refused",
          reason: "paid routing guard refused: " + (verdict.reason ?? "not allowed"),
          guard,
        })
        return { outcome: "refused", reason: "paid-guard", guard }
      }
    }

    const swing = async (fn) => {
      try {
        return { ok: true, value: await fn() }
      } catch (error) {
        return { ok: false, error: error && error.message ? error.message : String(error) }
      }
    }

    // Best-effort interrupt of the stuck execution; failure is non-fatal.
    if (ctx && ctx.session && typeof ctx.session.interrupt === "function") {
      await swing(() => ctx.session.interrupt({ sessionID, resume: false }))
    }

    const switched = await swing(() => ctx.session.switchModel({ sessionID, model: candidateRef }))
    if (!switched.ok) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: to.full,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "error",
        stage: "switchModel",
        reason: switched.error,
        guard,
      })
      return { outcome: "error", stage: "switchModel" }
    }

    const text = options.resumePrompt
      .replaceAll("{errorClass}", errorClass)
      .replaceAll("{from}", from.full ?? "unknown")
      .replaceAll("{to}", to.full ?? candidate)

    let prompted = false
    let promptError = null
    if (ctx && ctx.session && typeof ctx.session.prompt === "function") {
      const pr = await swing(() => ctx.session.prompt({ sessionID, text }))
      prompted = pr.ok
      if (!pr.ok) promptError = pr.error
    }

    swapCounts.set(sessionID, used + 1)
    lastFailure.set(sessionID, { at: now(), errorClass })

    if (!prompted) {
      await record({
        source,
        sessionID,
        agent: agent ?? null,
        fromModel: from.full,
        toModel: to.full,
        errorClass,
        errorType: describedError(error).type,
        errorStatus: describedError(error).status,
        attempt: attempt ?? null,
        outcome: "error",
        stage: "prompt",
        switched: true,
        reason: promptError ?? "session.prompt unavailable",
        guard,
      })
      return { outcome: "error", stage: "prompt", toModel: to.full }
    }

    await record({
      source,
      sessionID,
      agent: agent ?? null,
      fromModel: from.full,
      toModel: to.full,
      category,
      errorClass,
      errorType: describedError(error).type,
      errorStatus: describedError(error).status,
      attempt: attempt ?? null,
      outcome: "swapped",
      reason: "resumed same session on next selector-chain model",
      guard,
    })
    log.info("swapped " + sessionID + " " + (from.full ?? "?") + " -> " + to.full + " (" + errorClass + ")")
    return { outcome: "swapped", toModel: to.full }
  }

  // Trigger one swap asynchronously; never throws out of a hook or event.
  function triggerSwap(input) {
    const sessionID = input && input.sessionID
    if (!sessionID) return Promise.resolve({ outcome: "skipped", reason: "no-session" })
    if (inflight.has(sessionID)) return Promise.resolve({ outcome: "skipped", reason: "inflight" })
    inflight.add(sessionID)
    const promise = new Promise((resolve) => {
      const run = async () => {
        try {
          const result = await performSwap(input)
          resolve(result)
        } catch (error) {
          log.error("swap flow failed: " + (error && error.stack ? error.stack : String(error)))
          await record({
            source: input.source ?? "unknown",
            sessionID,
            agent: input.agent ?? null,
            fromModel: null,
            toModel: null,
            errorClass: null,
            errorType: null,
            errorStatus: null,
            attempt: input.attempt ?? null,
            outcome: "error",
            stage: "unexpected",
            reason: error && error.message ? error.message : String(error),
            guard: null,
          })
          resolve({ outcome: "error" })
        } finally {
          inflight.delete(sessionID)
        }
      }
      schedule(() => void run())
    })
    pending.add(promise)
    void promise.finally(() => pending.delete(promise))
    return promise
  }

  const registrations = []

  // Primary trigger: the retry hook runs for every provider failure before any
  // retry is scheduled. Veto the retry (never retry the failed model, D-224)
  // and hand off to the async swap flow.
  if (ctx && ctx.session && typeof ctx.session.hook === "function") {
    try {
      const registration = await ctx.session.hook("retry", (event) => {
        if (!event || typeof event.sessionID !== "string") return
        const errorClass = classifySwapError(event.error)
        if (!errorClass) return
        event.decision = { retry: false }
        void triggerSwap({
          sessionID: event.sessionID,
          agent: event.agent,
          failedRef: event.model,
          error: event.error,
          attempt: event.attempt,
          source: "retry-hook",
        })
      })
      if (registration) registrations.push(registration)
    } catch (error) {
      log.error("retry hook registration failed: " + (error && error.message ? error.message : String(error)))
    }
  }

  // Fallback trigger: provider failure events for cases the retry hook does
  // not see (e.g. terminal failures). Deduped by the inflight set and a
  // short per-session duplicate window that swallows the event emitted for the
  // failure the retry hook just handled.
  const abort = new AbortController()
  const handledEvents = new Set()
  const handleEvent = (event) => {
    if (!event || !event.data) return
    if (event.type !== "session.step.failed" && event.type !== "session.retry.scheduled") return
    const data = event.data
    if (typeof data.sessionID !== "string") return
    if (event.id) {
      if (handledEvents.has(event.id)) return
      handledEvents.add(event.id)
      if (handledEvents.size > 5000) handledEvents.delete(handledEvents.values().next().value)
    }
    const errorClass = classifySwapError(data.error)
    if (!errorClass) return
    if (inflight.has(data.sessionID)) return
    const recent = lastFailure.get(data.sessionID)
    if (recent && recent.errorClass === errorClass && now() - recent.at < options.eventDuplicateWindowMs) return
    void triggerSwap({
      sessionID: data.sessionID,
      agent: undefined,
      failedRef: undefined,
      error: data.error,
      attempt: typeof data.attempt === "number" ? data.attempt : undefined,
      source: "event:" + event.type,
    })
  }

  let subscriptionTask = null
  if (options.subscribeEvents && ctx && ctx.event && typeof ctx.event.subscribe === "function") {
    subscriptionTask = (async () => {
      while (!abort.signal.aborted) {
        try {
          for await (const event of ctx.event.subscribe({ signal: abort.signal })) {
            handleEvent(event)
          }
        } catch (error) {
          if (abort.signal.aborted) return
          log.warn("event stream failed; retrying: " + (error && error.message ? error.message : String(error)))
        }
        if (!abort.signal.aborted) await new Promise((resolve) => setTimeout(resolve, 1000))
      }
    })()
  }

  const cleanup = async () => {
    abort.abort()
    try {
      await Promise.allSettled(registrations.map((registration) => (registration && typeof registration.dispose === "function" ? registration.dispose() : undefined)))
    } catch {
      // best effort
    }
    if (subscriptionTask) await Promise.resolve(subscriptionTask).catch(() => undefined)
  }
  cleanup.dispose = cleanup
  cleanup.whenIdle = async () => {
    while (pending.size) await Promise.allSettled([...pending])
  }
  return cleanup
}
