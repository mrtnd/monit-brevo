#!/usr/bin/env bash
#
# monit-brevo-alert.sh - send a Monit event by email through the Brevo
# Transactional Email API. No local MTA is required.
#
# Usage: monit-brevo-alert.sh [WARN|CRIT|OK|TEST|ALERT]
#
# Monit calls this from an `exec` action and exports MONIT_SERVICE,
# MONIT_EVENT, MONIT_HOST, MONIT_DATE and MONIT_DESCRIPTION; those values
# are included in the message when present.
#
# Configuration (root:root, mode 600): /etc/monit/brevo.env
#   BREVO_API_KEY=...
#   BREVO_SENDER_EMAIL=verified-sender@example.com
#   ALERT_RECIPIENT_EMAIL=you@example.com
#   BREVO_SENDER_NAME=optional-display-name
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

readonly CONFIG_FILE="${MONIT_BREVO_ENV:-/etc/monit/brevo.env}"
readonly LOG_FILE="${MONIT_BREVO_LOG:-/var/log/monit-brevo.log}"
readonly STATE_DIR="${MONIT_BREVO_STATE_DIR:-/run/monit-brevo-alert}"
readonly COOLDOWN="${MONIT_BREVO_COOLDOWN:-900}"
readonly API_URL="https://api.brevo.com/v3/smtp/email"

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

build_test_body() {
    cat <<EOF
This is a delivery test for monit-brevo-alert.sh on $(host_label).

If you received it, the Brevo API key, verified sender and recipient are
working. No Monit check triggered this message.
EOF
}

# ---------------------------------------------------------------- delivery

send_email() {
    local subject="$1" body="$2" severity="$3" payload tmp err http_code rc message_id detail

    payload="$(jq -nc \
        --arg sender_name "$SENDER_NAME" \
        --arg sender_email "$BREVO_SENDER_EMAIL" \
        --arg recipient "$ALERT_RECIPIENT_EMAIL" \
        --arg subject "$subject" \
        --arg body "$body" \
        '{sender:{name:$sender_name,email:$sender_email},
          to:[{email:$recipient}],
          subject:$subject,
          textContent:$body}')" \
        || { log "ERROR: jq could not build the Brevo payload"; return 1; }

    tmp="$(mktemp)" || { log "ERROR: mktemp failed"; return 1; }
    err="$(mktemp)" || { log "ERROR: mktemp failed"; rm -f "$tmp"; return 1; }

    # The API key is fed to curl through a header file on a file
    # descriptor, so it never appears in the process argument list.
    http_code="$(printf '%s' "$payload" | curl \
        -sS --max-time 20 --connect-timeout 5 \
        --retry 2 --retry-delay 2 \
        --fail-with-body \
        -o "$tmp" -w '%{http_code}' \
        -X POST "$API_URL" \
        -H @<(printf 'accept: application/json\napi-key: %s\ncontent-type: application/json\n' "$BREVO_API_KEY") \
        --data-binary @- 2>"$err")"
    rc=$?

    if (( rc != 0 )) || [[ ! "$http_code" =~ ^20[0-2]$ ]]; then
        detail="$(tr '\n' ' ' < "$err" | tr -s ' ' | cut -c1-200)"
        log "ERROR: Brevo send failed (curl=$rc http=$http_code): $(tr -d '\n' < "$tmp" | cut -c1-300) ${detail}"
        rm -f "$tmp" "$err"
        return 1
    fi

    message_id="$(jq -r '.messageId // empty' "$tmp" 2>/dev/null || true)"
    log "sent $severity for ${MONIT_SERVICE:-manual} (http=$http_code messageId=${message_id:-unknown})"
    rm -f "$tmp" "$err"
    return 0
}

# -------------------------------------------------------------------- main

load_config() {
    [[ -r "$CONFIG_FILE" ]] || die "cannot read $CONFIG_FILE"
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"

    [[ -n "${BREVO_API_KEY:-}" ]] || die "BREVO_API_KEY is empty in $CONFIG_FILE"
    [[ -n "${BREVO_SENDER_EMAIL:-}" ]] || die "BREVO_SENDER_EMAIL is empty in $CONFIG_FILE"
    [[ -n "${ALERT_RECIPIENT_EMAIL:-}" ]] || die "ALERT_RECIPIENT_EMAIL is empty in $CONFIG_FILE"

    SENDER_NAME="${BREVO_SENDER_NAME:-$(hostname -s 2>/dev/null || printf 'monit')}"
}

main() {
    local severity subject body

    severity="$(normalize_severity "${1:-ALERT}")" || exit 2
    load_config

    if ! should_send "$severity"; then
        log "suppressed $severity for ${MONIT_SERVICE:-manual} (cooldown ${COOLDOWN}s)"
        return 0
    fi

    if [[ "$severity" == TEST ]]; then
        subject="[TEST] $(host_label): monit-brevo-alert delivery test"
        body="$(build_test_body)"
    else
        subject="$(build_subject "$severity")"
        body="$(build_body "$severity")"
    fi

    send_email "$subject" "$body" "$severity" || return 1
    record_state "$severity"
    return 0
}

main "$@"
