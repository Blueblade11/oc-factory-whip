import { test } from "node:test"
import assert from "node:assert/strict"
import { setup } from "../src/setup.js"

const FREE_MODEL = "commandcode/reflection/beam-contributor:free"
const FAILED_REF = { providerID: "commandcode", id: "recursive/flint-v1.1:free" }
const FAILED_FULL = "commandcode/recursive/flint-v1.1:free"
const PAID_MODEL = "vercel/deepseek/deepseek-v4.1-flash-1214#none"

function emptySelectorOutput(selected, extra = {}) {
  return {
    selected_model: selected,
    fallback_chain: selected ? [selected] : [],
    category_buckets: {
      lead: [],
      free: [FREE_MODEL],
      cheap: [PAID_MODEL],
      local: ["basalt/qwen4-local#low"],
      inactive_fallbacks: [],
    },
    tier: selected ? "free" : "none",
    ...extra,
  }
}

function makeEventChannel() {
  const buffer = []
  let wake = null
  let closed = false
  return {
    push(event) {
      buffer.push(event)
      if (wake) {
        const fn = wake
        wake = null
        fn()
      }
    },
    close() {
      closed = true
      if (wake) {
        const fn = wake
        wake = null
        fn()
      }
    },
    async *iterate(signal) {
      while (true) {
        if (buffer.length) {
          yield buffer.shift()
          continue
        }
        if (closed || signal?.aborted) return
        await new Promise((resolve) => {
          wake = resolve
          if (signal) signal.addEventListener("abort", resolve, { once: true })
        })
      }
    },
  }
}

function makeEnv(config = {}) {
  const {
    child = true,
    sessionModel = FAILED_REF,
    selector = { ok: true, candidate: FREE_MODEL, output: emptySelectorOutput(FREE_MODEL), code: 0, reason: "selected" },
    guard = { allowed: true, reason: "allowed", blockedBy: null, code: 0 },
    useEvents = false,
    options = {},
    switchError = null,
    promptError = null,
    missingSwitchModel = false,
    missingPrompt = false,
    selectorThrows = null,
  } = config

  const calls = { interrupt: [], switchModel: [], prompt: [], get: [], selector: [], guard: [] }
  const ledger = []
  const logs = []
  const hooks = {}
  let disposed = 0
  let time = 1_000_000
  const channel = useEvents ? makeEventChannel() : null

  const ctx = {
    options: { repoRoot: "C:\\fake\\repo", subscribeEvents: useEvents, ...options },
    location: { directory: "C:\\fake\\repo", project: { canonical: "C:\\fake\\repo" } },
    session: {
      get: async (input) => {
        calls.get.push(input)
        return { id: input.sessionID, parentID: child ? "ses_parent" : null, model: sessionModel }
      },
      hook: async (name, handler) => {
        hooks[name] = handler
        return {
          dispose: async () => {
            disposed++
          },
        }
      },
      interrupt: async (input) => {
        calls.interrupt.push(input)
      },
    },
    event: useEvents
      ? {
          subscribe: ({ signal }) => channel.iterate(signal),
        }
      : undefined,
  }

  if (!missingSwitchModel) {
    ctx.session.switchModel = async (input) => {
      if (switchError) throw new Error(switchError)
      calls.switchModel.push(input)
    }
  }
  if (!missingPrompt) {
    ctx.session.prompt = async (input) => {
      if (promptError) throw new Error(promptError)
      calls.prompt.push(input)
    }
  }

  const deps = {
    now: () => time,
    schedule: (fn) => fn(),
    appendLedger: async (_path, record) => {
      ledger.push(record)
    },
    log: {
      info: (m) => logs.push(["info", m]),
      warn: (m) => logs.push(["warn", m]),
      error: (m) => logs.push(["error", m]),
    },
    runners: {
      runSelector: async ({ excludes }) => {
        calls.selector.push({ excludes })
        if (selectorThrows) throw new Error(selectorThrows)
        return selector
      },
      runGuard: async ({ model, sessionID }) => {
        calls.guard.push({ model, sessionID })
        return guard
      },
    },
  }

  return {
    ctx,
    deps,
    calls,
    ledger,
    logs,
    hooks,
    channel,
    get disposed() {
      return disposed
    },
    advanceTime(ms) {
      time += ms
    },
  }
}

