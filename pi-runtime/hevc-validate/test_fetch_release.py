#!/usr/bin/env python3
"""Offline tests for fetch_release.py (stdlib only).

    python3 test_fetch_release.py

Uses the real asset list and notes of chromium-156.0.8078.79-1-rpt1-hevc1
(testdata/), and file:// URLs for the download cases.
"""

from __future__ import annotations

import contextlib
import copy
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fetch_release as fr  # noqa: E402

TAG = "chromium-156.0.8078.79-1-rpt1-hevc1"
REAL = json.loads((HERE / "testdata" / f"release-{TAG}.json").read_text(encoding="utf-8"))

DIGESTS_79 = {
    "chromium": "18cabcd5112469256ae5ceafed989e735f62d0691a75c0d5387ed758598edf1d",
    "chromium-common": "462cc6d18c80f5fd6d1181df4db005ed1363394a58bd7309761a204e2316f8af",
    "chromium-l10n": "3bee119040cb99963ce397d7eac4a159ccec5537bf2ac10cb022880ff3f628d8",
    "chromium-sandbox": "038cd0322fcdd7ac2db9b05dda62fc13d82e88b9044fbee6be1efdd5e4eb7211",
}


def run(argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = fr.main(argv)
    return rc, out.getvalue(), err.getvalue()


class Select(unittest.TestCase):
    def test_real_79_names_verify(self):
        # Assets use '.', notes use '~': every runtime deb must still match.
        self.assertIn("chromium_156.0.8078.79-1~deb13u1+rpt1_arm64.deb", REAL["body"])
        names = {a["name"] for a in REAL["assets"]}
        self.assertIn("chromium_156.0.8078.79-1.deb13u1+rpt1_arm64.deb", names)
        got = {a["package"]: a["sha256"] for a in fr.select(copy.deepcopy(REAL))}
        self.assertEqual(got, DIGESTS_79)

    def test_ignores_byproducts(self):
        rel = copy.deepcopy(REAL)
        rel["assets"] += [
            {"name": "chromium-driver_156.0.8078.79-1.deb13u1+rpt1_arm64.deb", "size": 1},
            {"name": "chromium-common-dbgsym_156.0.8078.79-1.deb13u1+rpt1_arm64.deb", "size": 1},
            {"name": "chromium_156.0.8078.79-1.deb13u1+rpt1_arm64.buildinfo", "size": 1},
        ]
        self.assertEqual(len(fr.select(rel)), 4)

    def refused(self, rel, needle):
        with self.assertRaises(fr.Refused) as cm:
            fr.select(rel)
        self.assertIn(needle, str(cm.exception))

    def test_missing_digest(self):
        rel = copy.deepcopy(REAL)
        rel["body"] = "\n".join(l for l in rel["body"].splitlines() if "chromium-sandbox_" not in l)
        self.refused(rel, "chromium-sandbox: no sha256 published")

    def test_no_digest_block_at_all(self):
        rel = copy.deepcopy(REAL)
        rel["body"] = "notes without checksums"
        self.refused(rel, "no sha256 published")

    def test_conflicting_digest_lines(self):
        rel = copy.deepcopy(REAL)
        rel["body"] += "\n" + "0" * 64 + "  chromium-l10n_156.0.8078.79-1.deb13u1+rpt1_all.deb\n"
        self.refused(rel, "chromium-l10n: conflicting sha256")

    def test_duplicate_package_is_ambiguous(self):
        rel = copy.deepcopy(REAL)
        rel["assets"].append({"name": "chromium_156.0.8078.80-1.deb13u1+rpt1_arm64.deb", "size": 5})
        self.refused(rel, "chromium: ambiguous, 2 assets")

    def test_missing_package(self):
        rel = copy.deepcopy(REAL)
        rel["assets"] = [a for a in rel["assets"] if not a["name"].startswith("chromium-l10n_")]
        self.refused(rel, "chromium-l10n: no asset")

    def test_wrong_arch(self):
        rel = copy.deepcopy(REAL)
        for a in rel["assets"]:
            if a["name"].startswith("chromium-sandbox_"):
                a["name"] = a["name"].replace("_arm64.deb", "_armhf.deb")
        self.refused(rel, "chromium-sandbox: architecture armhf")

    def test_mixed_versions(self):
        rel = copy.deepcopy(REAL)
        for a in rel["assets"]:
            if a["name"].startswith("chromium-common_"):
                a["name"] = a["name"].replace(".79-1", ".80-1")
        rel["body"] += "\n" + DIGESTS_79["chromium-common"] + \
            "  chromium-common_156.0.8078.80-1~deb13u1+rpt1_arm64.deb\n"
        self.refused(rel, "mixed versions")

    def test_list_real(self):
        rel = Path(tempfile.mkdtemp()) / "rel.json"
        rel.write_text(json.dumps(REAL), encoding="utf-8")
        rc, out, _ = run(["--tag", TAG, "--list", "--release-json", str(rel)])
        self.assertEqual(rc, 0)
        info = json.loads(out)
        self.assertEqual(info["total_size"], 79079368 + 36694452 + 8915612 + 163204)
        self.assertEqual(info["version"], "156.0.8078.79-1.deb13u1+rpt1")

    def test_save_release_round_trip(self):
        d = Path(tempfile.mkdtemp())
        rel, saved = d / "rel.json", d / "saved.json"
        rel.write_text(json.dumps(REAL), encoding="utf-8")
        rc, _, _ = run(["--tag", TAG, "--list", "--release-json", str(rel),
                        "--save-release", str(saved)])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(saved.read_text(encoding="utf-8")), REAL)

    def test_saved_json_for_another_tag_refused(self):
        rel = Path(tempfile.mkdtemp()) / "rel.json"
        rel.write_text(json.dumps(REAL), encoding="utf-8")
        rc, _, err = run(["--tag", "chromium-1.2.3-hevc1", "--list", "--release-json", str(rel)])
        self.assertEqual(rc, 1)
        self.assertIn("not chromium-1.2.3-hevc1", err)


