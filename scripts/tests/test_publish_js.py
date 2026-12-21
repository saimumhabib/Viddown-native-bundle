# SPDX-License-Identifier: GPL-3.0-or-later
"""publish_releases.py: Node.js and Deno are experimental. They are released only with their x86_64 zip AND the marker
that is uploaded after the emulator smoke test passed; when that is missing they are left out and nothing else is held back."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import tools  # noqa: E402

JS_LOCK = """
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
"""


class PublishJs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        d = Path(cls.tmp.name)
        cls.lock_path = d / "lock.toml"
        cls.lock_path.write_text((ROOT / "native" / "sources.lock.toml").read_text() + JS_LOCK)
        import tomllib
        cls.lk = tomllib.loads(cls.lock_path.read_text())["components"]
        cls.plan = json.dumps(tools.make_plan(cls.lk, False))
        cls.v = {t: tools.tool_version(t, cls.lk) for t in tools.configured_tools(cls.lk)}
        cls.d = d

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_publish(self, zips, markers=()):
        w = Path(tempfile.mkdtemp(dir=self.d))
        assets = w / "assets"
        assets.mkdir()
        for z in zips:
            (assets / z).write_bytes(b"z")
        for m in markers:
            (assets / m).write_text("passed\n")
        env = dict(os.environ, PATH=f"{ROOT / 'scripts/tests/fakebin'}:{os.environ['PATH']}", FAKE_LOG=str(w / "gh.log"),
                   FAKE_NOTES_DIR=str(w / "notes"), GH_TOKEN="x")
        (w / "gh.log").write_text("")
        r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/publish_releases.py"), "--plan", self.plan, "--assets", str(assets),
                            "--lock", str(self.lock_path), "--repo", "o/r", "--tmp", str(w / "tmp")], capture_output=True, text=True, env=env)
        log = (w / "gh.log").read_text()
        created = [ln.split()[3] for ln in log.splitlines() if ln.startswith("gh release create ")]
        index = json.loads((w / "tmp" / "components.json").read_text())["tools"] if (w / "tmp" / "components.json").exists() else None
        return r, created, index, w

    def required_zips(self):
        v = self.v
        return ([f"viddown-native-yt-dlp-{v['yt-dlp']}.zip"]
                + [f"viddown-native-{t}-{a}-{v[t]}.zip" for t in ("cpython", "ffmpeg") for a in ("arm64-v8a", "x86_64")])

    def js_zips(self, tool, *abis):
        return [f"viddown-native-{tool}-{a}-{self.v[tool]}.zip" for a in abis]

    def test_both_are_released_when_their_x86_64_zip_and_marker_exist(self):
        r, created, index, w = self.run_publish(self.required_zips() + self.js_zips("node", "x86_64", "arm64-v8a") + self.js_zips("deno", "x86_64"),
                                                ["smoke-passed-node-x86_64.txt", "smoke-passed-deno-x86_64.txt"])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("node-v24.1.0", created)
        self.assertIn("deno-v2.5.0", created)
        self.assertEqual(index["node"]["asset"], "viddown-native-node-{abi}-24.1.0.zip")
        self.assertTrue(index["node"]["experimental"] and index["deno"]["experimental"])
        self.assertEqual(index["node"]["abis_required"], [])
        self.assertEqual(sorted(index["node"]["abis_experimental"]), sorted(tools.ALL_ABIS))
        notes = (w / "notes" / "node-v24.1.0.md").read_text()
        self.assertIn("**x86_64**: built, and executed in CI", notes)
        self.assertIn("**arm64-v8a**: built from source, **not run-tested in CI**", notes)
        sums = [ln for ln in (w / "gh.log").read_text().splitlines() if "release create node-v24.1.0 " in ln][0]
        self.assertNotIn("smoke-passed", sums, "the marker is not a release asset")

    def test_without_the_smoke_marker_the_tool_is_left_out_and_the_others_are_released(self):
        r, created, index, _ = self.run_publish(self.required_zips() + self.js_zips("node", "x86_64", "arm64-v8a"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("node-v24.1.0", created)
        self.assertTrue([c for c in created if c.startswith("cpython-v")], created)
        self.assertIn("`node-v24.1.0` was **not** released", r.stdout)
        self.assertNotIn("node", index)

    def test_an_arm64_only_build_is_not_released_because_nothing_ran(self):
        r, created, _, _ = self.run_publish(self.required_zips() + self.js_zips("deno", "arm64-v8a"), ["smoke-passed-deno-x86_64.txt"])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("deno-v2.5.0", created)
        self.assertIn("`deno-v2.5.0` was **not** released", r.stdout)

    def test_a_missing_required_zip_still_refuses_everything(self):
        zips = [z for z in self.required_zips() if "cpython-x86_64" not in z]
        r, created, _, _ = self.run_publish(zips + self.js_zips("node", "x86_64"), ["smoke-passed-node-x86_64.txt"])
        self.assertEqual(r.returncode, 2)
        self.assertEqual(created, [], "nothing at all is published when a required tool is incomplete")


if __name__ == "__main__":
    unittest.main()
