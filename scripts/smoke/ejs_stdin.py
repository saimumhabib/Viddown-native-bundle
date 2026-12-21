#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run on the device: print the script yt-dlp would pipe into a JavaScript runtime, minus the challenge.

Same layout as yt-dlp's _construct_stdin (lib, a require() shim, core); instead of solving a player it only
prints the type of the solver's entry point, so a runtime that can load the solver prints "function".
"""
from yt_dlp_ejs.yt import solver

print(solver.lib())
print("function require(name) { const r = (lib?.lib ?? lib)[name]; if (!r) { throw `Missing library: ${name}`; } return r; }")
print(solver.core())
print("console.log(typeof jsc.default);")
