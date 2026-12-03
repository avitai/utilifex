# Recipe: turn pg_stat_statements into a one-pager

**Uses held scripts.** This recipe uses `migration-safety-checker.py` (held), which is held because statements are matched by pattern, not parsed, so unsafe forms its README names pass.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** when "the database is slow today", you have a
> repeatable 10-minute workflow that produces a postmortem
> identifying which queries to fix and what each change buys.

## Why bother?

`pg_stat_statements` is the canonical Postgres slow-query view, but
its raw output is wide and hard to scan. The extraction script
collapses each query's whitespace, cuts long queries to 240
characters, sorts by total time (the right metric: a 100ms query
called 100k times is a worse problem than a 10s query called once),
and prints a fixed-width table suitable for pasting into a doc. It
reads the Postgres 13+ column names (`total_exec_time`,
`mean_exec_time`).

## Prerequisites

- `pg_stat_statements` enabled:

  ```ini
  shared_preload_libraries = 'pg_stat_statements'
  ```

  Then in the DB: `CREATE EXTENSION pg_stat_statements;`
- A DB role with `pg_read_all_stats` (or superuser).
- Connection info in standard `PG*` env vars:

  ```bash
  export PGHOST=db.internal PGUSER=ops PGDATABASE=appdb
  # PGPASSWORD optionally; better to use ~/.pgpass
  ```

- utilifex installed with `bin/install.sh --include-held`, so the
  `utilifex-database-*` commands exist.

## Steps

### 1. Snapshot before the change window

```bash
utilifex-database-slow-query-extractor \
    --top 25 \
    --order total_time \
    --json-report=/tmp/slow-before.json \
    2> /tmp/slow-before.txt
```

The table is written through the log, which goes to stderr, hence
`2>`. Save both outputs. The text file holds the table; the JSON
report holds only counts (rows returned, highest total and mean
time).

### 2. (Optional) reset and watch

If your slow window is *now*, reset the cumulative stats so you
capture only the current period:

```bash
utilifex-database-slow-query-extractor \
    --top 25 --order total_time --reset
```

Wait 10-30 minutes. Then:

```bash
utilifex-database-slow-query-extractor \
    --top 25 --order total_time \
    --json-report=/tmp/slow-window.json \
    2> /tmp/slow-window.txt
```

The output now reflects only what ran in the watched window.

### 3. Read the table

Top-of-table is the most-total-time query. The columns are `calls`,
`total`, `mean`, `stddev`, `rows` and `query` (excerpts below show
the relevant ones). Three patterns:

**Pattern A: A single fat query.**

```text
calls  total      mean     query
12     8500.3ms   708.4ms  SELECT * FROM orders WHERE created_at > $1 ...
```

*Diagnosis:* one slow query. Run `EXPLAIN (ANALYZE, BUFFERS)` against it.

**Pattern B: A many-times-small query.**

```text
calls    total      mean    query
210000   3500.1ms   0.0ms   SELECT id FROM users WHERE email = $1
```

*Diagnosis:* the call rate is the problem, not per-call latency.
Cache the result (Redis), batch the calls (SELECT WHERE email = ANY($1)),
or add a covering index.

**Pattern C: Internal noise.**

```text
calls   total     query
500000  4000.1ms  SELECT pg_advisory_xact_lock($1)
```

*Diagnosis:* application is over-locking. Read the call site.

### 4. Pick three to fix

Land in the postmortem doc, three lines max per query:

> **Q1**: `SELECT * FROM orders WHERE created_at > $1 AND status = $2`
>
> - 8.5s/window; 12 calls; 708ms mean.
> - Missing index on `(status, created_at)`. Create it CONCURRENTLY.
> - Expected: a large reduction (rough estimate; needs EXPLAIN ANALYZE).

Don't pick more than three per cycle. Three measurable wins beat
ten fixes that obscure their effect.

### 5. EXPLAIN before changing

```bash
psql -c "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT ...your query..." > q1-before.json
```

Save it; re-run after the fix and diff. The
`Buffers: shared hit=N read=M` line is the most actionable: high
`read=` means cold-cache disk reads.

### 6. Land the fix

Whatever the fix is (index, query rewrite, app-side cache),
apply it through your migration tool. Use
[`migration-safety-checker.py`](../migration-safety-checker.py) (held)
on the migration file:

```bash
# migration-safety-checker.py is held, not yet released (its --help says why)
utilifex-database-migration-safety-checker \
    --path migrations/V042__add_orders_index.sql --fail-on page
```

### 7. Verify after

```bash
utilifex-database-slow-query-extractor \
    --top 25 --order total_time \
    --json-report=/tmp/slow-after.json \
    2> /tmp/slow-after.txt
```

Compare `/tmp/slow-after.txt` with `/tmp/slow-before.txt` (each log
line starts with a timestamp, so a raw `diff` marks every line). The
previously-#1 query should no longer be in the top 25 (or be
substantially lower in total time). Land both tables in the
postmortem.

## Verification

- Postmortem doc has: snapshots before+after, three queries
  fixed, `EXPLAIN ANALYZE` evidence, and the migration commit hash.
- App p99 latency (or whatever your SLI is) reflects the fix.

## Rollback

The slow-query extractor is read-only. The `--reset` flag is
destructive (clears cumulative stats); recovery is "wait for
data to accumulate again." If you need to preserve cumulative
stats, *don't* pass `--reset`.

The migration that landed the fix is rolled back through your
migration tool: outside the scope of this recipe.

## Anti-patterns

- **Sorting by `mean_time` for the headline list.** A query that
  ran once for 10 seconds isn't your problem; one that runs
  100k times for 10ms each is. Use `total_time`.
- **Fixing 20 queries in one PR.** No idea which one moved the
  needle. Three at a time.
- **Trusting `pg_stat_statements.calls` after a `pg_stat_reset()`
  on something else**: every `reset_*` function clears its own
  bucket, but inter-extension state can drift. Use
  `pg_stat_statements_reset()` and only that.
- **Adding indexes blindly.** An index improves reads at the cost
  of writes; if the slow query runs once a day but the table is
  written 100k times an hour, you've made things worse.
- **Running the extractor without `pg_read_all_stats`.** A
  non-privileged user sees other users' query text as
  `<insufficient privilege>`, so you can't tell which queries
  matter most.
