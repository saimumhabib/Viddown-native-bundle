#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Helpers for the Node.js and Deno Android builds: pure functions (unit-tested) + a small CLI for the shell scripts.

usage:
  jsrt.py rust-target <abi>                       Rust target triple of an Android ABI
  jsrt.py node-arch <abi>                         the <arch> argument of Node's android-configure
  jsrt.py filter-flags <help.txt> <flag>...       keep only the `configure` flags the pinned Node source knows;
                                                  the dropped ones go to stderr (a renamed flag must not break the build)
  jsrt.py install-configure-shim <node-src-dir>   make Node's configure.py also read $NODE_EXTRA_CONFIGURE_FLAGS
  jsrt.py v8-version <Cargo.lock>                 version of the `v8` crate (rusty_v8) the pinned Deno source builds against
  jsrt.py v8-check <version> <abi> --out FILE     is there an official rusty_v8 static library for this ABI? exit 0 = yes,
                                                  3 = no (reason on stderr). The answer, names and digests GitHub publishes go to FILE
  jsrt.py elf-check <file> <abi> [--report FILE]  the binary really is for this ABI, is PIE, needs only Android system libraries
  jsrt.py sha256 <file>
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

# Android ABI -> Rust target, Node's android-configure arch, ELF header facts.
ABIS: dict[str, dict] = {
    "arm64-v8a":   {"rust": "aarch64-linux-android",   "node_arch": "arm64",  "elf_machine": 183, "bits": 64},
    "armeabi-v7a": {"rust": "armv7-linux-androideabi", "node_arch": "arm",    "elf_machine": 40,  "bits": 32},
    "x86":         {"rust": "i686-linux-android",      "node_arch": "x86",    "elf_machine": 3,   "bits": 32},
    "x86_64":      {"rust": "x86_64-linux-android",    "node_arch": "x86_64", "elf_machine": 62,  "bits": 64},
}

# Size/speed trimming of Node.js. Each flag is passed only if the pinned source's `./configure --help` knows it.
NODE_OPTIONAL_FLAGS = (
    "--with-intl=none",                       # no ICU: about 30 MB smaller (no Intl, no String.normalize)
    "--without-inspector", "--without-npm", "--without-corepack", "--without-report",
    "--without-amaro", "--without-sqlite", "--disable-single-executable-application",
)

# What an executable in jniLibs may link against: libraries that ship with Android itself.
ANDROID_SYSTEM_LIBS = frozenset({"libc.so", "libm.so", "libdl.so", "liblog.so", "libz.so", "libandroid.so", "libstdc++.so"})

RUSTY_V8_API = "https://api.github.com/repos/denoland/rusty_v8/releases/tags/v{version}"
RUSTY_V8_DL = "https://github.com/denoland/rusty_v8/releases/download/v{version}/{name}"


class JsrtError(Exception):
    pass


def abi_info(abi: str) -> dict:
    if abi not in ABIS:
        raise JsrtError(f"unknown ABI '{abi}' (use {', '.join(ABIS)})")
    return ABIS[abi]


# ------------------------------------------------------------------ Node.js

def filter_flags(help_text: str, flags: list[str] | tuple[str, ...]) -> tuple[list[str], list[str]]:
    """(kept, dropped): a flag is kept when its name (the part before '=') appears in `./configure --help`."""
    kept, dropped = [], []
    for f in flags:
        name = f.split("=", 1)[0]
        if re.search(r"(?<![\w-])" + re.escape(name) + r"(?![\w-])", help_text):
            kept.append(f)
        else:
            dropped.append(f)
    return kept, dropped


CONFIGURE_SHIM = '''#!/usr/bin/env python3
# Installed by scripts/build/jsrt.py (viddown-native-bundle). The real script is configure_real.py.
# Appends the options in $NODE_EXTRA_CONFIGURE_FLAGS to whatever android-configure passes, however it calls configure.
import os
import runpy
import shlex
import sys

here = os.path.dirname(os.path.abspath(__file__))
sys.argv.extend(shlex.split(os.environ.get("NODE_EXTRA_CONFIGURE_FLAGS", "")))
runpy.run_path(os.path.join(here, "configure_real.py"), run_name="__main__")
'''


def install_configure_shim(src_dir: str | Path) -> None:
    """Put a shim in front of Node's configure.py.

    android-configure sets up the NDK toolchain (CC, CXX, GYP_DEFINES) and then runs Node's configure with fixed options.
    Instead of editing android-configure (whose text changes between Node versions) we make configure.py itself accept extra
    options from the environment: every route into it (./configure, python3 configure.py, ./configure.py) goes through the shim.
    """
    d = Path(src_dir)
    real, shim, real_new = d / "configure.py", d / "configure.py", d / "configure_real.py"
    if real_new.exists():
        raise JsrtError("configure.py was already replaced by the shim")
    if not real.is_file():
        raise JsrtError(f"{d}: this Node.js source has no configure.py")
    mode = real.stat().st_mode
    real.rename(real_new)
    shim.write_text(CONFIGURE_SHIM)
    shim.chmod(mode | 0o111)


