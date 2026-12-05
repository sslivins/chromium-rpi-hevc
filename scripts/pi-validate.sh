#!/bin/bash
# Release acceptance on Pi100: install (or stage) a build, run the HEVC
# harness, and gate the result on the evidence standard. Laptop side; drives
# pi-runtime/hevc-validate/pi-validate-remote.sh over ssh.
#
# Usage:
#   scripts/pi-validate.sh --tag TAG       --build-id HEX [options]
#   scripts/pi-validate.sh --debs DIR      --build-id HEX [options]
#   scripts/pi-validate.sh --smoke TARBALL --build-id HEX [options]
#
#   --tag      a published release: the laptop reads it from the GitHub API
#              once (GH_TOKEN, or `gh auth token`), the Pi downloads the four
#              runtime debs and verifies every sha256 (fetch_release.py).
#   --debs     a directory holding exactly the four runtime debs.
#   --smoke    a `cli.sh smoke-tarball` tarball; runs the raw binary, installs
#              nothing. --build-id is the ID smoke-tarball printed.
#   --build-id the expected /usr/lib/chromium/chromium (or smoke chrome)
#              GNU Build ID. debs: STAGE 7 of `cli.sh debs`. Required.
#   --host H         [agora@192.168.1.100]
#   --out DIR        where report.json, evidence.json and logs land
#                    [$CRH_STATE_DIR/pi-validate/RUN]
#   --keep-workdir   keep RUN/diag on the Pi (captures, logs)
#   --break-lock     end another live run's hold on the Pi first (operator only)
#
# Both package inputs pass the same gate before anything is installed:
# exactly chromium, chromium-common, chromium-sandbox (arm64) and
# chromium-l10n (all), one shared Version, and the chromium deb's Build ID
# equal to --build-id. apt then installs them with --reinstall
# --allow-downgrades and the installed binary's ID is checked again.
# Acceptance (evidence.py) needs 5/5 PASS (8bit 10bit hdr wp8 wp10), each with
# software_fallback_hits 0 and /dev/video19 open, from this run's report.
#
# Auth: PI_AUTH=auto|key|password [auto]. The password comes from the
# PI_PASSWORD environment variable only; it is moved into a shell variable and
# unset at start, reaches ssh through SSH_ASKPASS and sudo through stdin, and
# is never in any argv. From PowerShell:
#   try { $row = (& ~\.copilot\skills\secrets\sec.ps1 get agora_pis) -split "`r?`n" |
#           Where-Object { $_ -like '192.168.1.100,*' }
#         $env:PI_PASSWORD = $row.Split(',')[2]
#         bash scripts/pi-validate.sh --tag TAG --build-id HEX }
#   finally { Remove-Item Env:PI_PASSWORD -ErrorAction SilentlyContinue }
# The Pi's host key must already be in known_hosts (never auto-accepted).
#
# Exit: 0 good, 1 broken or refused, 2 could not test (busy, no space,
# unreachable, harness failure).
set -uo pipefail
set +x
unset BASH_XTRACEFD

PW="${PI_PASSWORD-}"
unset PI_PASSWORD

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS="$HERE/../pi-runtime/hevc-validate"
BASE=/var/tmp/crh-validate
HEADROOM=$((350 * 1024 * 1024))
HOST="${PI_HOST:-agora@192.168.1.100}"
PI_AUTH="${PI_AUTH:-auto}"
STATE_DIR="${CRH_STATE_DIR:-$HOME/.local/state/chromium-rpi-hevc}"
EXTRA_NEED="${CRH_TEST_EXTRA_NEED:-0}"   # tests: pretend the payload needs more space
PAUSE="${CRH_TEST_PAUSE_AFTER_LOCK:-0}"  # tests: hold the lock a while before working
export MSYS_NO_PATHCONV=1

MODE="" SRC="" BUILD_ID="" OUT="" KEEP=0 BREAK=0
usage() { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }
err() { printf 'pi-validate: %s\n' "$*" >&2; }
say() { printf '\n== %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --tag|--debs|--smoke)
            [ -z "$MODE" ] || { err "pick one of --tag, --debs, --smoke"; exit 2; }
            MODE="${1#--}"; SRC="${2:-}"; shift 2 || usage ;;
        --build-id) BUILD_ID="${2:-}"; shift 2 || usage ;;
        --host) HOST="${2:-}"; shift 2 || usage ;;
        --out) OUT="${2:-}"; shift 2 || usage ;;
        --keep-workdir) KEEP=1; shift ;;
        --break-lock) BREAK=1; shift ;;
        -h|--help) usage ;;
        *) err "unknown argument: $1"; exit 2 ;;
    esac
