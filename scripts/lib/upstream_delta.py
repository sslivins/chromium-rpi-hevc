#!/usr/bin/env python3
"""Compare two extracted RPi chromium debian/ trees for build/cli.sh impact.

Called by scripts/upstream-delta.sh; see that script for the user-facing CLI.

    upstream_delta.py [--markdown] --cli build/cli.sh [--from-label A --to-label B] DIR_A DIR_B

DIR_A and DIR_B each contain a debian/ directory. The report ends in one
verdict line:

    touches cli.sh dependencies: yes|no|manual (<reasons>)

Exit status: 0 = report printed (any verdict), 1 = could not analyse.
The verdict is also written to stderr as "VERDICT=<v>" for the wrapper.

"Watched" means: the debian/rules targets build/cli.sh copies or depends on
(override_dh_auto_configure, override_dh_auto_build-arch, ...), plus
everything they reach: rule prerequisites, make variables they expand
(transitively, including variables tested by conditionals around those
assignments), exported variables, and debian/ files named in their lines.
A change to anything watched is "yes". A change that can't be attributed
(top-level conditionals, includes, unparseable rules, changed helper files
nothing references, variables nothing references, dynamic make constructs)
is "manual". Only fully attributed, non-watched changes give "no".
"""

from __future__ import annotations

import argparse
import difflib
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

FIXED_WATCHED = (
    "override_dh_auto_configure",
    "override_dh_auto_build-arch",
    "override_dh_auto_clean",
)
WATCHED_PATTERNS = (re.compile(r"^override_dh_install"),)

ASSIGN_RE = re.compile(
    r"^(?P<mods>(?:(?:export|override|private)\s+)*)"
    r"(?P<name>[A-Za-z_][A-Za-z0-9_.\-]*)\s*(?P<op>\+|\?|::|:|!)?=(?P<val>.*)$",
    re.S,
)
EXPORT_ONLY_RE = re.compile(r"^(?:export|unexport)\s+([A-Za-z_][A-Za-z0-9_.\-\s]*)$")
COND_RE = re.compile(r"^\s*(ifeq|ifneq|ifdef|ifndef|else|endif)\b")
INCLUDE_RE = re.compile(r"^\s*-?s?include\s")
DEFINE_RE = re.compile(r"^\s*(?:(?:export|override)\s+)*define\s+([A-Za-z_][A-Za-z0-9_.\-]*)")
RULE_RE = re.compile(r"^(?P<targets>[^\t#:=][^:=]*?)\s*(?P<colon>::?)(?!=)(?P<rest>.*)$", re.S)
VARREF_RE = re.compile(r"\$[({]([A-Za-z_][A-Za-z0-9_.\-]*)[)}]")
DYNAMIC_RE = re.compile(r"\$[({](?:eval|call|value)\s|\$[({]\$")
DEBIAN_PATH_RE = re.compile(r"(?<![\w/.\-])(?:\./)?(debian/[A-Za-z0-9_.+/\-]+)")

# Packaging data that dh consumes during `debs` like any Debian package; none
# of it is copied or parsed by build/cli.sh's fast path.
INERT_RE = re.compile(
    r"^debian/("
    r"changelog|copyright|control|compat|watch|presubj|TODO|NEWS|dummy|clean|"
    r"README[^/]*|initial_bookmarks\.html|"
    r"[^/]+\.(install|links|dirs|docs|manpages|lintian-overrides|desktop|xml|"
    r"postinst|preinst|postrm|prerm|triggers|bug-control|NEWS|maintscript|examples)|"
    r"source/.*|upstream/.*|etc/.*"
    r")$"
)


class ParseError(Exception):
    pass


@dataclass
class Rules:
    targets: dict[str, list[str]] = field(default_factory=dict)
    prereqs: dict[str, set[str]] = field(default_factory=dict)
    variables: dict[str, list[str]] = field(default_factory=dict)
    var_conds: dict[str, set[str]] = field(default_factory=dict)
    exported: set[str] = field(default_factory=set)
    conds: list[str] = field(default_factory=list)
    includes: list[str] = field(default_factory=list)
    other: list[str] = field(default_factory=list)


