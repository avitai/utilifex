# `database`: guide

> Migration safety, replication monitoring, slow-query triage, dump
> rotation. The four shipped here answer:
>
> *Will this migration take production down?*
> *Is the read replica behind the primary?*
> *Why is the database slow today?*
> *Are old `pg_dump` files eating disk?*

## What's in here

| Script | What it does |
|---|---|
| [`migration-safety-checker.py`](migration-safety-checker.py) (held) | Lint `.sql` migration files for zero-downtime hazards. Severity-graded findings (`page` / `ticket` / `info`). Encodes the Postgres lock-hazard playbook: `CREATE INDEX` and `DROP INDEX` without `CONCURRENTLY`, `ADD COLUMN ... NOT NULL DEFAULT <volatile>`, `ADD CONSTRAINT UNIQUE`, `ALTER COLUMN TYPE`, `DROP COLUMN`, `RENAME COLUMN`, `UPDATE` without `WHERE`, missing `lock_timeout`. Comments are read as PostgreSQL reads them (not inside strings or dollar quotes). A path with no `.sql` file, or an unreadable file, is exit 2. |
| [`replication-lag-monitor.py`](replication-lag-monitor.py) | Read `pg_stat_replication` on the Postgres primary, or `SHOW REPLICA STATUS` on a MySQL 8.0.22+ replica. Per-replica `replay_lag` (Postgres) or `Seconds_Behind_Source` (MySQL, every channel), plus WAL bytes not yet replayed on Postgres. Exit 1 when a replica exceeds `--max-lag-sec` or `--max-bytes-behind`, is not streaming, has a stopped replication thread, or none is connected; 2 when the lag cannot be measured. |
| [`slow-query-extractor.py`](slow-query-extractor.py) | Read `pg_stat_statements` for top-N queries by `total_exec_time`/`mean_exec_time`/`calls`/`rows`. Optional `pg_stat_statements_reset()` after capture; a reset that fails is exit 2. Prints a fixed-width table through the log (stderr); the JSON report carries counts only. |
| [`dump-rotator.sh`](dump-rotator.sh) | Rotate dump files in a directory by `--keep-count N` and/or `--keep-time DAYS`. General-purpose (works for `pg_dump`, `mysqldump`, or any directory of dump files). Dry-run by default. Never deletes the newest file or anything outside `--path`, reads names null-separated, and refuses a run that would delete more than `--max-delete` (default 25) files. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`. The Python tools that
connect to a database read connection info from the standard libpq /
mysql env vars (`PG*` / `MYSQL_*`); there is no
`utilifex`-specific config layer.

## Why these four (and not all the obvious tools)?

Left out on purpose: `backup-restore-tester`, `atlas-lint-precommit`, `pgvector-index-tuner`. The reasons:

- **`backup-restore-tester`** would substantially overlap with
  [`scripts/backup/restore-drill.py`](../backup/restore-drill.py).
  The backup category is the right home for the "is this restorable?"
  test; this category is for *runtime* operational tooling.
- **`atlas-lint-precommit`** would wrap the Atlas lint command, which
  [went paywalled](https://dev.to/mickelsamuel/atlas-paywalled-their-migration-linter-here-are-your-free-alternatives-4god).
  The toolkit ships its own free linter (`migration-safety-checker.py` (held))
  instead.
- **`pgvector-index-tuner`** is too domain-specific (vector search
  ANN parameters).

The four shipped here are **vendor-neutral, env-driven, CI-friendly**
and answer the four questions above.

> :warning: **Atlas paywall.** The `atlas migrate lint` command is no
> longer in Atlas's free plan. If you were using Atlas-the-tool primarily
> for its lint, this category's `migration-safety-checker.py` (held) is
> the open-source replacement; if you were using Atlas for full
> declarative schema-as-code, [Squawk](https://squawkhq.com/) (Rust)
> is the most-established free linter and is documented in the
> decision matrix. Atlas-the-CLI (apply, plan, format) remains free.

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-database-<name>`.

1. **First, `migration-safety-checker.py` (held) as a pre-commit hook.**
   Catches the worst lock hazards before the diff lands.
   Recipe: [`safe-postgres-migration.md`](recipes/safe-postgres-migration.md).
2. **Next, `replication-lag-monitor.py` on a 1-minute cron.**
   Wire the JSON to your alert pipeline. Page on
   `over_threshold > 0`. Recipe:
   [`replication-incident-triage.md`](recipes/replication-incident-triage.md).
3. **Then `dump-rotator.sh` weekly.** Pair with whatever
   tool produces dumps; this just keeps the dir tidy.
4. **First "DB is slow today", `slow-query-extractor.py`.** Run
   ad-hoc; review the table it prints; feed into a postmortem.
   Recipe:
   [`pg-slow-query-postmortem.md`](recipes/pg-slow-query-postmortem.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape
  as every other category.
- `--dry-run` for the writers (`utilifex-database-dump-rotator --apply` is
  required to actually delete; `utilifex-database-migration-safety-checker (held)
  --dry-run` lists files without scanning).

## Universal escape hatches

- `utilifex-database-migration-safety-checker --fail-on ticket` (held) for stricter
  gating (catches DROP COLUMN, ALTER COLUMN TYPE, etc.).
- `utilifex-database-replication-lag-monitor --max-lag-sec 0` to fail on *any*
  lag (useful for synchronous-replica setups).
- `utilifex-database-slow-query-extractor --reset` to clear the statistics view
  after capture: pairs nicely with a "fresh window" postmortem.
- `utilifex-database-dump-rotator --keep-count 0 --keep-time 30` to enforce only
  age-based retention (any file older than 30 days regardless of
  count, except the newest, which is always kept).

## A word on permissions

- `migration-safety-checker.py` (held): read-only on filesystems; no DB
  connection.
- `dump-rotator.sh`: no DB connection; with `--apply` it deletes files
  in `--path`, so it needs write access to that directory.
- `replication-lag-monitor.py`: needs a DB role with SELECT on
  `pg_stat_replication` on the primary (Postgres) or the
  `REPLICATION CLIENT` privilege on the replica (MySQL).
- `slow-query-extractor.py`: needs `pg_read_all_stats` or
  superuser on Postgres.

## See also

- [`decision-matrix.md`](decision-matrix.md): Atlas vs Squawk vs
  pgroll; dbmate vs sqitch vs Flyway vs Liquibase; pgBackRest vs
  Percona XtraBackup; pg_stat_statements vs pg_stat_monitor;
  PgBouncer; pgvector.
- [`recipes/safe-postgres-migration.md`](recipes/safe-postgres-migration.md):
  wire the safety-checker into a PR gate.
- [`recipes/replication-incident-triage.md`](recipes/replication-incident-triage.md):
  runbook for "the replica is behind."
- [`recipes/pg-slow-query-postmortem.md`](recipes/pg-slow-query-postmortem.md):
  turn pg_stat_statements into a one-pager.
