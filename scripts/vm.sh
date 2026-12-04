#!/bin/bash
# Build-VM lifecycle from the laptop: NSG access, start, stop, and waiting on
# a detached build. One operator, one VM; see the chromium-arm-builder skill.
#
# Usage:
#   scripts/vm.sh status
#   scripts/vm.sh up [--cidr PREFIX]
#   scripts/vm.sh down [--force]
#   scripts/vm.sh wait [--run RUN] ROOT
#
# up      Make sure SSH is allowed from here, start the VM, wait for SSH.
#         If this machine's public IP (or --cidr PREFIX, e.g. for the MS VPN's
#         rotating egress) is already inside the AllowSSHFromMe sources,
#         nothing is written. Otherwise the rule's current sources are saved
#         to the state file *before* the change, then the prefix is appended.
#         A failure or interrupt after that rolls back this invocation's
#         change only. --cidr refuses anything that amounts to "any" (/0,
#         *, Internet, Any).
# down    Refuse while a build container runs or a vm-run.sh launch lock is
#         held on any ROOT under ~ on the VM (--force skips only this check,
#         and also skips it when the VM can't be reached). Then restore the
#         NSG sources saved by `up` -- only if the rule still holds what this
#         tool wrote; anything else is drift and is reported, never
#         overwritten (--force does not change that). Deallocates the VM even
#         when the NSG step failed, but then exits 1.
# status  Read-only: power state, NSG sources, this machine's IP, saved state,
#         and running build containers when the VM is reachable.
# wait    Follow a run started with `scripts/vm-run.sh --detach ROOT SUB` on
#         the VM. Pass the `run: RUN` id that --detach printed; without
#         --run, the VM's latest run on ROOT is bound once and kept across
#         reconnects (if the first connection drops before that, wait fails
#         rather than guess). Exits with the run's own exit code (lost run
#         3, unknown run 4, unbound/transport give-up 5). From PowerShell:
#           bash scripts/vm.sh wait --run RUN '~/chromium156-79'
#
# Environment (defaults in brackets):
#   VM_SUB [9e09ebcd-8a09-4696-86c5-6385299f1113]  VM_RG [agoragw-cms-dev-rg]
#   VM_NAME [chromium-builder-arm]  VM_NSG [chromium-builder-arm-nsg]
#   VM_RULE [AllowSSHFromMe]  VM_HOST [azureuser@20.245.125.168]
#   VM_REPO [~/chromium-rpi-hevc, the checkout on the VM used by `wait`]
#   VM_SSH_TIMEOUT [300]  WAIT_GIVE_UP [1800 s of failed reconnects]
#   CRH_STATE_DIR [~/.local/state/chromium-rpi-hevc]
#   AZ [az]  CRH_SSH [ssh; Windows OpenSSH when Git's ssh is unusable]
#   MYIP_URL [https://api.ipify.org]
#
# Exit: 0 ok, 1 failed or refused, 2 usage.
set -uo pipefail

VM_SUB="${VM_SUB:-9e09ebcd-8a09-4696-86c5-6385299f1113}"
VM_RG="${VM_RG:-agoragw-cms-dev-rg}"
VM_NAME="${VM_NAME:-chromium-builder-arm}"
VM_NSG="${VM_NSG:-chromium-builder-arm-nsg}"
VM_RULE="${VM_RULE:-AllowSSHFromMe}"
VM_HOST="${VM_HOST:-azureuser@20.245.125.168}"
VM_REPO="${VM_REPO:-~/chromium-rpi-hevc}"
VM_SSH_TIMEOUT="${VM_SSH_TIMEOUT:-300}"
WAIT_GIVE_UP="${WAIT_GIVE_UP:-1800}"
STATE_DIR="${CRH_STATE_DIR:-$HOME/.local/state/chromium-rpi-hevc}"
AZ="${AZ:-az}"
MYIP_URL="${MYIP_URL:-https://api.ipify.org}"
NSG_RETRY_SLEEP="${NSG_RETRY_SLEEP:-10}"
WAIT_RETRY_SLEEP="${WAIT_RETRY_SLEEP:-15}"
export MSYS_NO_PATHCONV=1

