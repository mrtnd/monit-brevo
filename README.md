# monit-brevo

[![mermaid](https://github.com/mrtnd/monit-brevo/actions/workflows/mermaid.yml/badge.svg)](https://github.com/mrtnd/monit-brevo/actions/workflows/mermaid.yml)

Lightweight Monit checks for a single Debian server that deliver alerts by
email through the Brevo Transactional Email API. No MTA (Postfix, Exim,
msmtp, ...) is installed or used.

Validated against Debian 12 (bookworm) and written for Debian 12/13.

## How it works

```mermaid
flowchart TD
    subgraph D["Monit daemon, one cycle every 60 s"]
        DROPIN["systemd drop-in<br/>ProtectHome=read-only"]
        SYS["System<br/>CPU, load, memory, swap"]
        FS["Filesystems<br/>space, inodes, fsflags"]
        PRG["Program checks<br/>zombies, OOM killer"]
        NET["Remote host<br/>TCP 443 to 1.1.1.1"]
        RB["File check<br/>/run/reboot-required"]
    end

    DROPIN --> FS
    SYS --> EVAL
    FS --> EVAL
    PRG --> EVAL
    NET --> EVAL
    RB --> EVAL

    EVAL{"check failed?"}
    EVAL -->|"yes: WARN or CRIT"| SCRIPT
    EVAL -->|"recovered: OK"| SCRIPT
    EVAL -->|"no"| QUIET["nothing sent"]

    SCRIPT["exec monit-brevo-alert.sh<br/>WARN / CRIT / OK"]

    subgraph A["monit-brevo-alert.sh"]
        ENVF["read /etc/monit/brevo.env<br/>600 root:root"]
        DEDUP{"same or lower severity<br/>within 900 s?<br/>OK with no prior alert?"}
        SUPPRESS["dropped, not sent"]
        JSON["build JSON with jq"]
        POST["curl POST<br/>api.brevo.com/v3/smtp/email"]
        LOG["append to<br/>/var/log/monit-brevo.log"]
    end

    SCRIPT --> ENVF --> DEDUP
    DEDUP -->|"yes"| SUPPRESS
    DEDUP -->|"no"| JSON --> POST
    POST -->|"2xx"| MAIL["email sent to ALERT_RECIPIENT_EMAIL"]
    POST -->|"2xx or error"| LOG
```

No `set mailserver` or `set alert` is used: Monit never speaks SMTP. Each
threshold rule `exec`s the script, which posts one message to the Brevo HTTP
API. The script coalesces per check (same or lower severity within 900 s is
dropped, an upgrade is sent at once) and sends `OK` only after a real alert for
that check, so a fresh install does not mail "everything is fine".

## Files

| Installed path | Purpose |
| --- | --- |
| `/etc/monit/brevo.env` | API key, verified sender, recipient (600 root:root) |
| `/usr/local/bin/monit-brevo-alert.sh` | Builds the JSON with `jq -n`, posts it with `curl` |
| `/usr/local/bin/check-oom.sh` | Detects OOM-killer events via `journalctl -k` |
| `/usr/local/bin/check-zombies.sh` | Counts `Z` processes (Monit has no such metric) |
| `/usr/local/sbin/monit-configure` | Generates the checks below; safe to re-run |
| `/etc/monit/conf.d/core-system` | CPU, load, memory, swap, zombies |
| `/etc/monit/conf.d/filesystems` | One block per local block-device filesystem |
| `/etc/monit/conf.d/extra-checks` | OOM, pending reboot, outbound TCP |
| `/etc/systemd/system/monit.service.d/10-monit-brevo-home.conf` | `ProtectHome=read-only` drop-in (see Behaviour) |
| `/etc/logrotate.d/monit-brevo` | Rotates `/var/log/monit-brevo.log` |

`monit-configure` also sets `set daemon 60` in `/etc/monit/monitrc`, disables
any active `set mailserver` / `set alert` line, and keeps a one-time backup
at `/etc/monit/monitrc.pre-monit-brevo`.

It adds a loopback-only HTTP listener (`set httpd port 2812`, `use address
127.0.0.1`, `allow 127.0.0.1`) because `monit status`/`monit summary` talk to
the daemon through it. It is not reachable from the network, but any local
process can query and control Monit; on a single-user host that is the usual
trade-off. Remove that block if you do not want the CLI.

## Install

```sh
git clone <repo-url> monit-brevo
cd monit-brevo
cp brevo.env.example brevo.env
$EDITOR brevo.env
sudo ./install.sh --env-file ./brevo.env
```

`--dry-run` previews the changes; `--skip-test` omits the one test email.
Without `--env-file`, the installer uses `./brevo.env`, then the already
installed `/etc/monit/brevo.env` (useful for re-runs).

`install.sh` installs `monit` with `--no-install-recommends` on purpose: the
Debian package recommends an MTA, which this setup must not pull in.

The sender address must be verified in Brevo. `install.sh` sends one `TEST`
email and fails loudly if Brevo does not return 2xx.

## Credentials

`brevo.env` is gitignored; only `brevo.env.example` is tracked. The installer
copies the real file to `/etc/monit/brevo.env` with mode 600 and ownership
root:root. The alert script reads that file, keeps the API key out of the
process argument list, and never logs it.

`BREVO_SENDER_NAME` is optional and defaults to the host's short hostname.

## Behaviour

- Checks run every 60s; thresholds use Monit's `for N cycles` (3 cycles =
  about 3 minutes). CRIT thresholds use 2 cycles so a sudden jump alerts
  CRIT before the WARN rule matures; the later WARN is then dropped as a
  lower severity by the 15-minute coalescing. A gradual rise sends WARN
  first and CRIT when it escalates.
- Filesystems are discovered from `findmnt` (parsed as JSON via `jq`, so
  mountpoints containing spaces are handled correctly, with fields decoded
  without escaping loss); only `/dev/*` block devices are monitored, so
  overlay/tmpfs/squashfs/network mounts are ignored. Inode checks are only
  generated for filesystems that have meaningful inodes. If two mountpoints
  sanitise to the same service name, later ones get a numeric suffix instead
  of colliding. Mountpoints that Monit's quoted paths cannot safely represent
  (quotes, backslashes or control characters) are skipped with a warning.
- Debian's `monit.service` sets `ProtectHome=yes`, which empties
  `/home` (and `/root`, `/run/user`) inside Monit's mount namespace.
  A filesystem check under `/home` then reports the masking tmpfs
  (~780 MB, green) instead of the real mount, so a full `/home` would
  never alert. `monit-configure` therefore (re)installs a
  `ProtectHome=read-only` systemd drop-in and reloads systemd on every
  run; no `monitrc` change can see through the mask.
- CPU percentages are aggregate across all cores; load thresholds are
  1.5x (WARN) and 2.5x (CRIT) `nproc`, recomputed on each `monit-configure`.
- `monit-brevo-alert.sh` coalesces repeats per service and rule: the same or
  lower severity for the same failing rule is dropped within 15 minutes,
  while a severity upgrade is sent immediately. Distinct rules of one check
  (for example CPU and memory of the system check) keep separate cooldown
  state. The rule cooldown survives recovery, so a flapping condition is
  damped instead of mailing on every flap.
- `OK` mail is only sent after a real alert for that check. This prevents
  "recovered" mail at daemon startup and for threshold transitions that
  never produced an alert. A quiet mailbox right after install is normal.
- Recovery uses `else if succeeded`, i.e. Monit's own success transition, for
  system, filesystem (space/inode), program, file and host checks; the
  filesystem `changed fsflags` rule has no recovery mail (see Notes). A
  lower-bound test such as `if memory usage < 77%` is **not** a recovery
  rule in Monit: it is
  another failure condition that is true almost permanently, which keeps the
  service in "Resource limit matched" and logs an error every cycle.
- The API key is passed to `curl` through a header file on a file
  descriptor, so it is not visible in `ps`.

## Verify

```sh
sudo monit -t
sudo systemctl status monit
systemctl show monit -p ProtectHome   # expect: read-only
sudo monit summary
sudo monit status
sudo monit-brevo-alert.sh TEST
tail -f /var/log/monit.log /var/log/monit-brevo.log
```

To exercise the whole chain, temporarily lower a threshold (for example
space usage to 1% on a scratch filesystem), `sudo systemctl restart monit`,
wait a few cycles, then restore and re-run `sudo monit-configure`.

If `/home` is a separate mount, compare its Monit
type/size (`monit status fs_home`) against `df /home`: they must agree,
otherwise `ProtectHome` is still masking it (see Behaviour).

Check Monit's `memory usage` figure against `free -m` once; Monit's
definition may differ from what you expect on a given kernel.

## Changing mounts or CPU count

```sh
sudo monit-configure
```

This rewrites the generated files and restarts Monit. `--dry-run` prints the
files and the `monitrc` diff without touching anything. If `monit -t` fails,
the previous configuration files are restored automatically.

## Deploying to another host

Copy the tracked files (or clone the repo) to the host and run:

```sh
sudo ./install.sh --env-file /path/to/brevo.env
```

Reuse the same verified sender and recipient; the sender name defaults to
that host's hostname, so alerts are distinguishable.

## Notes

- Deliberately no `check host ... ping`: ICMP is commonly filtered. The
  outbound check opens TCP/443 to 1.1.1.1 instead.
- Debian's `/run/reboot-required` is created by the unattended-upgrades
  kernel hook; if that package is not used, the reboot check stays quiet.
- Monit rejects `else if succeeded` after a `changed` test with a syntax
  error, so the `changed fsflags` rule intentionally has no recovery
  counterpart: an fsflags change sends one CRIT mail and no OK mail when
  it clears. The recovery rule for the space/inode thresholds sits after
  the last threshold test of each filesystem block, before the fsflags
  rule.
- An alert path failure (no network, Brevo down) cannot be delivered. The
  script logs the failure and `monit` logs the failed `exec`, but there is no
  out-of-band fallback by design.