function retryEvent(overrides = {}) {
  return {
    sessionID: "ses_child",
    agent: "implementer",
    model: FAILED_REF,
    error: { type: "error", message: "429 Too Many Requests", status: 429 },
    attempt: 1,
    decision: { retry: true, delay: 1000 },
    ...overrides,
  }
}

async function fireRetry(hooks, event) {
  hooks.retry(event)
}

test("retry hook vetoes retry and swaps a child session onto the next free model", async () => {
  const env = makeEnv()
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent()
  await fireRetry(env.hooks, event)
  assert.deepEqual(event.decision, { retry: false })
  await cleanup.whenIdle()

  assert.equal(env.calls.selector.length, 1)
  assert.deepEqual(env.calls.selector[0].excludes, [FAILED_FULL])
  assert.equal(env.calls.guard.length, 0, "free candidate must not call the paid guard")
  assert.equal(env.calls.interrupt.length, 1)
  assert.deepEqual(env.calls.interrupt[0], { sessionID: "ses_child", resume: false })
  assert.deepEqual(env.calls.switchModel, [
    { sessionID: "ses_child", model: { providerID: "commandcode", id: "reflection/beam-contributor:free" } },
  ])
  assert.equal(env.calls.prompt.length, 1)
  assert.equal(env.calls.prompt[0].sessionID, "ses_child")
  assert.match(env.calls.prompt[0].text, /D-224 auto-swap/)
  assert.match(env.calls.prompt[0].text, /rate-limit/)
  assert.match(env.calls.prompt[0].text, /flint-v1\.1:free/)
  assert.match(env.calls.prompt[0].text, /beam-contributor:free/)

  assert.equal(env.ledger.length, 1)
  const rec = env.ledger[0]
  assert.equal(rec.outcome, "swapped")
  assert.equal(rec.source, "retry-hook")
  assert.equal(rec.sessionID, "ses_child")
  assert.equal(rec.agent, "implementer")
  assert.equal(rec.fromModel, FAILED_FULL)
  assert.equal(rec.toModel, FREE_MODEL)
  assert.equal(rec.errorClass, "rate-limit")
  assert.equal(rec.errorStatus, 429)
  assert.equal(rec.attempt, 1)
  assert.equal(rec.category, "free")
  assert.equal(rec.guard, null)
  assert.equal(rec.timestamp, new Date(1_000_000).toISOString())

  await cleanup()
  assert.equal(env.disposed, 1)
})

test("non-swap-eligible provider error is left untouched", async () => {
  const env = makeEnv()
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent({
    error: { type: "provider.invalid-request", message: "bad request", status: 400 },
    decision: { retry: true, delay: 500 },
  })
  env.hooks.retry(event)
  await cleanup.whenIdle()
  assert.deepEqual(event.decision, { retry: true, delay: 500 })
  assert.equal(env.calls.switchModel.length, 0)
  assert.equal(env.calls.selector.length, 0)
  assert.equal(env.ledger.length, 0)
  await cleanup()
})

test("local candidate swaps without calling the paid guard", async () => {
  const local = "basalt/qwen4-local#low"
  const env = makeEnv({
    selector: { ok: true, candidate: local, output: emptySelectorOutput(local), code: 0, reason: "selected" },
  })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.guard.length, 0)
  assert.deepEqual(env.calls.switchModel[0].model, { providerID: "basalt", id: "qwen4-local", variant: "low" })
  assert.equal(env.ledger[0].category, "local")
  assert.equal(env.ledger[0].outcome, "swapped")
  await cleanup()
})