STATE="$STATE_DIR/nsg-$VM_SUB-$VM_RG-$VM_NSG-$VM_RULE.state"
LOCK="$STATE_DIR/vm.lock"

say() { printf '%s\n' "$*"; }
err() { printf 'vm.sh: %s\n' "$*" >&2; }
usage() { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }

pick_ssh() {
    if [ -n "${CRH_SSH:-}" ]; then SSH="$CRH_SSH"; return; fi
    if command -v ssh >/dev/null 2>&1 && ssh -V >/dev/null 2>&1; then
        SSH=ssh
    elif [ -x /c/Windows/System32/OpenSSH/ssh.exe ]; then
        SSH=/c/Windows/System32/OpenSSH/ssh.exe
    else
        err "no working ssh"; exit 1
    fi
}

# ------------------------------------------------------------------ lock
lock() {
    mkdir -p "$STATE_DIR"
    local tries=0 pid
    while ! mkdir "$LOCK" 2>/dev/null; do
        pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            err "another vm.sh is running (pid $pid)"; exit 1
        fi
        tries=$((tries + 1))
        [ "$tries" -le 3 ] || { err "cannot take $LOCK"; exit 1; }
        # A lock without a live pid is stale (crash, or a racing mkdir that
        # has not written its pid yet -- hence the short grace period).
        sleep 1
        pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
        if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
            say "taking over stale lock${pid:+ (pid $pid)}"
            rm -rf "$LOCK"
        fi
    done
    echo "$$" >"$LOCK/pid"
    LOCKED=1
}
unlock() { if [ "${LOCKED:-0}" = 1 ]; then rm -rf "$LOCK"; LOCKED=0; fi; }

# ------------------------------------------------------------------ azure
az_q() { "$AZ" "$@" --subscription "$VM_SUB" 2>"$STATE_DIR/az.err"; }

power_state() {
    local s
    s="$(az_q vm get-instance-view -g "$VM_RG" -n "$VM_NAME" \
        --query "instanceView.statuses[?starts_with(code,'PowerState/')].code | [0]" -o tsv)" || true
    s="$(printf '%s' "$s" | tr -d '\r')"
    case "$s" in PowerState/*) printf '%s\n' "${s#PowerState/}" ;; *) return 1 ;; esac
}

# The rule's sources as one space-separated, order-preserving list. Retries;
# an empty or failed read is an error, never "no sources".
read_sources() {
    local i out
    for i in 1 2 3; do
        out="$(az_q network nsg rule show -g "$VM_RG" --nsg-name "$VM_NSG" -n "$VM_RULE" \
            --query "join(' ', sourceAddressPrefixes || [sourceAddressPrefix])" -o tsv)" || out=""
        out="$(printf '%s' "$out" | tr -d '\r' | xargs)"
        if [ -n "$out" ] && [ "$out" != None ] && [ "$out" != null ]; then
            printf '%s\n' "$out"; return 0
        fi
        [ "$i" -lt 3 ] && sleep "$NSG_RETRY_SLEEP"
    done
    err "cannot read NSG rule $VM_NSG/$VM_RULE: $(tail -n 3 "$STATE_DIR/az.err" 2>/dev/null | tr '\n' ' ')"
    return 1
}

# Write a list. az's exit status is ignored on purpose (MFA warnings, writes
# that land despite an error); the caller always reads back.
write_sources() {
    local -a list
    read -ra list <<<"$1"
    az_q network nsg rule update -g "$VM_RG" --nsg-name "$VM_NSG" -n "$VM_RULE" \
        --source-address-prefixes "${list[@]}" -o none || true
}

same() { [ "$(tr ' ' '\n' <<<"$1" | sort -u | xargs)" = "$(tr ' ' '\n' <<<"$2" | sort -u | xargs)" ]; }

# Write LIST and confirm by read-back (up to 3 reads). 0 = live equals LIST.
write_verify() {
    local want="$1" live i
    write_sources "$want"
    for i in 1 2 3; do
        live="$(read_sources)" || return 1
        same "$live" "$want" && return 0
        [ "$i" -lt 3 ] && sleep "$NSG_RETRY_SLEEP"
    done
    LAST_LIVE="$live"
    return 1
}

# ------------------------------------------------------------------ CIDR
ip2int() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}
int2ip() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }
valid_ip() {
    local o
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do [ "$((10#$o))" -le 255 ] || return 1; done
}

# Normalise a prefix to network/len. Rejects anything meaning "any source".
norm_cidr() {
    local p="$1" ip len
    case "$p" in '*'|Any|any|Internet|internet|0.0.0.0/0|::/0) err "refusing --cidr $p: that allows any source"; return 1 ;; esac
    if [[ "$p" == */* ]]; then ip="${p%/*}"; len="${p#*/}"; else ip="$p"; len=32; fi
    valid_ip "$ip" || { err "not an IPv4 address: $ip"; return 1; }
    [[ "$len" =~ ^[0-9]{1,2}$ ]] && [ "$len" -le 32 ] || { err "bad prefix length: $len"; return 1; }
    [ "$len" -ge 1 ] || { err "refusing --cidr $p: /0 allows any source"; return 1; }
    local mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    echo "$(int2ip $(( $(ip2int "$ip") & mask )))/$len"
}

