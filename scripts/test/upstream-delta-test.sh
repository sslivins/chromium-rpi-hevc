#!/bin/bash
# Fixture tests for scripts/upstream-delta.sh.
#
# Usage: scripts/test/upstream-delta-test.sh [--network]
#
# Builds small synthetic debian/ trees in a temp dir, applies one change per
# case and checks the verdict. --network also runs the real .79 -> .129
# comparison, the pool -> release fallback, corrupt-cache repair and the
# repeat-run byte-identity check (needs internet).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
delta="$here/../upstream-delta.sh"
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT
pass=0
fail=0

ok() { echo "ok   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }

mkbase() {
    local d="$1"
    mkdir -p "$d/debian/patches" "$d/debian/scripts"
    cat >"$d/debian/rules" <<'EOF'
#!/usr/bin/make -f
include /usr/share/dpkg/pkg-info.mk
export CC=clang
extra = foo
defines = is_debug=false
defines += $(extra)
ifeq ($(DEB_HOST_ARCH),arm64)
defines += arm_thing=true
endif
ifeq ($(unrelated),yes)
unused_var = 1
endif

%:
	dh $@

out/Release/gn:
	./tools/gn/bootstrap/bootstrap.py -o $@

override_dh_auto_configure:
	./debian/scripts/unbundle

override_dh_auto_build-arch: out/Release/gn
	./out/Release/gn gen out/Release --args="$(defines)"
	python3 debian/helper.py add-hooks
	ninja -C out/Release chrome

override_dh_auto_clean:
	rm -rf out

override_dh_fixperms:
	dh_fixperms
	chmod 4755 x
EOF
    printf '#!/bin/sh\necho unbundle\n' >"$d/debian/scripts/unbundle"
    printf 'import subprocess\nsubprocess.run(["debian/inner.sh"])\n' >"$d/debian/helper.py"
    printf '#!/bin/sh\necho inner\n' >"$d/debian/inner.sh"
    printf 'a.patch\nb.patch\nc.patch\n' >"$d/debian/patches/series"
    printf 'chromium (1) trixie; urgency=low\n' >"$d/debian/changelog"
    printf 'Source: chromium\n' >"$d/debian/control"
}

# case NAME EXPECTED_VERDICT [GREP_PATTERN...] -- modifies "$t/NAME/b" via "mod_NAME"
run_case() {
    local name="$1" want="$2"; shift 2
    mkbase "$t/$name/a"
    mkbase "$t/$name/b"
    "mod_$name" "$t/$name/b/debian"
    local out rc
    set +e
    out="$("$delta" --exit-code --from-dir "$t/$name/a" --to-dir "$t/$name/b" 2>&1)"
    rc=$?
    set -e
    local got
    got="$(printf '%s\n' "$out" | sed -n 's/^touches cli.sh dependencies: \([a-z]*\).*/\1/p')"
    local want_rc=0
    case "$want" in yes) want_rc=10 ;; manual) want_rc=11 ;; esac
    if [ "$got" != "$want" ] || [ "$rc" -ne "$want_rc" ]; then
        bad "$name: want $want (rc $want_rc), got '${got:-none}' (rc $rc)"
        printf '%s\n' "$out" | sed 's/^/    | /'
        return
    fi
    local p
    for p in "$@"; do
        if ! printf '%s\n' "$out" | grep -qF -- "$p"; then
            bad "$name: output lacks '$p'"
            printf '%s\n' "$out" | sed 's/^/    | /'
            return
        fi
    done
    ok "$name -> $want"
}

mod_identical() { :; }
mod_indirect_var() { sed -i 's/^extra = foo/extra = bar/' "$1/rules"; }
mod_helper_direct() { echo '# changed' >>"$1/helper.py"; }
mod_helper_indirect() { echo 'echo changed' >>"$1/inner.sh"; }
mod_prereq() { sed -i 's|bootstrap.py -o \$@|bootstrap.py --no-rebuild -o $@|' "$1/rules"; }
mod_conditional() { sed -i 's/^ifeq (\$(unrelated),yes)/ifeq ($(unrelated),no)/' "$1/rules"; }
mod_include() { sed -i 's|^include /usr/share/dpkg/pkg-info.mk|include /usr/share/dpkg/default.mk|' "$1/rules"; }
mod_exported() { sed -i 's/^export CC=clang/export CC=gcc/' "$1/rules"; }
mod_nonwatched() { sed -i 's/chmod 4755 x/chmod 4755 y/' "$1/rules"; }
mod_install_added() { printf '\noverride_dh_install:\n\tdh_install -X.so.TOC\n' >>"$1/rules"; }
mod_series_mixed() { printf 'c.patch\na.patch\nd.patch\n' >"$1/patches/series"; }
mod_metadata_only() { echo 'chromium (2) trixie; urgency=low' >>"$1/changelog"; echo 'Build-Depends: x' >>"$1/control"; }
mod_malformed() { printf 'ifeq ($(x),y)\nfoo = 1\n' >>"$1/rules"; }
mod_rules_missing() { rm -f "$1/rules"; }

