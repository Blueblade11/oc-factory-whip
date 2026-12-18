#!/usr/bin/env python3
"""Plain-python test runner for the strategy tests (works without pytest).

Usage: python tests/run-tests.py   (from anywhere; resolves its own paths)
Exits 0 when all test_* functions pass, 1 otherwise.
"""
from __future__ import annotations

import pathlib
import sys
import traceback

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # for test_strategies
sys.path.insert(0, str(HERE.parent))  # for strategies

import test_strategies  # noqa: E402


def main() -> int:
    tests = [
        (name, fn)
        for name, fn in sorted(vars(test_strategies).items())
        if name.startswith("test_") and callable(fn)
    ]
    if not tests:
        print("no test functions found", file=sys.stderr)
        return 1
    failures = 0
    for name, fn in tests:
        try:
            fn()
            print(f"PASS {name}")
        except Exception:
            failures += 1
            print(f"FAIL {name}")
            traceback.print_exc()
    print(f"\n{len(tests) - failures}/{len(tests)} tests passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())