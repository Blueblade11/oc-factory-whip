import { spawn } from "node:child_process"
import { existsSync } from "node:fs"
import path from "node:path"
import { isSafeModelString, parseModelString } from "./model-string.js"

export function psQuote(value) {
  return "'" + String(value).replace(/'/g, "''") + "'"
}

// Build a PowerShell command invocation. Arrays use the PowerShell array
// literal so [string[]] parameters (selector -ExcludeModel) receive every
// element (repeated named parameters are rejected by the PowerShell binder).
export function buildPowerShellCommand(scriptPath, params = {}) {
  const parts = ["& " + psQuote(scriptPath)]
  for (const [key, value] of Object.entries(params)) {
    if (value === undefined || value === null || value === false) continue
    if (value === true) {
      parts.push("-" + key)
      continue
    }
    if (Array.isArray(value)) {
      parts.push("-" + key)
      parts.push("@(" + value.map(psQuote).join(",") + ")")
      continue
    }
    parts.push("-" + key)
    parts.push(psQuote(value))
  }
  return parts.join(" ")
}

function defaultPowerShell(options) {
  if (options.powershellPath) return options.powershellPath
  return process.platform === "win32" ? "pwsh.exe" : "pwsh"
}

export function runPowerShell(command, options = {}) {
  const exe = defaultPowerShell(options)
  const timeoutMs = Number.isFinite(options.timeoutMs) && options.timeoutMs > 0 ? options.timeoutMs : 30000
  const cwd = options.cwd

  const attempt = (bin) =>
    new Promise((resolve) => {
      let settled = false
      let stdout = ""
      let stderr = ""
      let child
      const finish = (result) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        resolve(result)
      }
      try {
        child = spawn(bin, ["-NoProfile", "-NonInteractive", "-Command", command], {
          cwd,
          windowsHide: true,
          shell: false,
        })
      } catch (err) {
        finish({ code: 127, stdout: "", stderr: String(err && err.message ? err.message : err), spawnError: err })
        return
      }
      const timer = setTimeout(() => {
        try {
          child.kill()
        } catch {}
        finish({ code: 124, stdout, stderr: stderr + "\ntimeout after " + timeoutMs + "ms", timedOut: true })
      }, timeoutMs)
      child.stdout.on("data", (chunk) => {
        stdout += chunk.toString("utf8")
      })
      child.stderr.on("data", (chunk) => {
        stderr += chunk.toString("utf8")
      })
      child.on("error", (err) => {
        finish({ code: 127, stdout, stderr: stderr + "\n" + String(err && err.message ? err.message : err), spawnError: err })
      })
      child.on("close", (code) => {
        finish({ code: code == null ? 1 : code, stdout, stderr })
      })
    })

  return attempt(exe).then((result) => {
    if (result && result.spawnError && result.spawnError.code === "ENOENT" && !options.powershellPath && process.platform === "win32" && exe.toLowerCase() !== "powershell.exe") {
      return attempt("powershell.exe")
    }
    return result
  })
}

export function parseJsonOutput(text) {
  if (typeof text !== "string") return null
  const trimmed = text.trim()
  if (!trimmed) return null
  const start = trimmed.indexOf("{")
  const end = trimmed.lastIndexOf("}")
  if (start < 0 || end <= start) return null
  try {
    return JSON.parse(trimmed.slice(start, end + 1))
  } catch {
    return null
  }
}

function selectorPath(repoRoot, options) {
  if (options.selectorScript) return options.selectorScript
  return path.join(repoRoot, "tools", "worker-model-select.ps1")
}

function guardPath(repoRoot, options) {
  if (options.paidGuardScript) return options.paidGuardScript
  return path.join(repoRoot, "tools", "paid-routing-guard.ps1")
}

export function createDefaultRunners({ repoRoot, options = {}, deps = {} }) {
  const exec = deps.runPowerShell ?? runPowerShell

  async function runSelector({ excludes = [] } = {}) {
    const script = selectorPath(repoRoot, options)
    if (!existsSync(script)) {
      return { ok: false, candidate: null, output: null, code: 127, reason: "selector script not found: " + script }
    }
    const safeExcludes = []
    for (const m of excludes) {
      if (isSafeModelString(m) && !safeExcludes.includes(m)) safeExcludes.push(m)
    }
    const command = buildPowerShellCommand(script, {
      Depth: 1,
      SkipLocalProbe: true,
      ExcludeModel: safeExcludes,
    })
    const res = await exec(command, {
      cwd: repoRoot,
      powershellPath: options.powershellPath,
      timeoutMs: options.commandTimeoutMs,
    })
    const output = parseJsonOutput(res.stdout)
    if (!output) {
      return {
        ok: false,
        candidate: null,
        output: null,
        code: res.code,
        reason: "selector output unparsable (exit " + res.code + "): " + String(res.stderr || res.stdout || "").trim().slice(0, 300),
      }
    }
    const selected = typeof output.selected_model === "string" ? output.selected_model.trim() : ""
    if (res.code !== 0 || !selected || !parseModelString(selected)) {
      return {
        ok: false,
        candidate: null,
        output,
        code: res.code,
        reason: selected ? "selector exit " + res.code : "selector returned no eligible model (tier=" + String(output.tier ?? "none") + ")",
      }
    }
    return { ok: true, candidate: selected, output, code: res.code, reason: "selected " + selected }
  }

  async function runGuard({ model, sessionID }) {
    const script = guardPath(repoRoot, options)
    if (!existsSync(script)) {
      return { allowed: false, reason: "paid routing guard script not found: " + script, blockedBy: "guard_missing", code: 127 }
    }
    const command = buildPowerShellCommand(script, {
      Mode: "guard",
      Model: model,
      SessionId: sessionID,
      Json: true,
    })
    const res = await exec(command, {
      cwd: repoRoot,
      powershellPath: options.powershellPath,
      timeoutMs: options.commandTimeoutMs,
    })
    const output = parseJsonOutput(res.stdout)
    const allowed = res.code === 0 && output != null && output.allowed === true
    const reason = output && typeof output.reason === "string" ? output.reason : String(res.stderr || res.stdout || "guard exit " + res.code).trim().slice(0, 300)
    return {
      allowed,
      reason,
      blockedBy: output && typeof output.blocked_by === "string" ? output.blocked_by : null,
      code: res.code,
    }
  }

  return { runSelector, runGuard }
}
