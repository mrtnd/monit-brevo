#!/usr/bin/env bash
#
# verify.sh - read-only post-install check. Run as root:
#   sudo ./verify.sh
#
# It does not send email and does not change any configuration.

set -uo pipefail

if (( EUID != 0 )); then
    echo "run as root: sudo $0" >&2
    exit 1
fi

echo "== monit =="
monit -V | head -n1
monit -t || true

echo
echo "== service =="
systemctl is-enabled monit 2>&1 || true
systemctl is-active monit 2>&1 || true

echo
echo "== systemd sandbox =="
protect_home="$(systemctl show monit -p ProtectHome --value 2>/dev/null || true)"
echo "ProtectHome=${protect_home:-unknown}"
case "$protect_home" in
    yes|true|tmpfs)
        echo "WARNING: /home is masked inside Monit's namespace, so filesystem checks under /home monitor a tmpfs instead of the real mount. Re-run monit-configure; it installs a ProtectHome=read-only drop-in."
        ;;
esac

echo
echo "== shared brevo-alert =="
brevo_alert="${BREVO_ALERT_BIN:-/usr/local/bin/brevo-alert}"
if [[ -x $brevo_alert ]]; then
    echo "executable: $brevo_alert"
else
    echo "MISSING executable: $brevo_alert (install the brevo-alert repo)"
fi
shared_env="${BREVO_ALERT_CONFIG:-/etc/brevo-alert/brevo.env}"
if [[ -f $shared_env ]]; then
    stat -c 'config: %n mode=%a owner=%U:%G' "$shared_env" 2>&1 || true
    case "$(stat -c '%a %U %G' "$shared_env" 2>/dev/null || true)" in
        "600 root root") ;;
        *) echo "WARNING: $shared_env must be mode 600 owned by root:root" ;;
    esac
else
    echo "MISSING config: $shared_env"
fi
if [[ -x $brevo_alert ]]; then
    "$brevo_alert" --test --dry-run >/dev/null 2>&1 \
        && echo "shared config validates (dry-run test OK)" \
        || echo "WARNING: shared config validation failed; run: $brevo_alert --test --dry-run"
fi
if [[ -f /var/log/brevo-alert.log ]]; then
    stat -c 'delivery log: %n mode=%a owner=%U:%G' /var/log/brevo-alert.log 2>&1 || true
else
    echo "delivery log: /var/log/brevo-alert.log not created yet"
fi

echo
echo "== managed monitrc lines =="
grep -nE '^[[:space:]]*(set daemon|set mailserver|set alert)' /etc/monit/monitrc || true

echo
echo "== monit summary =="
monit summary 2>&1 || true

echo
echo "== metric sanity (Monit vs free) =="
free -m | sed -n '1,3p'
monit status 2>/dev/null | grep -iE 'load average|memory usage|swap usage|cpu usage' | head -n8 || true

echo
echo "== helper scripts =="
/usr/local/bin/check-zombies.sh || true
/usr/local/bin/check-oom.sh || true

echo
echo "== extra checks =="
if grep -q 'reboot-required' /etc/monit/conf.d/extra-checks 2>/dev/null; then
    echo "WARNING: Monit still checks /run/reboot-required; uu-brevo-notify owns reboot alerts. Re-run monit-configure."
else
    echo "Monit has no reboot-required check (owned by uu-brevo-notify)."
fi

echo
echo "== recent monit alert log =="
tail -n 10 /var/log/monit-brevo.log 2>/dev/null || echo "(no alerts logged yet)"

echo
echo "== recent shared delivery log =="
tail -n 10 /var/log/brevo-alert.log 2>/dev/null || echo "(no deliveries logged yet)"
