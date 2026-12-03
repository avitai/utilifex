#!/usr/bin/env python3
r"""Purpose: alert when Postgres / MySQL replication lag exceeds a threshold.

Tags: database, postgres, mysql, replication, monitoring
Deps-Required:
Deps-Optional: psql mysql
OS: both
Status: released

Queries the standard replication-status views via the vendor CLIs
(`psql` for Postgres; `mysql` for MySQL) and reports per-replica lag.
Subprocess shells the queries so we don't pull in a Python DB driver
as a hard dep: the workhorses are scripted DBA queries, not ORM
calls.

Postgres, run on the primary (a standby refuses pg_current_wal_lsn()):
    SELECT application_name, client_addr,
           EXTRACT(EPOCH FROM replay_lag),
           pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn),
           state
    FROM pg_stat_replication;
  Each standby must be streaming, within --max-lag-sec and within
  --max-bytes-behind. A NULL replay_lag passes only in the state
  PostgreSQL documents as normal: caught up (0 bytes behind) and idle.
  Rows of a WAL sender sending a base backup (state `backup`) are not
  standbys and are left out. No standby at all is a finding.

MySQL, run on the replica (8.0.22+ syntax, SHOW SLAVE STATUS before):
    SHOW REPLICA STATUS\G
  Every channel must have Replica_IO_Running and Replica_SQL_Running
  `Yes` and Seconds_Behind_Source within --max-lag-sec. A server with no
  replication configured is a finding.

Exit 0 when every replica is within the limits; 1 when one is not, or the
server did not answer or timed out; 2 when nothing could be measured (a
missing client, a query error, output that could not be read, or a lag
that is unknown in a state the vendor does not document as normal).

Connection info comes from the vendor's standard env vars (no
utilifex-specific config):

    Postgres: PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE.
    MySQL:    MYSQL_HOST/MYSQL_TCP_PORT/MYSQL_PWD, or an option file.

Examples:
  replication-lag-monitor.py --kind postgres --max-lag-sec 60
  replication-lag-monitor.py --kind postgres --max-bytes-behind 268435456
  replication-lag-monitor.py --kind mysql --max-lag-sec 30 \
      --json-report=/var/log/repl-lag.json
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from dataclasses import dataclass
from typing import Annotated, Final, Literal

import typer

from utilifex.cli import (
    MAX_TIMEOUT_SECONDS,
    DryRun,
    JsonReport,
    LogLevel,
    ShowVersion,
    build_app,
    fail,
    finalize_report,
    get_context,
    prepare_context,
)
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="replication-lag-monitor",
    category="database",
    help_text="Alert when Postgres/MySQL replication lag exceeds a threshold.",
)

DEFAULT_MAX_LAG_SEC: Final = 60
DEFAULT_MAX_BYTES_BEHIND: Final = 1024**3
DEFAULT_TIMEOUT_SEC: Final = 15
FIELD_SEP: Final = "\x1f"
NULL: Final = "NULL"
PG_FIELDS: Final = 5

PG_QUERY: Final = (
    "SELECT application_name, COALESCE(client_addr::text, 'local'), "
    # replay_lag, not now() - reply_time: reply_time is the send time of the standby's
    # last reply message, which says nothing about how far behind its replay is.
    "COALESCE(EXTRACT(EPOCH FROM replay_lag)::text, 'NULL'), "
    "COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)::bigint::text, 'NULL'), "
    "state FROM pg_stat_replication"
)
# psql's documented exit statuses ("Exit Status" in the psql manual).
PSQL_CONNECTION_BAD: Final = 2
# MySQL client errors that mean the server did not answer (Client Error Message Reference):
# 2002 local socket, 2003 TCP connect, 2005 unknown host, 2006 server gone, 2013 lost.
_MYSQL_UNREACHABLE: Final = re.compile(r"^ERROR (2002|2003|2005|2006|2013) ", re.MULTILINE)
_MYSQL_SYNTAX_ERROR: Final = re.compile(r"^ERROR 1064 ", re.MULTILINE)


@dataclass(frozen=True, slots=True)
class Replica:
    """One replica's lag snapshot; `lag_sec` and `bytes_behind` are None when unknown."""

    name: str
    addr: str
    lag_sec: float | None
    bytes_behind: int | None
    state: str
    problem: str = ""


class QueryError(Exception):
    """A query that measured nothing; `exit_code` is 1 when the server did not answer."""

    def __init__(self, message: str, exit_code: int) -> None:
        """Keep the exit status the failure maps to."""
        super().__init__(message)
        self.exit_code = exit_code


