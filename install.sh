#!/usr/bin/env bash
#
# install.sh - install Monit checks that deliver alerts through brevo-alert.
#
# Usage:
#   sudo ./install.sh [--dry-run] [--skip-test]
#
# Prerequisite: the shared brevo-alert command must already be installed and
# configured (https://github.com/mrtnd/brevo-alert). Brevo credentials live
# only in /etc/brevo-alert/brevo.env; this repo does not install or own them.
#
# Idempotent: re-running updates the installed files and regenerates the
# Monit configuration. The one-time Monit test email is skipped with
# --skip-test. --dry-run only prints the planned actions.

set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
SKIP_TEST=0
BREVO_ALERT="${BREVO_ALERT_BIN:-/usr/local/bin/brevo-alert}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-test]

  --dry-run    show what would be installed and configured
  --skip-test  do not send the Monit test email through brevo-alert

Requires brevo-alert (https://github.com/mrtnd/brevo-alert) with credentials
in /etc/brevo-alert/brevo.env.
EOF
}

die() {
    printf 'install: %s\n' "$*" >&2
    exit 1
}

note() {
    printf 'install: %s\n' "$*"
}

parse_args() {
    while (( $# )); do
        case "$1" in
            --dry-run)   DRY_RUN=1 ;;
            --skip-test) SKIP_TEST=1 ;;
            -h|--help)   usage; exit 0 ;;
            *)           usage >&2; exit 2 ;;
        esac
        shift
    done
}

run() {
    if (( DRY_RUN )); then
        printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
    else
        "$@"
    fi
}

require_root() {
    if (( ! DRY_RUN )); then
        (( EUID == 0 )) || die "must be run as root (use sudo)"
    fi
}

check_platform() {
    [[ -r /etc/debian_version ]] || die "this script targets Debian"
    note "host $(hostname -s) - Debian $(cat /etc/debian_version)"
}

check_brevo_alert() {
    if [[ ! -x "$BREVO_ALERT" ]]; then
        die "shared delivery command not found at $BREVO_ALERT; install and configure https://github.com/mrtnd/brevo-alert first (or set BREVO_ALERT_BIN for a test path)"
    fi
}

install_packages() {
    export DEBIAN_FRONTEND=noninteractive

    # --no-install-recommends is required: the monit package recommends an
    # MTA (default-mta | postfix | mail-transport-agent), which this setup
    # deliberately does not use.
    run apt-get update -qq
    run apt-get install -y --no-install-recommends monit curl jq ca-certificates

    local version
    version="$(monit -V | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -n1)"
    if [[ -n "$version" ]] && ! dpkg --compare-versions "$version" ge 5.27; then
        die "monit $version is too old; CPU usage (user/system/wait) needs 5.27+"
    fi
}

warn_about_mta() {
    local pkg
    for pkg in postfix exim4 exim4-base exim4-daemon-light exim4-daemon-heavy \
        sendmail sendmail-bin msmtp msmtp-mta opensmtpd dma nullmailer esmtp-run; do
        if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q '^install ok installed'; then
            note "warning: $pkg is installed (not needed by this setup)"
        fi
    done
}

install_files() {
    run install -m 700 -o root -g root "$HERE/monit-brevo-alert.sh" /usr/local/bin/monit-brevo-alert.sh
    run install -m 700 -o root -g root "$HERE/check-oom.sh" /usr/local/bin/check-oom.sh
    run install -m 700 -o root -g root "$HERE/check-zombies.sh" /usr/local/bin/check-zombies.sh
    run install -m 700 -o root -g root "$HERE/monit-configure" /usr/local/sbin/monit-configure
    run install -m 644 -o root -g root "$HERE/logrotate-monit-brevo" /etc/logrotate.d/monit-brevo
    if [[ -e /var/log/monit-brevo.log ]]; then
        run chmod 600 /var/log/monit-brevo.log
    fi
}

print_plan() {
    cat <<EOF

Planned actions (dry run):
  1. apt-get install --no-install-recommends monit curl jq ca-certificates
  2. use shared delivery command $BREVO_ALERT (credentials in /etc/brevo-alert/brevo.env)
  3. install /usr/local/bin/{monit-brevo-alert,check-oom,check-zombies}.sh (700 root:root)
  4. install /usr/local/sbin/monit-configure (700 root:root)
  5. generate /etc/monit/conf.d/{core-system,filesystems,extra-checks}
  6. set "set daemon 60" in /etc/monit/monitrc, disable set mailserver/set alert
  7. install systemd drop-in (ProtectHome=read-only) so /home checks see the real mount, not the masking tmpfs
  8. monit -t && systemctl daemon-reload && systemctl restart monit
  9. send one test through monit-brevo-alert.sh TEST (uses brevo-alert; unless --skip-test)

EOF
}

print_summary() {
    note "Monit configuration:"
    if systemctl is-active --quiet monit; then
        note "monit is running"
        monit summary || true
    else
        note "warning: monit is not running; check: systemctl status monit"
    fi

    cat <<EOF

Next steps:
  monit status                 # current state of every check
  systemctl show monit -p ProtectHome   # expect: read-only (else /home checks are blind)
  tail -f /var/log/monit.log   # Monit's own log
  tail -f /var/log/monit-brevo.log   # Monit alert decisions and suppressions
  tail -f /var/log/brevo-alert.log   # shared Brevo delivery log
  sudo monit-brevo-alert.sh TEST

The Monit rules send OK mail only after a real alert for that check, so a
quiet mailbox right after installation is expected. Brevo credentials and
transport are managed by brevo-alert in /etc/brevo-alert/brevo.env.
EOF
}

main() {
    parse_args "$@"
    require_root
    check_platform
    check_brevo_alert

    if (( DRY_RUN )); then
        print_plan
        exit 0
    fi

    install_packages
    install_files
    warn_about_mta

    /usr/local/sbin/monit-configure

    if (( ! SKIP_TEST )); then
        note "sending delivery test through monit-brevo-alert.sh"
        /usr/local/bin/monit-brevo-alert.sh TEST
    fi

    print_summary
}

main "$@"