# Is prefix NEED (net/len) inside any source in LIST?
covered() {
    local need="$1" s net len nnet nlen mask
    local -a list
    read -ra list <<<"$2"
    nnet="$(ip2int "${need%/*}")"; nlen="${need#*/}"
    for s in "${list[@]}"; do
        case "$s" in '*'|Any|Internet|0.0.0.0/0) return 0 ;; esac
        if [[ "$s" == */* ]]; then net="${s%/*}"; len="${s#*/}"; else net="$s"; len=32; fi
        valid_ip "$net" && [[ "$len" =~ ^[0-9]+$ ]] || continue
        [ "$len" -le "$nlen" ] || continue
        mask=$(( len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
        [ $(( nnet & mask )) -eq $(( $(ip2int "$net") & mask )) ] && return 0
    done
    return 1
}

my_prefix() {
    local ip
    ip="$(curl -fsS --max-time 15 "$MYIP_URL" | tr -d '\r\n ')" || true
    valid_ip "$ip" || { err "cannot determine this machine's public IP from $MYIP_URL (use --cidr)"; return 1; }
    echo "$ip/32"
}

# ------------------------------------------------------------------ state
# key=value lines. original = sources before this tool's first widening;
# intended = what the latest widening wrote; prior = the widening before
# that (also ours), so a rollback of a second `up` keeps the first one.
state_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -n 1; }
state_write() { # original intended prior
    local tmp="$STATE.tmp"
    {
        echo "sub=$VM_SUB"; echo "rg=$VM_RG"; echo "nsg=$VM_NSG"; echo "rule=$VM_RULE"
        echo "original=$1"; echo "intended=$2"; echo "prior=$3"
        echo "saved_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >"$tmp" && mv -f "$tmp" "$STATE"
}
state_check_binding() {
    [ -f "$STATE" ] || return 0
    if [ "$(state_get sub)" != "$VM_SUB" ] || [ "$(state_get rg)" != "$VM_RG" ] \
        || [ "$(state_get nsg)" != "$VM_NSG" ] || [ "$(state_get rule)" != "$VM_RULE" ]; then
        err "state file $STATE does not match this target; refusing"; exit 1
    fi
}
show_state() {
    say "  original: $(state_get original)"
    say "  intended: $(state_get intended)"
    [ -n "$(state_get prior)" ] && say "  prior:    $(state_get prior)"
    say "  saved at: $(state_get saved_at)"
}

# ------------------------------------------------------------------ up
ROLLBACK_ARMED=0
UP_BEFORE="" UP_INTENDED=""
rollback() {
    [ "$ROLLBACK_ARMED" = 1 ] || return 0
    ROLLBACK_ARMED=0
    say "rolling back this invocation's NSG change"
    local live orig
    orig="$(state_get original)"
    if ! live="$(read_sources)"; then
        err "cannot read the rule; state kept in $STATE for a later 'vm.sh down'"
        return 1
    fi
    if same "$live" "$UP_BEFORE"; then
        say "the change never landed; nothing to undo"
    elif same "$live" "$UP_INTENDED"; then
        if ! write_verify "$UP_BEFORE"; then
            err "rollback did not verify (live: ${LAST_LIVE:-?}); state kept in $STATE"
            return 1
        fi
        say "restored: $UP_BEFORE"
    else
        err "rule drifted while up was running (live: $live); not touching it; state kept"
        return 1
    fi
    if same "$UP_BEFORE" "$orig"; then
        rm -f "$STATE"
    else
        state_write "$orig" "$UP_BEFORE" ""
    fi
}

on_exit() {
    local rc=$?
    if [ "$ROLLBACK_ARMED" = 1 ]; then
        rollback || true
        [ "$rc" -eq 0 ] && rc=1
    fi
    unlock
    exit "$rc"
}

cmd_up() {
    local cidr=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cidr) [ "$#" -ge 2 ] || usage; cidr="$2"; shift 2 ;;
            *) usage ;;
        esac
    done
    local need
    if [ -n "$cidr" ]; then
        need="$(norm_cidr "$cidr")" || exit 2
        local len="${need#*/}"
        [ "$len" -lt 16 ] && say "warning: $need is a wide range"
    fi
    lock
    trap on_exit EXIT
    trap 'exit 130' INT TERM HUP
    state_check_binding
    if [ -z "$cidr" ]; then need="$(my_prefix)" || exit 1; fi

    local live
    live="$(read_sources)" || exit 1
    say "NSG $VM_NSG/$VM_RULE sources: $live"

    if [ -f "$STATE" ]; then
        local orig intended prior
        orig="$(state_get original)"; intended="$(state_get intended)"; prior="$(state_get prior)"
        if same "$live" "$orig"; then
            say "saved state is already restored on the rule; discarding it"
            rm -f "$STATE"
        elif ! same "$live" "$intended" && ! { [ -n "$prior" ] && same "$live" "$prior"; }; then
            err "the rule has drifted from what this tool wrote; not touching it"
            show_state >&2
            err "live:     $live"
            err "fix the rule by hand, then remove $STATE"
            exit 1
        fi
    fi

    if covered "$need" "$live"; then
        say "$need is already allowed; no NSG change"
    else
        local want="$live $need" orig
        if [ -f "$STATE" ]; then
            orig="$(state_get original)"
            state_write "$orig" "$want" "$live"
        else
            orig="$live"
            state_write "$orig" "$want" ""
        fi
        UP_BEFORE="$live"; UP_INTENDED="$want"; ROLLBACK_ARMED=1
        say "saved original sources to $STATE"
        say "adding $need"
        if ! write_verify "$want"; then
            err "NSG write did not verify (live: ${LAST_LIVE:-unreadable})"
            exit 1
        fi
        say "NSG sources now: $want"
    fi

    local ps
    ps="$(power_state)" || { err "cannot read VM power state"; exit 1; }
    say "VM $VM_NAME: $ps"
    if [ "$ps" != running ]; then
        say "starting $VM_NAME ..."
        az_q vm start -g "$VM_RG" -n "$VM_NAME" -o none || true
        ps="$(power_state)" || true
        [ "$ps" = running ] || { err "VM did not start (state: ${ps:-unknown})"; exit 1; }
    fi

    pick_ssh
    say "waiting for SSH on $VM_HOST (up to ${VM_SSH_TIMEOUT}s) ..."
    local deadline=$(( $(date +%s) + VM_SSH_TIMEOUT ))
    until "$SSH" -o BatchMode=yes -o ConnectTimeout=10 "$VM_HOST" true </dev/null >/dev/null 2>&1; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            err "SSH to $VM_HOST did not come up; if you are on a VPN, retry with --cidr"
            exit 1
        fi
        sleep 5
    done
    ROLLBACK_ARMED=0
    say "VM up: ssh $VM_HOST"
}

