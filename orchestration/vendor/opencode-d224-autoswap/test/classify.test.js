import { test } from "node:test"
import assert from "node:assert/strict"
import { classifySwapError } from "../src/classify.js"

test("status 429 is rate-limit", () => {
  assert.equal(classifySwapError({ type: "error", message: "failed", status: 429 }), "rate-limit")
})

test("rate-limit type and messages", () => {
  assert.equal(classifySwapError({ type: "rate_limit_error", message: "" }), "rate-limit")
  assert.equal(classifySwapError({ type: "x", message: "HTTP 429: Too Many Requests" }), "rate-limit")
  assert.equal(classifySwapError({ type: "x", message: "quota exceeded for account" }), "rate-limit")
  assert.equal(classifySwapError({ type: "x", message: "usage limit reached" }), "rate-limit")
})

test("provider.go-active", () => {
  assert.equal(classifySwapError({ type: "provider.go-active", message: "nope" }), "provider.go-active")
  assert.equal(classifySwapError({ type: "x", message: "OpenCode Go is active" }), "provider.go-active")
})

test("provider.rejected / unavailable / health-probe-skipped", () => {
  assert.equal(classifySwapError({ type: "x", message: "provider rejected this request" }), "provider.rejected")
  assert.equal(
    classifySwapError({ type: "x", message: "upstream model provider is temporarily unavailable" }),
    "provider.unavailable",
  )
  assert.equal(classifySwapError({ type: "x", message: "provider health probe skipped" }), "provider.health-probe-skipped")
})

test("non-swap-eligible errors return null", () => {
  assert.equal(classifySwapError(null), null)
  assert.equal(classifySwapError(undefined), null)
  assert.equal(classifySwapError({ type: "provider.invalid-request", message: "bad request", status: 400 }), null)
  assert.equal(classifySwapError({ type: "context-overflow", message: "context too long" }), null)
  assert.equal(classifySwapError({ type: "", message: "unknown" }), null)
})
