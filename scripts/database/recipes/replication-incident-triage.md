# Recipe: replication-incident-triage runbook

> **Outcome:** when on-call gets paged for "replica behind primary",
> they have a one-page runbook that turns "the replica is broken"
> into a specific failure class within 5 minutes.

## Why bother?

Replication lag has half a dozen distinct causes; the *symptom*
(`Seconds_Behind_Source > 60` or `lag_sec > 60`) is identical for
all of them. Diagnosing them needs different next steps:

1. **Single-threaded SQL applier on the replica** (MySQL primarily).
   Fix: enable `replica_parallel_workers` with LOGICAL_CLOCK.
2. **Big transaction on the primary**. Fix: split the transaction.
3. **Missing index on the replica.** Fix: backfill the schema.
4. **Network saturation.** Fix: enable binlog/WAL compression.
5. **DDL serialization.** Fix: pgroll / online-DDL-tools.
6. **Replica disk full / IO saturation.** Fix: capacity.

The runbook below prescribes the order to check.

## Prerequisites

- `replication-lag-monitor.py` running on a 1-minute cron, alert
  pipeline configured to page on `over_threshold > 0`.
- utilifex installed with `bin/install.sh`, so the
  `utilifex-database-replication-lag-monitor` command exists.
- Read access to both primary and replica (DB role with SELECT on
  monitoring views; SSH for system metrics).

## Steps

### 1. Confirm the alert

The script reads no connection settings itself: it runs `psql`
(`--kind postgres`, the default) or `mysql` (`--kind mysql`) with its
own environment, so whatever those clients read from the environment
picks the server, for `psql` the standard `PG*` variables (`PGHOST`,
`PGUSER` and so on). The script only records, in the report's
`params.env_pg` and `params.env_mysql`, the names of the variables
that start with `PG`, `MYSQL_` or `MARIADB_`, never their values. For
Postgres point the connection at the **primary**, since the script
reads `pg_stat_replication` there.

```bash
utilifex-database-replication-lag-monitor \
    --kind postgres \
    --max-lag-sec 0 \
    --json-report=/tmp/lag.json
jq '.counts, .errors[]?' /tmp/lag.json
```

(For MySQL: `--kind mysql`, with the connection pointing at the
**replica**, since it runs `SHOW REPLICA STATUS` there.)

What the script calls lag: for Postgres, `replay_lag` from
`pg_stat_replication`, and it also compares the WAL bytes the standby
has not yet replayed (`pg_current_wal_lsn()` minus `replay_lsn`) with
`--max-bytes-behind` (default 1 GiB); for MySQL, `Seconds_Behind_Source`
on each channel. It exits 1 when a replica is over either limit, a
standby is not `streaming`, a MySQL replication thread is not running,
no standby is connected at all, or the server does not answer. A NULL
`replay_lag` passes only on a standby that is caught up (0 bytes
behind), the idle state PostgreSQL documents; any other unknown lag is
exit 2, as is a query that fails.

