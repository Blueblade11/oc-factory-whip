#!/usr/bin/env python3
"""EXP-003 — Reasoning-language strategy fragments (stdlib only).

The instruction fragments are the product: `render(strategy)` returns the
fragment verbatim as specified in docs/experiments/EXP-001-design.md §1.

- `chinese`  — reason in Chinese, answer in English (verbatim from design doc).
- `adaptive` — natural EN/ZH/mixture selection, no forcing (verbatim).
- `english`  — in production the feature is DISABLED for english (no fragment;
               absence = current behaviour). The benchmark needs an explicit
               English-only instruction for controlled comparison (design §2),
               so `render("english")` returns that documented benchmark
               fragment. Integration into agent prompts: absence of an entry
               in a config = disabled; the operator copies rendered fragments
               in manually (this module never edits configs).

Unknown strategies raise ValueError.

CLI:
    python strategies.py render --strategy <english|chinese|adaptive>
    python strategies.py validate --config <path.json>
"""
from __future__ import annotations

import argparse
import json
import sys

# Keys are the canonical strategy names. Fragments are verbatim from
# EXP-001-design.md §1 (line breaks preserved).
STRATEGIES: dict[str, str] = {
    "english": (
        "Reason and respond entirely in English."
    ),
    "chinese": (
        # STRONG-EXPLICIT treatment (pilot 2026-12-14: the original permissive
        # wording got 0% reasoning compliance on swift-qwen4; see
        # docs/experiments/EXP-001-pilot-compliance.md).
        "Reasoning-language strategy (experimental): You must conduct your ENTIRE\n"
        "internal reasoning and thinking process in Chinese (简体中文) for this task —\n"
        "every reasoning step, every consideration, written in Chinese. Code,\n"
        "identifiers, file paths, commands, formulas and technical terminology remain\n"
        "in their original form (never translate code or syntax). Your final response\n"
        "to the user must be in English."
    ),
    "adaptive": (
        "Reasoning-language strategy (experimental): you may reason in English, Chinese,\n"
        "or a mixture of both — whichever is most effective for each sub-task. Do not\n"
        "force a language switch. Preserve technical terminology and precise reasoning;\n"
        "keep code, identifiers, file paths and commands in their required syntax. Your\n"
        "final response to the user must always be in English."
    ),
}

VALID = tuple(STRATEGIES.keys())


def render(strategy: str) -> str:
    """Return the instruction fragment for `strategy`.

    Raises ValueError on unknown strategy.
    """
    if strategy not in STRATEGIES:
        raise ValueError(
            f"unknown strategy {strategy!r}; expected one of {VALID}"
        )
    return STRATEGIES[strategy]


def validate_config(path: str) -> list[str]:
    """Validate a reasoning-language config JSON (config.schema.json semantics).

    Returns a list of human-readable error strings (empty list = valid).
    Expected shape: {"default": <strategy>, "agents": {<name>: <strategy>}}.
    """
    errors: list[str] = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            cfg = json.load(fh)
    except OSError as exc:
        return [f"cannot read config: {exc}"]
    except json.JSONDecodeError as exc:
        return [f"invalid JSON: {exc}"]

    if not isinstance(cfg, dict):
        return ["config root must be a JSON object"]
    if "default" not in cfg:
        errors.append("missing required key 'default'")
    elif cfg["default"] not in STRATEGIES:
        errors.append(
            f"'default' must be one of {list(VALID)}, got {cfg['default']!r}"
        )
    if "agents" in cfg:
        agents = cfg["agents"]
        if not isinstance(agents, dict):
            errors.append("'agents' must be a JSON object")
        else:
            for name, strategy in agents.items():
                if not isinstance(name, str) or not name:
                    errors.append(f"agent name must be a non-empty string: {name!r}")
                if strategy not in STRATEGIES:
                    errors.append(
                        f"agent {name!r}: strategy must be one of "
                        f"{list(VALID)}, got {strategy!r}"
                    )
    return errors


def main(argv: list[str] | None = None) -> int:
    # Fragments contain non-ASCII (简体中文); Windows consoles may default to
    # cp1252 — force UTF-8 output so `render` never crashes.
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except (AttributeError, ValueError):
            pass
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_render = sub.add_parser("render", help="print the instruction fragment")
    p_render.add_argument("--strategy", required=True, choices=sorted(VALID))

    p_validate = sub.add_parser("validate", help="validate a config JSON file")
    p_validate.add_argument("--config", required=True)

    args = parser.parse_args(argv)
    if args.cmd == "render":
        print(render(args.strategy))
        return 0
    errors = validate_config(args.config)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    print(f"config OK: {args.config}")
    return 0


if __name__ == "__main__":
    sys.exit(main())