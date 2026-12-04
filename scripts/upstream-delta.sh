#!/bin/bash
# Summarise RPi's chromium packaging delta between two versions, and say
# whether it touches what build/cli.sh copies from debian/rules.
#
# Usage: scripts/upstream-delta.sh [--markdown] [--exit-code] FROM TO
#        scripts/upstream-delta.sh [--markdown] [--exit-code] --from-dir A --to-dir B
#
#   FROM, TO     Full Debian versions, epoch optional, e.g.
#                156.0.8078.79-1~deb13u1+rpt1 or 1:156.0.8078.129-1~deb13u1+rpt1
#   --from-dir/--to-dir
#                Compare two already-extracted trees (each containing debian/)
#                instead of downloading; used by the fixture tests.
#   --markdown   Markdown output (for pasting into an issue).
#   --exit-code  Exit 10 for verdict "yes", 11 for "manual", 0 for "no".
#
# Prints the debian/ file list, debian/patches/series added/removed/reordered
# entries, a highlighted diff of every watched debian/rules target and the
# variables/files it reaches, other changes with their impact, and one line:
#
#   touches cli.sh dependencies: yes|no|manual (<reasons>)
#
# "manual" means something changed whose impact can't be traced (top-level
# conditionals, includes, unreferenced helper scripts, unparseable rules).
#
# Downloads chromium_<ver>.dsc + .debian.tar.xz from the RPi pool, falling back
# to this repo's upstream-source-<ver> release (GitHub renames '~' to '.' in
# asset names). The tarball's sha256 is verified against the .dsc. Verified
# pairs are cached atomically under ${XDG_CACHE_HOME:-~/.cache}/chromium-rpi-hevc/debian/,
# and a cache hit is re-verified, so an interrupted or corrupt download is
# repaired by rerunning.
#
# Exit status: 0 report printed (or verdict "no" with --exit-code), 1 download/
# verify/analysis error, 2 usage error, 10/11 with --exit-code.
#
# Environment: POOL_URL, RELEASE_URL_BASE, UPSTREAM_DELTA_CACHE, PYTHON.
set -euo pipefail

usage() { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; }

repo="$(cd "$(dirname "$0")/.." && pwd)"
pool_url="${POOL_URL:-https://archive.raspberrypi.com/debian/pool/main/c/chromium}"
release_base="${RELEASE_URL_BASE:-https://github.com/sslivins/chromium-rpi-hevc/releases/download}"
cache_root="${UPSTREAM_DELTA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/chromium-rpi-hevc/debian}"

markdown=()
exit_code=0
from_dir=""
to_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --markdown) markdown=(--markdown); shift ;;
        --exit-code) exit_code=1; shift ;;
        --from-dir) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; from_dir="$2"; shift 2 ;;
        --to-dir) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; to_dir="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done

py="${PYTHON:-}"
if [ -z "$py" ]; then
    for c in python3 python; do
        if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(sys.version_info < (3, 8))' 2>/dev/null; then
            py="$c"; break
        fi
    done
fi
[ -n "$py" ] || { echo "python3 is required" >&2; exit 1; }

ver_re='^([0-9]+:)?[0-9][0-9.]*-[0-9]+~deb13u1\+rpt[0-9]+$'

sha_of() { sha256sum "$1" | awk '{print $1}'; }

# Expected sha256 of $2 according to the .dsc at $1.
dsc_sha() {
    awk -v want="$2" '
        /^Checksums-Sha256:$/ { c = 1; next }
        c && /^ / { if ($3 == want) print $1; next }
        c { exit }' "$1"
}

# fetch_one URL OUT: download to OUT (no partial file left behind on failure).
fetch_one() {
    rm -f "$2.part"
    if curl --fail --silent --show-error --location --retry 2 --connect-timeout 20 \
            --output "$2.part" "$1"; then
        mv -f "$2.part" "$2"
        return 0
    fi
    rm -f "$2.part"
    return 1
}

