#!/usr/bin/env python3
r"""Purpose: extract top-N slow queries from pg_stat_statements.

Tags: database, postgres, slow-queries, pg_stat_statements
Deps-Required: psql
Deps-Optional:
OS: both
Status: released

Reads `pg_stat_statements` (the canonical Postgres slow-query view)
and emits the top-N entries by `total_exec_time` or
`mean_exec_time`, with a normalized snippet of the query text.

Pre-requisites for the target database:

  1. The pg_stat_statements extension is enabled:
       shared_preload_libraries = 'pg_stat_statements'
       CREATE EXTENSION pg_stat_statements;
  2. Any role can read the view, but only superusers and roles with the
     privileges of `pg_read_all_stats` see the query text of other users.

Connection info comes from the standard libpq env vars:
PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE.

`--reset` calls pg_stat_statements_reset() after the capture; by default
only superusers may (PostgreSQL grants it to others with GRANT). A reset
that fails is status 2: the statistics were not cleared.

Exit 0 when captured (and reset, when asked); 2 when psql is missing, a
query fails, or its output cannot be read.

Examples:
  slow-query-extractor.py --top 10 --order total_time
  slow-query-extractor.py --top 25 --order mean_time \
      --json-report=/var/log/slow.json --reset
"""

from __future__ import annotations

import re
import shutil
import subprocess
from dataclasses import dataclass
from typing import Annotated, Final, Literal

import typer

from utilifex.cli import (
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
    name="slow-query-extractor",
    category="database",
    help_text="Extract top-N slow queries from pg_stat_statements.",
)

DEFAULT_TOP: Final = 10
# PostgreSQL's LIMIT takes a bigint; past it the query fails with "bigint out of range".
MAX_TOP: Final = 2**63 - 1
QUERY_TIMEOUT_S: Final = 15
FIELD_SEP: Final = "\x1f"
ROW_FIELDS: Final = 6
DISPLAY_CAP: Final = 240

ORDER_BY: Final[dict[str, str]] = {
    "total_time": "total_exec_time DESC",
    "mean_time": "mean_exec_time DESC",
    "calls": "calls DESC",
    "rows": "rows DESC",
}


@dataclass(frozen=True, slots=True)
class Row:
    """One row from pg_stat_statements."""

    query: str
    calls: int
    total_ms: float
    mean_ms: float
    stddev_ms: float
    rows: int


_NORMALIZE_RE: Final = re.compile(r"\s+")


def _normalize(query: str) -> str:
    """Collapse whitespace; trim long queries to 240 chars."""
    q = _NORMALIZE_RE.sub(" ", query.strip())
    return q if len(q) <= DISPLAY_CAP else q[: DISPLAY_CAP - 3] + "..."


class PsqlError(Exception):
    """psql could not run the query, or its output could not be read."""


def _run_psql(query: str) -> str:
    """Run one query with psql and return its unaligned output.

    psql exits 1 for its own fatal error, 2 when the connection went bad and 3 when the
    query failed under ON_ERROR_STOP ("Exit Status" in the psql manual); each is a failure.
    """
    psql = shutil.which("psql")
    if psql is None:
        raise PsqlError("psql not installed")
    cmd = [psql, "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-F", FIELD_SEP, "-c", query]
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            cmd,
            check=False,
            capture_output=True,
            text=True,
            timeout=QUERY_TIMEOUT_S,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise PsqlError(f"psql did not finish: {e}") from e
    if proc.returncode != 0:
        raise PsqlError(f"psql exited {proc.returncode}: {proc.stderr.strip()[:200]}")
    return proc.stdout


def _build_query(order: str, top: int) -> str:
    """Compose the pg_stat_statements query.

    `order_clause` and `top` come from a closed allow-list (ORDER_BY) and
    Typer's `min=1` int validation respectively, so this is not a user-
    controlled SQL surface.
    """
    order_clause = ORDER_BY[order]
    fixed = (
        "SELECT calls, round(total_exec_time::numeric, 1), "
        "round(mean_exec_time::numeric, 1), round(stddev_exec_time::numeric, 1), "
        "rows, regexp_replace(query, '\\s+', ' ', 'g') FROM pg_stat_statements "
    )
    return f"{fixed}ORDER BY {order_clause} LIMIT {top}"


def _parse_rows(text: str) -> list[Row]:
    """Unit-separator-delimited psql output -> Row list; the query text is the last field."""
    out: list[Row] = []
    for line in text.splitlines():
        if not line.strip():
            continue
        parts = line.split(FIELD_SEP, ROW_FIELDS - 1)
        try:
            if len(parts) != ROW_FIELDS:
                raise ValueError(f"{len(parts)} fields")
            out.append(
                Row(
                    calls=int(parts[0]),
                    total_ms=float(parts[1]),
                    mean_ms=float(parts[2]),
                    stddev_ms=float(parts[3]),
                    rows=int(parts[4]),
                    query=_normalize(parts[5]),
                )
            )
        except ValueError as e:
            raise PsqlError(f"unreadable pg_stat_statements row ({e}): {line!r}") from e
    return out


def _format_table(rows: list[Row]) -> list[str]:
    """Pretty-print the top-N rows."""
    if not rows:
        return ["(no rows returned)"]
    lines: list[str] = []
    lines.append(
        f"{'calls':>10} {'total':>12} {'mean':>10} {'stddev':>10} {'rows':>10}  query",
    )
    for r in rows:
        lines.append(
            f"{r.calls:>10} {r.total_ms:>10.1f}ms {r.mean_ms:>8.1f}ms "
            f"{r.stddev_ms:>8.1f}ms {r.rows:>10}  {r.query}",
        )
    return lines


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    top: Annotated[
        int,
        typer.Option("--top", help="Number of rows to surface.", min=1, max=MAX_TOP),
    ] = DEFAULT_TOP,
    order: Annotated[
        Literal["total_time", "mean_time", "calls", "rows"],
        typer.Option(
            "--order",
            help=f"Order by: {', '.join(sorted(ORDER_BY))} (default: total_time).",
        ),
    ] = "total_time",
    reset: Annotated[
        bool,
        typer.Option(
            "--reset/--no-reset",
            help="Call pg_stat_statements_reset() after capturing; a failed reset is status 2.",
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Extract top-N slow queries from pg_stat_statements."""
    del show_version
    prepare_context(
        ctx,
        name="slow-query-extractor",
        category="database",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("slow-query-extractor", "database")
    report.set_param("top", top)
    report.set_param("order", order)
    report.set_param("reset", reset)
    report.set_param("dry_run", cli.dry_run)

    if cli.dry_run:
        logger.info(
            "DRY-RUN: would query pg_stat_statements (top=%d, order=%s, reset=%s)",
            top,
            order,
            reset,
        )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        rows = _parse_rows(_run_psql(_build_query(order, top)))
    except PsqlError as e:
        fail(report, f"capture failed: {e}", json_report=cli.json_report)
    report.set_count("rows", len(rows))
    if rows:
        report.set_count("max_total_ms_x10", int(rows[0].total_ms * 10))
        report.set_count("max_mean_ms_x10", int(max(r.mean_ms for r in rows) * 10))
    for line in _format_table(rows):
        logger.info("%s", line)

    if reset:
        try:
            _run_psql("SELECT pg_stat_statements_reset()")
        except PsqlError as e:
            fail(report, f"reset failed, statistics not cleared: {e}", json_report=cli.json_report)
        report.set_count("reset_called", 1)

    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
