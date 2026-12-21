# SPDX-License-Identifier: GPL-3.0-or-later
"""The node and deno entries of native/source-templates.toml: tracked inside one major line, and enough independent sources
that check_lock_update.py's "at least two verifiable sources" rule can be met for a new version."""
import re
import sys
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import check_lock_update as clu  # noqa: E402

T = tomllib.loads((ROOT / "native" / "source-templates.toml").read_text())["components"]


class Templates(unittest.TestCase):
    def test_series_are_pinned_by_the_tag_pattern(self):
        node, deno = (re.compile(T[n]["track"]["pattern"]) for n in ("node", "deno"))
        self.assertTrue(node.match("v24.11.1") and not node.match("v26.0.0") and not node.match("v24.0.0-rc.1"))
        self.assertTrue(deno.match("v2.5.6") and not deno.match("v3.0.0") and not deno.match("v2.6.0-rc.2"))

    def test_the_policy_check_accepts_a_pinned_update_inside_the_series_and_rejects_a_major_jump(self):
        def entry(version, pins=True):
            h = "a" * 64
            return {"kind": "js-runtime", "version": version, "license": T["node"]["license"], "commit": "c" * 40, "sources": [
                {"name": "nodejs-org-release", "type": "tarball", "url": "u1", "sha256": h if pins else "UNPINNED"},
                {"name": "github-tag", "type": "tarball", "url": "u2", "sha256_uncompressed": h},
                {"name": "github-git", "type": "git", "url": "u3", "ref": "v" + version}]}
        problems, _ = clu.check({"node": entry("24.1.0")}, {"node": entry("24.2.0")}, T)
        self.assertEqual(problems, [])
        problems, _ = clu.check({"node": entry("24.1.0")}, {"node": entry("26.0.0")}, T)
        self.assertTrue(any("outside the tracked series" in p for p in problems), problems)

    def test_each_has_two_independent_ways_to_verify_a_new_version(self):
        for n in ("node", "deno"):
            srcs = T[n]["sources"]
            self.assertGreaterEqual(len(srcs), 2, n)
            self.assertTrue(any(s["type"] == "git" for s in srcs), f"{n}: the git source is verified by the tag commit")
            self.assertTrue(any(s["type"] == "tarball" for s in srcs), n)
            for s in srcs:
                if s["type"] == "tarball":
                    self.assertTrue(s.get("pin"), f"{n}/{s['name']} must say which hash is pinned")

    def test_a_new_component_always_needs_a_person(self):
        problems, _ = clu.check({}, {"node": {"kind": "js-runtime", "version": "24.1.0", "license": "MIT", "commit": "c" * 40, "sources": []}}, T)
        self.assertTrue(any("NEW component" in p for p in problems))


if __name__ == "__main__":
    unittest.main()
