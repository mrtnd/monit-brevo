# monit-brevo

[![mermaid](https://github.com/mrtnd/monit-brevo/actions/workflows/mermaid.yml/badge.svg)](https://github.com/mrtnd/monit-brevo/actions/workflows/mermaid.yml)

Lightweight Monit checks for a single Debian server that deliver alerts by
email through the Brevo Transactional Email API, using the shared `brevo-alert`
delivery command. No MTA (Postfix, Exim, msmtp, ...) is installed or used.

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
    end

    DROPIN --> FS
    SYS --> EVAL
    FS --> EVAL
    PRG --> EVAL
    NET --> EVAL

    EVAL{"check failed?"}
    EVAL -->|"yes: WARN or CRIT"| SCRIPT
    EVAL -->|"recovered: OK"| SCRIPT
    EVAL -->|"no"| QUIET["nothing sent"]

    SCRIPT["exec monit-brevo-alert.sh<br/>WARN / CRIT / OK"]

    subgraph A["monit-brevo-alert.sh (Monit policy)"]
        DEDUP{"same or lower severity<br/>within 900 s?<br/>OK with no prior alert?"}
        SUPPRESS["dropped, not sent"]
        LOG["append to<br/>/var/log/monit-brevo.log"]
    end

    subgraph SHARED["brevo-alert (shared delivery)"]
        CONFIG["read /etc/brevo-alert/brevo.env<br/>600 root:root"]
        JSON["build JSON with jq"]
        POST["curl POST<br/>api.brevo.com/v3/smtp/email"]
        SLOG["append to<br/>/var/log/brevo-alert.log"]
    end

    SCRIPT --> DEDUP
    DEDUP -->|"yes"| SUPPRESS
    DEDUP -->|"no"| CONFIG
    CONFIG --> JSON --> POST
    POST -->|"2xx"| MAIL["email sent to ALERT_RECIPIENT_EMAIL"]
    POST -->|"2xx or error"| SLOG
    DEDUP -->|"result"| LOG
```

No `set mailserver` or `set alert` is used: Monit never speaks SMTP. Each
threshold rule `exec`s the wrapper, which keeps Monit-specific coalescing state
and hands the message to `/usr/local/bin/brevo-alert` (the same delivery
command used by `authwatch` and `uu-brevo-notify`). The wrapper drops the same
or lower severity for a check within 900 s, sends an upgrade at once, and sends
`OK` only after a real alert for that check, so a fresh install does not mail
"everything is fine".

## Files

| Installed path | Purpose |
| --- | --- |
| `/usr/local/bin/brevo-alert` | Shared Brevo delivery CLI (installed from the `brevo-alert` repo) |
| `/etc/brevo-alert/brevo.env` | Shared API key, verified sender, recipient (600 root:root) |
| `/var/log/brevo-alert.log` | Shared delivery log, rotated by `/etc/logrotate.d/brevo-alert` |
| `/usr/local/bin/monit-brevo-alert.sh` | Monit severity/cooldown/recovery wrapper; calls `brevo-alert` |
| `/usr/local/bin/check-oom.sh` | Detects OOM-killer events via `journalctl -k` |
| `/usr/local/bin/check-zombies.sh` | Counts `Z` processes (Monit has no such metric) |
| `/usr/local/sbin/monit-configure` | Generates the checks below; safe to re-run |
| `/etc/monit/conf.d/core-system` | CPU, load, memory, swap, zombies |
| `/etc/monit/conf.d/filesystems` | One block per local block-device filesystem |
| `/etc/monit/conf.d/extra-checks` | OOM, outbound TCP |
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

Install and configure the shared `brevo-alert` command first:

```sh
git clone https://github.com/mrtnd/brevo-alert.git
cd brevo-alert
cp brevo.env.example brevo.env
$EDITOR brevo.env
sudo ./install.sh
```

Then install Monit and its checks from this repo:

```sh
git clone https://github.com/mrtnd/monit-brevo.git
cd monit-brevo
sudo ./install.sh --dry-run
sudo ./install.sh
```

`install.sh` requires the shared `brevo-alert` executable and fails with a
clear message if it is missing. Both installers support `--dry-run`;
`--skip-test` omits the one test email. Credentials belong only to the
`brevo-alert` repo (gitignored `brevo.env`), never to this one.

`install.sh` installs `monit` with `--no-install-recommends` on purpose: the
Debian package recommends an MTA, which this setup must not pull in.

The sender address must be verified in Brevo. `brevo-alert` sends one `TEST`
message during its install and fails loudly if Brevo does not return a `messageId`.
The Monit installer likewise sends a test via `monit-brevo-alert.sh TEST`
(which delegates to the shared test) unless `--skip-test` is given.

## Credentials

Credentials are owned and validated by the shared `brevo-alert` tool in
`/etc/brevo-alert/brevo.env` (mode 600, root:root; parent directory 700).
`BREVO_API_KEY`, `BREVO_SENDER_EMAIL` and `ALERT_RECIPIENT_EMAIL` are required;
`BREVO_SENDER_NAME` is optional and defaults to the host's short hostname.

This repo tracks no credential files. The shared command passes the API key to
`curl` through a header file on a file descriptor, so it is not visible in
`ps`, and never logs it. See the `brevo-alert` README for the template and
migration notes.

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
  damped instead of mailing on every flap. When a message is due, the wrapper
  composes the Monit subject/body and invokes `brevo-alert --subject ...`;
  Brevo transport, retries and the shared delivery log stay in `brevo-alert`.
- `OK` mail is only sent after a real alert for that check. This prevents
  "recovered" mail at daemon startup and for threshold transitions that
  never produced an alert. A quiet mailbox right after install is normal.
- Recovery uses `else if succeeded`, i.e. Monit's own success transition, for
  system, filesystem (space/inode), program and host checks; the filesystem
  `changed fsflags` rule has no recovery mail (see Notes). A lower-bound test
  such as `if memory usage < 77%` is **not** a recovery rule in Monit: it is
  another failure condition that is true almost permanently, which keeps the
  service in "Resource limit matched" and logs an error every cycle.
- Pending reboot reminders are owned by `uu-brevo-notify` (`uu-reboot-notify.timer`);
  `monit-configure` deliberately emits no `check file ... /run/reboot-required`
  rule, so reboot reminders are not duplicated.
- The API key is passed to `curl` by the shared `brevo-alert` command through a
  header file on a file descriptor, so it is not visible in `ps`.

## Verify

```sh
sudo ./verify.sh
sudo monit -t
sudo systemctl status monit
systemctl show monit -p ProtectHome   # expect: read-only
sudo monit summary
sudo monit status
sudo monit-brevo-alert.sh TEST
sudo brevo-alert --test --dry-run
tail -f /var/log/monit.log /var/log/monit-brevo.log /var/log/brevo-alert.log
```

`verify.sh` is read-only, sends no mail, and also checks the shared
`brevo-alert` prerequisite, config permissions, and delivery log.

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

Install and configure the shared `brevo-alert` command first (copy the repo
and `brevo.env`, then run `sudo ./install.sh`). Clone this repo and run
`sudo ./install.sh`; it reuses the shared `/etc/brevo-alert/brevo.env`,
including the verified sender and recipient, so alerts are distinguishable by
the host label in Monit subjects/bodies and the default sender name (the
host's short hostname).

## Notes

- Deliberately no `check host ... ping`: ICMP is commonly filtered. The
  outbound check opens TCP/443 to 1.1.1.1 instead.
- `/run/reboot-required` is handled by `uu-brevo-notify`, not Monit; avoid
  adding a second reboot reminder here.
- Monit rejects `else if succeeded` after a `changed` test with a syntax
  error, so the `changed fsflags` rule intentionally has no recovery
  counterpart: an fsflags change sends one CRIT mail and no OK mail when
  it clears. The recovery rule for the space/inode thresholds sits after
  the last threshold test of each filesystem block, before the fsflags
  rule.
- An alert path failure (no network, Brevo down) cannot be delivered. The
  wrapper logs the failure in `/var/log/monit-brevo.log`, `brevo-alert` logs
  details in `/var/log/brevo-alert.log`, and `monit` logs the failed `exec`;
  there is no out-of-band fallback by design.