If lag is now back under threshold by the time you respond, note
the alert in the postmortem channel ("intermittent: peak lag
NN seconds at HH:MM") and close out. Otherwise continue.

### 2. Check both ends

On the **primary**:

```bash
# Postgres
psql -c "SELECT * FROM pg_stat_replication"
# MySQL
mysql -e "SHOW REPLICAS"
```

Confirm the replica is **connected** (a row exists, IO/SQL threads
running). If the replica is disconnected:

- Postgres `pg_stat_replication` shows nothing → the WAL streaming
  connection died. Check `journalctl -u postgresql -n 100` for
  reason; common causes: WAL retention exhausted on primary
  (`max_wal_size` / `wal_keep_size`), network blip, replica
  process crashed.
- MySQL `Replica_IO_Running=No` → check `Last_IO_Error`. Common
  causes: bad credentials, GTID mismatch, network.

### 3. Quantify

On the **replica**:

```bash
# Postgres replica
psql -c "
SELECT
  CASE WHEN pg_is_in_recovery()
    THEN EXTRACT(EPOCH FROM (now() - pg_last_xact_replay_timestamp()))
    ELSE 0
  END AS replay_lag_sec,
  pg_last_wal_receive_lsn(),
  pg_last_wal_replay_lsn()
"

# MySQL replica
mysql -e "SHOW REPLICA STATUS\G"  # look at Seconds_Behind_Source
```

Two distinct numbers:

- **Receive lag**: how far behind WAL/binlog the replica's
  *receiver* is. Network or primary throughput problem.
- **Replay lag**: how far behind the *applier* is. CPU/IO on
  the replica side.

Big receive lag with small replay lag → the replica is keeping up
with what it has but the network is slow. Big replay lag with small
receive lag → the replica has the data but can't apply it fast
enough.

### 4. Triage by class

| Symptom on replica | Likely cause | Next step |
|---|---|---|
| Replay lag growing; CPU pegged on one core | Single-threaded applier | (MySQL) `SET GLOBAL replica_parallel_workers=8; SET GLOBAL replica_parallel_type='LOGICAL_CLOCK';` then `STOP REPLICA SQL_THREAD; START REPLICA SQL_THREAD;` |
| Replay lag growing; many cores busy | Big transaction on primary | Look at primary's slow log: `SELECT * FROM pg_stat_activity WHERE state='active' ORDER BY query_start LIMIT 5;` |
| Replay lag flat; %iowait > 50% | Replica disk IO bottleneck | Check `iotop`, `iostat -x 1 5`. Capacity issue. |
| Both lags growing; primary CPU low | Network saturation | `iperf3 -c <primary>` from replica; check switch port stats |
| Sudden disconnect with `WAL retention` error | Primary recycled WAL too quickly | Set `wal_keep_size` higher or use a replication slot |
| `ERROR: duplicate key value violates ...` in replica log | Schema drift (missing column / index on replica) | Re-sync schema; `pg_basebackup` from primary in worst case |

### 5. Capture the evidence

Save the JSON for the postmortem:

```bash
cp /tmp/lag.json incident-$(date -u +%Y%m%dT%H%MZ)-replication-lag.json
```

Add the `pg_stat_replication` / `SHOW REPLICA STATUS` snapshot;
`vmstat 1 10` from the replica; the primary's slow-log entries
during the incident window.

### 6. Mitigate

Apply the matching fix from step 4, then watch whether the replica
catches up. Re-run the monitor; its `lag=` and `bytes_behind=` values
should fall from run to run:

```bash
watch -n 30 'utilifex-database-replication-lag-monitor --kind mysql --max-lag-sec 60'
```

### 7. Postmortem in one page

The JSON reports gathered in step 5 are the evidence; the
postmortem is short:

- Started: $(jq -r .started_at /tmp/lag.json)
- Peak lag: $(jq -r .counts.max_lag_ms /tmp/lag.json) ms
- Class (from step 4):
- Mitigation:
- Permanent fix (capacity / config / migration):

## Verification

- After the fix, `utilifex-database-replication-lag-monitor` exits
  0 for 10 consecutive minutes: every replica is connected, streaming
  and within both limits.
- `pg_last_xact_replay_timestamp()` is within seconds of `now()`
  on the replica.
- The alert clears in your alert system.

## Rollback

Most mitigations in step 4 are runtime config changes; revert by
setting the same parameters back to the prior value. For
schema-drift fixes (missing index on replica), the new index
**stays**: that's the intended outcome.

## Anti-patterns

- **Restarting the replica without diagnosing.** Fixes a stuck IO
  thread but loses the chance to learn what went wrong.
- **Promoting the replica to primary because lag is high.** Lag
  is a symptom, not a primary failure. Don't trade replication
  state for fresh confusion.
- **Setting `--max-lag-sec 600`** to "make the alert quieter."
  10-minute lag means writes from 10 minutes ago aren't on the
  replica. If the primary fails over now, you lose those writes.
- **Forgetting the `pg_replication_slots` cleanup.** A slot left
  behind by a since-removed replica retains WAL forever, and your
  primary's disk fills silently.