test("paid candidate is fail-closed when the paid routing guard refuses", async () => {
  const env = makeEnv({
    selector: { ok: true, candidate: PAID_MODEL, output: emptySelectorOutput(PAID_MODEL), code: 0, reason: "selected" },
    guard: { allowed: false, reason: "daily budget exceeded", blockedBy: "budget", code: 1 },
  })
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent()
  env.hooks.retry(event)
  await cleanup.whenIdle()

  assert.deepEqual(event.decision, { retry: false }, "failed model is still never retried")
  assert.equal(env.calls.guard.length, 1)
  assert.deepEqual(env.calls.guard[0], { model: PAID_MODEL, sessionID: "ses_child" })
  assert.equal(env.calls.interrupt.length, 0)
  assert.equal(env.calls.switchModel.length, 0)
  assert.equal(env.calls.prompt.length, 0)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "refused")
  assert.equal(env.ledger[0].toModel, PAID_MODEL)
  assert.match(env.ledger[0].reason, /paid routing guard refused/)
  assert.equal(env.ledger[0].guard.allowed, false)
  assert.equal(env.ledger[0].guard.blockedBy, "budget")
  await cleanup()
})

test("paid candidate swaps only when the guard allows it", async () => {
  const env = makeEnv({
    selector: { ok: true, candidate: PAID_MODEL, output: emptySelectorOutput(PAID_MODEL), code: 0, reason: "selected" },
    guard: { allowed: true, reason: "allowed", blockedBy: null, code: 0 },
  })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.guard.length, 1)
  assert.deepEqual(env.calls.switchModel[0].model, {
    providerID: "vercel",
    id: "deepseek/deepseek-v4.1-flash-1214",
    variant: "none",
  })
  assert.equal(env.ledger[0].outcome, "swapped")
  assert.equal(env.ledger[0].category, "paid")
  assert.equal(env.ledger[0].guard.allowed, true)
  await cleanup()
})

test("primary sessions are refused by default and allowed with includePrimary", async () => {
  const env = makeEnv({ child: false })
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent()
  env.hooks.retry(event)
  await cleanup.whenIdle()
  assert.deepEqual(event.decision, { retry: false })
  assert.equal(env.calls.selector.length, 0)
  assert.equal(env.calls.switchModel.length, 0)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "refused")
  assert.equal(env.ledger[0].reason, "not-a-child-session")
  await cleanup()

  const env2 = makeEnv({ child: false, options: { includePrimary: true } })
  const cleanup2 = await setup(env2.ctx, env2.deps)
  env2.hooks.retry(retryEvent())
  await cleanup2.whenIdle()
  assert.equal(env2.calls.switchModel.length, 1)
  assert.equal(env2.ledger[0].outcome, "swapped")
  await cleanup2()
})

test("onlyChildSessions=false swaps primary sessions too", async () => {
  const env = makeEnv({ child: false, options: { onlyChildSessions: false } })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  await cleanup()
})

test("maxSwapsPerSession caps repeated swaps and records the cap", async () => {
  const env = makeEnv({ options: { maxSwapsPerSession: 2 } })
  const cleanup = await setup(env.ctx, env.deps)
  for (let i = 0; i < 3; i++) {
    const event = retryEvent({ attempt: i + 1 })
    env.hooks.retry(event)
    assert.deepEqual(event.decision, { retry: false })
    await cleanup.whenIdle()
  }
  assert.equal(env.calls.switchModel.length, 2)
  assert.deepEqual(
    env.ledger.map((r) => r.outcome),
    ["swapped", "swapped", "capped"],
  )
  assert.match(env.ledger[2].reason, /max swaps per session/)
  await cleanup()
})

test("selector with no candidate records no-candidate and does nothing", async () => {
  const env = makeEnv({
    selector: { ok: false, candidate: null, output: { tier: "none" }, code: 0, reason: "selector returned no eligible model" },
  })
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent()
  env.hooks.retry(event)
  await cleanup.whenIdle()
  assert.deepEqual(event.decision, { retry: false })
  assert.equal(env.calls.switchModel.length, 0)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "no-candidate")
  await cleanup()
})

