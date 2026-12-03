# Recipe: migrate crons to systemd timers without losing a job

**Uses held scripts.** This recipe uses `cron-doctor.sh` (held), which is held because only the first word of a command is judged, so a missing or world-writable script run through an interpreter passes.
This recipe uses `snapshot.sh` (held), which is held because restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every cron job on the host moves to a corresponding
> `.service` + `.timer` pair. You get journald logs, missed-run
> recovery, and `systemctl list-timers` visibility. Old crons are
> disabled, not deleted, until you've verified the timer fired
> successfully twice.

## Why bother?

cron quietly drops you into 1970-vintage operational ergonomics:

- **No structured logs.** Output goes to `MAILTO` (rarely set
  correctly) or `/dev/null`. Failures vanish.
- **No recovery.** If the host was off at 03:00, the job didn't run.
  Period. Cron has no notion of "that run was missed, run it now."
- **Weak security.** Cron runs jobs as the listed user with the
  user's full environment: no `ProtectSystem=`, no `PrivateTmp=`,
  no resource limits.
- **Hard to reason about.** "Did this cron actually run last night?"
  requires grepping logs scattered across the system.

systemd timers fix all four. The migration cost is one TOML spec
per cron line, which `systemd-timer-builder.py` turns into the two
unit files in 30 seconds.

## Prerequisites

- Linux host with systemd (any recent Debian, Ubuntu, RHEL, Fedora,
  Arch, etc.).
- Root if you're moving system crons; user shell if you're moving
  your own crontab.
- For user-local timers: utilifex installed with `bin/install.sh --include-held`
  as your user, which writes launchers named
  `utilifex-<category>-<name>` into `~/.local/bin` (on your `PATH`).
- For anything that runs as root (the audit in step 1, system
  timers): a root-owned install, because root must never run a
  clone, `.venv` or launcher that an ordinary user can write. Set it
  up once. Root needs `uv` on its `PATH` for this
  (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --include-held --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  Root's commands below call its launchers by full path in
  `/usr/local/bin`.

## Steps

### 1. Audit the existing crons

```bash
# cron-doctor.sh is held, not yet released (its --help says why)
sudo /usr/local/bin/utilifex-automation-cron-doctor \
    --json-report=/tmp/cron-audit.json
jq '.errors, .warnings' /tmp/cron-audit.json
```

Decide which crons to keep, which to delete (every-minute-pegging
debug crons left behind by junior staff), and which to migrate.

### 2. Translate one cron to a TOML spec

For each cron line you're keeping, write a `<name>.toml`:

```toml
# snapshot.sh is held, not yet released (its --help says why)
# /etc/utilifex-timers/nightly-backup.toml
name        = "nightly-backup"
description = "Nightly backup via restic"
exec        = "/usr/local/bin/utilifex-backup-snapshot --tool restic --repo /srv/restic-repo --source /home"
on_calendar = "*-*-* 03:00:00"
persistent  = true
randomized_delay_sec = 600

[environment]
RESTIC_PASSWORD_FILE = "/etc/utilifex-timers/restic.pwd"
```

Notes:

- The keys the builder reads are `name`, `description`, `exec`,
  `on_calendar`, `persistent` (default `true`),
  `randomized_delay_sec`, `user` (sets `User=`; system units only),
  `working_directory`, and an `[environment]` table.
- `on_calendar` uses systemd syntax: see `man systemd.time(7)`.
- `persistent = true` means *if the host was off at 03:00, run the
  job at the next boot*. Cron has nothing like it.
- `randomized_delay_sec = 600` delays each start by a random 0 to 10
  minutes so fleet-wide jobs don't all hammer the backup server at
  exactly 03:00.
- `[environment]` is for variables systemd should set; **never put
  secrets here**: they'd be world-readable in
  `systemctl show name.service`. Use `EnvironmentFile=` (set
  manually post-generation) or a secret-store integration.

### 3. Generate + install the units

System-wide (root):

```bash
sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
    --spec /etc/utilifex-timers/nightly-backup.toml \
    --output /etc/systemd/system/ \
    --enable --system
```

User-local:

```bash
utilifex-automation-systemd-timer-builder \
    --spec ~/timers/nightly-backup.toml \
    --output ~/.config/systemd/user/ \
    --enable
loginctl enable-linger "$USER"   # so the timer survives logout
```

### 4. Verify the timer is registered

```bash
systemctl list-timers --all | grep nightly-backup
```

Expected:

```text
NEXT                           LEFT      UNIT                   ACTIVATES
2026-04-28 03:09:42 UTC        4h 12min  nightly-backup.timer   nightly-backup.service
```

### 5. Trigger a test run

Don't wait for the scheduled time:

```bash
sudo systemctl start nightly-backup.service
journalctl -u nightly-backup.service --since "5 min ago"
```

Confirm it ran, look at the logs, fix any issues, re-test until clean.

### 6. Disable the old cron

Comment out (don't delete) the cron line in `/etc/crontab` /
`/etc/cron.d/<file>` / `crontab -e`. Leave a comment pointing at
the timer:

```cron
# snapshot.sh is held, not yet released (its --help says why)
# Migrated to systemd timer 2026-04-27; see nightly-backup.timer
# 0 3 * * * root /usr/local/bin/utilifex-backup-snapshot --tool restic --repo /srv/restic-repo --source /home
```

### 7. Watch for two successful runs

Wait for two scheduled-time runs (so you've covered both the normal
and the missed-run-recovery paths), then delete the cron comment
permanently.

## Verification

- `systemctl list-timers --all` shows the timer.
- `systemctl status nightly-backup.timer` shows `active (waiting)`.
- `journalctl -u nightly-backup.service --since yesterday` shows the
  expected output.
- `utilifex-automation-cron-doctor` (held) reports zero errors after the
  migration.
- `systemctl list-timers --all | grep -v nightly-backup` to see the
  rest of your queue at a glance.

## Rollback

If a timer misbehaves:

```bash
sudo systemctl disable --now nightly-backup.timer
sudo rm /etc/systemd/system/nightly-backup.{service,timer}
sudo systemctl daemon-reload
# Un-comment the original cron line in /etc/crontab
```

## Anti-patterns

- **Migrating without testing.** A timer that runs the same script
  but with a slightly different env (no `$PATH`, no `$HOME`) will
  fail differently than cron. Always run `systemctl start <name>.service`
  manually first.
- **Putting secrets in `[environment]`.** They end up world-readable.
  Use `EnvironmentFile=/etc/<name>/env` with `chmod 600`.
- **`Persistent=true` for jobs that don't tolerate catch-up.** A
  metric scraper *should* be persistent; a "post the daily standup
  link to Slack" job *should not* (you don't want yesterday's link
  posted today after a reboot).
- **Deleting the old cron immediately.** Two-week parallel-run
  window is cheap insurance. Cron is an "off"-comment away from
  re-enabling.
