# Migrate a PostgreSQL database across regions

**Uses held scripts.** This recipe uses `migration-safety-checker.py` (held), which is held because statements are matched by pattern, not parsed, so unsafe forms its README names pass.
This recipe uses `snapshot.sh` (held), which is held because restic retention selects snapshots by a path they include, so it can forget one that also covers another path.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** the database moves from `region-A` to `region-B`
> with a switchover window measured in seconds, not hours. The
> usual gotchas (DDL drift, sequence drift, large-object
> divergence, slow initial sync) get caught **before** the
> switchover instead of during.
>
> **Time:** 2 weeks soak, 30-minute switchover.

This recipe composes scripts from
[`database/`](https://github.com/avitai/utilifex/tree/main/scripts/database),
[`backup/`](https://github.com/avitai/utilifex/tree/main/scripts/backup)
and [`monitoring/`](https://github.com/avitai/utilifex/tree/main/scripts/monitoring).
Python scripts run through the `utilifex-<category>-<name>`
launchers that `bin/install.sh --include-held` writes into `~/.local/bin`; shell
scripts run from the root of the clone.

## Why logical replication (not pg_basebackup)

Two viable Postgres migration paths exist:

| Path | When to use |
|---|---|
| **Logical replication** (publisher/subscriber) | Cross-version migrations (PG 15 → 17), cross-platform (x86 → arm64), zero-downtime cutover, cross-region or cross-VPC. **The default for "this DB has to move".** |
| **`pg_basebackup` + WAL streaming** | Same major version, same architecture, you control both ends, "fail-over the primary" semantics. Faster for small DBs in the same DC. |

Logical replication is the usual choice for cross-region work
because it avoids the platform/collation compat issues that bite
physical streaming.

**Caveats logical replication has** that this recipe addresses:

- **DDL is NOT replicated.** Schema changes during the soak
  window need a different vehicle.
- **Sequences are NOT advanced.** Every sequence on the
  subscriber keeps its start value (usually 1) unless you
  explicitly copy the values.
- **Large objects** (the legacy `lo_*` API) are NOT replicated.
  Modern apps use `bytea`; check.
- **DROP TABLE / TRUNCATE** behaviour is per-publication.
- **Initial sync is slow** for huge tables; budget time.

## Prerequisites

- Source `pgA`: PostgreSQL 14+, `wal_level=logical`,
  `max_replication_slots >= 4`, `max_wal_senders >= 4`.
- Target `pgB`: same major version (or higher; cross-version
  upgrades land in the same flow), enough disk for the full
  dataset.
- Network reachability `pgB → pgA:5432`.
- A valid backup of `pgA` (per
  [`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md))
  taken just before this runbook starts.
- Permission for **`SUPERUSER`** on both ends or `REPLICATION` +
  `CREATE` on the relevant DBs.

## Steps

### 1. Pre-flight checks

```bash
# Source: confirm wal_level = logical
psql -h pgA -c 'SHOW wal_level'
# Target: confirm same major version
psql -h pgB -c 'SHOW server_version'
# Both: confirm settings
psql -h pgA -c 'SELECT name, setting FROM pg_settings
                WHERE name IN
                ('"'"'wal_level'"'"', '"'"'max_replication_slots'"'"',
                 '"'"'max_wal_senders'"'"', '"'"'max_logical_replication_workers'"'"')'
```

Lint any pending migrations against the safety checker:

```bash
# migration-safety-checker.py is held, not yet released (its --help says why)
utilifex-database-migration-safety-checker \
    --path migrations/ \
    --fail-on page \
    --json-report=/tmp/migrations.json
```

The checker's findings during a migration window are extra
dangerous: every page-grade lock holds up replication catchup.

### 2. Take a fresh backup of source

Dump the database, then snapshot the dump directory (the layout
from
[`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md)):

```bash
# snapshot.sh is held, not yet released (its --help says why)
pg_dump -h pgA --format=custom \
    --file=/var/backups/db/appdb.dump appdb
scripts/backup/snapshot.sh \
    --tool restic \
    --repo /srv/restic-pgA \
    --source /var/backups/db \
    --tag pre-migration-$(date -u +%Y%m%dT%H%MZ)
```

Then run a restore drill against the repository:

```bash
utilifex-backup-restore-drill \
    --tool restic \
    --repo /srv/restic-pgA \
    --num-snapshots 1 \
    --files-per-snapshot 10
```

The drill picks its snapshots at random, so it proves the
repository restores rather than this particular snapshot. Don't
proceed until this is green. **A migration without a
verified rollback target is not a migration.**

### 3. Schema synchronization (target ← source)

Schema-only dump from source, restore to target:

```bash
pg_dump -h pgA --schema-only --no-owner --no-privileges \
    --dbname=appdb > /tmp/schema.sql
psql -h pgB --dbname=appdb -f /tmp/schema.sql
```

If the migration includes a major-version upgrade, dump on the
*older* host and restore on the *newer*: a dump restores into a
newer major version.

### 4. Bulk-load big-table data via dump+restore (initial sync)

For tables over 50 GB, logical replication's COPY-then-stream
phase can take hours. Pre-seed via `pg_dump --data-only` of
the largest tables, then let logical replication do the catch-up:

```bash
# Source side:
mkdir -p /tmp/pg-seed
pg_dump -h pgA --data-only --table=public.events appdb \
    | gzip -9 > /tmp/pg-seed/events.sql.gz

# Move it across the wire; after an interruption, run the same
# command again: --partial keeps the partly sent file to resume from.
rsync -ah --partial --info=progress2 /tmp/pg-seed/ pgB-host:/tmp/pg-seed/

# Target side:
gunzip -c /tmp/pg-seed/events.sql.gz | psql -h pgB --dbname=appdb
```

For the rest of the schema, logical replication's initial COPY
is acceptable.

### 5. Set up the publication on source

```sql
-- Source pgA, as a SUPERUSER role:
CREATE PUBLICATION migration_pub FOR ALL TABLES;
```

`FOR ALL TABLES` is the simplest path. For partitioned tables or
selective replication, name them explicitly.

### 6. Set up the subscription on target

```sql
-- Target pgB:
CREATE SUBSCRIPTION migration_sub
  CONNECTION 'host=pgA port=5432 user=replicator dbname=appdb password=...'
  PUBLICATION migration_pub
  WITH (create_slot = true, slot_name = 'migration_sub_slot', copy_data = true);
```

`copy_data = true` is the initial COPY phase. For tables you
pre-seeded in step 4, switch to `copy_data = false` and use
`ALTER SUBSCRIPTION ... REFRESH PUBLICATION`; the exact
incantation depends on table count, and the
[Crunchy Data guide](https://www.crunchydata.com/blog/postgres-migrations-using-logical-replication)
covers it.

### 7. Watch the lag

The monitor reads `pg_stat_replication`, which lives on the
publisher: the subscription shows up there as one walsender. Point
the standard `PG*` variables at the source:

```bash
export PGHOST=pgA PGUSER=ops PGDATABASE=appdb
utilifex-database-replication-lag-monitor --kind postgres \
    --max-lag-sec 30 \
    --json-report=/tmp/lag.json
```

Initial sync produces big numbers. Watch for monotonic decrease in
the `bytes_behind=` value each log line prints; once it is under
1 MB and stable, you're caught up.

For the multi-day soak, run it every 5 minutes from your own crontab
with `--max-lag-sec 300` and the same `PG*` variables, and alert on a
non-zero exit status. Cron's `PATH` does not include `~/.local/bin`,
so name the launcher as
`$HOME/.local/bin/utilifex-database-replication-lag-monitor`. The
JSON report's `counts.over_threshold` holds the number of replicas
over the limit.

### 8. Sequence sync

This is the silent killer of logical-replication migrations:
sequences aren't replicated. After cutover, the target's
sequences are at their initial state and your next INSERT fails
with a unique-key violation.

Generate the sequence-set commands now (so they're ready to run
*just before* cutover):

```bash
psql -h pgA -At -d appdb -c "
SELECT 'SELECT setval(' || quote_literal(quote_ident(schemaname) || '.' || quote_ident(sequencename))
       || ', ' || last_value || ');'
FROM pg_sequences;
" > /tmp/sequence-bumps.sql
```

Re-run this *immediately* before step 11.

### 9. Validate row counts

```bash
# For each table, confirm row counts agree (modulo in-flight):
for tbl in $(psql -h pgA -At -d appdb -c "
SELECT schemaname || '.' || tablename FROM pg_tables
WHERE schemaname IN ('public', 'app');
"); do
  src=$(psql -h pgA -At -d appdb -c "SELECT count(*) FROM $tbl")
  tgt=$(psql -h pgB -At -d appdb -c "SELECT count(*) FROM $tbl")
  printf '%-50s src=%-12d tgt=%-12d delta=%d\n' "$tbl" "$src" "$tgt" "$((src - tgt))"
done
```

Expected: `delta` is 0 or a small positive number (in-flight).
Sustained negative deltas mean replication missed something.

### 10. Plan the cutover

Codify the cutover steps in a runbook. The minimum:

```text
T-30m: notify on-call, freeze deploys.
T-15m: silence noisy alerts.
T-0:   stop writes on source (or set application read-only).
T+30s: confirm replication caught up (lag_sec=0).
T+45s: run sequence-bumps.sql against target.
T+60s: switch app's PGHOST to pgB.
T+90s: smoke-test (read + write to pgB).
T+10m: drop subscription on pgB; drop publication on pgA.
T+24h: keep pgA running but isolated as fallback.
T+7d:  decommission pgA.
```

Silence with [`monitoring/alertmanager-silence.py`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/alertmanager-silence.py):

```bash
utilifex-monitoring-alertmanager-silence add \
    --url "$AM_URL" \
    --matcher database=postgres \
    --duration 1h \
    --author "$USER" \
    --comment "pgA → pgB region migration" \
    --apply \
    --json-report=/tmp/silence.json
SID=$(jq -r '.params.silence_id' /tmp/silence.json)
trap 'utilifex-monitoring-alertmanager-silence expire \
       --url "$AM_URL" --id "$SID" --apply' EXIT
```

The command logs to stderr and prints nothing on stdout, so the
silence ID comes from the JSON report.

### 11. Execute the cutover

Critical step ordering:

1. **Freeze writes.** Either pause the app or
   `ALTER DATABASE appdb SET default_transaction_read_only = ON`
   and reload connections.
2. **Wait for replication catchup.** On the source, the slot's
   `confirmed_flush_lsn` should reach `pg_current_wal_lsn()`:

   ```sql
   SELECT confirmed_flush_lsn, pg_current_wal_lsn()
   FROM pg_replication_slots
   WHERE slot_name = 'migration_sub_slot';
   ```

3. **Run `/tmp/sequence-bumps.sql` on the target.**
4. **Repoint the app** at `pgB` (rolling restart, DNS swap,
   pgBouncer reconfigure, etc.).
5. **Smoke-test** with a read AND a write.
6. **Drop the subscription**:

   ```sql
   DROP SUBSCRIPTION migration_sub;
   ```

7. **Drop the publication on source.**

### 12. Run the slow-query extractor on both ends post-cutover

The new region's machine class / cache state may surface slow
queries that didn't exist on the old host. Capture a baseline
immediately:

```bash
PGHOST=pgB utilifex-database-slow-query-extractor \
    --top 25 --order total_time --reset \
    --json-report=/var/log/post-migration-slow.json
```

Re-capture 24 hours later to find the steady state.

### 13. Post-migration validation

- Run [`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md)
  on the new host: backups must work end-to-end before pgA is
  decommissioned.
- Run `utilifex-database-replication-lag-monitor --kind postgres`
  with the `PG*` variables pointing at pgB, which lists pgB's
  *own* replicas (you have replicas on the new host, right?).
- Run `utilifex-database-migration-safety-checker` (held) against any post-cutover
  migrations: those land in a fresh region with potentially
  different load characteristics.

## Verification

- `utilifex-database-replication-lag-monitor --max-lag-sec 30`,
  run against pgA, stays green during the soak. It also fails a standby
  more than `--max-bytes-behind` bytes of WAL behind (1 GiB by default),
  so a standby that reports a small time lag while far behind in WAL is
  still caught; pass a smaller value for a stricter soak.
- Row-count diffs are zero post-cutover.
- App writes land on pgB (verify via `pg_stat_activity` on pgB
  showing the app's user in `usename` and the app hosts in
  `client_addr`).
- The first DR drill against the new host succeeds
  ([`docs/recipes/disaster-recovery-drill.md`](disaster-recovery-drill.md)).

## Rollback

The whole point of this runbook is that pgA stays alive
throughout. Rollback within the cutover window:

1. Repoint the app back at pgA (writes resume on pgA).
2. Drop the subscription on pgB.
3. Investigate; re-run the migration when the cause is fixed.

Rollback after several hours: data has diverged. Choose:

- Re-replicate pgB → pgA in reverse (fast if the diff is small).
- Take the outage and restore pgA from the step-2 backup.
- Reconcile the diff manually (only viable for small datasets).

This is why step 2's backup matters.

## Anti-patterns

- **Skipping step 2.** "There is a recent backup" is meaningless
  unless verified by `restore-drill.py`. The migration is the
  riskiest day of the year for the database.
- **Forgetting sequences (step 8).** First INSERT after
  cutover fails; you have a half-migrated database; rollback is
  expensive. **Test the sequence bump script in staging first.**
- **DDL during the soak window.** Logical replication doesn't
  carry it; the subscriber's schema drifts; the next replicated
  INSERT fails. Freeze schema changes for the duration.
- **Doing this without a soak.** Initial sync of a 100 GB DB can
  take 6 hours. Find that out 6 days before, not 6 minutes
  before.
- **Cutting over without measuring lag in seconds.** Bytes-
  behind can lie if WAL is small but transactions are large.
- **No rollback target.** A migration without a safety net is
  one disk failure from a Sunday-night incident.

## See also

- [`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md)
- [`database/recipes/safe-postgres-migration.md`](https://github.com/avitai/utilifex/blob/main/scripts/database/recipes/safe-postgres-migration.md)
- [`database/recipes/replication-incident-triage.md`](https://github.com/avitai/utilifex/blob/main/scripts/database/recipes/replication-incident-triage.md)
- [Crunchy Data: Postgres Migrations Using Logical Replication](https://www.crunchydata.com/blog/postgres-migrations-using-logical-replication)
- [Severalnines: Migration and upgrades: near zero-downtime](https://severalnines.com/blog/migration-and-upgrades-achieving-near-zero-downtime-in-postgresql/)
- [`docs/recipes/disaster-recovery-drill.md`](disaster-recovery-drill.md)
