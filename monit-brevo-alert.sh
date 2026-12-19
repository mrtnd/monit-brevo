#!/usr/bin/env bash
#
# monit-brevo-alert.sh - send a Monit event by email through the shared
# brevo-alert delivery command. No local MTA is required.
#
# Usage: monit-brevo-alert.sh [WARN|CRIT|OK|TEST|ALERT]
#
# Monit calls this from an `exec` action and exports MONIT_SERVICE,
# MONIT_EVENT, MONIT_HOST, MONIT_DATE and MONIT_DESCRIPTION; those values
# are included in the message when present.
#
# Brevo credentials and transport live in the shared tool:
#   /usr/local/bin/brevo-alert and /etc/brevo-alert/brevo.env
# Set BREVO_ALERT_BIN to use another path to the shared command.
#
# Repeated alerts for the same Monit service/rule are coalesced: an alert
# is suppressed when the same or a lower severity was sent for that rule
# within MONIT_BREVO_COOLDOWN seconds (default 900); a higher severity is
# sent at once. Recovery ("OK") mails are only sent for a service that
# already produced a real alert during this boot, which also prevents "OK"
# mail at daemon startup. Rule states survive recovery, so a flapping check
# is damped by the cooldown instead of mailing on every flap.
#
# Exit status: 0 = sent or intentionally suppressed, 1 = send failed,
#              2 = usage/configuration error.

set -uo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

readonly ALERT_BIN="${BREVO_ALERT_BIN:-brevo-alert}"
readonly LOG_FILE="${MONIT_BREVO_LOG:-/var/log/monit-brevo.log}"
readonly STATE_DIR="${MONIT_BREVO_STATE_DIR:-/run/monit-brevo-alert}"
readonly COOLDOWN="${MONIT_BREVO_COOLDOWN:-900}"

# ------------------------------------------------------------------ logging

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$$] $*"
    printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    logger -t monit-brevo-alert -- "$*" 2>/dev/null || true
}

die() {
    printf 'monit-brevo-alert: %s\n' "$*" >&2
    log "ERROR: $*"
    exit 2
}

# ------------------------------------------------------------------ helpers

normalize_severity() {
    local value="${1^^}"
    case "$value" in
        WARN|CRIT|OK|TEST|ALERT) printf '%s' "$value" ;;
        *) die "invalid severity '$1' (expected WARN, CRIT, OK, TEST or ALERT)" ;;
    esac
}

severity_rank() {
    case "$1" in
        OK)          printf '0' ;;
        WARN|ALERT)  printf '1' ;;
        CRIT)        printf '2' ;;
        TEST)        printf '3' ;;
        *)           printf '0' ;;
    esac
}

sanitize_state_key() {
    printf '%s' "${1:-manual}" | tr -c 'A-Za-z0-9_.-' '_'
}

# Monit's MONIT_DESCRIPTION names the failed test and includes changing
# measurements. Strip numbers so alerts from the same rule share one
# cooldown state, while distinct rules (e.g. CPU vs memory) do not
# suppress each other.
rule_key() {
    local description
    description="$(printf '%s' "${MONIT_DESCRIPTION:-}" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -s '[:space:]' ' ' \
        | sed -E 's/[0-9]+([.,][0-9]+)?/#/g')"
    printf '%s' "$description" | cksum | awk '{print $1}'
}

state_path() {
    printf '%s/%s' "$STATE_DIR" "$(sanitize_state_key "$1")"
}

rule_state_path() {
    printf '%s/%s.rule.%s' "$STATE_DIR" \
        "$(sanitize_state_key "${MONIT_SERVICE:-manual}")" \
        "$(rule_key)"
}

read_state_file() {
    local file="$1"
    [[ -r "$file" ]] && cat "$file"
}

previous_state() {
    read_state_file "$(state_path "$1")"
}

previous_rule_state() {
    read_state_file "$(rule_state_path)"
}