done
[ -n "$MODE" ] && [ -n "$SRC" ] || usage
BUILD_ID="${BUILD_ID,,}"
[[ "$BUILD_ID" =~ ^[0-9a-f]{40}$ ]] || { err "--build-id must be a 40-hex GNU Build ID"; exit 2; }
case "$PI_AUTH" in auto|key|password) ;; *) err "PI_AUTH must be auto, key or password"; exit 2 ;; esac
if [ "$PI_AUTH" != key ] && [ -z "$PW" ]; then
    err "PI_PASSWORD is not set (needed for ssh password auth and sudo; PI_AUTH=key skips the first)"
    exit 2
fi
# sudo -S consumes exactly one line; anything after a line break would reach
# the remote command's stdin. Refuse rather than send it.
case "$PW" in *$'\n'*|*$'\r'*)
    err "PI_PASSWORD contains a line break (wrong field or row extracted?)"; exit 2 ;;
esac

RUN="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
RUNDIR="$BASE/$RUN"
REMOTE="bash $RUNDIR/harness/pi-validate-remote.sh"
: "${OUT:=$STATE_DIR/pi-validate/$RUN}"
# Evidence is only ever read from a directory this run created, so a stale
# report from an earlier run can never be presented as this run's.
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
    err "--out $OUT already exists and is not empty; pick a new directory"; exit 2
fi
mkdir -p "$OUT" || exit 2
LOG="$OUT/pi-validate.log"
exec > >(tee -a "$LOG") 2>&1
echo "run: $RUN   mode: $MODE   host: $HOST   out: $OUT"

# ------------------------------------------------------------------ ssh
if [ -n "${CRH_SSH:-}" ]; then SSH="$CRH_SSH"
elif command -v ssh >/dev/null 2>&1 && ssh -V >/dev/null 2>&1; then SSH=ssh
elif [ -x /c/Windows/System32/OpenSSH/ssh.exe ]; then SSH=/c/Windows/System32/OpenSSH/ssh.exe
else err "no working ssh"; exit 2
fi

TMPD="$(mktemp -d)"
chmod 700 "$TMPD"
# Native (Windows) python needs Windows paths; MSYS_NO_PATHCONV stops the
# automatic conversion so remote /var/tmp paths survive.
if command -v cygpath >/dev/null 2>&1; then lp() { cygpath -w "$1"; }; else lp() { printf '%s' "$1"; }; fi
if python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then PY=python3; else PY=python; fi
ASKPASS=""
if [ "$PI_AUTH" != key ]; then
    # The helper holds no secret: it prints $CRH_PI_PW from its environment.
    case "$SSH" in
        *.exe|*.EXE)
            printf '@"%s" --noprofile --norc -c "printf '"'"'%%%%s\\n'"'"' \\"$CRH_PI_PW\\""\r\n' \
                "$(cygpath -w "$BASH")" >"$TMPD/askpass.cmd"
            ASKPASS="$(cygpath -w "$TMPD/askpass.cmd")" ;;
        *)
            printf '#!/bin/sh\nprintf '"'"'%%s\\n'"'"' "$CRH_PI_PW"\n' >"$TMPD/askpass"
            chmod 700 "$TMPD/askpass"
            ASKPASS="$TMPD/askpass" ;;
    esac
fi

ssh_opts=(-T -o StrictHostKeyChecking=yes -o ConnectTimeout=15
          -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o NumberOfPasswordPrompts=1)
case "$PI_AUTH" in
    key) ssh_opts+=(-o BatchMode=yes) ;;
    password) ssh_opts+=(-o PubkeyAuthentication=no -o PreferredAuthentications=password) ;;
esac

# pi CMD... : one session. The password reaches ssh only via the askpass
# helper's environment, set inside this subshell with `export` (a builtin).
pi() {
    (
        # Later sessions must not inherit the holder's stdin, or closing it
        # would never reach the Pi as EOF.
        [ -n "${HOLD_IN:-}" ] && exec {HOLD_IN}>&- {HOLD_OUT}<&-
        if [ -n "$ASKPASS" ]; then
            export CRH_PI_PW="$PW" SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-:0}"
        fi
        exec "$SSH" "${ssh_opts[@]}" "$HOST" "$@"
    )
}

