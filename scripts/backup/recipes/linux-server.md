# Recipe: Linux server backup with borg + remote rest-server

**Uses held scripts.** This recipe uses `preflight.sh` (held), which is held because free space is misread on a filesystem whose name looks like a line of df output.
This recipe uses `snapshot.sh` (held), which is held because restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
This recipe uses `offsite-sync.sh` (held), which is held because rclone's `no_data_encryption` setting, in the config or the environment, leaves plain text behind a crypt remote that passes the check.
`bin/install.sh` installs a held script only when given `--include-held`.

> Goal: a single Linux host (web server, app server, file server) backs
> up daily to a NAS with `borg`, and once a week the newest borg
> archive is mounted and backed up with `restic` to a remote
> rest-server. A weekly drill is non-negotiable.

This recipe uses **borg locally** (best dedup for log-heavy hosts) and
**restic for the off-site** (better cloud / network story). The two
tools never write to the same repository: the latest borg archive is
the source, and a separate restic repo is the off-site twin.

## Prerequisites

- Linux server. Hardened, dedicated `backup` user, ssh-keys-only.
- A NAS or other host reachable over SSH at `nas:/srv/backup/borg`.
- A remote rest-server (or VPS running it) at
  `https://offsite.example.com/restic`. See
  [restic's rest-server docs](https://restic.readthedocs.io/en/latest/030_preparing_a_new_repo.html#rest-server).
- `borg` 1.2+ on both server and NAS. `restic` 0.16+ on the server.
- A root-owned install of utilifex. The units below are system
  services that run as `backup`, which holds the repository
  passwords, so they must not run a clone, `.venv` or launcher that
  an ordinary user can write. Set it up once. Root needs `uv` on its `PATH` for
  this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --include-held --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  The commands below call its launchers by full path in
  `/usr/local/bin`. `backup` cannot write inside `/opt/utilifex`, and
  the scripts never log there: they write their logs to `$LOG_DIR`, by
  default `$XDG_STATE_HOME/utilifex/logs`, else
  `~/.local/state/utilifex/logs`. Each command sets
  `LOG_DIR=/var/log/utilifex` to keep a service user's logs with the
  system's.

## One-time setup

```bash
# preflight.sh is held, not yet released (its --help says why)
# 1. Backup user and password material
sudo useradd -m -s /usr/sbin/nologin backup
sudo install -d -o backup -g backup -m 700 /var/lib/utilifex
sudo install -d -o backup -g backup -m 750 /var/log/utilifex

# Borg passphrase
sudo -u backup bash -c '
  openssl rand -base64 48 > /var/lib/utilifex/borg-passphrase
  chmod 400 /var/lib/utilifex/borg-passphrase
'

# Restic password (different password: different repo)
sudo -u backup bash -c '
  openssl rand -base64 48 > /var/lib/utilifex/restic-password
  chmod 400 /var/lib/utilifex/restic-password
'

# 2. Initialise the borg repo on the NAS (over SSH)
sudo -u backup bash -c '
  export BORG_PASSCOMMAND="cat /var/lib/utilifex/borg-passphrase"
  borg init --encryption=repokey-blake2 nas:/srv/backup/borg
'

# 3. Initialise the off-site restic repo
sudo -u backup bash -c '
  export RESTIC_PASSWORD_FILE=/var/lib/utilifex/restic-password
  restic init --repo rest:https://backup-token@offsite.example.com/restic
'

# 4. Verify the borg side
sudo -u backup env BORG_PASSCOMMAND="cat /var/lib/utilifex/borg-passphrase" \
    LOG_DIR=/var/log/utilifex \
    /usr/local/bin/utilifex-backup-preflight \
    --dest nas:/srv/backup/borg --no-free-check \
    --tool borg --repo nas:/srv/backup/borg
```

## Daily snapshot (systemd timer)

`/etc/systemd/system/server-backup.service`:

```ini
# snapshot.sh is held, not yet released (its --help says why)
[Unit]
Description=Daily borg snapshot of system + databases

[Service]
Type=oneshot
User=backup
Group=backup
Environment="BORG_PASSCOMMAND=cat /var/lib/utilifex/borg-passphrase"
Environment=BORG_REPO=nas:/srv/backup/borg
Environment=LOG_DIR=/var/log/utilifex
ExecStart=/usr/local/bin/utilifex-backup-snapshot \
    --tool borg \
    --repo nas:/srv/backup/borg \
    --source /etc \
    --source /home \
    --source /var/log \
    --source /var/backups \
    --exclude '*/cache/*' \
    --exclude '*.pyc' \
    --tag server-daily \
    --keep-daily 14 --keep-weekly 8 --keep-monthly 6 \
    --preflight \
    --json-report=/var/log/utilifex/server-backup.json
```

`/etc/systemd/system/server-backup.timer`:

```ini
[Unit]
Description=Daily server backup

[Timer]
OnCalendar=*-*-* 02:30:00
Persistent=true
RandomizedDelaySec=600

[Install]
WantedBy=timers.target
```

Activate:

```bash
sudo systemctl enable --now server-backup.timer
```

Database dumps are produced *before* this runs by a separate
`db-dump.service` ordered with `Before=server-backup.service`: see
[`db-aware.md`](db-aware.md).

## Weekly off-site (different tool, different network path)

The off-site uses **restic**, not borg, because:

- Different tool = different bug surface. If a borg upgrade corrupts
  archives, the restic off-site is unaffected.
- restic's rest-server supports append-only mode out of the box,
  which makes the off-site ransomware-resistant.
- The off-site is for disasters, not granular restores; borg's dedup
  advantage is not needed there.

The bridge: a separate weekly job snapshots the borg-mounted archive
into the restic repo. (`utilifex-backup-offsite-sync --mode restic` (held)
fits only when both ends are restic; here the path is borg → restic
via an intermediate FUSE mount.)

`/etc/systemd/system/server-offsite.service`:

```ini
# snapshot.sh is held, not yet released (its --help says why)
[Unit]
Description=Weekly off-site mirror of latest borg archive
After=server-backup.service

[Service]
Type=oneshot
User=backup
Group=backup
Environment="BORG_PASSCOMMAND=cat /var/lib/utilifex/borg-passphrase"
Environment=RESTIC_PASSWORD_FILE=/var/lib/utilifex/restic-password
Environment=LOG_DIR=/var/log/utilifex
RuntimeDirectory=borg-latest
ExecStartPre=/bin/bash -c 'borg mount "nas:/srv/backup/borg::$(borg list --short --last 1 nas:/srv/backup/borg)" /run/borg-latest'
ExecStart=/usr/local/bin/utilifex-backup-snapshot \
    --tool restic \
    --repo rest:https://backup-token@offsite.example.com/restic \
    --source /run/borg-latest \
    --tag offsite-weekly \
    --keep-weekly 8 --keep-monthly 12 \
    --json-report=/var/log/utilifex/server-offsite.json
ExecStopPost=/usr/bin/borg umount /run/borg-latest
```

`snapshot.sh` (held) names each borg archive `TAG-<UTC start time>`
(`server-daily-2026-01-31T02-30-00Z`), and its prune considers only
archives of that form, so archives another job writes to the same
repository are left alone. There is no archive called `latest`: the
`ExecStartPre` line looks up the newest archive name with
`borg list --short --last 1`.

`OnCalendar=Sun *-*-* 03:30` in the timer.

## Weekly restore drill (the part most people skip)

```ini
[Service]
Type=oneshot
User=backup
Environment="BORG_PASSCOMMAND=cat /var/lib/utilifex/borg-passphrase"
Environment=LOG_DIR=/var/log/utilifex
ExecStart=/usr/local/bin/utilifex-backup-restore-drill \
    --tool borg \
    --repo nas:/srv/backup/borg \
    --num-snapshots 2 \
    --files-per-snapshot 25 \
    --json-report=/var/log/utilifex/server-drill.json
```

Each run picks 2 archives at random, restores 25 random files from
each into a temporary directory and checksums them. It exits 2 when
the archives cannot be listed or a restore fails, 1 when a sampled
file was not restored or an archive holds no file, and 0 otherwise;
`counts.files_checked` in the report says how many files it restored.

The unit passes no `--manifest`. A manifest maps each file path to
one checksum, and the sample changes from run to run: each day's new
archive changes the random picks, even with a fixed `--seed`. A
manifest recorded once with `--record-manifest` therefore makes a
later run exit 1 for every sampled file that is missing from it or
has changed since it was recorded.

For the off-site, run a separate drill against the restic repo on a
quieter monthly cadence: the bandwidth cost of restoring random files
from a remote rest-server is real.

## Alerting

Any of the JSON reports plug into Prometheus / Loki / Grafana. The
quick-and-dirty path:

```bash
# /usr/local/bin/check-utilifex-report
report="$1"
status=$(jq -r '.status' "$report")
[ "$status" = "success" ] || mail -s "[utilifex] $report not green" ops@example.com < "$report"
```

Hook this into a `OnFailure=` directive on each unit, or schedule it
as its own `:01:00` timer the morning after.

## Restoring (rehearse before you need it)

```bash
# From borg (preferred: local NAS, faster)
sudo -u backup borg list nas:/srv/backup/borg
sudo -u backup borg extract nas:/srv/backup/borg::SOME-ARCHIVE etc/nginx/

# From restic (off-site, slower but always reachable)
sudo -u backup restic --repo rest:https://offsite.example.com/restic \
    snapshots
sudo -u backup restic --repo rest:https://offsite.example.com/restic \
    restore SNAPSHOT-ID --target /tmp/restore-test --include /etc/nginx
```

If your restore drill has been green for 4 weeks straight, this should
*just work*. If not, fix the drill first.
