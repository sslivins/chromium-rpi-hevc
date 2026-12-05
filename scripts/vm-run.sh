#!/bin/bash
# Run a build/cli.sh subcommand in the build container on the build VM.
#
# Usage:
#   scripts/vm-run.sh [--detach] ROOT SUBCOMMAND [ARGS...]
#   scripts/vm-run.sh --wait [--run RUN] [--heartbeat S] [--tail N] ROOT
#
#   ROOT        Per-version work dir, e.g. ~/chromium154-57. Holds out/ (debs,
#               ccache, logs) and build-root/src (the chromium source tree).
#   --detach    Run in the background (survives the ssh session). Prints
#               `run: RUN`. The run's record lives in ROOT/.vm-run/RUN/
#               (log, pid, cmd, rc); ROOT/<subcommand>.log links to the
#               latest run's log and ROOT/.vm-run/last names the latest run.
#   --wait      Follow a detached run until it ends. Without --run it binds to
#               ROOT/.vm-run/last once and prints `waiting on run: RUN`. Log
#               lines are forwarded prefixed with "| ", status lines with
#               "[vm-run] ", and the last line is always exactly one frame
#                 @@VMRUN run=RUN status=exited|lost|missing rc=N@@
#               (exited: N is the container's rc; lost: the wrapper died
#               without recording an rc, N=3; missing: no such run, N=4).
#               The exit status is N. Laptop side: scripts/vm.sh wait.
#
# What this adds over a bare `docker run`:
#   - The image is tagged by the Dockerfile's CHROMIUM_BUILD_DEPS_VERSION and
#     built automatically when missing, so a version bump can't silently run
#     against the previous release's build-deps image.
#   - This checkout's build/cli.sh is bind-mounted over the copy baked into
#     the image, so script fixes never need an image rebuild and a stale image
#     can't run a stale cli.sh.
#   - Launches on one ROOT are serialised by a flock on ROOT/.vm-run/launch.lock
#     and refused while a container or an unfinished detached run is using
#     ROOT. (cli.sh also holds a flock on the tree; this just fails faster.)
#   - A detached run's exit code is recorded, so --wait can report it.
#   - CHROMIUM_DEBS_CONFIRM is passed through for `debs`.
#   - DOCKER overrides the docker binary (tests use scripts/test/fake-docker.sh).
set -euo pipefail

DOCKER="${DOCKER:-docker}"
FRAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

usage() { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }

# A run is alive while its wrapper process exists. The pid alone is not
# proof (pids get reused): the process's cmdline must also name this run.
run_alive() {
    local dir="$1" run pid
    run="$(basename "$dir")"
    [ -s "$dir/pid" ] || return 1
    pid="$(cat "$dir/pid")"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [ -r "/proc/$pid/cmdline" ] || return 1
    tr '\0' ' ' <"/proc/$pid/cmdline" | grep -q "vm-run-wrapper $run " || return 1
}

