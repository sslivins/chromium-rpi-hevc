#!/bin/bash
# Pi side of scripts/pi-validate.sh. Not meant to be run by hand, except
# `status`. Every subcommand works inside BASE/RUN, where BASE is
# /var/tmp/crh-validate and RUN is the laptop's run id.
#
#   hold     BASE RUN [--break-lock] [--keep-workdir]          (root)
#            Take BASE/lock, print preflight facts and READY, then hold the
#            lock until stdin reaches EOF (the laptop closed the session, or
#            died). On release: stop this run's runner, restore the agora
#            units that were active, delete BASE/RUN (keeping RUN/diag with
#            --keep-workdir), release the lock, print RELEASED.
#            A lock whose holder is alive is never touched: BUSY, exit 3.
#            A lock whose holder is dead is stale: restore its units, remove
#            its RUN, take over. --break-lock TERMs a live holder first.
#   own      BASE RUN                                              (any)
#            exit 0 only if RUN holds the lock and its holder is alive.
#   fetch    BASE RUN TAG                                          (agora)
#   pkgcheck BASE RUN EXPECT_ID EXTRA_NEED                         (agora)
#   smokecheck BASE RUN EXPECT_ID                                  (agora)
#   run      BASE RUN debs|smoke EXPECT_ID                         (root)
#   status   [BASE]
#
# Exit: 0 ok, 1 refused/broken, 2 could not test, 3 busy.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HEADROOM=$((350 * 1024 * 1024))
UNITS="agora-watchdog agora-player"
RUN_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4}$'

die() { echo "pi-validate-remote: $2" >&2; exit "$1"; }

