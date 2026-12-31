#!/usr/bin/env python3
"""Compatibility shim: forwards to modules/factory-tools/tools/local-ci-tests.py
with the identical invocation contract (same exit code)."""
import os
import runpy
import sys

_target = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "..", "modules", "factory-tools", "tools", "local-ci-tests.py")
if not os.path.isfile(_target):
    sys.stderr.write("local-ci-tests: module source not found: %s\n" % _target)
    sys.exit(2)

sys.argv[0] = os.path.abspath(_target)
try:
    runpy.run_path(os.path.abspath(_target), run_name="__main__")
except SystemExit:
    raise
except BaseException:
    sys.exit(2)