class Download(unittest.TestCase):
    """Fake release with tiny payloads served from file:// URLs."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.src = self.tmp / "src"
        self.src.mkdir()
        self.dest = self.tmp / "dest"
        assets, lines = [], []
        for pkg, arch in fr.RUNTIME.items():
            name = f"{pkg}_1.0-1.deb13u1+rpt1_{arch}.deb"
            data = f"payload of {pkg}\n".encode()
            (self.src / name).write_bytes(data)
            assets.append({"name": name, "size": len(data),
                           "browser_download_url": (self.src / name).as_uri()})
            lines.append(f"{hashlib.sha256(data).hexdigest()}  {name.replace('.deb13u1', '~deb13u1')}")
        self.rel = {"body": "```\n" + "\n".join(lines) + "\n```", "assets": assets}

    def fetch(self):
        p = self.tmp / "rel.json"
        p.write_text(json.dumps(self.rel), encoding="utf-8")
        return run(["--tag", "t", "--dest", str(self.dest), "--release-json", str(p)])

    def test_good_then_cached(self):
        rc, out, err = self.fetch()
        self.assertEqual(rc, 0, err)
        self.assertEqual(len(list(self.dest.glob("*.deb"))), 4)
        rc, out, _ = self.fetch()
        self.assertEqual(rc, 0)
        self.assertEqual(out.count("cached"), 4)

    def test_tampered_payload_refused_and_not_left(self):
        name = "chromium_1.0-1.deb13u1+rpt1_arm64.deb"
        (self.src / name).write_bytes(b"payload of chromiuM\n")  # same size, other bytes
        rc, _, err = self.fetch()
        self.assertEqual(rc, 1)
        self.assertIn("sha256 MISMATCH", err)
        self.assertFalse((self.dest / name).exists())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_corrupt_cache_is_replaced(self):
        self.assertEqual(self.fetch()[0], 0)
        name = "chromium-common_1.0-1.deb13u1+rpt1_arm64.deb"
        good = (self.dest / name).read_bytes()
        (self.dest / name).write_bytes(b"X" * len(good))
        rc, out, _ = self.fetch()
        self.assertEqual(rc, 0)
        self.assertIn(f"stale    {name}", out)
        self.assertEqual((self.dest / name).read_bytes(), good)

    def test_unreadable_release_is_exit_2(self):
        rc, _, err = run(["--tag", "t", "--dest", str(self.dest),
                          "--release-json", str(self.tmp / "missing.json")])
        self.assertEqual(rc, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
