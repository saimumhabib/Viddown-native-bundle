#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Print "<object-name> <sha256>" of the Linux x64 clang that a V8 DEPS file pins (the host compiler for
V8's build tools). Like the NDK it is a Google-provided toolchain: used to build, never shipped.

usage: v8_host_clang.py path/to/deps/v8/DEPS
"""
import re
import sys
from pathlib import Path

RX = re.compile(r"""['"]object_name['"]:\s*['"](Linux_x64/clang-llvmorg[^'"]+\.tar\.xz)['"]\s*,\s*"""
                r"""['"]sha256sum['"]:\s*['"]([a-f0-9]{64})""")


def main() -> int:
    m = RX.search(Path(sys.argv[1]).read_text(encoding="utf-8"))
    if not m:
        print("no pinned Linux x64 clang found in " + sys.argv[1], file=sys.stderr)
        return 1
    print(m.group(1), m.group(2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
