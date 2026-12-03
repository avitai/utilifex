# Recipe: database-aware backups (PostgreSQL / MySQL / MariaDB)

**Uses held scripts.** This recipe uses `snapshot.sh` (held), which is held because restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
`bin/install.sh` installs a held script only when given `--include-held`.

> Goal: a snapshot of `/var/lib/postgresql` is meaningless without
> coordination. This recipe shows how to take a *consistent* dump
> *before* the host snapshot picks it up.

The pattern is universal:

1. A **dump job** runs first and writes a logically consistent dump to
   `/var/backups/db/...`.
2. The host snapshot (`utilifex-backup-snapshot` (held)) runs next, capturing
   the dump file as part of `/var/backups`.
3. The off-site job runs last.

systemd's `Before=`/`After=`/`Requires=` keeps these in order.

## PostgreSQL: `pg_basebackup` + WAL archiving (preferred)

For Postgres of any meaningful size, **don't** rely on `pg_dump` from
a backup script: use continuous WAL archiving via `pgBackRest`.
That's outside this category's scope. For small / medium databases
that don't need PITR, `pg_dump` over a borg/restic snapshot is fine.

### `/etc/systemd/system/db-dump.service`

```ini
[Unit]
Description=Postgres logical dump (must run before host snapshot)
Before=server-backup.service

[Service]
Type=oneshot
User=postgres
# The leading + runs this one command as root, so it can create the directory.
ExecStartPre=+/usr/bin/install -d -o postgres -g postgres -m 700 /var/backups/db
ExecStart=/bin/bash -c '\
  set -Eeuo pipefail; \
  cd /var/backups/db; \
  for db in $(psql -At -c "SELECT datname FROM pg_database WHERE NOT datistemplate AND datallowconn"); do \
    pg_dump --format=custom --file=$db.dump.tmp $db && \
    mv $db.dump.tmp $db.dump; \
  done; \
  /usr/bin/find . -name "*.dump" -mtime +30 -delete'

[Install]
RequiredBy=server-backup.service
```

Enable it once with `sudo systemctl enable db-dump.service`.

Notes:

- `--format=custom` makes restore selective (single table or schema).
- `tmp` file then atomic `mv` so the snapshot never sees a half-written
  dump.
- Old dumps are pruned at 30 days; the borg/restic repo has its own
  retention beyond that.

`Before=server-backup.service` and the `RequiredBy=` that
`systemctl enable` installs together ensure the dump runs first AND
that the snapshot fails if the dump fails.

## MySQL / MariaDB: `mysqldump --single-transaction`

```ini
[Service]
Type=oneshot
User=mysql
ExecStartPre=+/usr/bin/install -d -o mysql -g mysql -m 700 /var/backups/db
ExecStart=/bin/bash -c '\
  set -Eeuo pipefail; \
  cd /var/backups/db; \
  mysqldump --single-transaction --quick --routines --events --triggers \
            --result-file=all.sql.tmp --all-databases && \
  mv all.sql.tmp all.sql; \
  find . -name "*.sql" -mtime +30 -delete'
```

`--single-transaction` provides a consistent point-in-time snapshot
for InnoDB tables without locking. MyISAM tables need
`--lock-tables` instead.

For databases over ~50 GB, switch to **Percona XtraBackup** (physical
backup, hot-snapshot of the data files). The convention is the
same: dump first, host snapshot picks it up.

## SQLite

SQLite is simpler: use the `.backup` command for atomicity:

```bash
sqlite3 /var/lib/app/db.sqlite ".backup '/var/backups/db/app.sqlite'"
```

`.backup` is safer than copying the file directly because SQLite may
have a WAL file that's mid-flight.

## Snapshot the dumps, not the live data files

Do **not** include `/var/lib/postgresql` or `/var/lib/mysql` in your
borg/restic source list. Those files change while the host snapshot
runs and the captured copy is corrupt. Capture the dumps at
`/var/backups/db/` instead.

```ini
# snapshot.sh is held, not yet released (its --help says why)
# --source /var/backups/db is the dumps.
ExecStart=/usr/local/bin/utilifex-backup-snapshot \
    --tool borg \
    --repo nas:/srv/backup/borg \
    --source /etc \
    --source /home \
    --source /var/log \
    --source /var/backups/db \
    --tag server-daily \
    --keep-daily 14 --keep-weekly 8 --keep-monthly 6 \
    --preflight
```

This is the `ExecStart=` of `server-backup.service` in
[`linux-server.md`](linux-server.md), which calls the root-owned
install in `/usr/local/bin` that recipe sets up: a system service
must not run a clone, `.venv` or launcher that an ordinary user can
write.

## Verify the dumps restore

```ini
[Service]
Type=oneshot
User=postgres
ExecStart=/bin/bash -c '\
  set -Eeuo pipefail; \
  for f in /var/backups/db/*.dump; do \
    pg_restore --list "$f" > /dev/null; \
  done'
```

`pg_restore --list` parses the dump file without touching any database;
it fails if the dump is corrupt. Run weekly. For a real restore drill,
restore the dump into a throwaway database and run schema integrity
checks. No script here wraps that step.

## Putting it together

For a small Postgres host, the chain is:

```text
db-dump.timer  →  db-dump.service
                   │
                   └── (ordered)
                       ▼
                   server-backup.service  (snapshots /var/backups/db)
                   │
                   └── (ordered)
                       ▼
                   server-offsite.service (mirrors to off-site)
                   │
                   └── (separate weekly timer)
                       ▼
                   restore-drill.service  (sample + checksum + alert)
```

systemd makes the ordering explicit; logs flow into `journalctl -u
server-backup.service`. Combine with the JSON reports in
`/var/log/utilifex/` and you have a full audit trail from dump to
verified-restorable backup.
