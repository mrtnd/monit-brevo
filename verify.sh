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
echo "== recent alert log =="
tail -n 10 /var/log/monit-brevo.log 2>/dev/null || echo "(no alerts logged yet)"
