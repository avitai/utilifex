# Recipe: home laptop backup with restic

**Uses held scripts.** This recipe uses `preflight.sh` (held), which is held because free space is misread on a filesystem whose name looks like a line of df output.
This recipe uses `snapshot.sh` (held), which is held because restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
This recipe uses `offsite-sync.sh` (held), which is held because rclone's `no_data_encryption` setting, in the config or the environment, leaves plain text behind a crypt remote that passes the check.
`bin/install.sh` installs a held script only when given `--include-held`.

> Goal: a laptop is backed up hourly to a USB drive when it's plugged
> in, and weekly to encrypted S3. A weekly restore-drill catches bit
> rot and tooling regressions before the next disaster.

## Prerequisites

- `restic`, `rclone`, `bash` 4+, `python` 3.11+ on the laptop.
- An external USB drive mounted at `/mnt/backup` (auto-mount is fine).
- An S3-compatible bucket (Backblaze B2, Wasabi, AWS S3, MinIO …)
  with a dedicated IAM key for backups.
- The `utilifex` repo cloned at `~/code/utilifex` and installed with
  `bin/install.sh --include-held`, which writes a small launcher script for each
  command into `~/.local/bin`.

## One-time setup

```bash
# preflight.sh is held, not yet released (its --help says why)
# 1. Initialise the local restic repo on the USB drive
export RESTIC_PASSWORD_FILE=~/.config/restic/password
mkdir -p "$(dirname "$RESTIC_PASSWORD_FILE")"
chmod 700 "$(dirname "$RESTIC_PASSWORD_FILE")"
openssl rand -base64 48 > "$RESTIC_PASSWORD_FILE"
chmod 400 "$RESTIC_PASSWORD_FILE"

restic init --repo /mnt/backup/restic-repo

# 2. Configure rclone for the S3 off-site, with a `crypt` overlay
rclone config        # add remotes:  's3-raw' (provider=AWS|Wasabi|...)
                     #               's3' (type=crypt, remote=s3-raw:bucket/restic)

# 3. Verify everything reaches the destination
utilifex-backup-preflight --dest /mnt/backup --min-free 10G \
    --tool restic --repo /mnt/backup/restic-repo
```

Save your restic password in your password manager **and** in an
offline location (printed paper in a fire safe is appropriate).
Without it the repo is unrecoverable.

## Hourly snapshot (systemd timer)

`~/.config/systemd/user/laptop-backup.service`:

```ini
# snapshot.sh is held, not yet released (its --help says why)
[Unit]
Description=Hourly restic snapshot of $HOME

[Service]
Type=oneshot
Environment=RESTIC_PASSWORD_FILE=%h/.config/restic/password
ExecStart=%h/.local/bin/utilifex-backup-snapshot \
    --tool restic \
    --repo /mnt/backup/restic-repo \
    --source %h \
    --tag laptop-hourly \
    --keep-daily 7 --keep-weekly 4 --keep-monthly 6 \
    --preflight \
    --json-report=/var/tmp/laptop-backup.json
```

`~/.config/systemd/user/laptop-backup.timer`:

```ini
[Unit]
Description=Hourly $HOME backup

[Timer]
OnBootSec=15min
OnUnitActiveSec=1h
Persistent=true

[Install]
WantedBy=timers.target
```

Activate:

```bash
systemctl --user enable --now laptop-backup.timer
```

If `/mnt/backup` is unmounted, the `--preflight` step fails and the
snapshot stops before restic runs, so the unit fails cleanly. The
timer starts it again an hour later.

## Weekly off-site sync (after the snapshot)

`~/.config/systemd/user/laptop-offsite.service`:

```ini
# offsite-sync.sh is held, not yet released (its --help says why)
[Unit]
Description=Weekly off-site sync of restic repo
After=laptop-backup.service

[Service]
Type=oneshot
ExecStart=%h/.local/bin/utilifex-backup-offsite-sync \
    --mode rclone \
    --src /mnt/backup/restic-repo \
    --dst s3:laptop-restic \
    --bwlimit 5M \
    --json-report=/var/tmp/laptop-offsite.json
```

`OnCalendar=Sun *-*-* 03:00` in the matching `.timer`.

If `/mnt/backup` is not mounted, its mount point is an empty directory:
`offsite-sync` (held) refuses an empty source, so the sync cannot empty the
off-site copy. `--dst s3:laptop-restic` must be the `crypt` remote; a
destination of any other type is refused.

The `--bwlimit 5M` is polite if you share the connection; remove it if
you have plenty of upstream.

## Weekly restore drill

`~/.config/systemd/user/restore-drill.service`:

```ini
[Unit]
Description=Weekly restic restore drill

[Service]
Type=oneshot
Environment=RESTIC_PASSWORD_FILE=%h/.config/restic/password
ExecStart=%h/.local/bin/utilifex-backup-restore-drill \
    --tool restic \
    --repo /mnt/backup/restic-repo \
    --num-snapshots 3 \
    --files-per-snapshot 20 \
    --json-report=/var/tmp/restore-drill.json
```

`OnCalendar=Sun *-*-* 04:00`.

Each run picks 3 snapshots at random, restores 20 random files from
each into a temporary directory and checksums them. It exits 2 when
the snapshots cannot be listed or a restore fails, 1 when a sampled
file was not restored or a snapshot holds no file, and 0 otherwise;
`counts.files_checked` in the report says how many files it restored.

The unit passes no `--manifest`. A manifest maps each file path to
one checksum, and the sample changes from run to run: new snapshots
change the random picks, even with a fixed `--seed`. A manifest
recorded once with `--record-manifest` therefore makes a later run
exit 1 for every sampled file that is missing from it or has changed
since it was recorded, which on a laptop is most of them.

## Reading the JSON reports

Every unit above writes a report under `/var/tmp/`. Wire any of
these into your dashboard:

```bash
jq -r '.status, .duration_seconds, .counts' /var/tmp/laptop-backup.json
```

## When something goes wrong

- **Drill exits 2** → a snapshot could not be listed or a restore
  failed; the report's `errors[]` says which. Run
  `restic check --read-data-subset=10%` to look for damage in the
  repository; if it is damaged, restore the affected snapshot from
  the off-site.
- **Preflight fails with "no password material"** → the systemd unit
  doesn't see your password file. Add `Environment=` to the unit or
  use `RESTIC_PASSWORD_COMMAND=...`.
- **Off-site sync is slow** → drop `--bwlimit` and let it run; rclone
  resumes if interrupted.
- **The USB drive is occasionally unmounted** → `laptop-backup.service`
  fails cleanly (the preflight step fails). systemd reports failure;
  the next hour's run picks up where it left off.