# root CMD... : like pi, with `sudo -k -S` reading the password as the first
# stdin line. -k forces sudo to consume it even if a timestamp is cached.
root() {
    { printf '%s\n' "$PW"; cat; } | pi "sudo -k -S -p '' -- $*"
}

HPID=""
RELEASED=0
UNITS_FAILED=""
REPORT_RESULT=0
cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP
    if [ -n "$HPID" ]; then
        exec {HOLD_IN}>&- 2>/dev/null
        local line
        while IFS= read -r -t 180 line <&"$HOLD_OUT"; do
            printf '[pi] %s\n' "$line" >>"$OUT/holder.log"
            case "$line" in
                KEPT=*) echo "kept on the Pi: ${line#KEPT=}" ;;
                UNITS_FAILED=*) UNITS_FAILED="${line#UNITS_FAILED=}" ;;
                RELEASED) RELEASED=1; break ;;
            esac
        done
        if [ "$RELEASED" = 1 ] && [ -z "$UNITS_FAILED" ]; then
            echo "Pi lock released, workdir removed, agora units restored"
        elif [ "$RELEASED" = 1 ]; then
            err "TEARDOWN FAILED: not active on the Pi after cleanup: $UNITS_FAILED (start them by hand: sudo systemctl start $UNITS_FAILED)"
            [ "$rc" -eq 0 ] && rc=2
        else
            err "TEARDOWN UNCONFIRMED: no RELEASED from the Pi holder; check with: ssh $HOST bash $RUNDIR/harness/pi-validate-remote.sh status"
            kill "$HPID" 2>/dev/null
            [ "$rc" -eq 0 ] && rc=2
        fi
        wait "$HPID" 2>/dev/null
    elif [ "${STAGED:-0}" = 1 ]; then
        pi "rm -rf $RUNDIR" </dev/null >/dev/null 2>&1   # never locked: only our harness copy
    fi
    # The verdict line comes last, after teardown is confirmed, from the final rc.
    if [ "$REPORT_RESULT" = 1 ]; then
        case "$rc" in
            0) echo "RESULT: GOOD" ;;
            1) echo "RESULT: BROKEN" ;;
            *) echo "RESULT: COULD NOT TEST" ;;
        esac
    fi
    rm -rf "$TMPD"
    PW=""
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

fail2() { err "$*"; exit 2; }