check_args() {
    case "$BASE" in /var/tmp/*) ;; *) die 2 "BASE must be under /var/tmp: $BASE" ;; esac
    [[ "$RUN" =~ $RUN_RE ]] || die 2 "bad run id: $RUN"
    RUNDIR="$BASE/$RUN"
    LOCK="$BASE/lock"
}

# pid alive and really a holder for that run
holder_alive() { # PID RUN
    local pid="$1" run="$2" cmd
    [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] || return 1
    cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)"
    case "$cmd" in *pi-validate-remote.sh\ hold\ *" $run"*) return 0 ;; esac
    return 1
}

lock_field() { cat "$LOCK/$1" 2>/dev/null; }

owns() { # RUN holds the lock and its holder lives
    [ "$(lock_field run)" = "$RUN" ] && holder_alive "$(lock_field pid)" "$RUN"
}

free_bytes() { df -B1 --output=avail "$1" 2>/dev/null | tail -1 | tr -d ' '; }

stop_runner() { # RUNDIR
    local pid="" _
    local pidf="$1/runner.pid"
    [ -f "$pidf" ] && pid="$(cat "$pidf")"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "stopping runner (process group $pid)"
        kill -TERM -- "-$pid" 2>/dev/null
        for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -KILL -- "-$pid" 2>/dev/null
        sleep 1
    fi
    # validate.py starts sway (and chromium under it) in their own sessions,
    # so the runner's process group misses them. Everything it starts names
    # the workdir RUNDIR/diag/ on its command line; the holder does not.
    if pgrep -f -- "$1/diag/" >/dev/null; then
        echo "stopping leftover validator processes under $1/diag/"
        pkill -TERM -f -- "$1/diag/"
        for _ in $(seq 1 10); do pgrep -f -- "$1/diag/" >/dev/null || return 0; sleep 1; done
        pkill -KILL -f -- "$1/diag/"
    fi
    return 0
}

restore_units() { # "unit unit" -> 0 only if every unit is active afterwards
    local u bad=""
    for u in $1; do
        if ! systemctl is-active --quiet "$u"; then
            echo "restoring $u"
            systemctl start "$u" || echo "WARNING: could not start $u"
        fi
    done
    sleep 2
    for u in $1; do systemctl is-active --quiet "$u" || bad="$bad $u"; done
    [ -z "$bad" ] && return 0
    echo "UNITS_FAILED=${bad# }"
    return 1
}

# ------------------------------------------------------------------ hold
cmd_hold() {
    local break=0 keep=0 a
    for a in "$@"; do
        case "$a" in
            --break-lock) break=1 ;;
            --keep-workdir) keep=1 ;;
            *) die 2 "hold: unknown option $a" ;;
        esac
    done
    [ "$(id -u)" -eq 0 ] || die 2 "hold must run as root"
    trap '' PIPE  # the laptop may vanish; cleanup must still finish

    local held=0
    release() {
        [ "$held" = 1 ] || return 0
        held=0
        stop_runner "$RUNDIR"
        restore_units "$(lock_field units)"
        # apt regenerates its package caches on install (~140 MB on Pi OS);
        # drop the ones that did not exist before this run.
        local c
        for c in $(lock_field apt_caches_absent); do rm -f "$c"; done
        if [ "$keep" = 1 ] && [ -d "$RUNDIR/diag" ]; then
            find "$RUNDIR" -mindepth 1 -maxdepth 1 ! -name diag -exec rm -rf {} +
            echo "KEPT=$RUNDIR/diag"
        else
            rm -rf "$RUNDIR"
        fi
        rm -rf "$LOCK"
        echo "RELEASED"
    }
    trap 'release; exit 143' TERM INT HUP
    trap 'release' EXIT

    mkdir -p "$BASE"
    local tries=0
    while ! mkdir "$LOCK" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -le 3 ] || die 2 "could not take $LOCK"
        local opid orun ostart
        opid="$(lock_field pid)"; orun="$(lock_field run)"; ostart="$(lock_field started)"
        if [ -z "$opid" ] && [ -n "$(find "$LOCK" -maxdepth 0 -newermt '-60 seconds' 2>/dev/null)" ]; then
            sleep 2; continue  # being created right now
        fi
        if holder_alive "$opid" "$orun"; then
            if [ "$break" = 1 ]; then
                echo "breaking lock: TERM holder $opid of run $orun"
                kill -TERM "$opid"
                local _
                for _ in $(seq 1 60); do [ -d "$LOCK" ] || break; sleep 1; done
                [ -d "$LOCK" ] && die 2 "holder $opid did not release"
                continue
            fi
            echo "BUSY run=$orun pid=$opid started=$ostart"
            exit 3
        fi
        echo "stale lock: run=${orun:-?} pid=${opid:-?} started=${ostart:-?} (holder gone); recovering"
        if [[ "$orun" =~ $RUN_RE ]] && [ -d "$BASE/$orun" ]; then
            stop_runner "$BASE/$orun"
            rm -rf "${BASE:?}/$orun"
            echo "removed $BASE/$orun"
        fi
        restore_units "$(lock_field units)"
        rm -rf "$LOCK"
    done
    held=1
    local active="" u
    for u in $UNITS; do systemctl is-active --quiet "$u" && active="$active $u"; done
    printf '%s\n' "$RUN" >"$LOCK/run"
    printf '%s\n' "${active# }" >"$LOCK/units"
    local absent="" c
    for c in /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin; do
        [ -e "$c" ] || absent="$absent $c"
    done
    printf '%s\n' "${absent# }" >"$LOCK/apt_caches_absent"
    date -u +%Y-%m-%dT%H:%M:%SZ >"$LOCK/started"
    printf '%s\n' "$$" >"$LOCK/pid"  # last: marks the lock complete

    [ -d "$RUNDIR" ] || die 2 "$RUNDIR missing (harness not staged)"
    echo "LOCKED run=$RUN units=${active# }"

    # preflight facts, KEY=VALUE
    local run_user run_home missing="" c clips="" f
    run_user="$(stat -c %U "$RUNDIR")"
    run_home="$(getent passwd "$run_user" | cut -d: -f6)"
    for c in ffmpeg grim sway flock dpkg-deb python3; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    python3 -c 'import PIL' 2>/dev/null || missing="$missing python3-pil"
    python3 -c 'import numpy' 2>/dev/null || missing="$missing python3-numpy"
    for f in hevc_8bit hevc_10bit hevc_hdr hevc_wp_8bit hevc_wp_10bit; do
        [ -s "$run_home/hevc-test/$f.mp4" ] || clips="$clips $f.mp4"
    done
    echo "FREE_ROOT=$(free_bytes /)"
    echo "FREE_VARTMP=$(free_bytes /var/tmp)"
    echo "DEPS_MISSING=${missing# }"
    echo "CLIPS_MISSING=${clips# }"
    echo "CUR_VERSION=$(dpkg-query -W -f='${Version}' chromium 2>/dev/null)"
    echo "CUR_BUILD_ID=$(python3 "$HERE/evidence.py" build-id /usr/lib/chromium/chromium 2>/dev/null)"
    echo "KERNEL=$(uname -r)"
    echo "READY"

    # Hold until the laptop closes stdin (or its connection dies).
    while IFS= read -r _; do :; done
    exit 0
}

# ------------------------------------------------------------- agora steps
cmd_own() { owns || die 1 "run $RUN does not hold $LOCK"; }

cmd_fetch() { # TAG
    owns || die 2 "run $RUN does not hold the lock"
    python3 "$HERE/fetch_release.py" --tag "$1" --release-json "$RUNDIR/release.json" \
        --dest "$RUNDIR/payload/debs"
}

cmd_pkgcheck() { # EXPECT_ID EXTRA_NEED
    local expect="${1,,}" extra="${2:-0}"
    owns || die 2 "run $RUN does not hold the lock"
    local dir="$RUNDIR/payload/debs"
    shopt -s nullglob
    local debs=("$dir"/*.deb) others=("$dir"/*)
    shopt -u nullglob
    [ "${#debs[@]}" -eq 4 ] && [ "${#others[@]}" -eq 4 ] \
        || die 1 "REFUSED: want exactly the 4 runtime .debs, found ${#debs[@]} debs, ${#others[@]} files"
    local d p a v s seen="" versions="" kb=0 chromium_deb=""
    for d in "${debs[@]}"; do
        p="$(dpkg-deb -f "$d" Package)" || die 1 "REFUSED: not a .deb: ${d##*/}"
        a="$(dpkg-deb -f "$d" Architecture)"; v="$(dpkg-deb -f "$d" Version)"
        s="$(dpkg-deb -f "$d" Installed-Size)"
        case "$p:$a" in
            chromium:arm64) chromium_deb="$d" ;;
            chromium-common:arm64|chromium-sandbox:arm64|chromium-l10n:all) ;;
            *) die 1 "REFUSED: unexpected package $p ($a) in ${d##*/}" ;;
        esac
        case " $seen " in *" $p "*) die 1 "REFUSED: $p appears twice" ;; esac
        seen="$seen $p"
        case " $versions " in *" $v "*) ;; *) versions="$versions $v" ;; esac
        kb=$((kb + ${s:-0}))
        printf '  %-17s %-6s %s\n' "$p" "$a" "$v"
    done
    [ "$(echo $versions | wc -w)" -eq 1 ] || die 1 "REFUSED: mixed versions:$versions"
    local id
    id="$(dpkg-deb --fsys-tarfile "$chromium_deb" | tar -xOf - ./usr/lib/chromium/chromium \
        | python3 "$HERE/evidence.py" build-id -)" || die 1 "REFUSED: no Build ID in the chromium deb"
    echo "VERSION=${versions# }"
    echo "DEB_BUILD_ID=$id"
    echo "INSTALLED_KB=$kb"
    [ "$id" = "$expect" ] || die 1 "REFUSED: deb Build ID $id != expected $expect (nothing installed)"
    local need=$((kb * 1024 + HEADROOM + extra)) free
    free="$(free_bytes /)"
    echo "SPACE need=$need free=$free (Installed-Size + 350 MB)"
    [ "$free" -ge "$need" ] || die 2 "NO SPACE: need $need bytes free on / for install + captures, have $free (nothing installed)"
}

