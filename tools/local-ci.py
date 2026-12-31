#!/usr/bin/env python3
"""Compatibility shim (Factory module split, T1149): the local-ci engine lives
in the module tree; this forwards with the identical invocation contract (same
arguments, same output, same exit code). A missing module source is never
masked as success: it is reported and the shim exits 2.

Repo-local CI: see docs/workflow/local-ci.md.
"""
import os
import runpy
import sys

_target = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "..", "modules", "factory-tools", "tools", "local-ci.py")
if not os.path.isfile(_target):
    sys.stderr.write("local-ci: module source not found: %s\n" % _target)
    sys.exit(2)

sys.argv[0] = os.path.abspath(_target)
try:
    runpy.run_path(os.path.abspath(_target), run_name="__main__")
except SystemExit:
    raise
except BaseException:  # never mask a failure as success
    sys.exit(2)