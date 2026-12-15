#!/usr/bin/env bash
#
# install.sh - install Monit + Brevo email alerting on Debian 12/13.
#
# Usage:
#   sudo ./install.sh [--dry-run] [--skip-test]
#
# Expects brevo.env next to this script:
#   BREVO_API_KEY=...
#   BREVO_SENDER_EMAIL=verified-sender@example.com
#   ALERT_RECIPIENT_EMAIL=you@example.com
#   BREVO_SENDER_NAME=optional
#
# Idempotent: re-running updates the installed files and regenerates the
# Monit configuration. The one-time Monit test email is skipped with
# --skip-test. --dry-run only prints the planned actions.

set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
SKIP_TEST=0
ENV_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-test] [--env-file PATH]

  --dry-run       show what would be installed and configured
  --skip-test     do not send the Brevo test email
  --env-file PATH read credentials from PATH instead of ./brevo.env

Without --env-file the installer looks for ./brevo.env next to this script,
then for the already installed /etc/monit/brevo.env.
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
            --env-file)
                [[ -n "${2:-}" ]] || die "--env-file requires a path"
                ENV_FILE="$2"
                shift
                ;;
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

resolve_env_file() {
    if [[ -n "$ENV_FILE" ]]; then
        return 0
    fi
    if [[ -r "$HERE/brevo.env" ]]; then
        ENV_FILE="$HERE/brevo.env"
    elif [[ -r /etc/monit/brevo.env ]]; then
        ENV_FILE=/etc/monit/brevo.env
    else
        die "no credentials found; copy brevo.env.example to brevo.env or use --env-file PATH"
    fi
}

validate_env() {
    local file="$ENV_FILE"
    [[ -r "$file" ]] || die "cannot read $file"

    (
        set -a
        # shellcheck source=/dev/null
        . "$file"
        [[ -n "${BREVO_API_KEY:-}" ]] || exit 1
        [[ -n "${BREVO_SENDER_EMAIL:-}" ]] || exit 1
        [[ -n "${ALERT_RECIPIENT_EMAIL:-}" ]] || exit 1
    ) || die "$file must define BREVO_API_KEY, BREVO_SENDER_EMAIL and ALERT_RECIPIENT_EMAIL"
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
    if [[ "$ENV_FILE" -ef /etc/monit/brevo.env ]]; then
        run chmod 600 /etc/monit/brevo.env
        run chown root:root /etc/monit/brevo.env
    else
        run install -m 600 -o root -g root "$ENV_FILE" /etc/monit/brevo.env
    fi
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

Planned actions (dry run) using credentials from $ENV_FILE:
  1. apt-get install --no-install-recommends monit curl jq ca-certificates
  2. install /etc/monit/brevo.env (600 root:root)
  3. install /usr/local/bin/{monit-brevo-alert,check-oom,check-zombies}.sh (700 root:root)
  4. install /usr/local/sbin/monit-configure (700 root:root)
  5. generate /etc/monit/conf.d/{core-system,filesystems,extra-checks}
  6. set "set daemon 60" in /etc/monit/monitrc, disable set mailserver/set alert
  7. install systemd drop-in (ProtectHome=read-only) so /home checks see the real mount, not the masking tmpfs
  8. monit -t && systemctl daemon-reload && systemctl restart monit
  9. send one Brevo TEST email (unless --skip-test)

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
  tail -f /var/log/monit-brevo.log
  sudo monit-brevo-alert.sh TEST

The Monit rules send OK mail only after a real alert for that check, so a
quiet mailbox right after installation is expected.

Credentials were read from $ENV_FILE. The installed copy is
/etc/monit/brevo.env (600 root:root); keep real credentials out of version
control.
EOF
}

main() {
    parse_args "$@"
    require_root
    check_platform
    resolve_env_file
    validate_env

    if (( DRY_RUN )); then
        print_plan
        exit 0
    fi

    install_packages
    install_files
    warn_about_mta

    /usr/local/sbin/monit-configure

    if (( ! SKIP_TEST )); then
        note "sending Brevo test email"
        /usr/local/bin/monit-brevo-alert.sh TEST
    fi

    print_summary
}

main "$@"
