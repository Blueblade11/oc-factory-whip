import { appendFile, mkdir } from "node:fs/promises"
import path from "node:path"

// Append one JSONL ledger record under gitignored orchestration/state.
// Records every swap decision (swapped / refused / no-candidate / error).
export async function appendLedger(ledgerPath, record) {
  const dir = path.dirname(ledgerPath)
  await mkdir(dir, { recursive: true })
  await appendFile(ledgerPath, JSON.stringify(record) + "\n", "utf8")
}