# verified_dir VER: print a cache dir holding a verified dsc + debian.tar.xz.
verified_dir() {
    local ver="$1" dir tmp dsc deb want got src="" url_ver asset_ver tag
    dir="$cache_root/$ver"
    dsc="chromium_${ver}.dsc"
    deb="chromium_${ver}.debian.tar.xz"
    if [ -f "$dir/$dsc" ] && [ -f "$dir/$deb" ]; then
        want="$(dsc_sha "$dir/$dsc" "$deb")"
        got="$(sha_of "$dir/$deb")"
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            echo "cache: $ver verified ($(cat "$dir/source" 2>/dev/null || echo ?))" >&2
            printf '%s\n' "$dir"
            return 0
        fi
        echo "cache: $ver failed verification; re-downloading" >&2
    fi
    mkdir -p "$cache_root"
    tmp="$(mktemp -d "$cache_root/.tmp.XXXXXX")"
    url_ver="${ver//+/%2B}"
    if fetch_one "$pool_url/chromium_${url_ver}.dsc" "$tmp/$dsc" \
        && fetch_one "$pool_url/chromium_${url_ver}.debian.tar.xz" "$tmp/$deb"; then
        src=pool
    else
        asset_ver="${ver//\~/.}"
        tag="upstream-source-${ver//\~/-}"
        tag="${tag//+/-}"
        echo "pool: $ver not available; trying release $tag" >&2
        if fetch_one "$release_base/$tag/chromium_${asset_ver//+/%2B}.dsc" "$tmp/$dsc" \
            && fetch_one "$release_base/$tag/chromium_${asset_ver//+/%2B}.debian.tar.xz" "$tmp/$deb"; then
            src="release $tag"
        fi
    fi
    if [ -z "$src" ]; then
        rm -rf "$tmp"
        echo "could not download chromium $ver packaging from the pool or the release" >&2
        return 1
    fi
    want="$(dsc_sha "$tmp/$dsc" "$deb")"
    got="$(sha_of "$tmp/$deb")"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        rm -rf "$tmp"
        echo "sha256 mismatch for $deb (dsc: ${want:-none}, got: $got)" >&2
        return 1
    fi
    printf '%s\n' "$src" >"$tmp/source"
    rm -rf "$dir"
    mv "$tmp" "$dir"
    echo "fetched: $ver ($src), sha256 verified" >&2
    printf '%s\n' "$dir"
}

work=""
verdict_file=""
cleanup() {
    if [ -n "$verdict_file" ]; then rm -f "$verdict_file"; fi
    if [ -n "$work" ]; then rm -rf "$work"; fi
}
trap cleanup EXIT

if [ -n "$from_dir$to_dir" ]; then
    [ -n "$from_dir" ] && [ -n "$to_dir" ] && [ "$#" -eq 0 ] || { usage >&2; exit 2; }
    a="$from_dir"; b="$to_dir"
    from_label="$from_dir"; to_label="$to_dir"
else
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    from="${1#*:}"; to="${2#*:}"
    for v in "$1" "$2"; do
        [[ "$v" =~ $ver_re ]] || { echo "invalid version: $v (want e.g. 156.0.8078.79-1~deb13u1+rpt1)" >&2; exit 2; }
    done
    from_label="$from"; to_label="$to"
    da="$(verified_dir "$from")" || exit 1
    db="$(verified_dir "$to")" || exit 1
    work="$(mktemp -d)"
    mkdir -p "$work/a" "$work/b"
    tar -xJf "$da/chromium_${from}.debian.tar.xz" -C "$work/a" || { echo "cannot extract $from" >&2; exit 1; }
    tar -xJf "$db/chromium_${to}.debian.tar.xz" -C "$work/b" || { echo "cannot extract $to" >&2; exit 1; }
    a="$work/a"; b="$work/b"
fi

verdict_file="$(mktemp)"
set +e
"$py" "$repo/scripts/lib/upstream_delta.py" ${markdown[@]+"${markdown[@]}"} \
    --cli "$repo/build/cli.sh" --from-label "$from_label" --to-label "$to_label" \
    "$a" "$b" 2>"$verdict_file"
rc=$?
set -e
grep -v '^VERDICT=' "$verdict_file" >&2 || true
verdict="$(sed -n 's/^VERDICT=//p' "$verdict_file" | tr -d '\r')"
[ "$rc" -eq 0 ] && [ -n "$verdict" ] || { echo "analysis failed (rc=$rc)" >&2; exit 1; }
if [ "$exit_code" -eq 1 ]; then
    case "$verdict" in
        yes) exit 10 ;;
        manual) exit 11 ;;
    esac
fi
exit 0