def logical_lines(text: str) -> list[str]:
    out: list[str] = []
    buf = ""
    for raw in text.split("\n"):
        raw = raw.rstrip("\r")
        if raw.endswith("\\"):
            buf += raw + "\n"
            continue
        out.append(buf + raw)
        buf = ""
    if buf:
        out.append(buf)
    return out


def parse_rules(text: str) -> Rules:
    r = Rules()
    current: list[str] = []
    cond_stack: list[str] = []
    define_name: str | None = None
    define_lines: list[str] = []

    def add_target_line(t: str, line: str) -> None:
        r.targets.setdefault(t, []).append(line)

    for line in logical_lines(text):
        if define_name is not None:
            define_lines.append(line)
            if re.match(r"^\s*endef\b", line):
                r.variables.setdefault(define_name, []).extend(define_lines)
                define_name = None
            continue
        if line.startswith("\t"):
            if not current:
                r.other.append(line)
                continue
            for t in current:
                add_target_line(t, line)
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m = COND_RE.match(line)
        if m:
            if current:
                for t in current:
                    add_target_line(t, line)
            else:
                r.conds.append(line)
            kw = m.group(1)
            if kw in ("ifeq", "ifneq", "ifdef", "ifndef"):
                cond_stack.append(line.strip())
            elif kw == "else":
                if not cond_stack:
                    raise ParseError(f"else without if: {line!r}")
                cond_stack[-1] = f"{cond_stack[-1]} | {line.strip()}"
            elif kw == "endif":
                if not cond_stack:
                    raise ParseError(f"unbalanced endif: {line!r}")
                cond_stack.pop()
            continue
        if INCLUDE_RE.match(line):
            current = []
            r.includes.append(line)
            continue
        m = DEFINE_RE.match(line)
        if m:
            current = []
            define_name = m.group(1)
            define_lines = [line]
            continue
        m = ASSIGN_RE.match(line)
        if m:
            current = []
            name = m.group("name")
            ctx = " / ".join(cond_stack)
            r.variables.setdefault(name, []).append(f"[{ctx}] {line}" if ctx else line)
            for c in cond_stack:
                r.var_conds.setdefault(name, set()).update(VARREF_RE.findall(c))
            if "export" in m.group("mods").split():
                r.exported.add(name)
            continue
        m = EXPORT_ONLY_RE.match(line)
        if m:
            current = []
            r.exported.update(m.group(1).split())
            r.other.append(line)
            continue
        m = RULE_RE.match(line)
        if m:
            targets = m.group("targets").split()
            rest = m.group("rest")
            if ASSIGN_RE.match(rest.strip()) and not rest.strip().startswith(";"):
                # target-specific variable ("t: VAR = value"): part of the target
                for t in targets:
                    add_target_line(t, line)
                current = []
                continue
            recipe_inline = ""
            if ";" in rest:
                rest, recipe_inline = rest.split(";", 1)
            pre = set(rest.split())
            for t in targets:
                add_target_line(t, line)
                r.prereqs.setdefault(t, set()).update(pre)
                if recipe_inline.strip():
                    add_target_line(t, "\t" + recipe_inline.strip())
            current = targets
            continue
        r.other.append(line)
    if define_name is not None:
        raise ParseError(f"unterminated define {define_name}")
    if cond_stack:
        raise ParseError(f"unterminated conditional: {cond_stack[-1]}")
    return r


def cli_targets(cli_path: Path) -> set[str]:
    try:
        text = cli_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return set()
    return set(re.findall(r"override_dh_[A-Za-z0-9_\-]*[A-Za-z0-9]", text))


@dataclass
class Watched:
    targets: set[str] = field(default_factory=set)
    variables: set[str] = field(default_factory=set)
    paths: set[str] = field(default_factory=set)
    why_var: dict[str, str] = field(default_factory=dict)
    why_target: dict[str, str] = field(default_factory=dict)
    dynamic: bool = False


