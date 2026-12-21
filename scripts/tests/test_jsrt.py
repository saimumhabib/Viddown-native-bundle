# SPDX-License-Identifier: GPL-3.0-or-later
"""scripts/build/jsrt.py: the helper of the Node.js and Deno builds (no network, no Android needed)."""
import json
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "build"))
import jsrt  # noqa: E402


def fake_elf(path: Path, machine: int, needed: list[str], bits: int = 64, e_type: int = 3, align: int = 0x1000) -> Path:
    """A minimal ELF with one PT_LOAD and one PT_DYNAMIC (DT_NEEDED entries + DT_STRTAB), enough for read_elf."""
    strtab = b"\0" + b"".join(n.encode() + b"\0" for n in needed)
    offs, o = [], 1
    for n in needed:
        offs.append(o)
        o += len(n) + 1
    dyn_fmt, dsz = ("<qQ", 16) if bits == 64 else ("<iI", 8)
    ehsz, phsz = (64, 56) if bits == 64 else (52, 32)
    phoff = ehsz
    dyn_off = phoff + 2 * phsz
    dyn_entries = [(1, x) for x in offs]
    str_off = dyn_off + (len(dyn_entries) + 2) * dsz         # entries + DT_STRTAB + DT_NULL
    dyn_entries.append((5, str_off))                          # DT_STRTAB: virtual address == file offset here
    dyn_entries.append((0, 0))
    dyn = b"".join(struct.pack(dyn_fmt, t, v) for t, v in dyn_entries)
    total = str_off + len(strtab)
    if bits == 64:
        eh = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01" + b"\0" * 9, e_type, machine, 1, 0, phoff, 0, 0, ehsz, phsz, 2, 0, 0, 0)
        load = struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, total, total, align)
        dynp = struct.pack("<IIQQQQQQ", 2, 6, dyn_off, dyn_off, dyn_off, len(dyn), len(dyn), 8)
    else:
        eh = struct.pack("<16sHHIIIIIHHHHHH", b"\x7fELF\x01\x01\x01" + b"\0" * 9, e_type, machine, 1, 0, phoff, 0, 0, ehsz, phsz, 2, 0, 0, 0)
        load = struct.pack("<IIIIIIII", 1, 0, 0, 0, total, total, 5, align)
        dynp = struct.pack("<IIIIIIII", 2, dyn_off, dyn_off, dyn_off, len(dyn), len(dyn), 6, 8)
    path.write_bytes(eh + load + dynp + dyn + strtab)
    return path


class Abis(unittest.TestCase):
    def test_every_abi_maps_to_an_rust_target_and_a_node_arch(self):
        self.assertEqual({a: i["rust"] for a, i in jsrt.ABIS.items()},
                         {"arm64-v8a": "aarch64-linux-android", "armeabi-v7a": "armv7-linux-androideabi",
                          "x86": "i686-linux-android", "x86_64": "x86_64-linux-android"})
        self.assertEqual({i["node_arch"] for i in jsrt.ABIS.values()}, {"arm64", "arm", "x86", "x86_64"})

    def test_unknown_abi_is_refused(self):
        with self.assertRaises(jsrt.JsrtError):
            jsrt.abi_info("mips")

    def test_cli(self):
        r = subprocess.run([sys.executable, str(ROOT / "scripts/build/jsrt.py"), "rust-target", "arm64-v8a"], capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "aarch64-linux-android")


