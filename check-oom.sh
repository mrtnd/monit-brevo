#!/usr/bin/env bash
#
# check-oom.sh - report recent kernel OOM-killer activity.
#
# Monit's `check program` treats a non-zero exit status as failure, so this
# script exits 1 when an OOM event is found and 0 when the kernel log is
# clean. The OOM_WINDOW environment variable overrides the look-back window;
# keep it slightly longer than Monit's check interval (60s).

set -uo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

readonly WINDOW="${OOM_WINDOW:-90 seconds ago}"
readonly PATTERN='Out of memory:|Killed process|oom-kill:'

if ! command -v journalctl >/dev/null 2>&1; then
    printf 'journalctl not found; cannot check the kernel log\n'
    exit 2
fi

if journalctl -k --no-pager -q --since "$WINDOW" 2>/dev/null | grep -qE "$PATTERN"; then
    printf 'OOM activity detected in the kernel log since %s\n' "$WINDOW"
    exit 1
fi

printf 'no OOM activity since %s\n' "$WINDOW"
exit 0