def compute_watched(roots: set[str], sides: list[Rules]) -> Watched:
    w = Watched()
    all_targets = set().union(*(s.targets.keys() for s in sides))
    todo_t = sorted(roots)
    for t in todo_t:
        w.why_target.setdefault(t, "used by build/cli.sh")
    todo_v: list[str] = []

    def scan_lines(lines: list[str], why: str) -> None:
        for ln in lines:
            if DYNAMIC_RE.search(ln):
                w.dynamic = True
            for v in VARREF_RE.findall(ln):
                if v not in w.variables:
                    w.variables.add(v)
                    w.why_var.setdefault(v, why)
                    todo_v.append(v)
            for p in DEBIAN_PATH_RE.findall(ln):
                w.paths.add(p.rstrip("/"))

    while todo_t or todo_v:
        while todo_t:
            t = todo_t.pop()
            if t in w.targets:
                continue
            w.targets.add(t)
            for s in sides:
                scan_lines(s.targets.get(t, []), f"used by {t}")
                for p in s.prereqs.get(t, set()):
                    if p in all_targets and p not in w.targets:
                        w.why_target.setdefault(p, f"prerequisite of {t}")
                        todo_t.append(p)
        while todo_v:
            v = todo_v.pop()
            for s in sides:
                scan_lines(s.variables.get(v, []), w.why_var.get(v, f"via {v}"))
                for cv in s.var_conds.get(v, set()):
                    if cv not in w.variables:
                        w.variables.add(cv)
                        w.why_var.setdefault(cv, f"conditional around {v}")
                        todo_v.append(cv)
    return w


def udiff(a: list[str], b: list[str], name: str) -> list[str]:
    lines: list[str] = []
    for ln in difflib.unified_diff(a, b, f"a/{name}", f"b/{name}", n=2, lineterm=""):
        lines.extend(ln.split("\n"))
    return lines


def read_series(path: Path) -> list[str]:
    if not path.is_file():
        return []
    out = []
    for ln in path.read_text(encoding="utf-8", errors="replace").splitlines():
        ln = ln.split("#", 1)[0].strip()
        if ln:
            out.append(ln.split()[0])
    return out


def list_files(root: Path) -> dict[str, bytes]:
    files = {}
    for p in sorted((root / "debian").rglob("*")):
        if p.is_symlink():
            files[p.relative_to(root).as_posix()] = b"symlink->" + str(p.readlink()).encode()
        elif p.is_file():
            files[p.relative_to(root).as_posix()] = p.read_bytes()
    return files


def install_sources(files: dict[str, bytes]) -> set[str]:
    srcs = set()
    for name, data in files.items():
        if name.endswith((".install", ".links")):
            for ln in data.decode("utf-8", "replace").splitlines():
                ln = ln.strip()
                if ln and not ln.startswith("#"):
                    first = ln.split()[0]
                    srcs.add(first[2:] if first.startswith("./") else first)
    return srcs