def _run_client(argv: list[str], timeout: int) -> tuple[int, str, str]:
    """Run a client; return (rc, stdout, stderr). A timeout is the server not answering."""
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            argv, check=False, capture_output=True, text=True, timeout=timeout
        )
    except subprocess.TimeoutExpired as e:
        raise QueryError(f"{argv[0]} timed out after {timeout}s", 1) from e
    except OSError as e:
        raise QueryError(f"could not run {argv[0]}: {e}", 2) from e
    return proc.returncode, proc.stdout, proc.stderr


def _number(text: str, what: str, line: str) -> float | None:
    if text == NULL:
        return None
    try:
        return float(text)
    except ValueError as e:
        raise QueryError(f"unreadable {what} {text!r} in: {line!r}", 2) from e


def _parse_pg_row(line: str) -> Replica | None:
    """One pg_stat_replication row; None for a WAL sender that is sending a base backup."""
    parts = line.split(FIELD_SEP)
    if len(parts) != PG_FIELDS:
        raise QueryError(f"unreadable pg_stat_replication row: {line!r}", 2)
    name, addr, lag_text, bytes_text, state = parts
    if state == "backup":
        logger.info("skipping %s: a base backup, not a standby", name or "(unnamed)")
        return None
    lag = _number(lag_text, "replay_lag", line)
    behind = _number(bytes_text, "bytes behind", line)
    return Replica(
        name=name or "(unnamed)",
        addr=addr,
        lag_sec=lag,
        bytes_behind=None if behind is None else int(behind),
        state=state,
        problem="" if state == "streaming" else f"state is {state}, not streaming",
    )


def _query_postgres(timeout: int) -> list[Replica]:
    """Read pg_stat_replication via psql."""
    psql = shutil.which("psql")
    if psql is None:
        raise QueryError("psql not installed", 2)
    argv = [psql, "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-F", FIELD_SEP, "-c", PG_QUERY]
    rc, out, err = _run_client(argv, timeout)
    if rc == PSQL_CONNECTION_BAD:
        raise QueryError(f"psql: the connection to the server went bad: {err.strip()[:200]}", 1)
    if rc != 0:
        raise QueryError(f"psql exited {rc}: {err.strip()[:200]}", 2)
    rows = (_parse_pg_row(line) for line in out.splitlines() if line.strip())
    return [r for r in rows if r is not None]


def _run_mysql(query: str, timeout: int) -> tuple[int, str, str]:
    mysql = shutil.which("mysql")
    if mysql is None:
        raise QueryError("mysql not installed", 2)
    return _run_client([mysql, "-B", "-e", query], timeout)


def _mysql_records(out: str) -> list[dict[str, str]]:
    """Split vertical (backslash-G) output into one dict per row, one row per channel."""
    records: list[dict[str, str]] = []
    for raw in out.splitlines():
        line = raw.strip()
        if line.startswith("***"):
            records.append({})
            continue
        if not line:
            continue
        key, sep, value = line.partition(":")
        if not sep or not records:
            raise QueryError(f"unreadable SHOW REPLICA STATUS line: {raw!r}", 2)
        records[-1][key.strip()] = value.strip()
    return records


def _mysql_replica(fields: dict[str, str]) -> Replica:
    """Judge one channel: both threads running, and a lag that is known."""

    def get(new: str, old: str) -> str:
        return fields.get(new) or fields.get(old) or ""

    io, sql = (
        get("Replica_IO_Running", "Slave_IO_Running"),
        get("Replica_SQL_Running", "Slave_SQL_Running"),
    )
    lag_text = get("Seconds_Behind_Source", "Seconds_Behind_Master")
    problem = ""
    if io != "Yes" or sql != "Yes":
        errors = "; ".join(
            e for e in (fields.get("Last_IO_Error"), fields.get("Last_SQL_Error")) if e
        )
        problem = f"replication threads io={io or '?'} sql={sql or '?'}" + (
            f": {errors}" if errors else ""
        )
    lag = _number(lag_text or NULL, "Seconds_Behind_Source", lag_text)
    return Replica(
        name=fields.get("Channel_Name") or fields.get("Channel_name") or "(default channel)",
        addr=get("Source_Host", "Master_Host") or "?",
        lag_sec=lag,
        bytes_behind=None,
        state=f"io={io},sql={sql}",
        problem=problem,
    )


def _query_mysql(timeout: int) -> list[Replica]:
    """Read SHOW REPLICA STATUS (SHOW SLAVE STATUS before MySQL 8.0.22) via mysql."""
    rc, out, err = _run_mysql("SHOW REPLICA STATUS\\G", timeout)
    if rc != 0 and _MYSQL_SYNTAX_ERROR.search(err):
        rc, out, err = _run_mysql("SHOW SLAVE STATUS\\G", timeout)
    if rc != 0:
        unreachable = _MYSQL_UNREACHABLE.search(err) is not None
        raise QueryError(f"mysql exited {rc}: {err.strip()[:200]}", 1 if unreachable else 2)
    return [_mysql_replica(fields) for fields in _mysql_records(out)]