# ------------------------------------------------------------ local input
say "input"
NEED1=0
case "$MODE" in
    tag)
        if [ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
            GH_TOKEN="$(gh auth token 2>/dev/null)"; export GH_TOKEN
        fi
        "$PY" "$(lp "$HARNESS/fetch_release.py")" --tag "$SRC" --list \
            --save-release "$(lp "$TMPD/release.json")" >"$OUT/release-list.json"
        r=$?
        [ "$r" -eq 0 ] || { err "release $SRC failed verification (fetch_release.py rc $r)"; exit "$r"; }
        NEED1="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["total_size"])' "$(lp "$OUT/release-list.json")")"
        echo "release $SRC: 4 runtime debs, $NEED1 bytes, digests published"
        ;;
    debs)
        [ -d "$SRC" ] || fail2 "--debs: not a directory: $SRC"
        shopt -s nullglob; debs=("$SRC"/*.deb); shopt -u nullglob
        [ "${#debs[@]}" -eq 4 ] || { err "--debs: want exactly 4 .deb files in $SRC, found ${#debs[@]}"; exit 1; }
        NEED1="$(cat "${debs[@]}" | wc -c)"
        echo "4 debs, $NEED1 bytes"
        ;;
    smoke)
        [ -f "$SRC" ] || fail2 "--smoke: no such file: $SRC"
        # stdin, not -f: GNU tar reads "C:\..." (a Windows path) as host:file.
        NEED1="$(tar -tvzf - <"$SRC" | awk '{s += $3} END {printf "%d", s}')" || fail2 "cannot list $SRC"
        echo "smoke tarball: $(wc -c <"$SRC") bytes packed, $NEED1 bytes extracted"
        ;;
esac

# --------------------------------------------------------------- staging
say "stage harness on the Pi ($RUNDIR)"
tar -C "$HARNESS" -cf - --exclude=testdata --exclude='test_*.py' --exclude=__pycache__ . \
    | pi "umask 022; mkdir -p $BASE && mkdir $RUNDIR && mkdir $RUNDIR/harness && tar -xf - -C $RUNDIR/harness" \
    2>"$TMPD/stage.err"
r=$?
if [ "$r" -ne 0 ]; then
    if grep -q 'Host key verification failed\|No .* host key is known\|REMOTE HOST IDENTIFICATION' "$TMPD/stage.err"; then
        err "the Pi's host key is not in known_hosts (or changed). Check it on the Pi console with"
        err "  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
        err "then compare with: ssh-keyscan -t ed25519 ${HOST#*@} | ssh-keygen -lf -   and add it to ~/.ssh/known_hosts"
    elif grep -q 'Permission denied' "$TMPD/stage.err"; then
        err "Pi auth failed"
    else
        sed 's/^/  /' "$TMPD/stage.err" >&2
        err "could not stage the harness (rc $r)"
    fi
    exit 2
fi
STAGED=1

# ------------------------------------------------------------------ lock
say "lock + preflight"
hold_args=""
[ "$BREAK" = 1 ] && hold_args="$hold_args --break-lock"
[ "$KEEP" = 1 ] && hold_args="$hold_args --keep-workdir"
coproc HOLD { pi "sudo -k -S -p '' -- $REMOTE hold $BASE $RUN$hold_args" 2>&1; }
HPID=$!   # not HOLD_PID: bash unsets that when it reaps the coproc
# Own copies of the pipe ends: bash closes the coproc's when it reaps it.
exec {HOLD_IN}>&"${HOLD[1]}" {HOLD_OUT}<&"${HOLD[0]}"
eval "exec ${HOLD[1]}>&- ${HOLD[0]}<&-"
printf '%s\n' "$PW" >&"$HOLD_IN"
declare -A PF=()
ready=0
while IFS= read -r -t 120 line <&"$HOLD_OUT"; do
    printf '[pi] %s\n' "$line" >>"$OUT/holder.log"
    case "$line" in
        READY) ready=1; break ;;
        BUSY*) err "Pi is busy: ${line#BUSY } (another pi-validate holds $BASE/lock)"; break ;;
        *=*) PF["${line%%=*}"]="${line#*=}" ;;
        *"Sorry, try again"*|*"incorrect password"*) err "sudo on the Pi refused the password"; break ;;
        *) echo "  $line" ;;
    esac
done
if [ "$ready" != 1 ]; then
    kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
    HPID=""
    [ -s "$OUT/holder.log" ] || err "no answer from the Pi holder"
    exit 2
fi
echo "locked; chromium ${PF[CUR_VERSION]:-?} (Build ID ${PF[CUR_BUILD_ID]:-?}), kernel ${PF[KERNEL]:-?}"
echo "free: / ${PF[FREE_ROOT]:-?}  /var/tmp ${PF[FREE_VARTMP]:-?}"
[ -z "${PF[DEPS_MISSING]:-}" ] || fail2 "harness deps missing on the Pi: ${PF[DEPS_MISSING]} (sudo apt-get install ffmpeg grim sway python3-pil python3-numpy util-linux)"
[ -z "${PF[CLIPS_MISSING]:-}" ] || fail2 "test clips missing on the Pi: ${PF[CLIPS_MISSING]} (run pi-runtime/hevc-validate/run-validation.sh once to generate them)"
if [ "$PAUSE" -gt 0 ]; then echo "test pause: holding the lock ${PAUSE}s"; sleep "$PAUSE"; fi

# Gate 1: what this run stages, before any byte is sent or downloaded.
free="${PF[FREE_ROOT]:-0}"
[ "${PF[FREE_VARTMP]:-0}" -lt "$free" ] && free="${PF[FREE_VARTMP]}"
need=$((NEED1 + HEADROOM + EXTRA_NEED))
echo "space gate 1: need $need (payload $NEED1 + 350 MB$( [ "$EXTRA_NEED" != 0 ] && printf ' + test extra %s' "$EXTRA_NEED"; true )), free $free"
if [ "$free" -lt "$need" ]; then
    if [ "$MODE" = smoke ]; then
        err "NO SPACE for the smoke tree: smoke validation is PENDING, not validated"
    else
        err "NO SPACE on the Pi for the payload; nothing uploaded or installed"
    fi
    exit 2
fi

# -------------------------------------------------------------- payload
say "payload"
case "$MODE" in
    tag)
        pi "$REMOTE own $BASE $RUN && cat >$RUNDIR/release.json" <"$TMPD/release.json" || fail2 "upload of release JSON failed"
        pi "$REMOTE fetch $BASE $RUN $SRC" </dev/null
        r=$?; [ "$r" -eq 0 ] || { err "download/verify on the Pi failed (rc $r)"; exit "$r"; }
        ;;
    debs)
        tar -C "$SRC" -cf - "${debs[@]##*/}" \
            | pi "$REMOTE own $BASE $RUN && mkdir -p $RUNDIR/payload/debs && tar -xf - -C $RUNDIR/payload/debs" \
            || fail2 "deb upload failed"
        ;;
    smoke)
        pi "$REMOTE own $BASE $RUN && mkdir -p $RUNDIR/payload/smoke && tar -xzf - -C $RUNDIR/payload/smoke" \
            <"$SRC" || fail2 "smoke upload failed"
        ;;