def path_users(path: str, rules: list[Rules]) -> list[str]:
    pat = re.compile(r"(?<![\w/.\-])(?:\./)?" + re.escape(path) + r"(?![\w.+\-])")
    hits = set()
    for r in rules:
        for t, lines in r.targets.items():
            if any(pat.search(ln) for ln in lines):
                hits.add(t)
    return sorted(hits)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True)
    ap.add_argument("--markdown", action="store_true")
    ap.add_argument("--from-label", default="FROM")
    ap.add_argument("--to-label", default="TO")
    ap.add_argument("dir_a")
    ap.add_argument("dir_b")
    args = ap.parse_args()
    try:
        sys.stdout.reconfigure(newline="\n")  # type: ignore[attr-defined]
        sys.stderr.reconfigure(newline="\n")  # type: ignore[attr-defined]
    except AttributeError:
        pass

    md = args.markdown
    a_root, b_root = Path(args.dir_a), Path(args.dir_b)
    for d in (a_root, b_root):
        if not (d / "debian").is_dir():
            print(f"upstream_delta: {d}/debian is not a directory", file=sys.stderr)
            return 1
    if not Path(args.cli).is_file():
        print(f"upstream_delta: {args.cli} not found", file=sys.stderr)
        return 1

    out: list[str] = []

    def h(title: str) -> None:
        out.append("")
        out.append(f"### {title}" if md else f"== {title}")

    def block(lines: list[str]) -> None:
        if not lines:
            return
        if md:
            out.append("```diff")
            out.extend(lines)
            out.append("```")
        else:
            out.extend("    " + ln for ln in lines)

    yes: list[str] = []
    manual: list[str] = []

    files_a = list_files(a_root)
    files_b = list_files(b_root)
    added = sorted(set(files_b) - set(files_a))
    removed = sorted(set(files_a) - set(files_b))
    changed = sorted(n for n in set(files_a) & set(files_b) if files_a[n] != files_b[n])

    out.append(("## " if md else "") + f"upstream-delta: {args.from_label} -> {args.to_label}")

    h("Files under debian/")
    if not (added or removed or changed):
        out.append("  (identical)")
    for label, names in (("added", added), ("removed", removed), ("changed", changed)):
        for n in names:
            new = "  NEW" if label == "added" and not n.startswith("debian/patches/") else ""
            out.append(f"  {label:8s} {n}{new}")

    h("debian/patches/series")
    sa = read_series(a_root / "debian/patches/series")
    sb = read_series(b_root / "debian/patches/series")
    set_a, set_b = set(sa), set(sb)
    s_add = [x for x in sb if x not in set_a]
    s_rm = [x for x in sa if x not in set_b]
    common_a = [x for x in sa if x in set_b]
    common_b = [x for x in sb if x in set_a]
    out.extend(f"  + {x}" for x in s_add)
    out.extend(f"  - {x}" for x in s_rm)
    if common_a != common_b:
        out.append("  ! order of common entries changed:")
        block(udiff(common_a, common_b, "series(common entries)"))
    if not (s_add or s_rm or common_a != common_b):
        out.append("  (no active-series change)")
    patch_files = [n for n in changed if n.startswith("debian/patches/") and n != "debian/patches/series"]
    if patch_files:
        out.append("  patch files with changed content:")
        out.extend(f"    {n}" for n in patch_files)
    out.append("  (series/patch changes are tested by `vm-run.sh ROOT patch` at zero fuzz, not by this verdict)")

    rules_a = files_a.get("debian/rules", b"").decode("utf-8", "replace")
    rules_b = files_b.get("debian/rules", b"").decode("utf-8", "replace")
    ra = rb = None
    try:
        ra = parse_rules(rules_a)
        rb = parse_rules(rules_b)
        if not ra.targets or not rb.targets:
            raise ParseError("no targets found (missing or empty debian/rules)")
    except ParseError as exc:
        h("debian/rules")
        out.append(f"  ?? PARSE ERROR: {exc}")
        manual.append(f"debian/rules could not be parsed ({exc})")
        ra = rb = None

    watched = Watched()
    if ra is not None and rb is not None:
        all_t = set(ra.targets) | set(rb.targets)
        roots = set(FIXED_WATCHED)
        roots |= {t for t in cli_targets(Path(args.cli)) if t in all_t}
        roots |= {t for t in all_t if any(p.match(t) for p in WATCHED_PATTERNS)}
        watched = compute_watched(roots, [ra, rb])
        for v in sorted(ra.exported | rb.exported):
            if v not in watched.variables:
                watched.variables.add(v)
                watched.why_var[v] = "exported to every recipe"

        h("debian/rules: watched (what build/cli.sh copies or depends on)")
        out.append("  targets:   " + ", ".join(sorted(watched.targets)))
        out.append("  variables: " + (", ".join(sorted(watched.variables)) or "-"))
        out.append("  files:     " + (", ".join(sorted(watched.paths)) or "-"))
        if watched.dynamic:
            out.append("  note: watched lines use $(eval/$(call/$(value or computed names; "
                       "unattributed rules changes count as manual")
        flagged = 0
        for t in sorted(all_t & watched.targets):
            la, lb = ra.targets.get(t), rb.targets.get(t)
            if la == lb:
                continue
            flagged += 1
            state = "ADDED" if la is None else "REMOVED" if lb is None else "CHANGED"
            out.append(f"  !! target {t} {state} ({watched.why_target.get(t, 'watched')})")
            block(udiff(la or [], lb or [], f"rules:{t}"))
            yes.append(f"{t} {state.lower()}")
        for v in sorted((set(ra.variables) | set(rb.variables)) & watched.variables):
            la, lb = ra.variables.get(v), rb.variables.get(v)
            if la == lb:
                continue
            flagged += 1
            state = "ADDED" if la is None else "REMOVED" if lb is None else "CHANGED"
            why = watched.why_var.get(v, "watched")
            out.append(f"  !! variable {v} {state} ({why})")
            block(udiff(la or [], lb or [], f"rules:${v}"))
            yes.append(f"variable {v} {state.lower()} ({why})")
        if not flagged:
            out.append("  (no watched change)")

        h("debian/rules: other changes")
        others = 0
        for t in sorted(all_t - watched.targets):
            la, lb = ra.targets.get(t), rb.targets.get(t)
            if la != lb:
                others += 1
                state = "added" if la is None else "removed" if lb is None else "changed"
                out.append(f"  target {t} {state} (not watched)")
        for v in sorted((set(ra.variables) | set(rb.variables)) - watched.variables):
            la, lb = ra.variables.get(v), rb.variables.get(v)
            if la == lb:
                continue
            others += 1
            users = sorted({t for r in (ra, rb) for t, lines in r.targets.items()
                            if any(re.search(r"\$[({]" + re.escape(v) + r"[)}]", ln) for ln in lines)})
            if users:
                out.append(f"  variable {v} changed (used only by non-watched: {', '.join(users)})")
            else:
                out.append(f"  ?? variable {v} changed and no target references it")
                block(udiff(la or [], lb or [], f"rules:${v}"))
                manual.append(f"variable {v} changed; use not traceable")
        for label, la, lb in (("conditional directives", ra.conds, rb.conds),
                              ("include lines", ra.includes, rb.includes),
                              ("unattributed top-level lines", ra.other, rb.other)):
            if la != lb:
                others += 1
                out.append(f"  ?? {label} changed")
                block(udiff(la, lb, f"rules:{label}"))
                manual.append(f"debian/rules {label} changed")
        if watched.dynamic and others:
            manual.append("watched recipes use dynamic make constructs and other rules lines changed")
        if not others:
            out.append("  (none)")

    h("Other changed files (impact)")
    inst = install_sources(files_a) | install_sources(files_b)
    listed = 0
    for n in added + removed + changed:
        if n == "debian/rules" or n.startswith("debian/patches/"):
            continue
        listed += 1
        state = "added" if n in added else "removed" if n in removed else "changed"
        users = path_users(n, [ra, rb]) if ra is not None else []
        if n in watched.paths or any(n.startswith(p + "/") for p in watched.paths):
            out.append(f"  !! {n} {state}: named by a watched recipe")
            yes.append(f"{n} {state} (named by a watched recipe)")
        elif ra is None:
            out.append(f"  ?? {n} {state}: rules unparsed, impact unknown")
        elif users:
            out.append(f"  {n} {state}: used only by non-watched {', '.join(users)}")
        elif n in inst:
            out.append(f"  {n} {state}: installed payload (*.install/*.links)")
        elif INERT_RE.match(n):
            out.append(f"  {n} {state}: packaging metadata")
        else:
            out.append(f"  ?? {n} {state}: not referenced by debian/rules or *.install; impact unknown")
            manual.append(f"{n} {state}, not traceable")
    if not listed:
        out.append("  (none)")

    if yes:
        verdict = "yes"
        reasons = yes + [f"also manual: {m}" for m in manual]
    elif manual:
        verdict, reasons = "manual", manual
    else:
        verdict, reasons = "no", []
    line = f"touches cli.sh dependencies: {verdict}"
    if reasons:
        line += " (" + "; ".join(reasons) + ")"
    out.append("")
    out.append(f"**{line}**" if md else line)
    print("\n".join(out))
    print(f"VERDICT={verdict}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
