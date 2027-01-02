import { test } from "node:test"
import assert from "node:assert/strict"
import {
  baseModelString,
  classifyCandidate,
  isSafeModelString,
  modelRefToString,
  parseModelString,
} from "../src/model-string.js"

test("parses provider/model#variant", () => {
  assert.deepEqual(parseModelString("basalt/qwen4-local#low"), {
    providerID: "basalt",
    id: "qwen4-local",
    variant: "low",
  })
})

test("keeps nested id path and :free suffix", () => {
  assert.deepEqual(parseModelString("commandcode/reflection/beam-contributor:free"), {
    providerID: "commandcode",
    id: "reflection/beam-contributor:free",
  })
  assert.deepEqual(parseModelString("vercel/deepseek/deepseek-v4.1-flash-1214#none"), {
    providerID: "vercel",
    id: "deepseek/deepseek-v4.1-flash-1214",
    variant: "none",
  })
})

test("round-trips and rejects malformed strings", () => {
  assert.equal(modelRefToString(parseModelString("basalt/qwen4-local#low")), "basalt/qwen4-local#low")
  assert.equal(modelRefToString(parseModelString("commandcode/x/y:free")), "commandcode/x/y:free")
  assert.equal(parseModelString("no-slash"), null)
  assert.equal(parseModelString("/leading"), null)
  assert.equal(parseModelString("provider/"), null)
  assert.equal(parseModelString(""), null)
  assert.equal(parseModelString(42), null)
})

test("baseModelString strips variant but keeps :free", () => {
  assert.equal(baseModelString("basalt/qwen4-local#low"), "basalt/qwen4-local")
  assert.equal(baseModelString("commandcode/x/y:free"), "commandcode/x/y:free")
})

test("isSafeModelString guards PowerShell interpolation", () => {
  assert.equal(isSafeModelString("vercel/deepseek/deepseek-v4.1-flash-1214#none"), true)
  assert.equal(isSafeModelString("commandcode/x:free"), true)
  assert.equal(isSafeModelString("foo'; Remove-Item x #"), false)
  assert.equal(isSafeModelString("a b"), false)
  assert.equal(isSafeModelString(null), false)
})

test("classifyCandidate free / local / paid", () => {
  const selector = {
    category_buckets: {
      free: ["commandcode/reflection/beam-contributor:free", { model: "opencode-go/hy4-flash" }],
      local: ["basalt/qwen4-local#low"],
    },
  }
  assert.equal(classifyCandidate("commandcode/reflection/beam-contributor:free", selector), "free")
  assert.equal(classifyCandidate("opencode-go/hy4-flash", selector), "free")
  assert.equal(classifyCandidate("basalt/qwen4-local#low", selector), "local")
  assert.equal(classifyCandidate("other/model:free", selector), "free")
  assert.equal(classifyCandidate("vercel/deepseek/deepseek-v4.1-flash-1214#none", selector), "paid")
  assert.equal(classifyCandidate({ model: "x/y", category: "paid" }, selector), "paid")
  assert.equal(classifyCandidate({ model: "x/y", category: "free" }, selector), "free")
  assert.equal(classifyCandidate("basalt/qwen4-local#high", selector), "local")
  assert.equal(classifyCandidate(null, selector), "paid")
})
