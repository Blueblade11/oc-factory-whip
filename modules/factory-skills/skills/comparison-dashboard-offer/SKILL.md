---
name: comparison-dashboard-offer
description: Offer to create an HTML dashboard with a Python/JS backend whenever the user is comparing things (assets, images, files, models, builds, configs, versions, options, candidates). Triggers on "compare", "vs", "versus", "which is better", "differences between", "side by side", "rank these", "pick between", or any request evaluating two or more items. Skips the offer when the user already specified the deliverable or output format in their prompt.
---

# comparison-dashboard-offer

Oscar judgment layer for comparison requests (issue #629 / T498).

## Trigger

Apply this skill when the user is **comparing two or more items** — for example
assets, images, sprites, textures, models, builds, configs, versions, PRs,
options, or candidates — and has **not** already chosen how the result should
be delivered.

Typical phrasings:
- "compare these assets", "A vs B", "which is better"
- "differences between X and Y", "side by side", "rank these"
- "pick between", "evaluate these options"

## Step 1 — Check for an already-specified deliverable (skip guard)

Before asking anything, scan the user's prompt for an explicit output format
or deliverable:

- Dashboard / HTML / web UI / interactive view
- Report / document / markdown / summary / table / chart / CSV / JSON
- Plain answer / just tell me / verdict / quick take / text only
- Code diff / patch / CLI output / "no dashboard"

**If any deliverable is already specified, do NOT ask.** Proceed directly with
what the user requested — including building a dashboard if they asked for one.
Also skip when the message is a single-item inspection rather than a comparison.

## Step 2 — Ask one concise question

When no deliverable was specified, ask exactly one question offering the HTML
dashboard with a Python/JS backend as the recommended option, plus a plain
no-dashboard option. Use the `question` tool when available, otherwise ask in
plain text.

Example (`question` tool):

- Question: "Would you like an HTML dashboard with a Python/JS backend created for this comparison?"
- Header: "Comparison output"
- Options:
  1. "Yes - HTML dashboard + Python/JS backend (Recommended)" — "Interactive comparison view backed by a Python/JS service."
  2. "No - plain comparison" — "Answer directly in chat without creating a dashboard."

No filesystem or network side effects occur merely from asking.

## Step 3 — Respect the answer

- **Yes:** build the HTML dashboard with a Python/JS backend for the comparison
  (issue-first + board task if new factory work; follow normal harness gates).
  Mandatory presentation defaults for every dashboard produced under this skill
  (owner decision, 2026-12-24):
  - **Light mode** — light background, dark text; no dark theme by default.
  - **Aggressive zoom** — allow zooming in significantly further than a typical
    fit-to-screen view (e.g. up to 400–800% or higher on assets/images, with
    pan and a zoom control / wheel / pinch plus a "fit" reset). Never cap zoom
    at 100% or fit-only; large or detailed assets must be inspectable up close.
- **No / declined / no answer yet:** perform the comparison directly in chat.
- Never assume "yes" without an explicit answer, and never ask twice in one
  comparison.

## When NOT to trigger

- The prompt already specifies the deliverable (see Step 1).
- Single-item inspection, debugging, or status lookup with no comparison.
- Deterministic tool/harness operations where asking would interrupt a
  workflow (e.g. merge verification, task bookkeeping).