# ------------------------------------------------------------------ Deno / rusty_v8

def v8_crate_version(cargo_lock_text: str) -> str:
    pkgs = tomllib.loads(cargo_lock_text).get("package", [])
    versions = sorted({p["version"] for p in pkgs if p.get("name") == "v8"})
    if not versions:
        raise JsrtError("Cargo.lock has no 'v8' package")
    if len(versions) > 1:
        raise JsrtError(f"Cargo.lock has several v8 versions {versions}; do not know which one to check")
    return versions[0]


def v8_asset_names(rust_target: str) -> dict[str, str]:
    return {"archive": f"librusty_v8_release_{rust_target}.a.gz", "binding": f"src_binding_release_{rust_target}.rs"}


def v8_assets_in_release(release: dict, version: str, rust_target: str) -> dict:
    """Look the two files rusty_v8 publishes per target up in GitHub's release JSON.

    Raises JsrtError when the static library is missing (the build is then not possible without building V8 itself).
    The binding file is optional here: the v8 crate falls back to its own copy.
    """
    names = v8_asset_names(rust_target)
    have = {a["name"]: a for a in release.get("assets", [])}
    if names["archive"] not in have:
        raise JsrtError(f"rusty_v8 v{version} publishes no {names['archive']}")
    out = {}
    for key, n in names.items():
        a = have.get(n)
        out[key] = None if a is None else {"name": n, "size": a.get("size"), "digest": a.get("digest"),
                                           "url": RUSTY_V8_DL.format(version=version, name=n)}
    return out


def github_json(url: str, token: str | None = None, timeout: float = 60) -> dict:
    req = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "viddown-native-bundle-jsrt/1",
                                               **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (https, fixed host)
        return json.load(r)


# ------------------------------------------------------------------ ELF

PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3
DT_NULL, DT_NEEDED, DT_STRTAB, DT_SONAME = 0, 1, 5, 14


def _cstr(f, off: int) -> str:
    f.seek(off)
    buf = b""
    while True:
        chunk = f.read(256)
        if not chunk:
            break
        i = chunk.find(b"\0")
        if i >= 0:
            buf += chunk[:i]
            break
        buf += chunk
    return buf.decode("utf-8", "replace")


def read_elf(path: str | Path) -> dict:
    """The facts about an ELF file that matter for an Android executable (little-endian files only)."""
    with open(path, "rb") as f:
        ident = f.read(16)
        if len(ident) < 16 or ident[:4] != b"\x7fELF":
            raise JsrtError(f"{path}: not an ELF file")
        if ident[5] != 1:
            raise JsrtError(f"{path}: not little-endian (Android ABIs are)")
        is64 = ident[4] == 2
        f.seek(0)
        if is64:
            h = struct.unpack("<16sHHIQQQIHHHHHH", f.read(64))
            e_type, e_machine, e_phoff, e_phentsize, e_phnum = h[1], h[2], h[5], h[9], h[10]
        else:
            h = struct.unpack("<16sHHIIIIIHHHHHH", f.read(52))
            e_type, e_machine, e_phoff, e_phentsize, e_phnum = h[1], h[2], h[5], h[9], h[10]
        phs = []
        for i in range(e_phnum):
            f.seek(e_phoff + i * e_phentsize)
            if is64:
                p_type, _fl, off, vaddr, _pa, filesz, _ms, align = struct.unpack("<IIQQQQQQ", f.read(56))
            else:
                p_type, off, vaddr, _pa, filesz, _ms, _fl, align = struct.unpack("<IIIIIIII", f.read(32))
            phs.append({"type": p_type, "offset": off, "vaddr": vaddr, "filesz": filesz, "align": align})

        def to_off(v: int) -> int:
            for p in phs:
                if p["type"] == PT_LOAD and p["vaddr"] <= v < p["vaddr"] + p["filesz"]:
                    return p["offset"] + (v - p["vaddr"])
            raise JsrtError(f"{path}: virtual address {v:#x} is in no PT_LOAD segment")

        interp = None
        for p in phs:
            if p["type"] == PT_INTERP:
                interp = _cstr(f, p["offset"])
        needed_offsets, soname_off, strtab = [], None, None
        dyn = next((p for p in phs if p["type"] == PT_DYNAMIC), None)
        if dyn:
            f.seek(dyn["offset"])
            raw = f.read(dyn["filesz"])
            size = 16 if is64 else 8
            fmt = "<qQ" if is64 else "<iI"
            for i in range(0, len(raw) - size + 1, size):
                tag, val = struct.unpack(fmt, raw[i:i + size])
                if tag == DT_NULL:
                    break
                if tag == DT_NEEDED:
                    needed_offsets.append(val)
                elif tag == DT_SONAME:
                    soname_off = val
                elif tag == DT_STRTAB:
                    strtab = val
        needed: list[str] = []
        soname = None
        if needed_offsets or soname_off is not None:
            if strtab is None:
                raise JsrtError(f"{path}: dynamic section without a string table")
            base = to_off(strtab)
            needed = [_cstr(f, base + o) for o in needed_offsets]
            soname = _cstr(f, base + soname_off) if soname_off is not None else None
    aligns = [p["align"] for p in phs if p["type"] == PT_LOAD]
    return {"bits": 64 if is64 else 32, "type": e_type, "machine": e_machine, "interp": interp, "needed": needed, "soname": soname,
            "has_dynamic": dyn is not None, "load_align_min": min(aligns) if aligns else None,
            "load_align_max": max(aligns) if aligns else None}