# Decide whether this event is worth an email.
should_send() {
    local severity="$1" previous last_ts="" last_sev="" now

    [[ "$severity" == TEST ]] && return 0

    mkdir -p "$STATE_DIR" 2>/dev/null || die "cannot create $STATE_DIR"
    chmod 700 "$STATE_DIR" 2>/dev/null || true
    now="$(date +%s)"

    # A recovery is only meaningful if this service alerted earlier. This
    # also suppresses the transition to "healthy" that Monit reports when
    # it starts, and recoveries of conditions that never crossed a limit.
    if [[ "$severity" == OK ]]; then
        if previous="$(previous_state "${MONIT_SERVICE:-manual}")"; then
            read -r last_ts last_sev <<< "$previous" || true
        fi
        [[ -n "$last_sev" && "$last_sev" != "OK" ]] && return 0
        return 1
    fi

    if previous="$(previous_rule_state)"; then
        read -r last_ts last_sev <<< "$previous" || true
    fi

    if [[ -n "$last_ts" && -n "$last_sev" ]] && (( now - last_ts < COOLDOWN )); then
        if (( $(severity_rank "$severity") <= $(severity_rank "$last_sev") )); then
            return 1
        fi
    fi

    return 0
}

record_state() {
    local severity="$1" now service_file rule_file
    [[ "$severity" == TEST ]] && return 0
    now="$(date +%s)"
    service_file="$(state_path "${MONIT_SERVICE:-manual}")"
    printf '%s %s\n' "$now" "$severity" > "$service_file"
    chmod 600 "$service_file" 2>/dev/null || true
    if [[ "$severity" != OK ]]; then
        rule_file="$(rule_state_path)"
        printf '%s %s\n' "$now" "$severity" > "$rule_file"
        chmod 600 "$rule_file" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------- message

host_label() {
    printf '%s' "${MONIT_HOST:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'host')}"
}

build_subject() {
    local severity="$1" host service description short

    host="$(host_label)"
    service="${MONIT_SERVICE:-manual}"
    description="${MONIT_DESCRIPTION:-no description supplied}"
    short="${description%%$'\n'*}"
    (( ${#short} > 90 )) && short="${short:0:87}..."

    printf '[%s] %s: %s - %s' "$severity" "$host" "$service" "$short"
}

build_body() {
    local severity="$1"

    cat <<EOF
Monit event on $(host_label)

Severity    : $severity
Service     : ${MONIT_SERVICE:-manual}
Event       : ${MONIT_EVENT:-manual run}
Date        : ${MONIT_DATE:-$(date -Is)}
Description : ${MONIT_DESCRIPTION:-none}

--
Sent by monit-brevo-alert.sh
EOF
}

# ---------------------------------------------------------------- delivery

send_email() {
    local subject="$1" body="$2" severity="$3" rc

    printf '%s\n' "$body" | "$ALERT_BIN" --subject "$subject"
    rc=$?
    if (( rc != 0 )); then
        log "ERROR: $ALERT_BIN failed for ${MONIT_SERVICE:-manual} (rc=$rc)"
        return "$rc"
    fi

    log "sent $severity for ${MONIT_SERVICE:-manual} via $ALERT_BIN"
    return 0
}

# -------------------------------------------------------------------- main

main() {
    local severity subject body rc

    severity="$(normalize_severity "${1:-ALERT}")" || exit 2

    if ! command -v "$ALERT_BIN" >/dev/null 2>&1; then
        log "ERROR: shared delivery command '$ALERT_BIN' not found"
        return 2
    fi

    if [[ "$severity" == TEST ]]; then
        "$ALERT_BIN" --test
        rc=$?
        if (( rc != 0 )); then
            log "ERROR: brevo-alert test failed (rc=$rc)"
        else
            log "test message sent via $ALERT_BIN"
        fi
        return "$rc"
    fi

    if ! should_send "$severity"; then
        log "suppressed $severity for ${MONIT_SERVICE:-manual} (cooldown ${COOLDOWN}s)"
        return 0
    fi

    subject="$(build_subject "$severity")"
    body="$(build_body "$severity")"

    send_email "$subject" "$body" "$severity"
    rc=$?
    (( rc == 0 )) || return "$rc"
    record_state "$severity"
    return 0
}

main "$@"
