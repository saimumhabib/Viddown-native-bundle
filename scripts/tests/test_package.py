# SPDX-License-Identifier: GPL-3.0-or-later
"""package.py makes one zip PER TOOL out of what the build scripts left in dist/."""
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


class Package(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        d = Path(cls.tmp.name)
        cls.dist = d / "dist"
        abi = cls.dist / "x86_64"
        for rel in ("jniLibs/x86_64/libviddown_python.so", "jniLibs/x86_64/libpython3.14.so", "jniLibs/x86_64/libssl_python.so",
                    "jniLibs/x86_64/libcrypto_python.so", "jniLibs/x86_64/libffmpeg.so", "jniLibs/x86_64/libffprobe.so",
                    "assets/python-lib-3.14-x86_64.zip", "assets/python-version.txt", "metadata/ffmpeg-configure-x86_64.txt"):
            (abi / rel).parent.mkdir(parents=True, exist_ok=True)
            (abi / rel).write_bytes(rel.encode())
        for rel in ("assets/ytdlp-site-packages.zip", "metadata/python-packages.json"):
            (cls.dist / "shared" / rel).parent.mkdir(parents=True, exist_ok=True)
            (cls.dist / "shared" / rel).write_bytes(rel.encode())
        # node and deno are built into their OWN tree, dist/<tool>/<abi>/
        for tool, so in (("node", "libviddown_node.so"), ("deno", "libviddown_deno.so")):
            for rel in (f"jniLibs/x86_64/{so}", "metadata/build.json", f"metadata/{tool}-elf-x86_64.json", "licenses/deno-crates/CRATES.txt"):
                if rel.startswith("licenses") and tool != "deno":
                    continue
                f = cls.dist / tool / "x86_64" / rel
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes(json.dumps({"tool": tool, "binary_bytes": 7}).encode() if rel.endswith("build.json") else rel.encode())
        # the real lock does not contain node/deno before the first update-sources PR is merged; this one does
        cls.lock = d / "lock.toml"
        cls.lock.write_text((ROOT / "native" / "sources.lock.toml").read_text() + '''
[components.node]
kind = "js-runtime"
version = "24.1.0"
license = "MIT"
commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[components.deno]
kind = "js-runtime"
version = "2.5.0"
license = "MIT"
commit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
''')
        cls.d = d

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def package(self, *args):
        r = subprocess.run([sys.executable, str(ROOT / "scripts/package.py"), *args, "--dist", str(self.dist),
                            "--sources", str(self.d / "src"), "--build", str(self.d / "build")], capture_output=True, text=True)
        return r

    def names(self, zip_name):
        with zipfile.ZipFile(self.dist / "release" / zip_name) as z:
            return {n for n in z.namelist() if not n.startswith("licenses/")}

    def test_ytdlp_zip_has_only_the_site_packages(self):
        self.assertEqual(self.package("yt-dlp", "--version-tag", "2026.10.26").returncode, 0)
        n = self.names("viddown-native-yt-dlp-2026.10.26.zip")
        self.assertIn("assets/ytdlp-site-packages.zip", n)
        self.assertFalse([x for x in n if x.startswith("jniLibs/")])

    def test_cpython_zip_has_python_and_openssl_but_not_ffmpeg(self):
        self.assertEqual(self.package("cpython", "x86_64", "--version-tag", "3.14.10").returncode, 0)
        n = self.names("viddown-native-cpython-x86_64-3.14.10.zip")
        for f in ("jniLibs/x86_64/libviddown_python.so", "jniLibs/x86_64/libssl_python.so", "assets/python-lib-3.14-x86_64.zip"):
            self.assertIn(f, n)
        self.assertNotIn("jniLibs/x86_64/libffmpeg.so", n)
        self.assertNotIn("metadata/ffmpeg-configure-x86_64.txt", n)

    def test_ffmpeg_zip_has_only_ffmpeg(self):
        self.assertEqual(self.package("ffmpeg", "x86_64", "--version-tag", "8.1.3").returncode, 0)
        n = self.names("viddown-native-ffmpeg-x86_64-8.1.3.zip")
        self.assertIn("jniLibs/x86_64/libffmpeg.so", n)
        self.assertIn("jniLibs/x86_64/libffprobe.so", n)
        self.assertNotIn("jniLibs/x86_64/libviddown_python.so", n)
        self.assertFalse([x for x in n if x.startswith("assets/")])

    def test_build_info_names_the_tool_and_its_release_tag(self):
        self.package("ffmpeg", "x86_64", "--version-tag", "8.1.3")
        with zipfile.ZipFile(self.dist / "release" / "viddown-native-ffmpeg-x86_64-8.1.3.zip") as z:
            info = json.loads(z.read("BUILD_INFO.json"))
        self.assertEqual((info["tool"], info["release_tag"], info["abi"]), ("ffmpeg", "ffmpeg-v8.1.3", "x86_64"))
        self.assertEqual(len(info["content_id"]), 12)

    def test_node_zip_has_only_the_node_executable(self):
        r = self.package("node", "x86_64", "--version-tag", "24.1.0", "--lock", str(self.lock))
        self.assertEqual(r.returncode, 0, r.stderr)
        n = self.names("viddown-native-node-x86_64-24.1.0.zip")
        self.assertIn("jniLibs/x86_64/libviddown_node.so", n)
        self.assertIn("metadata/build.json", n)
        self.assertFalse([x for x in n if "deno" in x or "python" in x or "ffmpeg" in x], n)

    def test_deno_zip_carries_the_crate_licences(self):
        r = self.package("deno", "x86_64", "--version-tag", "2.5.0", "--lock", str(self.lock))
        self.assertEqual(r.returncode, 0, r.stderr)
        with zipfile.ZipFile(self.dist / "release" / "viddown-native-deno-x86_64-2.5.0.zip") as z:
            names = set(z.namelist())
            info = json.loads(z.read("BUILD_INFO.json"))
        self.assertIn("jniLibs/x86_64/libviddown_deno.so", names)
        self.assertIn("licenses/deno-crates/CRATES.txt", names)
        self.assertNotIn("jniLibs/x86_64/libviddown_node.so", names)
        self.assertEqual((info["tool"], info["release_tag"]), ("deno", "deno-v2.5.0"))
        self.assertEqual(info["build"], {"tool": "deno", "binary_bytes": 7}, "what the build script recorded is part of BUILD_INFO.json")

    def test_cpython_zip_never_picks_up_a_js_runtime(self):
        stray = self.dist / "x86_64" / "jniLibs" / "x86_64" / "libviddown_node.so"
        stray.write_bytes(b"x")
        try:
            self.assertEqual(self.package("cpython", "x86_64", "--version-tag", "3.14.10").returncode, 0)
            self.assertNotIn("jniLibs/x86_64/libviddown_node.so", self.names("viddown-native-cpython-x86_64-3.14.10.zip"))
        finally:
            stray.unlink()

    def test_a_tool_that_is_not_in_the_lock_yet_is_refused_clearly(self):
        r = self.package("node", "x86_64", "--version-tag", "24.1.0")        # the repo's real lock has no node yet
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not in the lock file", r.stderr)

    def test_abi_rules(self):
        self.assertNotEqual(self.package("cpython", "--version-tag", "1").returncode, 0)          # needs an ABI
        self.assertNotEqual(self.package("yt-dlp", "x86_64", "--version-tag", "1").returncode, 0)  # has none
        self.assertNotEqual(self.package("ffmpeg", "x86_64").returncode, 0)                        # tag is required


if __name__ == "__main__":
    unittest.main()
