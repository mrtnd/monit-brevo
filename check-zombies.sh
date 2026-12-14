#!/usr/bin/env bash
#
# check-zombies.sh - count zombie processes.
#
# Monit has no zombie metric, so this helper is run through `check program`.
# It exits 1 when the count exceeds ZOMBIE_THRESHOLD (default 10), which is
# what makes the Monit rule fire.

set -uo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

readonly THRESHOLD="${ZOMBIE_THRESHOLD:-10}"

count="$(ps -eo stat= | awk '$1 ~ /^Z/ { n++ } END { print n + 0 }')"

if (( count > THRESHOLD )); then
    printf 'zombies=%d exceeds threshold=%d\n' "$count" "$THRESHOLD"
    exit 1
fi

printf 'zombies=%d threshold=%d\n' "$count" "$THRESHOLD"
exit 0
