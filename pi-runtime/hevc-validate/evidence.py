#!/usr/bin/env python3
"""Release-acceptance gate for one pi-validate.sh run (stdlib only).

    evidence.py build-id FILE            # print the GNU Build ID of an ELF
    evidence.py build-id -               # ... read from stdin (streamed)
    evidence.py check --report R --run-id RUN --started EPOCH \
        --expect-build-id HEX --build-id NAME=HEX [--build-id ...] \
        --validator-rc N --out evidence.json

`check` fails closed. It passes only when the report is this run's (run_id
matches, started no earlier than the run), has no top-level error, the
validator exited 0, there is exactly one result for each of the five clips,
each result's pass is literally true, hw_decode.software_fallback_hits is the
integer 0, hw_decode.open_v4l2_nodes is a list containing /dev/video19, and
every recorded Build ID equals the expected one. It writes evidence.json with
every check either way. Exit: 0 pass, 1 fail, 2 usage/unreadable input.
"""

from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path

LABELS = ("8bit", "10bit", "hdr", "wp8", "wp10")
HW_NODE = "/dev/video19"
HEX40 = re.compile(r"^[0-9a-f]{40}$")
NT_GNU_BUILD_ID = 3
PT_NOTE = 4


class NoBuildId(Exception):
    pass


def _parse_notes(blob: bytes, endian: str) -> str | None:
    off = 0
    while off + 12 <= len(blob):
        namesz, descsz, ntype = struct.unpack_from(endian + "III", blob, off)
        off += 12
        name = blob[off:off + namesz]
        off += (namesz + 3) & ~3
        desc = blob[off:off + descsz]
        off += (descsz + 3) & ~3
        if ntype == NT_GNU_BUILD_ID and name.rstrip(b"\0") == b"GNU":
            return desc.hex()
    return None


def build_id_from_stream(f) -> str:
    """Read just enough of an ELF stream to find NT_GNU_BUILD_ID, then drain
    the rest so a producer like `tar -xO` never sees a broken pipe."""
    buf = bytearray()

    def need(n: int) -> None:
        while len(buf) < n:
            chunk = f.read(max(1 << 20, n - len(buf)))
            if not chunk:
                raise NoBuildId("truncated ELF")
            buf.extend(chunk)

    try:
        need(64)
        if buf[:4] != b"\x7fELF":
            raise NoBuildId("not an ELF file")
        is64 = buf[4] == 2
        endian = "<" if buf[5] == 1 else ">"
        if is64:
            phoff, = struct.unpack_from(endian + "Q", buf, 0x20)
            phentsize, phnum = struct.unpack_from(endian + "HH", buf, 0x36)
        else:
            phoff, = struct.unpack_from(endian + "I", buf, 0x1C)
            phentsize, phnum = struct.unpack_from(endian + "HH", buf, 0x2A)
        need(phoff + phentsize * phnum)
        notes = []
        for i in range(phnum):
            base = phoff + i * phentsize
            if is64:
                ptype, _flags, poff, _va, _pa, pfilesz = struct.unpack_from(endian + "IIQQQQ", buf, base)
            else:
                ptype, poff, _va, _pa, pfilesz = struct.unpack_from(endian + "IIIII", buf, base)
            if ptype == PT_NOTE:
                notes.append((poff, pfilesz))
        for poff, size in sorted(notes):
            need(poff + size)
            found = _parse_notes(bytes(buf[poff:poff + size]), endian)
            if found:
                return found
        raise NoBuildId("no NT_GNU_BUILD_ID note")
    finally:
        while f.read(1 << 20):
            pass


def build_id(path: str) -> str:
    if path == "-":
        return build_id_from_stream(sys.stdin.buffer)
    with open(path, "rb") as f:
        return build_id_from_stream(f)