# Unfinished = no rc recorded and the wrapper is still alive.
unfinished_runs() {
    local base="$1/.vm-run" d
    [ -d "$base" ] || return 0
    for d in "$base"/*/; do
        d="${d%/}"
        [ -d "$d" ] || continue
        [ -e "$d/rc" ] && continue
        run_alive "$d" && basename "$d"
    done
    return 0
}

frame() {
    printf '@@VMRUN run=%s status=%s rc=%s@@\n' "$1" "$2" "$3"
    exit "$3"
}

cmd_wait() {
    local run="" heartbeat=60 tail_n=40
    while [ "$#" -gt 1 ]; do
        case "$1" in
            --run) run="$2"; shift 2 ;;
            --heartbeat) heartbeat="$2"; shift 2 ;;
            --tail) tail_n="$2"; shift 2 ;;
            *) usage ;;
        esac
    done
    [ "$#" -eq 1 ] || usage
    [[ "$heartbeat" =~ ^[0-9]+$ ]] && [[ "$tail_n" =~ ^[0-9]+$ ]] || usage
    local root
    root="$(realpath -m "$1")"
    if [ -z "$run" ]; then
        if [ -s "$root/.vm-run/last" ]; then
            run="$(cat "$root/.vm-run/last")"
        else
            echo "[vm-run] no detached run recorded on $root"
            frame "-" missing 4
        fi
    fi
    if ! [[ "$run" =~ $FRAME_RE ]] || [ ! -d "$root/.vm-run/$run" ] || [ ! -s "$root/.vm-run/$run/cmd" ]; then
        echo "[vm-run] no such run on $root: $run"
        frame "${run//[^A-Za-z0-9._-]/_}" missing 4
    fi
    echo "waiting on run: $run"
    local dir="$root/.vm-run/$run" log="$root/.vm-run/$run/log"
    echo "[vm-run] $(cat "$dir/cmd")"
    local shown=0 total quiet=0 rc
    if [ -f "$log" ]; then
        total="$(wc -l <"$log")"
        shown=$(( total > tail_n ? total - tail_n : 0 ))
    fi
    while :; do
        # Order matters: read rc/liveness first, then flush the log, so the
        # last lines a finished run wrote are always shown before the frame.
        rc=""
        local alive=0
        [ -e "$dir/rc" ] && rc="$(cat "$dir/rc")"
        [ -z "$rc" ] && run_alive "$dir" && alive=1
        if [ -f "$log" ]; then
            total="$(wc -l <"$log")"
            if [ "$total" -gt "$shown" ]; then
                sed -n "$((shown + 1)),${total}p" "$log" | sed 's/^/| /'
                shown="$total"
                quiet=0
            fi
        fi
        if [ -n "$rc" ]; then
            [[ "$rc" =~ ^[0-9]+$ ]] || { echo "[vm-run] unreadable rc file: $rc"; frame "$run" lost 3; }
            frame "$run" exited "$rc"
        fi
        if [ "$alive" -eq 0 ]; then
            # The wrapper may have written rc between the two checks.
            [ -e "$dir/rc" ] && continue
            echo "[vm-run] wrapper for $run is gone and recorded no exit code"
            frame "$run" lost 3
        fi
        sleep 5
        quiet=$((quiet + 5))
        if [ "$heartbeat" -gt 0 ] && [ "$quiet" -ge "$heartbeat" ]; then
            echo "[vm-run] $run still running ($(date -u +%H:%M:%SZ))"
            quiet=0
        fi
    done
}

if [ "${1:-}" = "--wait" ]; then
    shift
    cmd_wait "$@"
fi

detach=0
if [ "${1:-}" = "--detach" ]; then
    detach=1
    shift
fi
[ "$#" -ge 2 ] || usage

root="$(realpath -m "$1")"
sub="$2"
shift 2

repo="$(cd "$(dirname "$0")/.." && pwd)"
deps_version="$(sed -n 's/^ARG CHROMIUM_BUILD_DEPS_VERSION=//p' "$repo/build/Dockerfile")"
[ -n "$deps_version" ] || { echo "cannot read CHROMIUM_BUILD_DEPS_VERSION from build/Dockerfile" >&2; exit 1; }
pinned="$(sed -n 's/^readonly CHROMIUM_VERSION_FULL="\(.*\)"$/\1/p' "$repo/build/cli.sh")"
[ "$pinned" = "$deps_version" ] || {
    echo "pin mismatch: build/cli.sh=$pinned build/Dockerfile=$deps_version" >&2
    echo "(use scripts/vendor-upstream-source.sh --write-pins)" >&2
    exit 1
}
image="chromium-rpi-build:deps-$(printf '%s' "$deps_version" | tr '~+' '--')"

if ! "$DOCKER" image inspect "$image" >/dev/null 2>&1; then
    echo "building $image ..."
    "$DOCKER" build -q -t "$image" \
        --build-arg "CHROMIUM_BUILD_DEPS_VERSION=$deps_version" "$repo/build"
fi

label="chromium-rpi-hevc.root=$root"
mkdir -p "$root/out" "$root/build-root/src" "$root/.vm-run"

case "$sub" in
    status|logs|tail) readonly_sub=1 ;;
    *) readonly_sub=0 ;;
esac

if [ "$readonly_sub" -eq 0 ]; then
    # Held until the container (foreground) or the wrapper's pid file
    # (detached) exists, so two launches can't both pass the checks below.
    exec 9>"$root/.vm-run/launch.lock"
    flock -n 9 || { echo "another vm-run.sh launch is in progress on $root" >&2; exit 1; }
    running="$("$DOCKER" ps -q --filter "label=$label")"
    if [ -n "$running" ]; then
        echo "a build container is already running on $root: $running" >&2
        "$DOCKER" ps --filter "label=$label" --format '  {{.ID}} {{.Command}} up {{.RunningFor}}' >&2
        exit 1
    fi
    busy="$(unfinished_runs "$root")"
    if [ -n "$busy" ]; then
        echo "an unfinished detached run is using $root: $busy" >&2
        exit 1
    fi
fi

args=(run --rm --label "$label"
    -v "$root/out:/out"
    -v "$root/build-root/src:/build/src"
    -v "$repo/patches:/patches:ro"
    -v "$repo/build/cli.sh:/usr/local/bin/chromium-rpi-hevc:ro")
[ -n "${CHROMIUM_DEBS_CONFIRM:-}" ] && args+=(-e "CHROMIUM_DEBS_CONFIRM=$CHROMIUM_DEBS_CONFIRM")
args+=(--entrypoint /bin/bash "$image" /usr/local/bin/chromium-rpi-hevc "$sub" "$@")

if [ "$detach" -eq 0 ]; then
    exec "$DOCKER" "${args[@]}"
fi

run="$sub-$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$run" =~ $FRAME_RE ]] || run="run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
dir="$root/.vm-run/$run"
mkdir "$dir"
printf '%q ' "$DOCKER" "${args[@]}" >"$dir/cmd"
echo >>"$dir/cmd"

# The wrapper records its own pid, runs the container and writes the rc
# atomically. Its argv carries "vm-run-wrapper RUN" for run_alive(). fd 9 is
# closed so the wrapper doesn't keep the launch lock for the whole build.
# shellcheck disable=SC2016
wrapper='
dir="$2"; shift 2
echo "$$" >"$dir/pid.tmp" && mv "$dir/pid.tmp" "$dir/pid"
"$@"
rc=$?
echo "$rc" >"$dir/rc.tmp" && mv "$dir/rc.tmp" "$dir/rc"
'
nohup setsid bash -c "$wrapper" vm-run-wrapper "$run" "$dir" "$DOCKER" "${args[@]}" \
    >"$dir/log" 2>&1 </dev/null 9>&- &
for _ in $(seq 1 100); do
    [ -s "$dir/pid" ] && break
    sleep 0.1
done
[ -s "$dir/pid" ] || { echo "wrapper for $run did not start (see $dir/log)" >&2; exit 1; }
echo "$run" >"$root/.vm-run/last.tmp" && mv "$root/.vm-run/last.tmp" "$root/.vm-run/last"
ln -sfn ".vm-run/$run/log" "$root/$sub.log"
echo "started $sub on $root (image $image)"
echo "log: $root/$sub.log"
echo "run: $run"
