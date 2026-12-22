#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Precompile every .py under the given directories to .pyc, so the phone never has to.

Why: the app starts a NEW Python process for every yt-dlp call and runs it with
PYTHONDONTWRITEBYTECODE=1. Without .pyc files Python compiles every module it imports from source on
every single run (yt-dlp alone is ~1200 files), which is most of the 20-30 s a fetch used to take.

Rules that make the result safe to ship:
  * Bytecode is only valid for ONE Python minor version (the magic number). --expect-python makes this
    script refuse to run under any other interpreter, so a wrong-version .pyc can never be shipped.
    (A stale .pyc is not dangerous at run time - Python recompiles it - but it would silently bring
    the slowness back, so the build must fail loudly instead.)
  * Hash-based "unchecked" .pyc: Python does not compare mtimes and does not even read the source,
    so extracting the zip on a phone (new mtimes) cannot invalidate them. The source file is still
    shipped next to each .pyc: tracebacks need it, and it is what the licence/source offer refers to.
  * Optimization level 0 (docstrings kept), the same as `python file.py`, so behaviour is identical.

usage: precompile_pyc.py DIR [DIR ...] --expect-python 3.14
                         [--require REL_PATH.py ...] [--tolerate-errors]

  --require REL_PATH   after compiling, REL_PATH (relative to the DIR that contains it) must have a .pyc;
                       the build fails if it does not (catches "compiled nothing" and wrong-tag problems)
  --tolerate-errors    a file that fails to compile is only reported (it will be compiled at run time),
                       instead of failing the build. Used for the CPython stdlib, whose tree we do not control.
"""
import argparse
import compileall
import importlib.util
import py_compile
import sys
from pathlib import Path


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dirs", nargs="+", type=Path)
    ap.add_argument("--expect-python", required=True, help="major.minor of the Python that will RUN the bytecode, e.g. 3.14")
    ap.add_argument("--require", action="append", default=[], metavar="REL_PATH")
    ap.add_argument("--tolerate-errors", action="store_true")
    a = ap.parse_args()

    have = f"{sys.version_info.major}.{sys.version_info.minor}"
    if have != a.expect_python:
        print(f"ERROR: this is Python {have}, but the bytecode must be made by Python {a.expect_python} "
              f"(a .pyc only works on the minor version that wrote it)", file=sys.stderr)
        return 2
    if sys.flags.optimize:
        print("ERROR: run without -O/-OO or PYTHONOPTIMIZE (the shipped bytecode must be unoptimized)", file=sys.stderr)
        return 2

    ok = True
    for d in a.dirs:
        if not d.is_dir():
            print(f"ERROR: not a directory: {d}", file=sys.stderr)
            return 1
        good = compileall.compile_dir(
            str(d), quiet=1, force=True, workers=0, optimize=0,
            invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
        n = sum(1 for _ in d.rglob("*.pyc"))
        size = sum(p.stat().st_size for p in d.rglob("*.pyc"))
        print(f"{d}: {n} .pyc files, {size / 1e6:.1f} MB" + ("" if good else "  (some files failed to compile)"), file=sys.stderr)
        if not good and not a.tolerate_errors:
            ok = False

    for rel in a.require:
        hit = [d for d in a.dirs if (d / rel).is_file()]
        if not hit:
            print(f"ERROR: required file not found in any of the directories: {rel}", file=sys.stderr)
            return 1
        cached = Path(importlib.util.cache_from_source(str(hit[0] / rel), optimization=""))
        if not cached.is_file():
            print(f"ERROR: no bytecode was produced for {rel} (expected {cached})", file=sys.stderr)
            return 1
    if not ok:
        print("ERROR: some files could not be compiled (see above)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