@dataclass(frozen=True, slots=True)
class Limits:
    """The thresholds a replica is judged against."""

    max_lag_sec: int
    max_bytes_behind: int


def _judge(r: Replica, limits: Limits) -> tuple[int, str]:
    """(0, "") when within the limits, (1, why) for a finding, (2, why) when not measured."""
    if r.problem:
        return 1, r.problem
    if r.bytes_behind is not None and r.bytes_behind > limits.max_bytes_behind:
        return 1, f"{r.bytes_behind} bytes behind > {limits.max_bytes_behind}"
    if r.lag_sec is None:
        if r.bytes_behind == 0:
            logger.info("%s@%s: caught up and idle (lag NULL, 0 bytes behind)", r.name, r.addr)
            return 0, ""
        return 2, "lag unknown (NULL) while not caught up"
    if r.lag_sec > limits.max_lag_sec:
        return 1, f"lag={r.lag_sec:g}s > threshold={limits.max_lag_sec}s"
    return 0, ""


def _judge_all(report: Report, replicas: list[Replica], limits: Limits) -> int:
    rc = 0
    over = 0
    for r in replicas:
        line = f"{r.name}@{r.addr} state={r.state} lag={r.lag_sec}s bytes_behind={r.bytes_behind}"
        verdict, why = _judge(r, limits)
        if verdict == 0:
            logger.info("OK   %s", line)
            continue
        over += verdict == 1
        logger.warning("%s %s: %s", "OVER" if verdict == 1 else "UNKNOWN", line, why)
        report.add_error(f"{r.name}@{r.addr}: {why}")
        rc = max(rc, verdict)
    known = [r.lag_sec for r in replicas if r.lag_sec is not None]
    report.set_count("replicas", len(replicas))
    report.set_count("over_threshold", over)
    # A count is a whole number: the lag in milliseconds keeps a fractional lag's precision.
    report.set_count("max_lag_ms", round(max(known, default=0) * 1000))
    return rc


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    kind: Annotated[
        Literal["postgres", "mysql"],
        typer.Option("--kind", help="Database kind: 'postgres' (run on the primary) or 'mysql'."),
    ] = "postgres",
    max_lag_sec: Annotated[
        int,
        typer.Option("--max-lag-sec", help="A finding when a replica's lag exceeds this.", min=0),
    ] = DEFAULT_MAX_LAG_SEC,
    max_bytes_behind: Annotated[
        int,
        typer.Option(
            "--max-bytes-behind",
            help="Postgres: a finding when a standby's replay is this many WAL bytes behind.",
            min=0,
        ),
    ] = DEFAULT_MAX_BYTES_BEHIND,
    timeout_sec: Annotated[
        int,
        typer.Option(
            "--timeout-sec",
            help="Seconds before a query counts as unanswered.",
            min=1,
            max=MAX_TIMEOUT_SECONDS,
        ),
    ] = DEFAULT_TIMEOUT_SEC,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Alert when replication lag exceeds the threshold.

    Exit 0 within the limits, 1 for a replica outside them, a broken or missing replica, or a
    server that did not answer, 2 when nothing could be measured.
    """
    del show_version
    prepare_context(
        ctx,
        name="replication-lag-monitor",
        category="database",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("replication-lag-monitor", "database")
    report.set_param("kind", kind)
    report.set_param("max_lag_sec", max_lag_sec)
    report.set_param("max_bytes_behind", max_bytes_behind)
    report.set_param("dry_run", cli.dry_run)
    # Record which connection variables are set, never their values.
    report.set_param("env_pg", ",".join(sorted(k for k in os.environ if k.startswith("PG"))))
    report.set_param(
        "env_mysql",
        ",".join(sorted(k for k in os.environ if k.startswith(("MYSQL_", "MARIADB_")))),
    )

    if cli.dry_run:
        logger.info("DRY-RUN: would query %s replication status (max_lag=%ds)", kind, max_lag_sec)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        replicas = _query_postgres(timeout_sec) if kind == "postgres" else _query_mysql(timeout_sec)
    except QueryError as e:
        fail(report, str(e), json_report=cli.json_report, exit_code=e.exit_code)
    if not replicas:
        where = (
            "no standby connected to this primary"
            if kind == "postgres"
            else "no replication configured"
        )
        fail(report, f"{where}: nothing is replicating", json_report=cli.json_report, exit_code=1)

    rc = _judge_all(report, replicas, Limits(max_lag_sec, max_bytes_behind))
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
