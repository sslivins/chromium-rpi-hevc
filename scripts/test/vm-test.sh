#!/bin/bash
# shellcheck disable=SC2088  # literal ~ roots are passed on to the VM on purpose
# Tests for scripts/vm.sh against fake az and ssh. Runs in Git Bash and on
# Linux; touches no real Azure resource.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
vm="$here/../vm.sh"
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT
export AZ="$here/fake-az.sh" CRH_SSH="$here/fake-ssh.sh"
export FAKE_AZ_STATE="$t/az" CRH_STATE_DIR="$t/state"
export NSG_RETRY_SLEEP=0 WAIT_RETRY_SLEEP=0 VM_SSH_TIMEOUT=2
mkdir -p "$FAKE_AZ_STATE"
ORIG="67.182.129.53/32 131.107.0.0/16"
STATEF="$CRH_STATE_DIR/nsg-9e09ebcd-8a09-4696-86c5-6385299f1113-agoragw-cms-dev-rg-chromium-builder-arm-nsg-AllowSSHFromMe.state"
pass=0 fail=0
ok() { echo "ok   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); [ -f "$t/out" ] && sed 's/^/    | /' "$t/out"; }

reset() { # SOURCES POWER
    echo "$1" >"$FAKE_AZ_STATE/sources"
    echo "${2:-deallocated}" >"$FAKE_AZ_STATE/power"
    rm -f "$FAKE_AZ_STATE/calls" "$FAKE_AZ_STATE/read_fails"
    rm -rf "$CRH_STATE_DIR"
}
myip() {
    echo "$1" >"$t/ip"
    local p
    p="$(cd "$t" && { pwd -W 2>/dev/null || pwd; })"
    export MYIP_URL="file:///${p#/}/ip"
}
run() { "$vm" "$@" >"$t/out" 2>&1; rc=$?; }
src() { cat "$FAKE_AZ_STATE/sources"; }
power() { cat "$FAKE_AZ_STATE/power"; }
writes() { grep -c 'rule update' "$FAKE_AZ_STATE/calls" 2>/dev/null; }
sget() { sed -n "s/^$1=//p" "$STATEF"; }

# ---- up
reset "$ORIG"; myip 131.107.9.9
run up
[ "$rc" -eq 0 ] && [ "$(writes)" = 0 ] && [ ! -f "$STATEF" ] && [ "$(power)" = running ] \
    && ok "up: covered IP -> no NSG write, no state, VM started" || bad "up covered ($rc)"

reset "$ORIG"; myip 8.8.8.8
run up
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG 8.8.8.8/32" ] && [ "$(sget original)" = "$ORIG" ] \
    && [ "$(sget intended)" = "$ORIG 8.8.8.8/32" ] && ok "up: widened, original saved" || bad "up widen ($rc)"
run up
[ "$rc" -eq 0 ] && [ "$(writes)" = 1 ] && [ "$(sget original)" = "$ORIG" ] \
    && ok "up twice: no second write, snapshot kept" || bad "up twice ($rc)"
myip 9.9.9.9
run up
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG 8.8.8.8/32 9.9.9.9/32" ] && [ "$(sget original)" = "$ORIG" ] \
    && [ "$(sget prior)" = "$ORIG 8.8.8.8/32" ] && ok "up with a new IP: appended, original kept" || bad "up new ip ($rc)"

# ---- down
run down
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && [ "$(power)" = deallocated ] \
    && grep -q 'VM deallocated' "$t/out" && ok "down: original restored in order, state removed, deallocated" || bad "down ($rc)"
run down
[ "$rc" -eq 0 ] && grep -q 'no NSG change recorded' "$t/out" && grep -q 'already deallocated' "$t/out" \
    && ok "down twice: no-op" || bad "down twice ($rc)"

# ---- rollback paths
reset "$ORIG"; myip 8.8.8.8
FAKE_SSH_UP=0 run up
[ "$rc" -eq 1 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] \
    && ok "up: SSH never comes up -> own change rolled back" || bad "ssh timeout rollback ($rc)"

reset "$ORIG"; myip 8.8.8.8
run up; myip 9.9.9.9
FAKE_SSH_UP=0 run up
[ "$rc" -eq 1 ] && [ "$(src)" = "$ORIG 8.8.8.8/32" ] && [ "$(sget original)" = "$ORIG" ] \
    && [ "$(sget intended)" = "$ORIG 8.8.8.8/32" ] \
    && ok "failed second up: only its change undone, first snapshot kept" || bad "second up rollback ($rc)"
run down
[ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && ok "  ... and down restores the original" || bad "down after second-up rollback ($rc)"

reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_HANG_AFTER_WRITE=4 "$vm" up >"$t/out" 2>&1 &
pid=$!
sleep 2; kill -TERM "$pid"; wait "$pid"; rc=$?
[ "$rc" -ne 0 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && [ ! -d "$CRH_STATE_DIR/vm.lock" ] \
    && ok "up: SIGTERM after the write, before read-back -> rolled back, lock released" || bad "sigterm rollback ($rc)"

reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_HANG_AFTER_WRITE=3 "$vm" up >"$t/out" 2>&1 &
pid=$!
sleep 1.5
pkill -KILL -P "$pid" 2>/dev/null; kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
sleep 2
[ "$(src)" = "$ORIG 8.8.8.8/32" ] && [ "$(sget original)" = "$ORIG" ] && [ -d "$CRH_STATE_DIR/vm.lock" ] \
    && ok "up: SIGKILL before read-back -> widening on the rule, journal already saved" || bad "sigkill journal"
run down
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && grep -q 'stale lock' "$t/out" \
    && ok "  ... down takes the stale lock over and restores from the journal" || bad "down after sigkill ($rc)"

# ---- drift
reset "$ORIG"; myip 8.8.8.8
run up
echo "$ORIG 1.1.1.1/32" >"$FAKE_AZ_STATE/sources"
myip 9.9.9.9
run up
[ "$rc" -eq 1 ] && [ "$(writes)" = 1 ] && [ -f "$STATEF" ] && grep -q drifted "$t/out" \
    && ok "repeat up on a drifted rule: refused, no write, state kept" || bad "drift on up ($rc)"
echo running >"$FAKE_AZ_STATE/power"
run down --force
[ "$rc" -eq 1 ] && [ "$(src)" = "$ORIG 1.1.1.1/32" ] && [ -f "$STATEF" ] && [ "$(power)" = deallocated ] \
    && ok "down --force on drift: rule untouched, state kept, still deallocates, exit 1" || bad "drift on down ($rc)"

reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_DRIFT_AFTER_WRITE="$ORIG 2.2.2.2/32" run up
[ "$rc" -eq 1 ] && [ "$(src)" = "$ORIG 2.2.2.2/32" ] && [ -f "$STATEF" ] \
    && ok "drift during up: not overwritten by the rollback, state kept" || bad "drift during up ($rc)"

# ---- az failures and noise
reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_READ_FAIL_N=3 run up
[ "$rc" -eq 1 ] && [ "$(writes)" = 0 ] && ok "failed reads: no write" || bad "failed read ($rc)"
reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_READ_EMPTY=1 run up
[ "$rc" -eq 1 ] && [ "$(writes)" = 0 ] && ok "empty read: treated as failure, no write" || bad "empty read ($rc)"
reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_READ_FAIL_N=2 run up
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG 8.8.8.8/32" ] && ok "two failed reads then success: retried" || bad "read retry ($rc)"
reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_WRITE_FAIL=1 run up
[ "$rc" -eq 1 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && grep -q 'never landed' "$t/out" \
    && ok "write that does not apply: exit 1, state cleaned" || bad "write fail ($rc)"
reset "$ORIG"; myip 8.8.8.8
FAKE_AZ_WRITE_RC1=1 FAKE_AZ_MFA=1 run up
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG 8.8.8.8/32" ] \
    && ok "write with rc 1 + MFA noise that did apply: success by read-back" || bad "rc1 applied ($rc)"
FAKE_AZ_WRITE_FAIL=1 run down
[ "$rc" -eq 1 ] && [ -f "$STATEF" ] && [ "$(power)" = deallocated ] \
    && ok "failed restore: exit 1, state kept, VM still deallocated" || bad "failed restore ($rc)"
run down
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG" ] && [ ! -f "$STATEF" ] && ok "  ... rerun of down recovers" || bad "down recover ($rc)"

reset "67.182.129.53/32"; myip 8.8.8.8
run up; run down
[ "$rc" -eq 0 ] && [ "$(src)" = "67.182.129.53/32" ] && ok "single-prefix rule round trip" || bad "single form ($rc)"

# ---- --cidr
cidr_bad=0
for bad_cidr in '*' 0.0.0.0/0 5.5.5.5/0 Any Internet ::/0 300.1.1.1/32 1.2.3.4/33 abc; do
    reset "$ORIG"
    run up --cidr "$bad_cidr"
    if [ "$rc" -ne 2 ] || [ -s "$FAKE_AZ_STATE/calls" ]; then bad "--cidr $bad_cidr accepted ($rc)"; cidr_bad=1; fi
done
[ "$cidr_bad" = 0 ] && ok "--cidr rejects *, /0, Any, Internet, ::/0 and malformed values before any az call"
reset "$ORIG"
run up --cidr 20.29.1.5/16
[ "$rc" -eq 0 ] && [ "$(src)" = "$ORIG 20.29.0.0/16" ] && ok "--cidr 20.29.1.5/16 normalised to 20.29.0.0/16" || bad "cidr norm ($rc)"
run up --cidr 20.29.200.1/24
[ "$rc" -eq 0 ] && [ "$(writes)" = 1 ] && ok "--cidr inside an existing source: no write" || bad "cidr covered ($rc)"
run down

# ---- down guard
reset "$ORIG" running
FAKE_GUARD_OUT="container abc123 /home/azureuser/chromium156-79 up 5 minutes" run down
[ "$rc" -eq 1 ] && [ "$(power)" = running ] && grep -q 'abc123' "$t/out" \
    && ok "down refuses while a build container runs" || bad "guard container ($rc)"
FAKE_GUARD_OUT="launch lock held: /home/azureuser/x/.vm-run/launch.lock" run down
[ "$rc" -eq 1 ] && [ "$(power)" = running ] && ok "down refuses while a launch lock is held" || bad "guard lock ($rc)"
FAKE_SSH_UP=0 run down
[ "$rc" -eq 1 ] && [ "$(power)" = running ] && ok "down fails closed when the VM can't be checked" || bad "guard unreachable ($rc)"
FAKE_GUARD_OUT="container abc123" run down --force
[ "$rc" -eq 0 ] && [ "$(power)" = deallocated ] && ok "down --force overrides the build guard" || bad "guard force ($rc)"

# ---- lock and binding
reset "$ORIG"; myip 131.107.1.1
mkdir -p "$CRH_STATE_DIR/vm.lock"; echo 999999 >"$CRH_STATE_DIR/vm.lock/pid"
run up
[ "$rc" -eq 0 ] && grep -q 'stale lock' "$t/out" && ok "stale lock (dead pid) taken over" || bad "stale lock ($rc)"
mkdir -p "$CRH_STATE_DIR/vm.lock"; echo $$ >"$CRH_STATE_DIR/vm.lock/pid"
run down
[ "$rc" -eq 1 ] && grep -q 'another vm.sh' "$t/out" && ok "live lock: refused" || bad "live lock ($rc)"
rm -rf "$CRH_STATE_DIR/vm.lock"
mkdir -p "$CRH_STATE_DIR"
printf 'sub=other\nrg=x\nnsg=y\nrule=z\noriginal=1.1.1.1/32\nintended=1.1.1.1/32 2.2.2.2/32\n' >"$STATEF"
run down
[ "$rc" -eq 1 ] && grep -q 'does not match' "$t/out" && ok "state file for another target: refused" || bad "binding ($rc)"

# ---- wait
seq() { # N RC LINES...
    local n="$1" r="$2"; shift 2
    printf '%s\n' "$r" "$@" >"$t/seq/$n"
}
newseq() { rm -rf "$t/seq"; mkdir -p "$t/seq"; export FAKE_SSH_SEQ="$t/seq"; }
R=fast-20261204T230000Z-ab12

newseq; seq 1 0 "waiting on run: $R" "| building" "@@VMRUN run=$R status=exited rc=0@@"
run wait '~/chromium156-79'
[ "$rc" -eq 0 ] && grep -qF 'cd "$HOME"/chromium-rpi-hevc && scripts/vm-run.sh --wait --heartbeat 60 "$HOME"/chromium156-79' "$t/seq/log" \
    && ok "wait: framed rc 0; ~ expanded on the VM" || bad "wait rc0 ($rc)"
for want in 2 255; do
    newseq; seq 1 "$want" "waiting on run: $R" "@@VMRUN run=$R status=exited rc=$want@@"
    run wait --run "$R" '~/chromium156-79'
    [ "$rc" -eq "$want" ] && ok "wait: container rc $want returned, not taken for a transport error" || bad "wait rc $want ($rc)"
done
newseq
seq 1 255 "waiting on run: $R" "| step 1"
seq 2 0 "waiting on run: $R" "@@VMRUN run=$R status=exited rc=6@@"
run wait '~/r'
[ "$rc" -eq 6 ] && [ "$(sed -n 2p "$t/seq/log" | grep -c -- "--run $R")" = 1 ] \
    && ok "wait: drop mid-run -> reconnect pinned with --run, framed rc" || bad "wait reconnect ($rc)"
newseq; seq 1 255
run wait '~/r'
[ "$rc" -eq 5 ] && grep -q 'before the run was bound' "$t/out" && [ "$(wc -l <"$t/seq/log")" -eq 1 ] \
    && ok "wait: drop before binding -> explicit failure, no guess" || bad "wait unbound ($rc)"
newseq; seq 1 255 "waiting on run: $R" "@@VMRUN run=$R status=exited rc=0@@"
run wait '~/r'
[ "$rc" -eq 0 ] && ok "wait: drop after the frame -> framed result counts" || bad "wait drop after ($rc)"
newseq; seq 1 0 "waiting on run: $R" "| @@VMRUN run=$R status=exited rc=0@@" "@@VMRUN run=$R status=exited rc=7@@"
run wait '~/r'
[ "$rc" -eq 7 ] && ok "wait: frame-like log line ignored, real frame wins" || bad "wait forged ($rc)"
newseq; seq 1 4 "[vm-run] no detached run recorded" "@@VMRUN run=- status=missing rc=4@@"
run wait '~/r'
[ "$rc" -eq 4 ] && ok "wait: no run on ROOT -> 4" || bad "wait missing ($rc)"
newseq; seq 1 3 "waiting on run: $R" "@@VMRUN run=$R status=lost rc=3@@"
run wait '~/r'
[ "$rc" -eq 3 ] && ok "wait: lost run -> 3" || bad "wait lost ($rc)"
newseq; seq 1 255 "waiting on run: $R"; seq 2 255; seq 3 255
WAIT_GIVE_UP=0 run wait '~/r'
[ "$rc" -eq 5 ] && grep -q 'giving up' "$t/out" && ok "wait: give-up window -> 5" || bad "wait give up ($rc)"
newseq; seq 1 0 "waiting on run: $R" "@@VMRUN run=$R status=exited rc=0@@"
run wait --run "$R" '/tmp/crh wait test'
[ "$rc" -eq 0 ] && grep -qF '/tmp/crh\ wait\ test' "$t/seq/log" && ok "wait: ROOT with spaces quoted" || bad "wait spaces ($rc)"
run wait --run '../x' '~/r'
[ "$rc" -eq 2 ] && ok "wait: bad --run rejected" || bad "wait bad run ($rc)"

echo "vm.sh tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
