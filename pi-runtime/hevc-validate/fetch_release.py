#!/usr/bin/env python3
"""Download and verify the runtime debs of a chromium-rpi-hevc release.

    fetch_release.py --tag chromium-156.0.8078.79-1-rpt1-hevc1 --dest DIR
    fetch_release.py --tag TAG --list          # sizes/digests only, no download

Asset names are discovered from the GitHub API rather than reconstructed from
a version string. GitHub rewrites '~' to '.' in asset filenames, while the
sha256 block that publish-release.sh writes into the release notes uses the
Debian names with '~'; both sides are normalised ('~' -> '.') before matching.

Verification is mandatory. The release must contain exactly one asset for each
of the four runtime packages (chromium, chromium-common, chromium-sandbox for
arm64, chromium-l10n for all), all with the same version, and the notes must
publish exactly one sha256 for each. Anything else -- a missing or duplicate
package, a missing, duplicate or mismatching digest, a mixed version -- exits
1 and leaves no unverified .deb in DEST. There is no opt-out.

Exit: 0 verified, 1 verification failed, 2 usage or network error.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

REPO = "sslivins/chromium-rpi-hevc"

# package -> required architecture. Build byproducts (-driver, -shell, dbgsym,
# .buildinfo, .changes) are deliberately not runtime packages.
RUNTIME = {
    "chromium": "arm64",
    "chromium-common": "arm64",
    "chromium-sandbox": "arm64",
    "chromium-l10n": "all",
}

DEB_NAME = re.compile(r"^(chromium(?:-[a-z0-9]+)*)_([^_/]+)_([a-z0-9]+)\.deb$")
SHA_LINE = re.compile(r"^([0-9a-f]{64})\s+\*?(\S+)\s*$", re.MULTILINE)


class Refused(Exception):
    """The release does not pass verification (exit 1)."""


def norm(name: str) -> str:
    return name.replace("~", ".")


def api(url: str) -> dict:
    headers = {"Accept": "application/vnd.github+json"}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def published_digests(body: str) -> dict[str, str]:
    """Normalised filename -> digest. A name listed twice is ambiguous."""
    out: dict[str, str] = {}
    dup: set[str] = set()
    for digest, name in SHA_LINE.findall(body or ""):
        key = norm(name)
        if key in out and out[key] != digest:
            dup.add(key)
        out[key] = digest
    for key in dup:
        out[key] = ""  # poisoned: matched below as "ambiguous"
    return out


def select(rel: dict) -> list[dict]:
    """Return the four runtime assets with their expected digest, or raise."""
    digests = published_digests(rel.get("body") or "")
    found: dict[str, list[dict]] = {p: [] for p in RUNTIME}
    for a in rel.get("assets", []):
        m = DEB_NAME.match(norm(a.get("name", "")))
        if not m or m.group(1) not in RUNTIME:
            continue
        pkg, ver, arch = m.groups()
        found[pkg].append({**a, "package": pkg, "version": ver, "arch": arch})

    problems = []
    chosen = []
    for pkg, arch in RUNTIME.items():
        cands = found[pkg]
        if not cands:
            problems.append(f"{pkg}: no asset in release")
            continue
        if len(cands) > 1:
            names = ", ".join(sorted(c["name"] for c in cands))
            problems.append(f"{pkg}: ambiguous, {len(cands)} assets ({names})")
            continue
        a = cands[0]
        if a["arch"] != arch:
            problems.append(f"{pkg}: architecture {a['arch']}, want {arch}")
        want = digests.get(norm(a["name"]))
        if want is None:
            problems.append(f"{pkg}: no sha256 published for {a['name']}")
        elif want == "":
            problems.append(f"{pkg}: conflicting sha256 lines for {a['name']}")
        a["sha256"] = want
        chosen.append(a)
    versions = sorted({a["version"] for a in chosen})
    if len(versions) > 1:
        problems.append(f"mixed versions: {', '.join(versions)}")
    if problems:
        raise Refused("; ".join(problems))
    return sorted(chosen, key=lambda a: a["package"])


def download(asset: dict, dest: Path) -> None:
    name = asset["name"]
    out = dest / name
    if out.exists():
        if out.stat().st_size == asset["size"] and sha256(out) == asset["sha256"]:
            print(f"cached   {name}  sha256 verified")
            return
        print(f"stale    {name}  (size or digest differs); re-downloading")
        out.unlink()
    part = dest / (name + ".part")
    print(f"download {name} ({asset['size'] / 1e6:.1f} MB)", flush=True)
    try:
        urllib.request.urlretrieve(asset["browser_download_url"], part)
        got = sha256(part)
        if got != asset["sha256"]:
            raise Refused(f"sha256 MISMATCH for {name}: expected {asset['sha256']}, got {got}")
        part.replace(out)
    finally:
        if part.exists():
            part.unlink()
    print(f"         {name}  sha256 verified")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--tag", required=True)
    ap.add_argument("--dest", help="download directory (required unless --list)")
    ap.add_argument("--repo", default=REPO)
    ap.add_argument("--list", action="store_true",
                    help="print the verified selection as JSON (name, size, sha256) and exit")
    ap.add_argument("--save-release", metavar="FILE",
                    help="with --list: also save the release JSON read from the API")
    ap.add_argument("--release-json", metavar="FILE",
                    help="verify against a release JSON saved by --save-release instead of "
                         "calling the API (pi-validate.sh: one authenticated call on the laptop)")
    args = ap.parse_args(argv)
    if not args.list and not args.dest:
        ap.error("--dest is required unless --list")

    try:
        if args.release_json:
            rel = json.loads(Path(args.release_json).read_text(encoding="utf-8"))
        else:
            rel = api(f"https://api.github.com/repos/{args.repo}/releases/tags/{args.tag}")
    except (urllib.error.URLError, OSError, ValueError) as exc:
        print(f"cannot read release {args.tag}: {exc}", file=sys.stderr)
        return 2

    try:
        if rel.get("tag_name", args.tag) != args.tag:
            raise Refused(f"release JSON is for {rel.get('tag_name')}, not {args.tag}")
        assets = select(rel)
        if args.list:
            if args.save_release:
                Path(args.save_release).write_text(json.dumps(rel), encoding="utf-8")
            json.dump({
                "tag": args.tag,
                "version": assets[0]["version"],
                "total_size": sum(a["size"] for a in assets),
                "assets": [{k: a[k] for k in ("name", "package", "arch", "size", "sha256")}
                           for a in assets],
            }, sys.stdout, indent=2)
            print()
            return 0
        dest = Path(args.dest)
        dest.mkdir(parents=True, exist_ok=True)
        for a in assets:
            download(a, dest)
    except Refused as exc:
        print(f"REFUSED {args.tag}: {exc}", file=sys.stderr)
        return 1
    except (urllib.error.URLError, OSError) as exc:
        print(f"download failed: {exc}", file=sys.stderr)
        return 2
    print(f"4 runtime debs in {dest}, all sha256-verified (version {assets[0]['version']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