test("selector throwing is recorded as an error and does not break the hook", async () => {
  const env = makeEnv({ selectorThrows: "selector blew up" })
  const cleanup = await setup(env.ctx, env.deps)
  const event = retryEvent()
  env.hooks.retry(event)
  await cleanup.whenIdle()
  assert.deepEqual(event.decision, { retry: false })
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "error")
  assert.equal(env.ledger[0].stage, "unexpected")
  assert.match(env.ledger[0].reason, /selector blew up/)
  await cleanup()
})

test("selector returning the failed model is refused", async () => {
  const env = makeEnv({
    selector: { ok: true, candidate: FAILED_FULL, output: emptySelectorOutput(FAILED_FULL), code: 0, reason: "selected" },
  })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 0)
  assert.equal(env.ledger[0].outcome, "refused")
  assert.equal(env.ledger[0].reason, "selector returned the failed model")
  await cleanup()
})

test("switchModel failure records error without prompting", async () => {
  const env = makeEnv({ switchError: "switch refused" })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.prompt.length, 0)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "error")
  assert.equal(env.ledger[0].stage, "switchModel")
  assert.match(env.ledger[0].reason, /switch refused/)
  await cleanup()
})

test("prompt failure records error with switched=true and still counts the swap", async () => {
  const env = makeEnv({ promptError: "prompt refused" })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "error")
  assert.equal(env.ledger[0].stage, "prompt")
  assert.equal(env.ledger[0].switched, true)
  assert.match(env.ledger[0].reason, /prompt refused/)

  // The swap was applied, so the session's swap budget is consumed.
  env.hooks.retry(retryEvent({ attempt: 2 }))
  await cleanup.whenIdle()
  assert.equal(env.ledger.length, 2)
  assert.equal(env.ledger[1].toModel, FREE_MODEL, "second failure may swap again (budget not exhausted)")
  await cleanup()
})

test("missing switchModel or prompt surfaces as an error record", async () => {
  const env = makeEnv({ missingSwitchModel: true })
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.ledger[0].outcome, "error")
  assert.equal(env.ledger[0].stage, "switchModel")
  await cleanup()

  const env2 = makeEnv({ missingPrompt: true })
  const cleanup2 = await setup(env2.ctx, env2.deps)
  env2.hooks.retry(retryEvent())
  await cleanup2.whenIdle()
  assert.equal(env2.ledger[0].outcome, "error")
  assert.equal(env2.ledger[0].stage, "prompt")
  assert.equal(env2.ledger[0].switched, true)
  await cleanup2()
})

test("event fallback swaps on session.step.failed and dedupes repeated failures", async () => {
  const env = makeEnv({ useEvents: true })
  const cleanup = await setup(env.ctx, env.deps)
  // Give the subscription loop a tick to attach.
  await new Promise((resolve) => setTimeout(resolve, 5))

  env.channel.push({
    id: "evt_1",
    type: "session.step.failed",
    data: { sessionID: "ses_child", assistantMessageID: "msg_1", error: { type: "error", message: "429", status: 429 } },
  })
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].source, "event:session.step.failed")
  assert.equal(env.ledger[0].outcome, "swapped")

  // Same error class inside the duplicate window (the retry scheduled event
  // for the failure we just swapped) must not double-swap.
  env.channel.push({
    id: "evt_2",
    type: "session.retry.scheduled",
    data: { sessionID: "ses_child", assistantMessageID: "msg_1", attempt: 1, at: 1, error: { type: "error", message: "429", status: 429 } },
  })
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  assert.equal(env.ledger.length, 1)

  // A different swap-eligible class after the window swaps again.
  env.advanceTime(60_000)
  env.channel.push({
    id: "evt_3",
    type: "session.step.failed",
    data: {
      sessionID: "ses_child",
      assistantMessageID: "msg_2",
      error: { type: "x", message: "upstream model provider is temporarily unavailable" },
    },
  })
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 2)
  assert.equal(env.ledger.length, 2)
  assert.equal(env.ledger[1].errorClass, "provider.unavailable")

  // Duplicate event ids are ignored.
  env.advanceTime(60_000)
  env.channel.push({
    id: "evt_3",
    type: "session.step.failed",
    data: { sessionID: "ses_child", assistantMessageID: "msg_3", error: { type: "error", message: "429", status: 429 } },
  })
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 2)

  await cleanup()
})

