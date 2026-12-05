#!/bin/bash
# Stand-in for ssh, for scripts/test/vm-test.sh (used through CRH_SSH).
#   FAKE_SSH_UP=0          every connection fails (rc 255)
#   FAKE_GUARD_OUT=TEXT    findings the VM-side guard prints (`bash -s`)
#   FAKE_SSH_SEQ=DIR       for vm-run.sh --wait: files DIR/1, DIR/2, ... are
#                          used in turn; line 1 is the exit code, the rest is
#                          printed. The remote command is appended to DIR/log.
set -u
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift  # host
cmd="$*"
if [ "${FAKE_SSH_UP:-1}" = 0 ]; then
    echo "ssh: connect to host fake port 22: Connection timed out" >&2
    exit 255
fi
case "$cmd" in
    true) exit 0 ;;
    "bash -s")
        cat >/dev/null
        [ -n "${FAKE_GUARD_OUT:-}" ] && printf '%s\n' "$FAKE_GUARD_OUT"
        echo GUARD-DONE
        exit 0
        ;;
    *vm-run.sh\ --wait*)
        seq="${FAKE_SSH_SEQ:?}"
        echo "$cmd" >>"$seq/log"
        n=$(( $(cat "$seq/n" 2>/dev/null || echo 0) + 1 ))
        echo "$n" >"$seq/n"
        [ -f "$seq/$n" ] || { echo "fake-ssh: no response $n" >&2; exit 255; }
        rc="$(head -n 1 "$seq/$n")"
        tail -n +2 "$seq/$n"
        exit "$rc"
        ;;
    *) echo "fake-ssh: unsupported: $cmd" >&2; exit 99 ;;
esac
