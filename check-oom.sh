#!/usr/bin/env bash
#
# check-oom.sh - report recent kernel OOM-killer activity.
#
# Monit's `check program` treats a non-zero exit status as failure, so this
# script exits 1 when an OOM event is found and 0 when the kernel log is
# clean. Exit 2 means the journal itself could not be read, so "no OOM"
# is never reported on the basis of a failed journalctl. The OOM_WINDOW
# environment variable overrides the look-back window; keep it slightly
# longer than Monit's check interval (60s).

set -uo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

readonly WINDOW="${OOM_WINDOW:-90 seconds ago}"
readonly PATTERN='Out of memory:|Killed process|oom-kill:'

if ! command -v journalctl >/dev/null 2>&1; then
    printf 'journalctl not found; cannot check the kernel log\n'
    exit 2
fi

# Capture the journal first so a journalctl failure is distinguishable
# from a clean kernel log: piped straight into grep, both cases would
# look like "no match" and exit 0.
if ! kernel_log="$(journalctl -k --no-pager -q --since "$WINDOW" 2>/dev/null)"; then
    printf 'journalctl failed; cannot check the kernel log\n'
    exit 2
fi

if printf '%s\n' "$kernel_log" | grep -qE "$PATTERN"; then
    printf 'OOM activity detected in the kernel log since %s\n' "$WINDOW"
    exit 1
fi

printf 'no OOM activity since %s\n' "$WINDOW"
exit 0
