#!/bin/bash
# Stand-in for docker, for scripts/test/vm-run-test.sh and vm-test.sh.
#
# Handles only what scripts/vm-run.sh calls. State (running "containers")
# lives in $FAKE_DOCKER_STATE. `run` behaviour comes from the environment:
#   FAKE_SLEEP    seconds to run (default 0)
#   FAKE_RC       exit code (default 0)
#   FAKE_LOGLINE  an extra line to print first (e.g. a forged frame)
set -u
state="${FAKE_DOCKER_STATE:?FAKE_DOCKER_STATE not set}"
mkdir -p "$state"

case "${1:-}" in
    image|build) exit 0 ;;
    ps)
        shift
        label="" quiet=0
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -q) quiet=1; shift ;;
                --filter) label="${2#label=}"; shift 2 ;;
                --format) shift 2 ;;
                *) shift ;;
            esac
        done
        for f in "$state"/*.c; do
            [ -e "$f" ] || continue
            pid="$(sed -n 1p "$f")"
            kill -0 "$pid" 2>/dev/null || { rm -f "$f"; continue; }
            if [ -z "$label" ] || [ "$(sed -n 2p "$f")" = "$label" ]; then
                id="$(basename "$f" .c)"
                if [ "$quiet" -eq 1 ]; then echo "$id"; else echo "  $id fake up"; fi
            fi
        done
        exit 0
        ;;
    run)
        shift
        label=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --label) label="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        id="fake$$"
        printf '%s\n%s\n' "$$" "$label" >"$state/$id.c"
        trap 'rm -f "$state/$id.c"' EXIT
        [ -n "${FAKE_LOGLINE:-}" ] && printf '%s\n' "$FAKE_LOGLINE"
        echo "fake container $id start (label $label)"
        end=$(( $(date +%s) + ${FAKE_SLEEP:-0} ))
        while [ "$(date +%s)" -lt "$end" ]; do
            echo "fake container working $(date -u +%T)"
            sleep 1
        done
        echo "fake container $id exit ${FAKE_RC:-0}"
        exit "${FAKE_RC:-0}"
        ;;
    *) echo "fake-docker: unsupported: $*" >&2; exit 99 ;;
esac