class NodeFlags(unittest.TestCase):
    HELP = "  --without-inspector   disable the V8 inspector\n  --with-intl=...  Intl mode\n  --without-npm  do not install npm\n  --without-inspectors-extra\n"

    def test_only_flags_the_source_knows_are_kept(self):
        kept, dropped = jsrt.filter_flags(self.HELP, ["--with-intl=none", "--without-inspector", "--without-amaro", "--without-npm"])
        self.assertEqual(kept, ["--with-intl=none", "--without-inspector", "--without-npm"])
        self.assertEqual(dropped, ["--without-amaro"])

    def test_a_longer_flag_does_not_count_as_the_shorter_one(self):
        kept, dropped = jsrt.filter_flags("  --without-inspectors-extra\n", ["--without-inspector"])
        self.assertEqual((kept, dropped), ([], ["--without-inspector"]))

    def node_tree(self, d: Path) -> Path:
        """A stand-in for a Node.js source tree: Node's `configure` is a sh script that runs configure.py."""
        (d / "configure.py").write_text("import sys\nprint('ARGS:', ' '.join(sys.argv[1:]))\n")
        (d / "configure.py").chmod(0o755)
        (d / "configure").write_text('#!/bin/sh\nexec python3 configure.py "$@"\n')
        (d / "configure").chmod(0o755)
        return d

    def run_in(self, d: Path, cmd: list[str], flags: str | None):
        env = {"PATH": "/usr/bin:/bin"}
        if flags is not None:
            env["NODE_EXTRA_CONFIGURE_FLAGS"] = flags
        return subprocess.run(cmd, cwd=d, capture_output=True, text=True, env=env)

    def test_every_way_into_configure_gets_the_extra_flags(self):
        with tempfile.TemporaryDirectory() as d:
            d = self.node_tree(Path(d))
            jsrt.install_configure_shim(d)
            for cmd in (["./configure", "--dest-os=android"], ["python3", "configure.py", "--dest-os=android"],
                        ["./configure.py", "--dest-os=android"]):
                r = self.run_in(d, cmd, "--without-npm --with-intl=none")
                self.assertEqual(r.stdout.strip(), "ARGS: --dest-os=android --without-npm --with-intl=none", (cmd, r.stderr))

    def test_without_the_variable_nothing_is_added(self):
        with tempfile.TemporaryDirectory() as d:
            d = self.node_tree(Path(d))
            jsrt.install_configure_shim(d)
            self.assertEqual(self.run_in(d, ["./configure", "--dest-os=android"], None).stdout.strip(), "ARGS: --dest-os=android")

    def test_the_shim_keeps_the_real_script_and_the_exit_code(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / "configure.py").write_text("import sys\nsys.exit(3)\n")
            jsrt.install_configure_shim(d)
            self.assertTrue((d / "configure_real.py").is_file())
            self.assertEqual(self.run_in(d, ["python3", "configure.py"], "--x").returncode, 3)

    def test_a_second_install_or_a_missing_script_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            d = self.node_tree(Path(d))
            jsrt.install_configure_shim(d)
            with self.assertRaises(jsrt.JsrtError):
                jsrt.install_configure_shim(d)
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(jsrt.JsrtError):
                jsrt.install_configure_shim(d)


class V8(unittest.TestCase):
    LOCK = '[[package]]\nname = "serde"\nversion = "1.0.0"\n\n[[package]]\nname = "v8"\nversion = "147.1.0"\n'

    def test_version_of_the_v8_crate(self):
        self.assertEqual(jsrt.v8_crate_version(self.LOCK), "147.1.0")

    def test_no_or_ambiguous_v8_is_an_error(self):
        with self.assertRaises(jsrt.JsrtError):
            jsrt.v8_crate_version('[[package]]\nname = "serde"\nversion = "1"\n')
        with self.assertRaises(jsrt.JsrtError):
            jsrt.v8_crate_version(self.LOCK + '\n[[package]]\nname = "v8"\nversion = "146.0.0"\n')

    def release(self, *names):
        return {"assets": [{"name": n, "size": 7, "digest": "sha256:" + "a" * 64} for n in names]}

    def test_assets_are_found_by_target(self):
        rel = self.release("librusty_v8_release_aarch64-linux-android.a.gz", "src_binding_release_aarch64-linux-android.rs",
                           "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz")
        a = jsrt.v8_assets_in_release(rel, "147.1.0", "aarch64-linux-android")
        self.assertEqual(a["archive"]["name"], "librusty_v8_release_aarch64-linux-android.a.gz")
        self.assertEqual(a["archive"]["url"], "https://github.com/denoland/rusty_v8/releases/download/v147.1.0/librusty_v8_release_aarch64-linux-android.a.gz")
        self.assertEqual(a["binding"]["name"], "src_binding_release_aarch64-linux-android.rs")

    def test_a_target_without_a_library_is_reported_as_missing(self):
        rel = self.release("librusty_v8_release_aarch64-linux-android.a.gz")
        with self.assertRaises(jsrt.JsrtError):
            jsrt.v8_assets_in_release(rel, "147.1.0", "armv7-linux-androideabi")

    def test_the_binding_file_is_optional(self):
        a = jsrt.v8_assets_in_release(self.release("librusty_v8_release_x86_64-linux-android.a.gz"), "1.0.0", "x86_64-linux-android")
        self.assertIsNone(a["binding"])


