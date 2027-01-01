import { test } from "node:test"
import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"
import {
  buildPowerShellCommand,
  createDefaultRunners,
  parseJsonOutput,
  psQuote,
  runPowerShell,
} from "../src/runner.js"

// Any existing file satisfies the runners' fail-closed script-existence check;
// the injected runPowerShell never executes it.
const existingScript = fileURLToPath(import.meta.url)

test("psQuote doubles single quotes", () => {
  assert.equal(psQuote("plain"), "'plain'")
  assert.equal(psQuote("it's"), "'it''s'")
})

test("buildPowerShellCommand emits array literal for arrays and bare switches for true", () => {
  const cmd = buildPowerShellCommand("C:\\repo\\tools\\sel.ps1", {
    Depth: 1,
    SkipLocalProbe: true,
    ExcludeModel: ["a/b", "c/d#low"],
    Json: true,
    Missing: undefined,
    Off: false,
  })
  assert.equal(
    cmd,
    "& 'C:\\repo\\tools\\sel.ps1' -Depth '1' -SkipLocalProbe -ExcludeModel @('a/b','c/d#low') -Json",
  )
})

test("parseJsonOutput extracts the JSON object from noisy output", () => {
  assert.deepEqual(parseJsonOutput('warning line\n{\n "a": 1\n}\n'), { a: 1 })
  assert.equal(parseJsonOutput(""), null)
  assert.equal(parseJsonOutput("no json"), null)
  assert.equal(parseJsonOutput("{broken"), null)
})

test("runSelector succeeds with selected model", async () => {
  let seen = null
  const runners = createDefaultRunners({
    repoRoot: "C:\\repo",
    options: { selectorScript: existingScript },
    deps: {
      runPowerShell: async (command) => {
        seen = command
        return {
          code: 0,
          stdout: JSON.stringify({
            selected_model: "commandcode/reflection/beam-contributor:free",
            fallback_chain: ["commandcode/reflection/beam-contributor:free"],
            category_buckets: { free: ["commandcode/reflection/beam-contributor:free"], local: [] },
          }),
          stderr: "",
        }
      },
    },
  })
  const res = await runners.runSelector({ excludes: ["vercel/x#none", "vercel/x", "vercel/x", "bad';x"] })
  assert.equal(res.ok, true)
  assert.equal(res.candidate, "commandcode/reflection/beam-contributor:free")
  assert.match(seen, /-Depth '1'/)
  assert.match(seen, /-SkipLocalProbe/)
  assert.match(seen, /-ExcludeModel @\('vercel\/x#none','vercel\/x'\)/)
  assert.doesNotMatch(seen, /bad/)
})

test("runSelector fails closed on no candidate, non-zero exit, or unparsable output", async () => {
  const make = (result) =>
    createDefaultRunners({
      repoRoot: "C:\\repo",
      options: { selectorScript: existingScript },
      deps: { runPowerShell: async () => result },
    })

  const empty = await make({ code: 0, stdout: JSON.stringify({ selected_model: "", tier: "none" }), stderr: "" }).runSelector()
  assert.equal(empty.ok, false)
  assert.match(empty.reason, /no eligible model/)

  const nonzero = await make({ code: 1, stdout: JSON.stringify({ selected_model: "a/b" }), stderr: "" }).runSelector()
  assert.equal(nonzero.ok, false)

  const garbage = await make({ code: 0, stdout: "not json", stderr: "boom" }).runSelector()
  assert.equal(garbage.ok, false)
  assert.match(garbage.reason, /unparsable/)
})

test("runGuard is fail-closed: allowed only on exit 0 with allowed === true", async () => {
  const make = (result) =>
    createDefaultRunners({
      repoRoot: "C:\\repo",
      options: { paidGuardScript: existingScript },
      deps: { runPowerShell: async () => result },
    })

  const ok = await make({
    code: 0,
    stdout: JSON.stringify({ allowed: true, reason: "allowed" }),
    stderr: "",
  }).runGuard({ model: "vercel/x#none", sessionID: "ses_1" })
  assert.equal(ok.allowed, true)

  const blocked = await make({
    code: 1,
    stdout: JSON.stringify({ allowed: false, reason: "daily budget exceeded", blocked_by: "budget" }),
    stderr: "",
  }).runGuard({ model: "vercel/x#none", sessionID: "ses_1" })
  assert.equal(blocked.allowed, false)
  assert.equal(blocked.blockedBy, "budget")

  const lyingExit = await make({
    code: 1,
    stdout: JSON.stringify({ allowed: true, reason: "allowed" }),
    stderr: "",
  }).runGuard({ model: "vercel/x#none", sessionID: "ses_1" })
  assert.equal(lyingExit.allowed, false)

  const unparsable = await make({ code: 0, stdout: "not json", stderr: "err" }).runGuard({
    model: "vercel/x#none",
    sessionID: "ses_1",
  })
  assert.equal(unparsable.allowed, false)
})

test("runGuard builds the documented guard invocation", async () => {
  let seen = null
  const runners = createDefaultRunners({
    repoRoot: "C:\\repo",
    options: { paidGuardScript: existingScript },
    deps: {
      runPowerShell: async (command) => {
        seen = command
        return { code: 0, stdout: JSON.stringify({ allowed: true }), stderr: "" }
      },
    },
  })
  await runners.runGuard({ model: "vercel/deepseek/deepseek-v4.1-flash-1214#none", sessionID: "ses_abc" })
  assert.ok(seen.startsWith("& '" + existingScript + "'"), seen)
  assert.match(seen, /-Mode 'guard'/)
  assert.match(seen, /-Model 'vercel\/deepseek\/deepseek-v4\.1-flash-1214#none'/)
  assert.match(seen, /-SessionId 'ses_abc'/)
  assert.match(seen, /-Json/)
})

const pwshAvailable = (() => {
  try {
    return spawnSync("pwsh", ["-NoProfile", "-Command", "exit 0"], { windowsHide: true }).status === 0
  } catch {
    return false
  }
})()

test("runPowerShell executes a real pwsh command", { skip: !pwshAvailable }, async () => {
  const res = await runPowerShell("Write-Output '{\"ok\":true}'", { timeoutMs: 20000 })
  assert.equal(res.code, 0, res.stderr)
  assert.deepEqual(parseJsonOutput(res.stdout), { ok: true })
})

test("runPowerShell reports non-zero exit and timeout", { skip: !pwshAvailable }, async () => {
  const fail = await runPowerShell("Write-Error 'nope'; exit 3", { timeoutMs: 20000 })
  assert.equal(fail.code, 3)
  const slow = await runPowerShell("Start-Sleep -Seconds 10", { timeoutMs: 300 })
  assert.equal(slow.code, 124)
  assert.equal(slow.timedOut, true)
})