test("event fallback ignores non-swap-eligible errors and unrelated events", async () => {
  const env = makeEnv({ useEvents: true })
  const cleanup = await setup(env.ctx, env.deps)
  await new Promise((resolve) => setTimeout(resolve, 5))
  env.channel.push({ id: "e1", type: "session.step.started", data: { sessionID: "ses_child" } })
  env.channel.push({
    id: "e2",
    type: "session.step.failed",
    data: { sessionID: "ses_child", assistantMessageID: "m", error: { type: "provider.invalid-request", message: "bad", status: 400 } },
  })
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup.whenIdle()
  assert.equal(env.calls.selector.length, 0)
  assert.equal(env.ledger.length, 0)
  await cleanup()
})

test("concurrent triggers for the same session are deduped while in flight", async () => {
  const env = makeEnv()
  const queue = []
  env.deps.schedule = (fn) => queue.push(fn)
  const cleanup = await setup(env.ctx, env.deps)

  env.hooks.retry(retryEvent())
  env.hooks.retry(retryEvent({ attempt: 2 }))
  assert.equal(queue.length, 1, "second trigger while inflight must be skipped")

  queue.shift()()
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  assert.equal(env.ledger.length, 1)
  await cleanup()
})

test("cleanup aborts the event stream, disposes the hook and is idempotent", async () => {
  const env = makeEnv({ useEvents: true })
  const cleanup = await setup(env.ctx, env.deps)
  await new Promise((resolve) => setTimeout(resolve, 5))
  await cleanup()
  assert.equal(env.disposed, 1)
  await cleanup()
  assert.equal(env.disposed, 2)
})

test("options customize maxSwapsPerSession, selector/guard scripts and resumePrompt", async () => {
  let runnerArgs = null
  const env = makeEnv({
    options: {
      maxSwapsPerSession: 1,
      resumePrompt: "SWAP {errorClass}: {from} => {to}",
    },
  })
  const originalCreate = env.deps.runners
  env.deps.runners = {
    runSelector: async (args) => {
      runnerArgs = args
      return originalCreate.runSelector(args)
    },
    runGuard: originalCreate.runGuard,
  }
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.deepEqual(runnerArgs.excludes, [FAILED_FULL])
  assert.equal(env.calls.prompt[0].text, `SWAP rate-limit: ${FAILED_FULL} => ${FREE_MODEL}`)

  env.hooks.retry(retryEvent({ attempt: 2 }))
  await cleanup.whenIdle()
  assert.equal(env.calls.switchModel.length, 1)
  assert.equal(env.ledger[1].outcome, "capped")
  await cleanup()
})

test("does not register a retry hook when session.hook is unavailable", async () => {
  const env = makeEnv()
  delete env.ctx.session.hook
  const cleanup = await setup(env.ctx, env.deps)
  assert.equal(Object.keys(env.hooks).length, 0)
  await cleanup()
})

test("selector failure in default runners (missing script) records no-candidate", async () => {
  const env = makeEnv()
  env.ctx.options.repoRoot = "C:\\definitely-not-a-real-repo-path-xyz"
  delete env.ctx.options.selectorScript
  env.deps.runners = undefined
  const cleanup = await setup(env.ctx, env.deps)
  env.hooks.retry(retryEvent())
  await cleanup.whenIdle()
  assert.equal(env.ledger.length, 1)
  assert.equal(env.ledger[0].outcome, "no-candidate")
  await cleanup()
})