def check(report: dict | None, *, run_id: str, started: float, expect: str,
          ids: dict[str, str], validator_rc: int) -> dict:
    checks: list[dict] = []

    def add(name: str, ok: bool, detail: str = "") -> None:
        checks.append({"check": name, "pass": bool(ok), "detail": detail})

    expect = expect.lower()
    add("expected Build ID is 40 hex", bool(HEX40.match(expect)), expect)
    for name, got in ids.items():
        got = (got or "").lower()
        add(f"Build ID {name}", got == expect and bool(HEX40.match(got)),
            f"{got or 'none'} vs expected {expect}")
    if not ids:
        add("at least one Build ID recorded", False)
    add("validator exit code 0", validator_rc == 0, str(validator_rc))

    clips = []
    if not isinstance(report, dict):
        add("report readable", False, "missing or not a JSON object")
    else:
        add("report run_id matches", report.get("run_id") == run_id,
            f"{report.get('run_id')!r} vs {run_id!r}")
        se = report.get("started_epoch")
        fresh = isinstance(se, (int, float)) and not isinstance(se, bool) and se >= started - 5
        add("report started during this run", fresh, f"{se!r} vs run start {started}")
        add("no top-level error", "error" not in report, str(report.get("error", "")))
        add("report pass is true", report.get("pass") is True, repr(report.get("pass")))
        results = report.get("results")
        if not isinstance(results, list):
            add("results is a list", False, repr(type(results)))
            results = []
        labels = [r.get("label") if isinstance(r, dict) else None for r in results]
        add("exactly one result per clip", sorted(labels, key=str) == sorted(LABELS),
            f"got {labels}")
        for r in results:
            if not isinstance(r, dict):
                continue
            label = r.get("label")
            hw = r.get("hw_decode") if isinstance(r.get("hw_decode"), dict) else {}
            hits = hw.get("software_fallback_hits")
            nodes = hw.get("open_v4l2_nodes")
            hits_ok = isinstance(hits, int) and not isinstance(hits, bool) and hits == 0
            nodes_ok = isinstance(nodes, list) and HW_NODE in nodes
            add(f"{label}: pass is true", r.get("pass") is True, repr(r.get("pass")))
            add(f"{label}: software_fallback_hits == 0", hits_ok, repr(hits))
            add(f"{label}: {HW_NODE} opened", nodes_ok, repr(nodes))
            clips.append({"label": label, "pass": r.get("pass") is True and hits_ok and nodes_ok,
                          "software_fallback_hits": hits, "open_v4l2_nodes": nodes})

    ok = all(c["pass"] for c in checks)
    return {
        "verdict": "PASS" if ok else "FAIL",
        "run_id": run_id,
        "expected_build_id": expect,
        "build_ids": ids,
        "kernel": report.get("kernel") if isinstance(report, dict) else None,
        "chromium_version": report.get("chromium_version") if isinstance(report, dict) else None,
        "chromium_binary": report.get("chromium_binary") if isinstance(report, dict) else None,
        "clips": clips,
        "checks": checks,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build-id")
    b.add_argument("path")
    c = sub.add_parser("check")
    c.add_argument("--report", required=True)
    c.add_argument("--run-id", required=True)
    c.add_argument("--started", type=float, required=True)
    c.add_argument("--expect-build-id", required=True)
    c.add_argument("--build-id", action="append", default=[], metavar="NAME=HEX")
    c.add_argument("--validator-rc", type=int, required=True)
    c.add_argument("--out", required=True)
    args = ap.parse_args(argv)

    if args.cmd == "build-id":
        try:
            print(build_id(args.path))
        except (NoBuildId, OSError) as exc:
            print(f"no Build ID: {exc}", file=sys.stderr)
            return 1
        return 0

    ids = {}
    for item in args.build_id:
        name, sep, val = item.partition("=")
        if not sep:
            ap.error(f"--build-id wants NAME=HEX, got {item!r}")
        ids[name] = val
    try:
        report = json.loads(Path(args.report).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        report = None
    ev = check(report, run_id=args.run_id, started=args.started,
               expect=args.expect_build_id, ids=ids, validator_rc=args.validator_rc)
    Path(args.out).write_text(json.dumps(ev, indent=2) + "\n", encoding="utf-8")

    print("-" * 72)
    print(f"{'clip':6s}  {'verdict':7s}  {'fallback_hits':13s}  open_v4l2_nodes")
    for cl in ev["clips"]:
        print(f"{str(cl['label']):6s}  {'PASS' if cl['pass'] else 'FAIL':7s}  "
              f"{str(cl['software_fallback_hits']):13s}  {cl['open_v4l2_nodes']}")
    for name, got in ids.items():
        print(f"Build ID {name}: {got or 'none'} "
              f"({'MATCH' if (got or '').lower() == ev['expected_build_id'] else 'MISMATCH'})")
    for chk in ev["checks"]:
        if not chk["pass"]:
            print(f"  failed: {chk['check']}  {chk['detail']}")
    print(f"EVIDENCE: {ev['verdict']}  ({args.out})")
    return 0 if ev["verdict"] == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