run_case identical no "(no watched change)"
run_case indirect_var yes "variable extra CHANGED"
run_case helper_direct yes "debian/helper.py changed: named by a watched recipe"
run_case helper_indirect manual "debian/inner.sh changed: not referenced"
run_case prereq yes "target out/Release/gn CHANGED (prerequisite of override_dh_auto_build-arch)"
run_case conditional manual "conditional directives changed"
run_case include manual "include lines changed"
run_case exported yes "variable CC CHANGED (exported to every recipe)"
run_case nonwatched no "target override_dh_fixperms changed (not watched)"
run_case install_added yes "target override_dh_install ADDED"
run_case series_mixed no "+ d.patch" "- b.patch" "order of common entries changed"
run_case metadata_only no "debian/changelog changed: packaging metadata"
run_case malformed manual "PARSE ERROR"
run_case rules_missing manual "PARSE ERROR"

# usage errors must not touch the network
set +e
"$delta" not-a-version 156.0.8078.79-1~deb13u1+rpt1 >/dev/null 2>&1; rc=$?
set -e
[ "$rc" -eq 2 ] && ok "invalid version -> exit 2" || bad "invalid version: rc $rc"

if [ "${1:-}" = "--network" ]; then
    export UPSTREAM_DELTA_CACHE="$t/cache"
    from=156.0.8078.79-1~deb13u1+rpt1
    to=156.0.8078.129-1~deb13u1+rpt1
    set +e
    out1="$("$delta" --exit-code "$from" "$to" 2>"$t/err1")"; rc1=$?
    out2="$("$delta" --exit-code "1:$from" "1:$to" 2>"$t/err2")"; rc2=$?
    set -e
    if [ "$rc1" -eq 10 ] \
        && grep -qF "!! target override_dh_install ADDED" <<<"$out1" \
        && grep -qF "+[ifeq (\$(component_build),yes)] defines+=enable_mojom_message_id_scrambling=true" <<<"$out1" \
        && grep -qF "touches cli.sh dependencies: yes" <<<"$out1"; then
        ok "real .79 -> .129: yes, override_dh_install added, mojom scrambling define flagged"
    else
        bad "real .79 -> .129 (rc $rc1)"; printf '%s\n' "$out1" | sed 's/^/    | /'; cat "$t/err1"
    fi
    grep -q '^cache: .* verified' "$t/err2" && [ "$out1" = "$out2" ] && [ "$rc2" -eq 10 ] \
        && ok "repeat run: cache hit, byte-identical output, epoch accepted" \
        || { bad "repeat run differs or missed cache"; cat "$t/err2"; }
    set +e
    out3="$("$delta" --exit-code "$from" "$from" 2>/dev/null)"; rc3=$?
    set -e
    [ "$rc3" -eq 0 ] && grep -qF "touches cli.sh dependencies: no" <<<"$out3" \
        && ok ".79 -> .79: no" || bad ".79 -> .79 (rc $rc3)"
    # corrupt the cached tarball: the next run must notice and repair it
    deb="$UPSTREAM_DELTA_CACHE/$to/chromium_${to}.debian.tar.xz"
    head -c 1000 "$deb" >"$deb.x" && mv "$deb.x" "$deb"
    set +e
    "$delta" "$from" "$to" >/dev/null 2>"$t/err4"; rc4=$?
    set -e
    [ "$rc4" -eq 0 ] && grep -q 'failed verification; re-downloading' "$t/err4" \
        && ok "corrupt cache repaired on rerun" || { bad "corrupt cache (rc $rc4)"; cat "$t/err4"; }
    # pool unavailable: fall back to this repo's upstream-source release
    rm -rf "${UPSTREAM_DELTA_CACHE:?}/$from"
    set +e
    POOL_URL=https://archive.raspberrypi.com/debian/pool/main/c/no-such-dir \
        "$delta" "$from" "$from" >/dev/null 2>"$t/err5"; rc5=$?
    set -e
    [ "$rc5" -eq 0 ] && grep -q "fetched: $from (release upstream-source-156.0.8078.79-1-deb13u1-rpt1)" "$t/err5" \
        && ok "pool missing -> release fallback with '.'-renamed assets" || { bad "fallback (rc $rc5)"; cat "$t/err5"; }
    # neither source available: a clean error, nothing cached
    set +e
    POOL_URL=https://archive.raspberrypi.com/nope RELEASE_URL_BASE=https://github.com/sslivins/nope/releases/download \
        "$delta" 156.0.8078.1-1~deb13u1+rpt9 "$from" >/dev/null 2>"$t/err6"; rc6=$?
    set -e
    [ "$rc6" -eq 1 ] && [ ! -e "$UPSTREAM_DELTA_CACHE/156.0.8078.1-1~deb13u1+rpt9" ] \
        && ! ls "$UPSTREAM_DELTA_CACHE"/.tmp.* >/dev/null 2>&1 \
        && ok "unavailable version -> exit 1, no partial cache" || { bad "unavailable (rc $rc6)"; cat "$t/err6"; }
fi

echo "upstream-delta tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
