#!/usr/bin/env python3
"""Offline tests for evidence.py (stdlib only): python3 test_evidence.py"""

from __future__ import annotations

import copy
import io
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import evidence as ev  # noqa: E402

BID = "7f1f6c62df71732555b13d3f4d06ca77002e5fb3"
RUN = "20261204T230000Z-ab12"
START = 1_800_000_000.0


def elf(build_id: str | None, pad: int = 0) -> bytes:
    """Minimal little-endian ELF64 with one PT_NOTE (optionally no build-id)."""
    if build_id is None:
        note = struct.pack("<III", 4, 4, 1) + b"GNU\0" + b"\0" * 4  # NT_GNU_ABI_TAG
    else:
        desc = bytes.fromhex(build_id)
        note = struct.pack("<III", 4, len(desc), 3) + b"GNU\0" + desc
    phoff = 64
    note_off = phoff + 56 + pad
    hdr = bytearray(64)
    hdr[:4] = b"\x7fELF"
    hdr[4], hdr[5], hdr[6] = 2, 1, 1
    struct.pack_into("<Q", hdr, 0x20, phoff)
    struct.pack_into("<HH", hdr, 0x36, 56, 1)
    ph = struct.pack("<IIQQQQQQ", 4, 4, note_off, 0, 0, len(note), len(note), 4)
    return bytes(hdr) + ph + b"\0" * pad + note + b"\0" * 4096


def good_report() -> dict:
    return {
        "run_id": RUN, "started_epoch": START + 10, "kernel": "6.12", "pass": True,
        "results": [
            {"label": l, "pass": True,
             "hw_decode": {"software_fallback_hits": 0,
                           "open_v4l2_nodes": ["/dev/video19", "/dev/media1"]}}
            for l in ev.LABELS
        ],
    }


def run_check(report, ids=None, rc=0, expect=BID):
    return ev.check(report, run_id=RUN, started=START, expect=expect,
                    ids={"installed": BID} if ids is None else ids, validator_rc=rc)


class BuildId(unittest.TestCase):
    def test_reads_note(self):
        self.assertEqual(ev.build_id_from_stream(io.BytesIO(elf(BID))), BID)

    def test_note_far_into_stream(self):
        self.assertEqual(ev.build_id_from_stream(io.BytesIO(elf(BID, pad=3 << 20))), BID)

    def test_drains_rest_of_stream(self):
        f = io.BytesIO(elf(BID) + b"x" * (5 << 20))
        ev.build_id_from_stream(f)
        self.assertEqual(f.read(), b"")

    def test_elf_without_build_id(self):
        with self.assertRaises(ev.NoBuildId):
            ev.build_id_from_stream(io.BytesIO(elf(None)))

    def test_not_elf(self):
        with self.assertRaises(ev.NoBuildId):
            ev.build_id_from_stream(io.BytesIO(b"#!/bin/sh\n" + b"\0" * 100))

    def test_cli_on_file(self):
        p = Path(tempfile.mkdtemp()) / "bin"
        p.write_bytes(elf(BID))
        self.assertEqual(ev.main(["build-id", str(p)]), 0)


class Check(unittest.TestCase):
    def assertFails(self, result, needle):
        self.assertEqual(result["verdict"], "FAIL")
        failed = [c["check"] for c in result["checks"] if not c["pass"]]
        self.assertTrue(any(needle in f for f in failed), failed)

    def test_all_pass(self):
        r = run_check(good_report())
        self.assertEqual(r["verdict"], "PASS", [c for c in r["checks"] if not c["pass"]])
        self.assertEqual(len(r["clips"]), 5)

    def test_fallback_hits_as_string(self):
        rep = good_report()
        rep["results"][1]["hw_decode"]["software_fallback_hits"] = "0"
        self.assertFails(run_check(rep), "10bit: software_fallback_hits")

    def test_fallback_hits_null_or_bool(self):
        for bad in (None, False):
            rep = good_report()
            rep["results"][0]["hw_decode"]["software_fallback_hits"] = bad
            self.assertFails(run_check(rep), "8bit: software_fallback_hits")

    def test_fallback_hits_nonzero(self):
        rep = good_report()
        rep["results"][4]["hw_decode"]["software_fallback_hits"] = 2
        self.assertFails(run_check(rep), "wp10: software_fallback_hits")

    def test_missing_node_list(self):
        rep = good_report()
        del rep["results"][2]["hw_decode"]["open_v4l2_nodes"]
        self.assertFails(run_check(rep), "hdr: /dev/video19")

    def test_wrong_node(self):
        rep = good_report()
        rep["results"][2]["hw_decode"]["open_v4l2_nodes"] = ["/dev/video10"]
        self.assertFails(run_check(rep), "hdr: /dev/video19")

    def test_pass_truthy_but_not_true(self):
        rep = good_report()
        rep["results"][3]["pass"] = 1
        self.assertFails(run_check(rep), "wp8: pass is true")

    def test_duplicate_label(self):
        rep = good_report()
        rep["results"].append(copy.deepcopy(rep["results"][0]))
        self.assertFails(run_check(rep), "exactly one result per clip")

    def test_missing_label(self):
        rep = good_report()
        rep["results"].pop()
        self.assertFails(run_check(rep), "exactly one result per clip")

    def test_extra_label(self):
        rep = good_report()
        rep["results"].append({**copy.deepcopy(rep["results"][0]), "label": "4k"})
        self.assertFails(run_check(rep), "exactly one result per clip")

    def test_stale_run_id(self):
        rep = good_report()
        rep["run_id"] = "older-run"
        self.assertFails(run_check(rep), "run_id")

    def test_stale_started(self):
        rep = good_report()
        rep["started_epoch"] = START - 3600
        self.assertFails(run_check(rep), "started during this run")

    def test_report_without_started_epoch(self):
        rep = good_report()
        del rep["started_epoch"]
        self.assertFails(run_check(rep), "started during this run")

    def test_top_level_error(self):
        rep = good_report()
        rep["error"] = "RuntimeError: sway died"
        self.assertFails(run_check(rep), "no top-level error")

    def test_validator_rc(self):
        self.assertFails(run_check(good_report(), rc=1), "validator exit code")

    def test_id_mismatch(self):
        r = run_check(good_report(), ids={"deb": BID, "installed": "0" * 40})
        self.assertFails(r, "Build ID installed")

    def test_no_ids_recorded(self):
        self.assertFails(run_check(good_report(), ids={}), "at least one Build ID")

    def test_missing_report(self):
        self.assertFails(run_check(None), "report readable")

    def test_cli_writes_evidence(self):
        d = Path(tempfile.mkdtemp())
        (d / "report.json").write_text(json.dumps(good_report()), encoding="utf-8")
        rc = ev.main(["check", "--report", str(d / "report.json"), "--run-id", RUN,
                      "--started", str(START), "--expect-build-id", BID,
                      "--build-id", f"installed={BID}", "--validator-rc", "0",
                      "--out", str(d / "evidence.json")])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads((d / "evidence.json").read_text())["verdict"], "PASS")


if __name__ == "__main__":
    unittest.main(verbosity=2)
