# `database`: third-party tools decision matrix

> The four scripts in this category are runtime ops glue. This
> matrix picks the bigger pieces of the database ecosystem alongside
> them.

## Quick verdict

- **Use [Squawk](https://squawkhq.com/) for Postgres migration linting.**
  Rust binary, fast, well-tested rules for lock hazards. Atlas's
  lint is no longer free, so Squawk is the default free choice. The
  `migration-safety-checker.py` (held) script is the Python alternative with its
  rules in plain view, for projects that already run utilifex.
- **Use [pgroll](https://github.com/xataio/pgroll) for production
  migrations.** It implements the multi-step pattern (start dual-
  schema, backfill, swap, drop) so unsafe changes become safe.
  Heavier than Squawk; the right call when ops takes precedence
  over migration ergonomics.
- **Use [`dbmate`](https://github.com/amacneil/dbmate)** for
  plain-SQL migrations: tiny, language-agnostic, treats the
  filesystem as the source of truth. The right pick when the team
  is a polyglot or the ORM is in the way.
- **Use [`sqitch`](https://sqitch.org/)** for tag-based migrations
  with proper rebase/revert support. Mature; lower velocity than
  dbmate.
- **Use [Flyway](https://flywaydb.org/) or
  [Liquibase](https://liquibase.com/)** if your shop is already on
  the JVM and the team prefers the XML/YAML changelog model. Both
  are mature and proprietary-tier-supported; less momentum than
  the Atlas/dbmate ecosystem.
- **Use [pgBackRest](https://pgbackrest.org/) for Postgres backups.**
  The gold standard: incremental, parallel, S3-aware, encrypted.
  Outclasses ad-hoc `pg_dump` for any production setup.
- **Use [Percona XtraBackup](https://www.percona.com/software/mysql-database/percona-xtrabackup)
  for MySQL hot backups.** Equivalent role: incremental, online,
  doesn't lock writes.
- **Use `pg_stat_statements`** as the primary slow-query view on
  Postgres. The `slow-query-extractor.py` script reads it. For richer
  observability (query plans, wait events) consider
  [`pg_stat_monitor`](https://github.com/percona/pg_stat_monitor)
  (Percona's superset) or [`pgwatch`](https://github.com/cybertec-postgresql/pgwatch)
  for full continuous monitoring. `pgwatch2` is archived; its
  maintainers point to `pgwatch` as its successor.
- **Use [PgBouncer](https://www.pgbouncer.org/) for connection
  pooling.** The alternative is
  [`pgcat`](https://github.com/postgresml/pgcat) (Rust, newer,
  multi-cluster).
- **Use [`pgvector`](https://github.com/pgvector/pgvector)** for
  embedding storage in Postgres, for apps that don't want a separate
  vector database.

## Comparison

### Migration tools

| Tool | Status | Strengths | Weaknesses |
|---|---|---|---|
| **Atlas** | mixed (CLI free; lint paywalled) | Best DX overall; declarative schema-as-code; CLI is great | Lint is a paid feature; free alternatives now favoured |
| **Squawk** | active (Rust) | Fast; broad Postgres rule library; one binary | Postgres-only; rules less ergonomic than Atlas |
| **`migration-safety-checker.py` (held)** (this) | this category | No database connection or extra binary; readable regex rules; CI-friendly | Postgres-only; smaller rule set than Squawk |
| **pgroll** | active | Implements safe-step pattern (start, backfill, swap) | Heavier; you write changes its way |
| **dbmate** | active | Plain SQL; filesystem-as-source; language-agnostic | No declarative-schema support; manual lint |
| **sqitch** | active | Tag-based; mature revert | Steeper ramp; verbose |
| **Flyway** | active (commercial-tier) | Mature; JVM ecosystem; great IDE plugins | Proprietary tiers; less momentum |
| **Liquibase** | active (commercial-tier) | XML/YAML changelogs; mature | Verbose; dated UX |

### Backups (Postgres / MySQL)

| Tool | DB | Strengths | Weaknesses |
|---|---|---|---|
| **pgBackRest** | Postgres | Gold standard: incremental, parallel, S3, encrypted, deduped | Postgres-only; setup once-only learning curve |
| **`pg_dump` / `pg_restore`** | Postgres | Always-available; logical (portable) | Slow for big DBs; no incremental |
| **WAL streaming** (incl. wal-g, wal-e) | Postgres | Continuous protection; PITR | More moving parts than pgBackRest |
| **Percona XtraBackup** | MySQL | Hot online backup; incremental; doesn't lock | InnoDB-tuned (MyISAM is best-effort) |
| **`mysqldump`** | MySQL | Always-available; logical | Locks tables (FLUSH TABLES); not for big DBs |

### Slow-query / observability

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`pg_stat_statements`** | n/a (the reference) | Built-in; cumulative; aggregated | No query plans / wait events |
| **`pg_stat_monitor`** | pg_stat_statements at high depth | Adds plan + wait-event capture; Percona-maintained | Extra extension; more disk |
| **`pg_stat_activity`** | top for DB | Snapshot of currently-running queries | No history |
| **`pg_buffercache`** | guessing what's hot | Shows pages currently in shared_buffers | Just CSV; needs interpretation |
| **`pgwatch`** (successor of the archived `pgwatch2`) | manual scripts | Continuous; Grafana dashboards | Heavier: a daemon and a store for its metrics |
| **MySQL Performance Schema `events_statements_summary_by_digest`** | n/a | The reference for MySQL slow queries | Easy to mis-tune |
| **`mysql.slow_log` table** | log file | Queryable | Adds load; not the primary path |

### Connection pooling

| Tool | Strengths | Weaknesses |
|---|---|---|
| **PgBouncer** | Mature; tiny; widely deployed | Single-cluster; configuration footguns |
| **pgcat** | Rust; multi-cluster; load-balancing | Newer; less proven in production |
| **odyssey** | Yandex's PgBouncer alternative; thread-per-connection | Smaller community |
| **ProxySQL** (MySQL) | Query routing, caching, mirroring | Not a pure pooler |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `migration-safety-checker.py` (held) | Squawk, Atlas lint, pg-migration-lint | Plain Python with readable regex rules; fewer rules than Squawk but covers the lock-hazard list. |
| `replication-lag-monitor.py` | `pgwatch`, vendor cloud monitoring | Stand-alone; one-shot; CI-friendly; no daemon. |
| `slow-query-extractor.py` | `pg_stat_monitor` UIs, vendor consoles | One-shot extraction; pairs cleanly with `--reset` for postmortems. |
| `dump-rotator.sh` | logrotate, pgBackRest's own retention | General-purpose; no DB knowledge needed; works for any "directory of dumps". |

## What this toolkit does not replace

- **The DB engine.** The scripts use Postgres / MySQL; they do not
  reinvent them.
- **A migration framework.** Pick Squawk + dbmate, or Flyway, or
  pgroll. The toolkit's linter is one component, not a framework.
- **Continuous DB monitoring.** Run `pgwatch` / `pg_stat_monitor` /
  vendor cloud monitoring. The scripts here are ad-hoc + cron tools.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| `psql -f migration.sql` | "It locked prod for 6 minutes" | `migration-safety-checker.py` (held) | [`safe-postgres-migration.md`](recipes/safe-postgres-migration.md) |
| Atlas free-tier | "Lint left the free tier" | Squawk OR the toolkit's checker | [`safe-postgres-migration.md`](recipes/safe-postgres-migration.md) |
| Manually checking pg_stat_replication | "Did anyone notice the replica froze?" | `replication-lag-monitor.py` cron | [`replication-incident-triage.md`](recipes/replication-incident-triage.md) |
| Eyeballing slow log | "Hard to find the worst query" | `slow-query-extractor.py` | [`pg-slow-query-postmortem.md`](recipes/pg-slow-query-postmortem.md) |
| `find /backups -mtime +30 -delete` | "Risk of nuking the wrong files" | `dump-rotator.sh` (dry-run by default) | - |