# ------------------------------------------------------------------ down
# Runs on the VM via `bash -s`: anything that means a build is running or
# about to start, on any ROOT under ~. Prints one line per finding.
# shellcheck disable=SC2016
GUARD_SCRIPT='
docker ps --filter label=chromium-rpi-hevc.root --format "container {{.ID}} {{.Label \"chromium-rpi-hevc.root\"}} up {{.RunningFor}}" 2>/dev/null
find "$HOME" -maxdepth 4 -type d -name .vm-run 2>/dev/null | while read -r base; do
    if [ -e "$base/launch.lock" ] && ! flock -n "$base/launch.lock" true 2>/dev/null; then
        echo "launch lock held: $base/launch.lock"
    fi
    for d in "$base"/*/; do
        d="${d%/}"; run="$(basename "$d")"
        [ -e "$d/rc" ] || [ ! -s "$d/pid" ] && continue
        pid="$(cat "$d/pid")"
        [ -r "/proc/$pid/cmdline" ] && tr "\0" " " <"/proc/$pid/cmdline" | grep -q "vm-run-wrapper $run " \
            && echo "unfinished run: $d (pid $pid)"
    done
done
echo GUARD-DONE
'

cmd_down() {
    local force=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --force) force=1; shift ;;
            *) usage ;;
        esac
    done
    lock
    trap on_exit EXIT
    trap 'exit 130' INT TERM HUP
    state_check_binding

    local ps
    ps="$(power_state)" || { err "cannot read VM power state"; exit 1; }
    say "VM $VM_NAME: $ps"
    if [ "$ps" != deallocated ] && [ "$ps" != stopped ] && [ "$ps" != deallocating ]; then
        pick_ssh
        local out
        out="$("$SSH" -o BatchMode=yes -o ConnectTimeout=15 "$VM_HOST" 'bash -s' <<<"$GUARD_SCRIPT" 2>/dev/null | tr -d '\r')"
        if ! grep -qx GUARD-DONE <<<"$out"; then
            if [ "$force" = 1 ]; then
                say "cannot check the VM for running builds; --force: continuing"
            else
                err "cannot reach $VM_HOST to check for running builds; refusing (use --force)"
                exit 1
            fi
        elif grep -vx GUARD-DONE <<<"$out" | grep -q .; then
            say "the VM is busy:"
            grep -vx GUARD-DONE <<<"$out" | sed 's/^/  /'
            if [ "$force" = 1 ]; then
                say "--force: stopping anyway"
            else
                err "refusing to stop it (use --force)"
                exit 1
            fi
        else
            say "no build container or launch on the VM"
        fi
    fi

    local nsg_rc=0
    if [ ! -f "$STATE" ]; then
        say "no NSG change recorded by vm.sh; leaving $VM_RULE alone"
    else
        local orig intended prior live
        orig="$(state_get original)"; intended="$(state_get intended)"; prior="$(state_get prior)"
        if ! live="$(read_sources)"; then
            nsg_rc=1
        elif same "$live" "$orig"; then
            say "NSG already at the saved sources; discarding state"
            rm -f "$STATE"
        elif same "$live" "$intended" || { [ -n "$prior" ] && same "$live" "$prior"; }; then
            say "restoring NSG sources: $orig"
            if write_verify "$orig"; then
                rm -f "$STATE"
                say "NSG restored"
            else
                err "restore did not verify (live: ${LAST_LIVE:-unreadable}); state kept in $STATE"
                nsg_rc=1
            fi
        else
            err "the rule has drifted from what this tool wrote; not touching it"
            show_state >&2
            err "live:     $live"
            nsg_rc=1
        fi
    fi

    if [ "$ps" = deallocated ]; then
        say "VM already deallocated"
    else
        say "deallocating $VM_NAME ..."
        az_q vm deallocate -g "$VM_RG" -n "$VM_NAME" -o none || true
        ps="$(power_state)" || true
        if [ "$ps" != deallocated ]; then
            err "VM is not deallocated (state: ${ps:-unknown})"
            exit 1
        fi
        say "VM deallocated"
    fi
    exit "$nsg_rc"
}

# ------------------------------------------------------------------ status
cmd_status() {
    [ "$#" -eq 0 ] || usage
    mkdir -p "$STATE_DIR"
    local ps live ip
    ps="$(power_state)" || ps="unknown ($(tail -n 1 "$STATE_DIR/az.err" 2>/dev/null))"
    say "VM $VM_NAME: $ps"
    live="$(read_sources)" || live="unreadable"
    say "NSG $VM_NSG/$VM_RULE sources: $live"
    if ip="$(my_prefix 2>/dev/null)"; then
        if covered "$ip" "$live"; then say "this machine: $ip (allowed)"; else say "this machine: $ip (NOT allowed)"; fi
    fi
    if [ -f "$STATE" ]; then
        say "saved NSG state: $STATE"
        show_state
    else
        say "saved NSG state: none"
    fi
    if [ "$ps" = running ]; then
        pick_ssh
        local out
        if out="$("$SSH" -o BatchMode=yes -o ConnectTimeout=10 "$VM_HOST" 'bash -s' <<<"$GUARD_SCRIPT" 2>/dev/null | tr -d '\r')" \
            && grep -qx GUARD-DONE <<<"$out"; then
            grep -vx GUARD-DONE <<<"$out" | sed 's/^/  /' | grep . || say "  no build container or launch"
        else
            say "  VM not reachable over SSH"
        fi
    fi
}

# ------------------------------------------------------------------ wait
# A literal ~/x (as typed in PowerShell with single quotes) is expanded on
# the VM; anything else is quoted verbatim.
remote_path() {
    # shellcheck disable=SC2016,SC2088  # literal ~ and $HOME are for the VM's shell
    case "$1" in
        '~') printf '"$HOME"' ;;
        '~/'*) printf '"$HOME"/%q' "${1#\~/}" ;;
        *) printf '%q' "$1" ;;
    esac
}

cmd_wait() {
    local run=""
    while [ "$#" -gt 1 ]; do
        case "$1" in
            --run) run="$2"; shift 2 ;;
            *) usage ;;
        esac
    done
    [ "$#" -eq 1 ] || usage
    [ -z "$run" ] || [[ "$run" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { err "bad run id: $run"; exit 2; }
    pick_ssh
    local root_q repo_q
    root_q="$(remote_path "$1")"
    repo_q="$(remote_path "$VM_REPO")"
    local tmp fail_since="" bound="$run"
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    while :; do
        local cmd="cd $repo_q && scripts/vm-run.sh --wait --heartbeat 60"
        [ -n "$bound" ] && cmd+=" --run $bound"
        cmd+=" $root_q"
        "$SSH" -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
            "$VM_HOST" "$cmd" </dev/null 2>&1 | tr -d '\r' | tee "$tmp"
        local rcs=("${PIPESTATUS[@]}")
        if [ -z "$bound" ]; then
            bound="$(sed -n 's/^waiting on run: \([A-Za-z0-9._-]*\)$/\1/p' "$tmp" | head -n 1)"
        fi
        local frame
        frame="$(grep -E '^@@VMRUN run=[^ ]+ status=[a-z]+ rc=[0-9]+@@$' "$tmp" | tail -n 1)"
        if [ -n "$frame" ]; then
            local f_run f_status f_rc
            f_run="$(sed 's/^@@VMRUN run=\([^ ]*\) .*/\1/' <<<"$frame")"
            f_status="$(sed 's/.* status=\([a-z]*\) .*/\1/' <<<"$frame")"
            f_rc="$(sed 's/.* rc=\([0-9]*\)@@$/\1/' <<<"$frame")"
            if [ "$f_run" = "$bound" ] || { [ -z "$bound" ] && [ "$f_status" = missing ]; }; then
                say "vm.sh wait: run ${bound:-?} $f_status, rc $f_rc"
                exit "$f_rc"
            fi
            err "ignoring a result frame for another run ($f_run)"
        fi
        if [ -z "$bound" ]; then
            err "connection lost before the run was bound (ssh rc ${rcs[0]}); rerun with --run <id printed by --detach>"
            exit 5
        fi
        : "${fail_since:=$(date +%s)}"
        if [ $(( $(date +%s) - fail_since )) -ge "$WAIT_GIVE_UP" ]; then
            err "giving up after ${WAIT_GIVE_UP}s without a result for $bound (ssh rc ${rcs[0]})"
            exit 5
        fi
        # Any output since the last failure means the link works; restart
        # the give-up window from now.
        grep -q . "$tmp" && fail_since="$(date +%s)"
        err "connection lost (ssh rc ${rcs[0]}); reconnecting to run $bound in ${WAIT_RETRY_SLEEP}s"
        sleep "$WAIT_RETRY_SLEEP"
    done
}

case "${1:-}" in
    up) shift; cmd_up "$@" ;;
    down) shift; cmd_down "$@" ;;
    status) shift; cmd_status "$@" ;;
    wait) shift; cmd_wait "$@" ;;
    *) usage ;;
esac