class Elf(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_reads_machine_and_needed_libraries(self):
        f = fake_elf(self.d / "a", 183, ["libc.so", "libm.so", "libdl.so"], align=16384)
        info = jsrt.read_elf(f)
        self.assertEqual((info["bits"], info["machine"], info["type"]), (64, 183, 3))
        self.assertEqual(info["needed"], ["libc.so", "libm.so", "libdl.so"])
        self.assertEqual(jsrt.check_elf(info, "arm64-v8a"), [])
        self.assertTrue(jsrt.elf_report(info, "arm64-v8a", [])["aligned_for_16k_pages"])

    def test_32_bit_elf(self):
        info = jsrt.read_elf(fake_elf(self.d / "b", 40, ["libc.so"], bits=32))
        self.assertEqual((info["bits"], info["machine"], info["needed"]), (32, 40, ["libc.so"]))
        self.assertEqual(jsrt.check_elf(info, "armeabi-v7a"), [])
        self.assertFalse(jsrt.elf_report(info, "armeabi-v7a", [])["aligned_for_16k_pages"])

    def test_the_wrong_architecture_is_caught(self):
        info = jsrt.read_elf(fake_elf(self.d / "c", 62, ["libc.so"]))      # an x86_64 binary
        errs = jsrt.check_elf(info, "arm64-v8a")
        self.assertTrue(any("machine" in e for e in errs), errs)

    def test_a_32_bit_binary_for_a_64_bit_abi_is_caught(self):
        info = jsrt.read_elf(fake_elf(self.d / "d", 183, ["libc.so"], bits=32))
        self.assertTrue(any("32-bit" in e for e in jsrt.check_elf(info, "arm64-v8a")))

    def test_a_library_android_does_not_have_is_caught(self):
        info = jsrt.read_elf(fake_elf(self.d / "e", 183, ["libc.so", "libc++_shared.so"]))
        errs = jsrt.check_elf(info, "arm64-v8a")
        self.assertEqual(len(errs), 1)
        self.assertIn("libc++_shared.so", errs[0])

    def test_a_non_pie_executable_is_caught(self):
        info = jsrt.read_elf(fake_elf(self.d / "f", 183, ["libc.so"], e_type=2))
        self.assertTrue(any("ET_DYN" in e for e in jsrt.check_elf(info, "arm64-v8a")))

    def test_not_an_elf_is_an_error(self):
        (self.d / "g").write_bytes(b"MZ not elf at all......")
        with self.assertRaises(jsrt.JsrtError):
            jsrt.read_elf(self.d / "g")

    def test_the_parser_agrees_with_a_real_binary(self):
        info = jsrt.read_elf(sys.executable)           # whatever Python this machine runs
        self.assertEqual(info["bits"], 64 if sys.maxsize > 2**32 else 32)
        self.assertTrue(any(n.startswith("libc.so") for n in info["needed"]), info["needed"])

    def test_cli_exit_code_and_report(self):
        f = fake_elf(self.d / "h", 183, ["libc.so"], align=16384)
        rep = self.d / "rep.json"
        cmd = [sys.executable, str(ROOT / "scripts/build/jsrt.py"), "elf-check", str(f)]
        ok = subprocess.run([*cmd, "arm64-v8a", "--report", str(rep)], capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertTrue(json.loads(rep.read_text())["aligned_for_16k_pages"])
        bad = subprocess.run([*cmd, "x86_64"], capture_output=True, text=True)
        self.assertEqual(bad.returncode, 1)
        self.assertIn("ERROR", bad.stderr)


if __name__ == "__main__":
    unittest.main()
