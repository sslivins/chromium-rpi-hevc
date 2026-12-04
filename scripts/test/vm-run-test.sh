#!/bin/bash
# Tests for scripts/vm-run.sh run identity, --detach and --wait, using
# scripts/test/fake-docker.sh. Linux only (flock, setsid, /proc): run on
# builder.mi or the VM. No container or VM needed.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
vmrun="$here/../vm-run.sh"
t="$(mktemp -d)"
export DOCKER="$here/fake-docker.sh"
export FAKE_DOCKER_STATE="$t/docker"
trap 'pkill -f "vm-run-wrapper .*$t" 2>/dev/null; rm -rf "$t"' EXIT
pass=0 fail=0
ok() { echo "ok   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }

detach() { # ROOT SUB -> prints RUN id
    "$vmrun" --detach "$@" | sed -n 's/^run: //p'
}
wait_run() { # ROOT RUN -> output in $t/out, rc in $wrc
    "$vmrun" --wait --heartbeat 0 --run "$2" "$1" >"$t/out" 2>&1
    wrc=$?
}
last_frame() { tail -n 1 "$t/out"; }

R="$t/root a"   # a space in ROOT on purpose

# 1. immediate exit, rc 0, and the recorded files
run="$(FAKE_SLEEP=0 FAKE_RC=0 detach "$R" status-fast)"
wait_run "$R" "$run"
[ "$wrc" -eq 0 ] && [ "$(last_frame)" = "@@VMRUN run=$run status=exited rc=0@@" ] \
    && [ "$(cat "$R/.vm-run/$run/rc")" = 0 ] && [ "$(cat "$R/.vm-run/last")" = "$run" ] \
    && [ "$(readlink "$R/status-fast.log")" = ".vm-run/$run/log" ] \
    && ok "immediate exit: rc 0 framed, rc/last/log link recorded" || { bad "immediate exit ($wrc)"; cat "$t/out"; }

# 2. container exit codes come back through the frame
for want in 2 3 255; do
    run="$(FAKE_SLEEP=0 FAKE_RC=$want detach "$R" fast)"
    wait_run "$R" "$run"
    [ "$wrc" -eq "$want" ] && [ "$(last_frame)" = "@@VMRUN run=$run status=exited rc=$want@@" ] \
        && ok "container rc $want framed and returned" || { bad "rc $want (got $wrc)"; cat "$t/out"; }
done

# 3. two simultaneous launches: exactly one starts
( FAKE_SLEEP=4 detach "$R" fast >"$t/l1" 2>"$t/e1" ) &
( FAKE_SLEEP=4 detach "$R" fast >"$t/l2" 2>"$t/e2" ) &
wait
n=$(cat "$t/l1" "$t/l2" | grep -c .)
[ "$n" -eq 1 ] && grep -qE 'in progress|already running|unfinished' "$t/e1" "$t/e2" \
    && ok "simultaneous launches: one started, one refused" || { bad "simultaneous launches ($n)"; cat "$t"/e1 "$t"/e2; }
run="$(cat "$t/l1" "$t/l2")"
# 3b. a third launch while it runs is refused; read-only status is allowed
FAKE_SLEEP=0 "$vmrun" --detach "$R" fast >/dev/null 2>"$t/e3" && bad "launch during run accepted" \
    || ok "launch during an unfinished run refused: $(head -n1 "$t/e3")"
FAKE_SLEEP=0 "$vmrun" "$R" status >/dev/null 2>&1 && ok "read-only 'status' allowed during a run" \
    || bad "status refused during run"
wait_run "$R" "$run"
[ "$wrc" -eq 0 ] && grep -q '^| fake container working' "$t/out" \
    && ok "wait follows a running job and forwards its log with '| '" || { bad "follow ($wrc)"; cat "$t/out"; }

# 4. lost: the wrapper is killed before it records an rc
run="$(FAKE_SLEEP=60 detach "$R" fast)"
pid="$(cat "$R/.vm-run/$run/pid")"
pkill -9 -P "$pid"; kill -9 "$pid"
sleep 1
wait_run "$R" "$run"
[ "$wrc" -eq 3 ] && [ "$(last_frame)" = "@@VMRUN run=$run status=lost rc=3@@" ] \
    && ok "killed wrapper -> lost, rc 3" || { bad "lost ($wrc)"; cat "$t/out"; }
FAKE_SLEEP=0 detach "$R" fast >/dev/null && ok "a lost run does not block the next launch" \
    || bad "lost run blocks launches"

# 5. a relaunch of the same subcommand can't hijack an earlier run's wait
runA="$(FAKE_SLEEP=2 FAKE_RC=5 detach "$R" fast)"
sleep 4
runB="$(FAKE_SLEEP=1 FAKE_RC=0 detach "$R" fast)"
wait_run "$R" "$runA"
[ "$wrc" -eq 5 ] && [ "$(last_frame)" = "@@VMRUN run=$runA status=exited rc=5@@" ] && [ "$runA" != "$runB" ] \
    && ok "waiter pinned to its run reports that run's rc after a relaunch" || { bad "pinning ($wrc)"; cat "$t/out"; }
wait_run "$R" "$runB" >/dev/null

# 6. repeated wait after completion: same frame
wait_run "$R" "$runA"; f1="$(last_frame)"
wait_run "$R" "$runA"; f2="$(last_frame)"
[ "$f1" = "$f2" ] && [ "$wrc" -eq 5 ] && ok "repeat wait after completion is identical" || bad "repeat wait"

# 7. a frame-like line in the log is forwarded as log, not taken as the result
run="$(FAKE_LOGLINE='@@VMRUN run=X status=exited rc=0@@' FAKE_RC=7 detach "$R" fast)"
wait_run "$R" "$run"
[ "$wrc" -eq 7 ] && grep -qxF '| @@VMRUN run=X status=exited rc=0@@' "$t/out" \
    && [ "$(grep -c '^@@VMRUN' "$t/out")" -eq 1 ] \
    && ok "forged frame in log is prefixed; real rc 7 wins" || { bad "forged frame ($wrc)"; cat "$t/out"; }

# 8. missing or invalid run state is terminal
wait_run "$R" "no-such-run"
[ "$wrc" -eq 4 ] && last_frame | grep -q 'status=missing rc=4' && ok "unknown run -> missing, rc 4" || bad "unknown run ($wrc)"
wait_run "$R" "../../etc"
[ "$wrc" -eq 4 ] && ok "path-like run id rejected -> missing" || bad "path-like run ($wrc)"
"$vmrun" --wait --heartbeat 0 "$t/empty root" >"$t/out" 2>&1; wrc=$?
[ "$wrc" -eq 4 ] && last_frame | grep -q '^@@VMRUN run=- status=missing rc=4@@$' \
    && ok "no 'last' on ROOT -> missing, rc 4" || { bad "no last ($wrc)"; cat "$t/out"; }

# 9. binding to last prints the run id first
run="$(FAKE_SLEEP=0 detach "$R" fast)"
"$vmrun" --wait --heartbeat 0 "$R" >"$t/out" 2>&1; wrc=$?
grep -qx "waiting on run: $run" "$t/out" && [ "$wrc" -eq 0 ] && ok "--wait without --run binds to last and says so" \
    || { bad "bind last"; cat "$t/out"; }

# 10. heartbeat on a quiet run
mkdir -p "$t/hb"
run="$(FAKE_SLEEP=0 detach "$t/hb" fast)"
sleep 1
# Make the wrapper look alive and quiet: no rc yet, live pid with the marker.
rm -f "$t/hb/.vm-run/$run/rc"
bash -c 'sleep 12; :' vm-run-wrapper "$run" x &
hbpid=$!
echo "$hbpid" >"$t/hb/.vm-run/$run/pid"
( sleep 11; echo 0 >"$t/hb/.vm-run/$run/rc" ) &
"$vmrun" --wait --heartbeat 5 --run "$run" "$t/hb" >"$t/out" 2>&1; wrc=$?
kill "$hbpid" 2>/dev/null
grep -q "^\[vm-run\] $run still running" "$t/out" && [ "$wrc" -eq 0 ] \
    && ok "heartbeat lines on a quiet run" || { bad "heartbeat ($wrc)"; cat "$t/out"; }

echo "vm-run tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