smoke_bin() {
    local bins=("$RUNDIR"/payload/smoke/*/chrome)
    [ "${#bins[@]}" -eq 1 ] && [ -f "${bins[0]}" ] || return 1
    printf '%s\n' "${bins[0]}"
}

cmd_smokecheck() { # EXPECT_ID
    local expect="${1,,}" bin id
    owns || die 2 "run $RUN does not hold the lock"
    bin="$(smoke_bin)" || die 1 "REFUSED: smoke payload has no single */chrome"
    id="$(python3 "$HERE/evidence.py" build-id "$bin")" || die 1 "REFUSED: no Build ID in $bin"
    echo "SMOKE_BIN=$bin"
    echo "SMOKE_BUILD_ID=$id"
    [ "$id" = "$expect" ] || die 1 "REFUSED: smoke Build ID $id != expected $expect"
    local free need=$((HEADROOM + ${2:-0}))
    free="$(free_bytes /)"
    echo "SPACE need=$need free=$free (captures + 350 MB)"
    [ "$free" -ge "$need" ] || die 2 "NO SPACE for captures: need $need, have $free"
}

# ------------------------------------------------------------- root runner
cmd_run() { # MODE EXPECT_ID
    exec </dev/null
    local mode="$1" expect="${2,,}"
    [ "$(id -u)" -eq 0 ] || die 2 "run must run as root"
    owns || die 2 "run $RUN does not hold the lock"
    printf '%s\n' "$$" >"$RUNDIR/runner.pid"
    local started ids=() val_args=(--workdir "$RUNDIR/diag" --run-id "$RUN")
    started="$(date +%s)"
    case "$mode" in
        debs)
            local dir="$RUNDIR/payload/debs" pre post debs
            pre="$(dpkg-deb --fsys-tarfile "$dir"/chromium_*.deb | tar -xOf - ./usr/lib/chromium/chromium \
                | python3 "$HERE/evidence.py" build-id -)" || die 1 "no Build ID in the chromium deb"
            [ "$pre" = "$expect" ] || die 1 "deb Build ID $pre != $expect (nothing installed)"
            echo "== install (apt --reinstall --allow-downgrades)"
            debs=("$dir"/*.deb)
            DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --reinstall \
                "${debs[@]}" || die 2 "apt install failed"
            post="$(python3 "$HERE/evidence.py" build-id /usr/lib/chromium/chromium)" \
                || die 1 "installed chromium has no Build ID"
            echo "installed $(dpkg-query -W -f='${Version}' chromium), Build ID $post"
            ids=(--build-id "deb=$pre" --build-id "installed=$post")
            ;;
        smoke)
            local bin sid
            bin="$(smoke_bin)" || die 1 "smoke payload has no single */chrome"
            sid="$(python3 "$HERE/evidence.py" build-id "$bin")" || die 1 "no Build ID in $bin"
            ids=(--build-id "smoke=$sid")
            val_args+=(--chromium "$bin")
            ;;
        *) die 2 "run: bad mode $mode" ;;
    esac
    echo "== validate"
    bash "$HERE/run-validation.sh" "${val_args[@]}"
    local vrc=$?
    echo "== evidence (validator rc $vrc)"
    python3 "$HERE/evidence.py" check --report "$RUNDIR/diag/report.json" --run-id "$RUN" \
        --started "$started" --expect-build-id "$expect" "${ids[@]}" \
        --validator-rc "$vrc" --out "$RUNDIR/diag/evidence.json"
    local erc=$?
    chmod -R a+rX "$RUNDIR/diag" 2>/dev/null
    rm -f "$RUNDIR/runner.pid"
    [ "$vrc" -eq 2 ] && exit 2
    exit "$erc"
}

cmd_status() {
    echo "lock: $(cat "$LOCK/run" 2>/dev/null || echo none)  pid=$(lock_field pid) started=$(lock_field started) units=$(lock_field units)"
    if [ -d "$LOCK" ]; then
        holder_alive "$(lock_field pid)" "$(lock_field run)" && echo "holder: alive" || echo "holder: gone (stale)"
    fi
    ls -1 "$BASE" 2>/dev/null | sed 's/^/  /'
    echo "free /: $(free_bytes /)"
}

sub="${1:-}"; shift || true
case "$sub" in
    status) BASE="${1:-/var/tmp/crh-validate}"; LOCK="$BASE/lock"; cmd_status ;;
    hold|own|fetch|pkgcheck|smokecheck|run)
        [ $# -ge 2 ] || die 2 "$sub: BASE RUN required"
        BASE="$1"; RUN="$2"; shift 2; check_args
        "cmd_$sub" "$@" ;;
    *) die 2 "usage: $0 hold|own|fetch|pkgcheck|smokecheck|run|status ..." ;;
esac
