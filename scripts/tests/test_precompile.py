# SPDX-License-Identifier: GPL-3.0-or-later
"""precompile_pyc.py: hash-based bytecode, only under the right Python, never silently empty."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = ROOT / "scripts" / "build" / "precompile_pyc.py"
MM = f"{sys.version_info.major}.{sys.version_info.minor}"


def run(*args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


class Precompile(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)
        (self.d / "pkg").mkdir()
        (self.d / "pkg" / "__init__.py").write_text("X = 1\n")
        (self.d / "pkg" / "mod.py").write_text("def f():\n    return 'ok'\n")

    def tearDown(self):
        self.tmp.cleanup()

    def pyc(self, rel):
        return Path(importlib.util.cache_from_source(str(self.d / rel), optimization=""))

    def test_writes_unchecked_hash_pyc_next_to_the_sources(self):
        r = run(str(self.d), "--expect-python", MM, "--require", "pkg/mod.py")
        self.assertEqual(r.returncode, 0, r.stderr)
        pyc = self.pyc("pkg/mod.py")
        self.assertTrue(pyc.is_file())
        self.assertTrue((self.d / "pkg" / "mod.py").is_file(), "the source must still be shipped")
        flags = int.from_bytes(pyc.read_bytes()[4:8], "little")
        self.assertEqual(flags, 0b01, "flags 0b01 = hash-based, not checked against the source")

    def test_bytecode_is_used_even_when_the_source_is_newer(self):
        run(str(self.d), "--expect-python", MM)
        src = self.d / "pkg" / "mod.py"
        src.write_text("def f():\n    return 'changed'\n")      # mtime moves on, like a fresh unzip on a phone
        r = subprocess.run([sys.executable, "-B", "-c", "import pkg.mod as m; print(m.f())"], cwd=self.d, capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "ok", r.stderr)

    def test_refuses_to_run_under_another_python_minor_version(self):
        r = run(str(self.d), "--expect-python", "2.7")
        self.assertEqual(r.returncode, 2)
        self.assertFalse(self.pyc("pkg/mod.py").exists())

    def test_missing_required_file_fails_the_build(self):
        self.assertEqual(run(str(self.d), "--expect-python", MM, "--require", "pkg/nope.py").returncode, 1)

    def test_a_file_that_does_not_compile_fails_unless_tolerated(self):
        (self.d / "pkg" / "broken.py").write_text("def (:\n")
        self.assertEqual(run(str(self.d), "--expect-python", MM).returncode, 1)
        r = run(str(self.d), "--expect-python", MM, "--tolerate-errors", "--require", "pkg/mod.py")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_missing_directory_is_an_error(self):
        self.assertEqual(run(str(self.d / "nope"), "--expect-python", MM).returncode, 1)


if __name__ == "__main__":
    unittest.main()