esac

# ---------------------------------------------------- package gate (agora)
say "artifact gate"
if [ "$MODE" = smoke ]; then
    pi "$REMOTE smokecheck $BASE $RUN $BUILD_ID $EXTRA_NEED" </dev/null
else
    pi "$REMOTE pkgcheck $BASE $RUN $BUILD_ID $EXTRA_NEED" </dev/null
fi
r=$?
case "$r" in 0) ;; 1) err "REFUSED before install"; exit 1 ;; *) exit 2 ;; esac

# ----------------------------------------------------- install + validate
say "install + validate (root)"
runmode=debs; [ "$MODE" = smoke ] && runmode=smoke
root "setsid -w $REMOTE run $BASE $RUN $runmode $BUILD_ID" </dev/null
vr=$?
echo "runner rc $vr"

# ----------------------------------------------------------- collect
pi "tar -C $RUNDIR/diag -cf - report.json evidence.json codecs.txt" </dev/null \
    | tar -xf - -C "$OUT"
cr=("${PIPESTATUS[@]}")
if [ "${cr[0]}" -ne 0 ] || [ "${cr[1]}" -ne 0 ] || [ ! -s "$OUT/evidence.json" ]; then
    err "could not collect this run's report/evidence from the Pi (ssh tar ${cr[0]}, local tar ${cr[1]})"
    [ "$vr" -eq 1 ] && exit 1
    exit 2
fi
say "result"
"$PY" - "$(lp "$OUT/evidence.json")" "$RUN" "$vr" <<'PY'
import json, sys
e = json.load(open(sys.argv[1], encoding="utf-8"))
run, vr = sys.argv[2], int(sys.argv[3])
print(f"run {e.get('run_id')}  kernel {e.get('kernel')}  chromium {e.get('chromium_version')}")
for c in e.get("clips", []):
    print(f"  {str(c.get('label')):6s} {'PASS' if c.get('pass') else 'FAIL'}  "
          f"software_fallback_hits={c.get('software_fallback_hits')}  open_v4l2_nodes={c.get('open_v4l2_nodes')}")
for k, v in (e.get("build_ids") or {}).items():
    print(f"  Build ID {k}: {v}")
print(f"  expected:     {e.get('expected_build_id')}")
print(f"EVIDENCE: {e.get('verdict')}")
if e.get("run_id") != run:
    print(f"pi-validate: evidence run_id {e.get('run_id')!r} != this run {run!r}", file=sys.stderr)
    sys.exit(3)
if vr == 0 and e.get("verdict") != "PASS":
    print("pi-validate: runner said good but evidence verdict is not PASS", file=sys.stderr)
    sys.exit(3)
PY
pr=$?
if [ "$pr" -ne 0 ]; then
    err "evidence check failed (rc $pr); not reporting GOOD"
    [ "$vr" -eq 0 ] && vr=1
fi
echo "report: $OUT/report.json   evidence: $OUT/evidence.json"
REPORT_RESULT=1   # cleanup prints RESULT after the Pi confirms teardown
exit "$vr"