def check_elf(info: dict, abi: str, allowed=ANDROID_SYSTEM_LIBS) -> list[str]:
    want = abi_info(abi)
    errors = []
    if info["machine"] != want["elf_machine"]:
        errors.append(f"built for ELF machine {info['machine']}, but {abi} needs {want['elf_machine']} (a host binary, or the wrong ABI)")
    if info["bits"] != want["bits"]:
        errors.append(f"{info['bits']}-bit ELF, but {abi} is {want['bits']}-bit")
    if info["type"] != 3:
        errors.append(f"ELF type {info['type']} is not ET_DYN: Android only runs position-independent executables")
    for lib in info["needed"]:
        if lib not in allowed:
            errors.append(f"links against {lib}, which Android does not provide (it would have to be shipped next to the binary)")
    return errors


def elf_report(info: dict, abi: str, errors: list[str]) -> dict:
    return {"abi": abi, "machine": info["machine"], "bits": info["bits"], "needed": info["needed"], "interp": info["interp"],
            "load_align_min": info["load_align_min"],
            # Android 15+ devices with 16 KB pages and Google Play want segments aligned to 16 KB (64-bit ABIs)
            "aligned_for_16k_pages": bool(info["load_align_min"] and info["load_align_min"] >= 16384),
            "errors": errors}


def sha256_file(path: str | Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ------------------------------------------------------------------ CLI

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("rust-target", "node-arch"):
        sub.add_parser(name).add_argument("abi")
    ff = sub.add_parser("filter-flags")
    ff.add_argument("help_file")
    ff.add_argument("flags", nargs="+")
    sub.add_parser("install-configure-shim").add_argument("src_dir")
    sub.add_parser("v8-version").add_argument("cargo_lock")
    vc = sub.add_parser("v8-check")
    vc.add_argument("version")
    vc.add_argument("abi")
    vc.add_argument("--out", required=True)
    ec = sub.add_parser("elf-check")
    ec.add_argument("file")
    ec.add_argument("abi")
    ec.add_argument("--report")
    sub.add_parser("sha256").add_argument("file")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "rust-target":
            print(abi_info(a.abi)["rust"])
        elif a.cmd == "node-arch":
            print(abi_info(a.abi)["node_arch"])
        elif a.cmd == "filter-flags":
            kept, dropped = filter_flags(Path(a.help_file).read_text(errors="replace"), a.flags)
            print("\n".join(kept))
            for d in dropped:
                print(f"note: this Node.js source has no configure flag {d.split('=')[0]}; left out", file=sys.stderr)
        elif a.cmd == "install-configure-shim":
            install_configure_shim(a.src_dir)
        elif a.cmd == "v8-version":
            print(v8_crate_version(Path(a.cargo_lock).read_text()))
        elif a.cmd == "v8-check":
            target = abi_info(a.abi)["rust"]
            token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
            try:
                release = github_json(RUSTY_V8_API.format(version=a.version), token)
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    print(f"rusty_v8 has no release v{a.version}", file=sys.stderr)
                    return 3
                raise JsrtError(f"could not read the rusty_v8 release list: HTTP {e.code}") from e
            except (urllib.error.URLError, TimeoutError) as e:
                raise JsrtError(f"could not read the rusty_v8 release list: {e}") from e
            try:
                assets = v8_assets_in_release(release, a.version, target)
            except JsrtError as e:
                print(f"{e}; V8 for {a.abi} ({target}) is not available from the Deno project", file=sys.stderr)
                return 3
            Path(a.out).write_text(json.dumps({"v8_crate": a.version, "rust_target": target, "assets": assets,
                                               "note": "static V8 library published by the Deno project (rusty_v8); "
                                                       "'digest' is what GitHub reports for the asset, null when it reports none"},
                                              indent=2) + "\n")
        elif a.cmd == "elf-check":
            info = read_elf(a.file)
            errors = check_elf(info, a.abi)
            rep = elf_report(info, a.abi, errors)
            if a.report:
                Path(a.report).write_text(json.dumps(rep, indent=2) + "\n")
            print(json.dumps(rep))
            if errors:
                print("\n".join(f"ERROR: {e}" for e in errors), file=sys.stderr)
                return 1
        elif a.cmd == "sha256":
            print(sha256_file(a.file))
    except JsrtError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
