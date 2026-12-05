#!/bin/bash
# Stand-in for az, for scripts/test/vm-test.sh. Handles only the calls
# scripts/vm.sh makes. State lives in $FAKE_AZ_STATE:
#   power     PowerState suffix (running, deallocated, ...)
#   sources   space-separated NSG source list
#   calls     one line per invocation (for "no write happened" checks)
# Knobs (environment):
#   FAKE_AZ_MFA=1              AADSTS50078 noise on stderr for every call
#   FAKE_AZ_READ_FAIL_N=N      the first N rule reads fail (counter in state)
#   FAKE_AZ_READ_EMPTY=1       rule reads succeed but print nothing
#   FAKE_AZ_WRITE_FAIL=1       writes fail and do not apply
#   FAKE_AZ_WRITE_RC1=1        writes apply but exit 1
#   FAKE_AZ_DRIFT_AFTER_WRITE=LIST   someone else changes the rule right after
#   FAKE_AZ_HANG_AFTER_WRITE=S       writes apply, then az takes S seconds
#   FAKE_AZ_DEALLOC_FAIL=1     deallocate does nothing
set -u
st="${FAKE_AZ_STATE:?FAKE_AZ_STATE not set}"
echo "$*" >>"$st/calls"
[ "${FAKE_AZ_MFA:-0}" = 1 ] && echo "AADSTS50078: Due to a configuration change made by your administrator ... you must use multi-factor authentication" >&2

case "$1 $2" in
    "vm get-instance-view") echo "PowerState/$(cat "$st/power")" ;;
    "vm start") echo running >"$st/power" ;;
    "vm deallocate") [ "${FAKE_AZ_DEALLOC_FAIL:-0}" = 1 ] || echo deallocated >"$st/power" ;;
    "network nsg")
        case "$3 $4" in
            "rule show")
                n="${FAKE_AZ_READ_FAIL_N:-0}"
                used="$(cat "$st/read_fails" 2>/dev/null || echo 0)"
                if [ "$used" -lt "$n" ]; then
                    echo $((used + 1)) >"$st/read_fails"
                    echo "ERROR: (fake) read failed" >&2
                    exit 1
                fi
                [ "${FAKE_AZ_READ_EMPTY:-0}" = 1 ] && exit 0
                cat "$st/sources"
                ;;
            "rule update")
                shift 4
                list=()
                while [ "$#" -gt 0 ]; do
                    if [ "$1" = --source-address-prefixes ]; then
                        shift
                        while [ "$#" -gt 0 ] && [ "${1#-}" = "$1" ]; do list+=("$1"); shift; done
                    else
                        shift
                    fi
                done
                if [ "${FAKE_AZ_WRITE_FAIL:-0}" = 1 ]; then
                    echo "ERROR: (fake) write failed" >&2; exit 1
                fi
                echo "${list[*]}" >"$st/sources"
                [ -n "${FAKE_AZ_DRIFT_AFTER_WRITE:-}" ] && echo "$FAKE_AZ_DRIFT_AFTER_WRITE" >"$st/sources"
                [ -n "${FAKE_AZ_HANG_AFTER_WRITE:-}" ] && sleep "$FAKE_AZ_HANG_AFTER_WRITE"
                [ "${FAKE_AZ_WRITE_RC1:-0}" = 1 ] && { echo "ERROR: (fake) but applied" >&2; exit 1; }
                ;;
            *) echo "fake-az: unsupported: $*" >&2; exit 99 ;;
        esac
        ;;
    *) echo "fake-az: unsupported: $*" >&2; exit 99 ;;
esac
exit 0
